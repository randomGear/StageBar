import AppKit
import Foundation

/// 可用的新版本信息（来自 GitHub Releases 的 `releases/latest`）。
struct UpdateInfo: Equatable {
    let version: String
    let tagName: String
    let releaseURL: URL
    /// `StageBar-<tag>-macos-arm64.zip` 的下载地址；Release 没有这个产物时为 nil，只能手动下载安装。
    let zipDownloadURL: URL?
    /// `SHA256SUMS.txt` 的下载地址；缺失时为 nil。
    let checksumsURL: URL?
    /// Release 正文（已去除首尾空白）。
    let releaseNotes: String?

    /// Release 同时带有 ZIP 产物与 SHA256SUMS.txt 才能应用内更新（fail-closed）。
    var canAutoUpdate: Bool { zipDownloadURL != nil && checksumsURL != nil }

    /// 与 `package_release.sh` / `release.yml` 约定的产物文件名（tag 带前缀 v）。
    static func zipAssetName(forTagName tagName: String) -> String {
        "StageBar-\(tagName)-macos-arm64.zip"
    }

    static let checksumsAssetName = "SHA256SUMS.txt"
}

enum UpdateCheckState: Equatable {
    case idle
    case checking
    case upToDate
    case available(UpdateInfo)
    /// 应用内更新：下载中；`progress` 取 0.0...1.0，总大小未知时为 nil。
    case downloading(info: UpdateInfo, progress: Double?)
    /// 下载完成，正在做 SHA-256 / Bundle ID / 签名校验。
    case verifying(info: UpdateInfo)
    /// 校验通过，正在替换安装并重启。
    case installing(info: UpdateInfo)
    /// 手动检查失败，或应用内更新中途失败时带有可展示的文案；自动检查失败保持静默。
    case failed(String)
}

/// 更新流程的「阶段」。下载进度不算阶段变化——否则菜单栏右键菜单要跟着每 100ms 重建一次。
enum UpdateCheckPhase: Equatable {
    case idle
    case checking
    case upToDate
    case available
    case downloading
    case verifying
    case installing
    case failed

    init(_ state: UpdateCheckState) {
        switch state {
        case .idle: self = .idle
        case .checking: self = .checking
        case .upToDate: self = .upToDate
        case .available: self = .available
        case .downloading: self = .downloading
        case .verifying: self = .verifying
        case .installing: self = .installing
        case .failed: self = .failed
        }
    }
}

struct UpdateCheckError: LocalizedError {
    let message: String

    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? { message }
}

/// 菜单栏右键菜单里更新条目用到的动作，由 AppDelegate 提供选择器。
struct UpdateMenuActions {
    let startUpdate: Selector
    /// 下载 / 校验 / 安装进行中，或更新出错时，点菜单条目唤出偏好设置窗口查看进度与原因。
    let showProgress: Selector
    let openReleasePage: Selector
    let copyUpgradeCommand: Selector
}

/// 轻量 GitHub Releases 版本检查（零依赖 `URLSession`）+ 应用内自动更新的状态编排。
@MainActor
final class UpdateChecker: ObservableObject {
    @Published private(set) var state: UpdateCheckState = .idle {
        didSet {
            // 只在「阶段」变化时回调：下载进度每隔 100ms 就变一次，不能让 AppDelegate 跟着高频重建菜单
            if UpdateCheckPhase(oldValue) != UpdateCheckPhase(state) {
                onStateChanged?(state)
            }
        }
    }

    /// 阶段变化回调：AppDelegate 借此刷新菜单栏右键菜单。
    var onStateChanged: ((UpdateCheckState) -> Void)?

    /// 正式环境取 `CFBundleShortVersionString`；声明为 var 便于测试注入。
    var currentVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""

    /// 与 README 一致的安装 / 升级一键命令。`nonisolated`：`UpdaterSupport` 的纯函数也要引用它。
    nonisolated static let upgradeCommand = "curl -fsSL https://raw.githubusercontent.com/randomGear/StageBar/main/install.sh | bash"

    private static let releasesLatestAPI = URL(string: "https://api.github.com/repos/randomGear/StageBar/releases/latest")!
    private static let releasesPageURL = URL(string: "https://github.com/randomGear/StageBar/releases/latest")!
    private static let lastCheckKey = "StageBar.lastUpdateCheck.v1"
    /// 自动静默检查周期与节流间隔：每 1 小时检查一次。
    static let autoCheckInterval: TimeInterval = 60 * 60

    private let session: URLSession
    private let updater: AppUpdater
    private var periodicCheckTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    /// `updater` 传 nil 时在 init 体内创建：`@MainActor` 类型的默认参数会在非隔离上下文里求值。
    init(session: URLSession = UpdateChecker.makeSession(), updater: AppUpdater? = nil) {
        self.session = session
        self.updater = updater ?? AppUpdater()
    }

    deinit {
        periodicCheckTimer?.invalidate()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    /// `nonisolated`：默认参数在非隔离上下文中求值，而 URLSession 的创建本身与主线程无关。
    nonisolated private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    /// 处于 `.available` 时的新版本信息；更新进行中 / 失败后为 nil。
    var availableUpdate: UpdateInfo? {
        if case .available(let info) = state {
            return info
        }
        return nil
    }

    /// 应用内更新是否正在进行（下载 / 校验 / 安装）。
    var isInstallingUpdate: Bool {
        switch state {
        case .downloading, .verifying, .installing: return true
        default: return false
        }
    }

    /// 应用内更新失败时留下的版本信息：菜单据此提示「查看详情」，「重试」据此直接重新下载。
    private(set) var failedUpdate: UpdateInfo?

    /// 启动后的静默检查 + 常驻后台每 1 小时定时检查（休眠唤醒满 1 小时也会顺带静默查一次）。
    func scheduleAutomaticCheckIfDue(delay: TimeInterval = 5) {
        startPeriodicCheckLoopIfNeeded()
        guard !isAutoCheckThrottled else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.checkIfDueSilently()
        }
    }

    func stopAutomaticChecks() {
        periodicCheckTimer?.invalidate()
        periodicCheckTimer = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
    }

    private func startPeriodicCheckLoopIfNeeded() {
        if periodicCheckTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: Self.autoCheckInterval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.checkIfDueSilently()
                }
            }
            // 允许系统合并唤醒（Timer Coalescing），兼顾续航
            timer.tolerance = 60
            periodicCheckTimer = timer
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    // 刚唤醒时 Wi-Fi 往往还在重连，稍等 10 秒再按节流规则静默检查
                    try? await Task.sleep(for: .seconds(10))
                    await self?.checkIfDueSilently()
                }
            }
        }
    }

    private func checkIfDueSilently() async {
        guard !isAutoCheckThrottled else { return }
        await check(manual: false)
    }

    func checkManually() {
        Task { @MainActor [weak self] in
            await self?.check(manual: true)
        }
    }

    func check(manual: Bool) async {
        // 更新进行中不被新的检查打断，否则界面会从「下载中」跳回「发现新版本」
        switch state {
        case .checking, .downloading, .verifying, .installing: return
        default: break
        }
        let previousState = state
        // 静默后台检查时，若此前已发现新版本，不先把状态切成 .checking 避免菜单闪烁
        if manual || !isAvailable(previousState) {
            state = .checking
        }
        failedUpdate = nil
        // 无论成败都记一次时间戳，避免离线时反复请求
        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)

        var request = URLRequest(url: Self.releasesLatestAPI)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("StageBar/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            // GitHub 未鉴权接口每小时 60 次，超出会返回 403 / 429
            guard http.statusCode == 200 else {
                throw UpdateCheckError(http.statusCode == 403 || http.statusCode == 429
                    ? "GitHub 接口请求过于频繁，请稍后再试（HTTP \(http.statusCode)）"
                    : "GitHub 返回了异常状态（HTTP \(http.statusCode)）")
            }
            let info: UpdateInfo?
            do {
                info = try Self.parse(releaseJSON: data, currentVersion: currentVersion)
            } catch {
                throw UpdateCheckError("无法解析 GitHub 返回的版本信息")
            }
            state = info.map { .available($0) } ?? .upToDate
        } catch {
            // 无论手动还是自动检查，失败时若此前已发现新版本则还原 previousState，不盖掉「立即更新」提示
            if isAvailable(previousState) {
                state = previousState
            } else if manual {
                state = .failed("无法完成检查：\(error.localizedDescription)")
            } else {
                state = .idle
            }
        }
    }

    private func isAvailable(_ state: UpdateCheckState) -> Bool {
        if case .available = state { return true }
        return false
    }

    // MARK: - 应用内更新

    /// 对当前的 `availableUpdate` 启动应用内更新。只在 `.available` 状态下生效，重复调用不会触发第二次下载。
    func startAutoUpdate() {
        guard case .available(let info) = state, info.canAutoUpdate else { return }
        failedUpdate = nil
        state = .downloading(info: info, progress: nil)
        updater.start(info: info) { [weak self] event in
            self?.handle(event, for: info)
        }
    }

    /// 取消进行中的下载，状态回到 `.available`；不在下载阶段时什么都不做。
    func cancelUpdate() {
        guard case .downloading(let info, _) = state else { return }
        updater.cancel()
        state = .available(info)
    }

    /// 「重试」：应用内更新失败时用上一次的版本信息直接重新下载；检查失败时重新检查。
    func retry() {
        guard case .failed = state else { return }
        if let info = failedUpdate, info.canAutoUpdate {
            state = .available(info)
            startAutoUpdate()
        } else {
            checkManually()
        }
    }

    /// 当前（或刚才失败的）更新对应的发布页。
    var releasePageURL: URL {
        if case .available(let info) = state { return info.releaseURL }
        if case .downloading(let info, _) = state { return info.releaseURL }
        if case .verifying(let info) = state { return info.releaseURL }
        if case .installing(let info) = state { return info.releaseURL }
        return failedUpdate?.releaseURL ?? Self.releasesPageURL
    }

    func openReleasePage() {
        NSWorkspace.shared.open(releasePageURL)
    }

    func copyUpgradeCommand() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.upgradeCommand, forType: .string)
    }

    private func handle(_ event: AppUpdater.Event, for info: UpdateInfo) {
        switch event {
        case .progress(let value):
            state = .downloading(info: info, progress: value)
        case .verifying:
            state = .verifying(info: info)
        case .installing:
            state = .installing(info: info)
        case .finished:
            // 替换脚本已启动，当前进程马上退出，不必再改状态
            break
        case .failed(let error):
            switch error {
            case .cancelled, .signatureChangeDeclined:
                // 用户主动放弃：回到「发现新版本」，临时文件已由 AppUpdater 清理
                state = .available(info)
            default:
                failedUpdate = info
                state = .failed("更新失败：\(error.localizedDescription)")
            }
        }
    }

    private var isAutoCheckThrottled: Bool {
        guard let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date else { return false }
        return Date().timeIntervalSince(last) < Self.autoCheckInterval
    }

    // MARK: - 菜单栏右键菜单

    /// 右键菜单里与更新有关的条目；没有需要展示的内容时返回空数组（调用方据此决定要不要加分隔线）。
    static func updateMenuItems(
        for state: UpdateCheckState,
        failedUpdate: UpdateInfo?,
        actions: UpdateMenuActions
    ) -> [NSMenuItem] {
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            NSMenuItem(title: title, action: action, keyEquivalent: "")
        }

        switch state {
        case .idle, .checking, .upToDate:
            return []
        case .available(let info):
            var items: [NSMenuItem] = []
            if info.canAutoUpdate {
                items.append(item("立即更新到 v\(info.version)…", actions.startUpdate))
                items.append(item("前往下载", actions.openReleasePage))
            } else {
                items.append(item("发现新版本 v\(info.version) — 前往下载", actions.openReleasePage))
            }
            items.append(item("复制一键升级命令", actions.copyUpgradeCommand))
            return items
        case .downloading(let info, let progress):
            if let progress {
                let percent = Int((max(0, min(progress, 1)) * 100).rounded())
                return [item("正在下载更新 v\(info.version)（\(percent)%）…", actions.showProgress)]
            }
            return [item("正在下载更新 v\(info.version)…", actions.showProgress)]
        case .verifying:
            return [item("正在校验安装包与签名…", actions.showProgress)]
        case .installing:
            return [item("正在安装并重启 StageBar…", actions.showProgress)]
        case .failed(let message) where failedUpdate != nil:
            return [item("更新未完成：\(message) — 查看详情…", actions.showProgress)]
        case .failed:
            // 只是手动「检查更新」失败，不打扰菜单；偏好设置里有原因和重试
            return []
        }
    }

    // MARK: - 解析

    /// 解析 `releases/latest` 响应；远程版本不比 `currentVersion` 新时返回 nil。
    static func parse(releaseJSON data: Data, currentVersion: String) throws -> UpdateInfo? {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = object["tag_name"] as? String else {
            throw URLError(.cannotParseResponse)
        }
        let version = normalize(tagName)
        guard isNewer(version, than: currentVersion) else { return nil }
        let urlString = object["html_url"] as? String
        let assets = object["assets"] as? [[String: Any]] ?? []
        func assetURL(named name: String) -> URL? {
            for asset in assets where asset["name"] as? String == name {
                guard let link = asset["browser_download_url"] as? String else { continue }
                return URL(string: link)
            }
            return nil
        }
        let notes = (object["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return UpdateInfo(
            version: version,
            tagName: tagName,
            releaseURL: urlString.flatMap(URL.init(string:)) ?? releasesPageURL,
            zipDownloadURL: assetURL(named: UpdateInfo.zipAssetName(forTagName: tagName)),
            checksumsURL: assetURL(named: UpdateInfo.checksumsAssetName),
            releaseNotes: (notes?.isEmpty ?? true) ? nil : notes
        )
    }

    /// `v0.8.0` / `0.8.0-rc1` → `0.8.0`：去掉前缀 v 与预发布后缀，只保留语义化版本数字。
    static func normalize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        return text.split(whereSeparator: { $0 == "-" || $0 == "+" }).first.map(String.init) ?? text
    }

    /// 语义化版本比较：仅当远程版本严格大于本地版本时才提示；本地版本缺失时不提示，避免误报。
    static func isNewer(_ remote: String, than local: String) -> Bool {
        guard !local.isEmpty else { return false }
        let remoteParts = remote.split(separator: ".").map { Int($0) ?? 0 }
        let localParts = local.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(remoteParts.count, localParts.count) {
            let remoteValue = index < remoteParts.count ? remoteParts[index] : 0
            let localValue = index < localParts.count ? localParts[index] : 0
            if remoteValue != localValue {
                return remoteValue > localValue
            }
        }
        return false
    }
}
