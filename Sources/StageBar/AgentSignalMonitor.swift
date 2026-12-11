import AppKit
import Darwin
import Foundation

/// GUI Agent 工作状态信号中心。
///
/// 来源有两路，Hook 优先：各 Agent 的生命周期 Hook 把状态写成 `~/.stagebar/signals/<应用>-<会话>.json`
/// （见 `AgentHookInstaller` 托管的脚本），这里用目录事件源零轮询地监听；Gemini 另有只读的窗口探测兜底。
/// 同一应用的多个会话按 `waiting > working > justFinished > idle` 聚合成一个状态，从「工作中 / 等待确认」
/// 回到「空闲」后先亮 20 秒「刚刚完成」（用户切到这个应用时提前收掉）。设置页的「测试状态灯」是第三路，盖在真实信号上面。
///
/// 文件读取与清理都在后台串行队列；主线程只做聚合。
@MainActor
final class AgentSignalMonitor {
    /// 目录事件后的节流：一次 Hook 的原子替换只触发一次重扫。
    nonisolated static let debounceInterval: TimeInterval = 0.08
    /// 从「工作中 / 等待确认」回到「空闲」后，「刚刚完成」的停留时长。
    /// 8 秒在切窗间隙容易错过，所以放到 20 秒；用户切进这个应用时由 `clearJustFinished(bundleID:)` 提前收掉，不会残留。
    nonisolated static let justFinishedDuration: TimeInterval = 20
    /// `working` / `waiting` 这么久没有新信号就当作失联，降级为空闲。
    nonisolated static let staleInterval: TimeInterval = 5 * 60
    /// 看门狗巡检间隔：清理失联的 working 与过期的文件。
    nonisolated static let watchdogInterval: TimeInterval = 30
    /// 空闲信号的保留时长，过期后清掉，目录不会无限变大。
    nonisolated static let idleFileLifetime: TimeInterval = 30 * 60

    nonisolated static func defaultDirectory() -> URL {
        AgentHookInstaller.defaultStageBarDirectory().appendingPathComponent("signals", isDirectory: true)
    }

    let directory: URL

    /// 各应用当前的状态；`idle` 不在其中。
    private(set) var snapshots: [String: AgentSignalSnapshot] = [:]
    var onSignalsChanged: (([String: AgentSignalSnapshot]) -> Void)?

    private(set) lazy var geminiAXObserver = GeminiAXObserver(
        hookSilence: { [weak self] in self?.secondsSinceLastHookSignal(for: GeminiAXObserver.bundleID) },
        onSnapshot: { [weak self] snapshot in
            self?.setAXSnapshot(snapshot, for: GeminiAXObserver.bundleID)
        }
    )

    // 三路来源各自保存，发布时再合并
    private var hookSnapshots: [String: AgentSignalSnapshot] = [:]
    private var axSnapshots: [String: AgentSignalSnapshot] = [:]
    private var testSnapshots: [String: AgentSignalSnapshot] = [:]

    // 聚合用的记忆
    private var lastHookSignalDates: [String: Date] = [:]
    private var lastRawStates: [String: AgentWorkState] = [:]
    private var lastActiveSnapshots: [String: AgentSignalSnapshot] = [:]
    private var justFinishedUntil: [String: Date] = [:]
    /// 应用退出时递增：之前读到的文件内容一律作废，不会在清空之后又把旧状态写回来。
    private var generation = 0

    private var justFinishedTask: Task<Void, Never>?
    private var testTask: Task<Void, Never>?

    // 目录监听
    private var isRunning = false
    private var fileSource: DispatchSourceFileSystemObject?
    private var watchdogTimer: DispatchSourceTimer?
    private var debounceItem: DispatchWorkItem?
    private let ioQueue = DispatchQueue(label: "dev.stagebar.agent-signal.io", qos: .utility)

    init(directory: URL = AgentSignalMonitor.defaultDirectory()) {
        self.directory = directory
    }

    deinit {
        MainActor.assumeIsolated {
            fileSource?.cancel()
            watchdogTimer?.cancel()
            debounceItem?.cancel()
            justFinishedTask?.cancel()
            testTask?.cancel()
        }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        // 启动时不主动创建 ~/.stagebar/signals：从未启用过状态灯的用户目录保持干净；
        // 目录已存在（或之后启用 Hook / 外部脚本写入时再创建）即自动接入监听。
        reopenDirectory(createIfMissing: false)
        startWatchdog()
        // Gemini 的窗口探测由 StageStore 打开开关时才会真正开始，这里不用启动
        if fileSource != nil {
            scheduleRescan()
        }
    }

    /// 首次启用 Hook 状态灯时确保信号目录存在并立即建立目录监听。
    func ensureSignalDirectoryWatching() {
        guard isRunning else { return }
        reopenDirectory(createIfMissing: true)
        scheduleRescan()
    }

    /// 停止之后不再有任何动作：定时器与事件源可能已经排在主队列里，靠 `isRunning` 挡住。
    func stop() {
        isRunning = false
        fileSource?.cancel()
        fileSource = nil
        watchdogTimer?.cancel()
        watchdogTimer = nil
        debounceItem?.cancel()
        debounceItem = nil
        justFinishedTask?.cancel()
        testTask?.cancel()
        geminiAXObserver.stop()
    }

    // MARK: - 目录监听

    private func reopenDirectory(createIfMissing: Bool = false) {
        guard isRunning else { return }
        fileSource?.cancel()
        fileSource = nil
        if !FileManager.default.fileExists(atPath: directory.path) {
            guard createIfMissing else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 目录被删掉重建后旧的描述符就失效了，重开一次
                if let events = source?.data, !events.intersection([.delete, .rename]).isEmpty {
                    self.reopenDirectory(createIfMissing: false)
                }
                self.scheduleRescan()
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        fileSource = source
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.watchdogInterval, repeating: Self.watchdogInterval, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.watchdogTick() }
        }
        timer.resume()
        watchdogTimer = timer
    }

    /// 立即做一次看门狗巡检：唤醒 / 解锁后调用，失联的 working 不用等到下一个节拍。
    func sweepNow() {
        watchdogTick()
    }

    private func watchdogTick() {
        guard isRunning else { return }
        if fileSource == nil { reopenDirectory(createIfMissing: false) }
        guard fileSource != nil else { return }
        let directory = self.directory
        let generation = self.generation
        ioQueue.async {
            let now = Date()
            // 先读后清：失联的 working 在 apply 里按「失联」处理，不会闪一下「刚刚完成」
            let records = Self.readRecords(in: directory, now: now)
            Self.pruneFiles(in: directory, now: now)
            Task { @MainActor [weak self] in self?.apply(records, generation: generation) }
        }
    }

    private func scheduleRescan() {
        guard isRunning else { return }
        debounceItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let directory = self.directory
            let generation = self.generation
            self.ioQueue.async {
                let records = Self.readRecords(in: directory, now: Date())
                Task { @MainActor [weak self] in self?.apply(records, generation: generation) }
            }
        }
        debounceItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounceInterval, execute: item)
    }

    // MARK: - 聚合

    private func apply(_ records: [AgentSignalRecord], generation: Int) {
        guard isRunning, generation == self.generation else { return }
        let now = Date()

        // 同一会话只看最新的一份
        var latest: [String: AgentSignalRecord] = [:]
        for record in records {
            let key = record.bundleID + "\u{0}" + record.sessionID
            if let existing = latest[key], existing.timestamp > record.timestamp { continue }
            latest[key] = record
        }

        var next: [String: AgentSignalSnapshot] = [:]
        var sawGeminiHook = false
        for record in latest.values {
            if record.timestamp > (lastHookSignalDates[record.bundleID] ?? .distantPast) {
                lastHookSignalDates[record.bundleID] = record.timestamp
            }
            // 最近有 Hook 信号的应用以 Hook 为准（哪怕它报的是空闲），窗口探测的结论作废
            if now.timeIntervalSince(record.timestamp) < GeminiAXObserver.hookSilenceThreshold {
                axSnapshots[record.bundleID] = nil
                if record.bundleID == GeminiAXObserver.bundleID { sawGeminiHook = true }
            }
            guard record.state != .idle else { continue }
            guard now.timeIntervalSince(record.timestamp) < Self.staleInterval else {
                // 失联的「工作中 / 等待确认」：降级为空闲，但不算「刚刚完成」
                lastRawStates[record.bundleID] = nil
                continue
            }
            if let current = next[record.bundleID] {
                let priority = record.state.aggregatePriority
                let currentPriority = current.state.aggregatePriority
                guard priority > currentPriority
                    || (priority == currentPriority && record.timestamp > current.updatedAt)
                else { continue }
            }
            next[record.bundleID] = AgentSignalSnapshot(
                bundleID: record.bundleID, state: record.state, detail: record.detail,
                updatedAt: record.timestamp, source: .hook
            )
        }
        hookSnapshots = next
        publish(now: now)
        // Gemini 的 Hook 一说话，窗口观察器就该马上停手，而不是等它的下一个节拍
        if sawGeminiHook { geminiAXObserver.refresh() }
    }

    /// 用户切到这个应用了：「刚刚完成」不用再留到超时，直接收掉（提醒已经送达）。
    /// 不是「刚刚完成」状态时什么都不做，也不会触发回调。
    func clearJustFinished(bundleID: String) {
        guard justFinishedUntil[bundleID] != nil else { return }
        justFinishedUntil[bundleID] = nil
        lastActiveSnapshots[bundleID] = nil
        publish(now: Date())
    }

    /// 合并三路来源并派生「刚刚完成」，有变化才回调。
    private func publish(now: Date) {
        let raw = axSnapshots.merging(hookSnapshots) { hook, _ in hook }
        var result: [String: AgentSignalSnapshot] = [:]
        var nextExpiry: Date?
        let bundles = Set(raw.keys).union(lastRawStates.keys).union(lastActiveSnapshots.keys).union(justFinishedUntil.keys)

        for bundle in bundles {
            let state = raw[bundle]?.state ?? .idle
            if let active = raw[bundle] { lastActiveSnapshots[bundle] = active }

            if state != .idle {
                lastRawStates[bundle] = state
                justFinishedUntil[bundle] = nil
                result[bundle] = raw[bundle]
                continue
            }

            let previous = lastRawStates[bundle]
            lastRawStates[bundle] = nil
            if let until = justFinishedUntil[bundle] {
                if now < until {
                    result[bundle] = AgentSignalSnapshot(bundleID: bundle, state: .justFinished, detail: nil,
                                                         updatedAt: now, source: lastActiveSnapshots[bundle]?.source ?? .hook)
                    nextExpiry = min(nextExpiry ?? until, until)
                } else {
                    justFinishedUntil[bundle] = nil
                    lastActiveSnapshots[bundle] = nil
                }
            } else if previous == .working || previous == .waiting {
                let until = now.addingTimeInterval(Self.justFinishedDuration)
                justFinishedUntil[bundle] = until
                result[bundle] = AgentSignalSnapshot(bundleID: bundle, state: .justFinished, detail: nil,
                                                     updatedAt: now, source: lastActiveSnapshots[bundle]?.source ?? .hook)
                nextExpiry = until
            } else {
                lastActiveSnapshots[bundle] = nil
            }
        }

        // 测试信号盖在真实信号上面
        for (bundle, snapshot) in testSnapshots {
            result[bundle] = snapshot
        }

        justFinishedTask?.cancel()
        if let nextExpiry {
            let delay = max(0, nextExpiry.timeIntervalSinceNow)
            justFinishedTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.publish(now: Date())
            }
        }

        if result != snapshots {
            snapshots = result
            onSignalsChanged?(result)
        }
    }

    // MARK: - 窗口探测来源

    func setAXSnapshot(_ snapshot: AgentSignalSnapshot?, for bundleID: String) {
        guard let snapshot else {
            guard axSnapshots[bundleID] != nil else { return }
            axSnapshots[bundleID] = nil
            publish(now: Date())
            return
        }
        let rebased = AgentSignalSnapshot(bundleID: bundleID, state: snapshot.state, detail: snapshot.detail,
                                          updatedAt: snapshot.updatedAt, source: snapshot.source)
        guard axSnapshots[bundleID] != rebased else { return }
        axSnapshots[bundleID] = rebased
        publish(now: Date())
    }

    /// 最近一次 Hook 信号距今的秒数；从没有过 Hook 信号时为 nil。
    func secondsSinceLastHookSignal(for bundleID: String) -> TimeInterval? {
        lastHookSignalDates[bundleID].map { Date().timeIntervalSince($0) }
    }

    func lastHookSignalDate(for bundleID: String) -> Date? {
        lastHookSignalDates[bundleID]
    }

    // MARK: - 应用退出

    /// 应用退出：内存状态立刻清空（不走「刚刚完成」），信号文件在后台删掉。
    func handleApplicationTermination(bundleID: String) {
        generation += 1
        hookSnapshots[bundleID] = nil
        axSnapshots[bundleID] = nil
        lastHookSignalDates[bundleID] = nil
        lastRawStates[bundleID] = nil
        lastActiveSnapshots[bundleID] = nil
        justFinishedUntil[bundleID] = nil
        let directory = self.directory
        ioQueue.async {
            Self.removeSignalFiles(in: directory, bundleID: bundleID)
        }
        publish(now: Date())
    }

    // MARK: - 测试状态灯

    /// 按顺序演示一遍：工作中（1.5 秒）→ 等待确认（1.5 秒）→ 刚刚完成（2 秒）→ 回到真实状态。
    func runTestSignalSequence(for bundleID: String) {
        guard isRunning else { return }
        testTask?.cancel()
        testTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let steps: [(AgentWorkState, TimeInterval)] = [(.working, 1.5), (.waiting, 1.5), (.justFinished, 2.0)]
            for (state, duration) in steps {
                guard !Task.isCancelled else { return }
                self.testSnapshots[bundleID] = AgentSignalSnapshot(
                    bundleID: bundleID, state: state, detail: state == .justFinished ? nil : "测试状态灯",
                    updatedAt: Date(), source: .test
                )
                self.publish(now: Date())
                try? await Task.sleep(for: .seconds(duration))
            }
            guard !Task.isCancelled else { return }
            self.testSnapshots[bundleID] = nil
            self.publish(now: Date())
        }
    }

    // MARK: - 文件（后台队列）

    /// 文件名只接受 `[A-Za-z0-9._-]` + `.json`：这个目录对外可见，不能顺着文件名读到别处去。
    nonisolated static func isSignalFileName(_ name: String) -> Bool {
        name.hasSuffix(".json") && !name.hasPrefix(".") && AgentSignalRecord.isSafeToken(name)
    }

    /// 与上报脚本一致的安全化：不是 `[A-Za-z0-9._-]` 的一律换成 `_`。
    nonisolated static func sanitized(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            let isLetter = (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
            let isDigit = (0x30...0x39).contains(scalar.value)
            let allowed = isLetter || isDigit || scalar == "." || scalar == "_" || scalar == "-"
            result.unicodeScalars.append(allowed ? scalar : "_")
        }
        return result
    }

    nonisolated private static func signalFileURLs(in directory: URL, prefix: String = "") -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names
            .filter { isSignalFileName($0) && $0.hasPrefix(prefix) }
            .sorted()
            .map { directory.appendingPathComponent($0) }
    }

    nonisolated private static func readRecords(in directory: URL, now: Date) -> [AgentSignalRecord] {
        signalFileURLs(in: directory).compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
            return AgentSignalRecord(json: json, now: now)
        }
    }

    /// 看门狗：清掉失联的 `working` / `waiting` 文件与过期的空闲文件；脚本没来得及改名的临时文件
    /// 与读不懂的文件放一小时再清，避免和正在写的脚本抢。
    nonisolated private static func pruneFiles(in directory: URL, now: Date) {
        let fileManager = FileManager.default
        let names = (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names {
            let url = directory.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  let modified = attributes[.modificationDate] as? Date
            else { continue }
            let age = now.timeIntervalSince(modified)

            if isSignalFileName(name) {
                let record = (try? Data(contentsOf: url))
                    .flatMap { try? JSONSerialization.jsonObject(with: $0) }
                    .flatMap { AgentSignalRecord(json: $0, now: now) }
                guard let record else {
                    if age > 3600 { try? fileManager.removeItem(at: url) }
                    continue
                }
                let lifetime = record.state == .idle ? idleFileLifetime : staleInterval
                if now.timeIntervalSince(record.timestamp) > lifetime {
                    try? fileManager.removeItem(at: url)
                }
            } else if name.hasPrefix(".tmp-"), age > 3600 {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    nonisolated private static func removeSignalFiles(in directory: URL, bundleID: String) {
        for url in signalFileURLs(in: directory, prefix: sanitized(bundleID) + "-") {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
