import Foundation

/// 协作台性能探针。看板和信箱在关键位置报一声：视图重算一次 `body`、解析一次 Markdown、读一次库、算一次布局。
/// 平时没有人读它，每一下只是一次不争用的加锁和数组自增；离屏 harness 接上它来数「一次刷新里各做了多少事、各花了多久」。
/// 协作台的卡顿（2026-12-10）就是靠它量出来、又靠它确认修好的，所以留在代码里当回归检查的依据。
/// 只在「一次重算 / 一次读库」这种粒度上用，别逐像素、逐字符地报。
enum CollabPerf {
    enum Event: Int, CaseIterable, Sendable {
        // 协作台窗口与 Raw Logs
        case windowBody, topBarBody, sidebarBody, roleRowBody, middleColumnBody, threadRowBody, timelineBody, cardBody
        case searchFieldBody, composerBody
        case markdownRender, mailSnapshotRefresh, mailReloadMessages
        // 读回来的结果真的换了界面上的数据（和原来一样就不记）
        case mailMessagesApplied, mailItemsApplied
        // 协作台的那份转发（`AgentMailFeed`）真的往外发了一次：采样心跳时它应该是 0
        case feedPublish
        // 任务看板：`boardReload` 是真的去后台读了一次，`boardReloadApplied` 是读回来的结果对得上世代号、被用了
        case boardBody, boardListBody, boardDetailBody, graphCardBody, graphCanvasDraw, graphLayoutCompute
        case activityBody, activityCollect, activityRows, boardReloadRequested, boardReload, boardReloadApplied
        // 读库（在哪个线程上调用的，由调用处决定；样本里分得清主线程和后台）
        case dbBoardTasks, dbBoardAgents, dbBoardDetail, dbMailMessages, dbThreadSummary
    }

    struct Sample: Equatable, Sendable {
        var count = 0
        var nanoseconds: UInt64 = 0
        /// 其中在主线程上同步做的。读库的几项要求这里是 0：界面里不许再同步等数据库。
        var mainThreadCount = 0
        var mainThreadNanoseconds: UInt64 = 0
        var milliseconds: Double { Double(nanoseconds) / 1_000_000 }
        var mainThreadMilliseconds: Double { Double(mainThreadNanoseconds) / 1_000_000 }
    }

    private final class Ledger: @unchecked Sendable {
        let lock = NSLock()
        var counts = [Int](repeating: 0, count: Event.allCases.count)
        var nanoseconds = [UInt64](repeating: 0, count: Event.allCases.count)
        var mainCounts = [Int](repeating: 0, count: Event.allCases.count)
        var mainNanoseconds = [UInt64](repeating: 0, count: Event.allCases.count)
    }

    private static let ledger = Ledger()

    /// 排查时用：开着的时候每件事按先后记一笔（带时刻），用来看一件事情里各步的先后与间隔。平时不开。
    private final class Trace: @unchecked Sendable {
        let lock = NSLock()
        var enabled = false
        var entries: [(event: Event, at: UInt64)] = []
    }

    private static let trace = Trace()

    /// 开 / 关追踪。打开时从头记。
    static var isTracing: Bool {
        get {
            trace.lock.lock()
            defer { trace.lock.unlock() }
            return trace.enabled
        }
        set {
            trace.lock.lock()
            if newValue { trace.entries.removeAll(keepingCapacity: true) }
            trace.enabled = newValue
            trace.lock.unlock()
        }
    }

    /// 追踪记下的事，每件一行：自第一件起过了多少毫秒。
    static func traceReport() -> [String] {
        trace.lock.lock()
        defer { trace.lock.unlock() }
        guard let first = trace.entries.first?.at else { return [] }
        return trace.entries.map { "+\(String(format: "%.1f", Double($0.at &- first) / 1_000_000)) ms \($0.event)" }
    }

    private static func record(_ event: Event, _ elapsed: UInt64) {
        let onMain = Thread.isMainThread
        ledger.lock.lock()
        ledger.counts[event.rawValue] &+= 1
        ledger.nanoseconds[event.rawValue] &+= elapsed
        if onMain {
            ledger.mainCounts[event.rawValue] &+= 1
            ledger.mainNanoseconds[event.rawValue] &+= elapsed
        }
        ledger.lock.unlock()
        trace.lock.lock()
        if trace.enabled { trace.entries.append((event, DispatchTime.now().uptimeNanoseconds)) }
        trace.lock.unlock()
    }

    /// 这件事发生了一次。
    static func note(_ event: Event) {
        record(event, 0)
    }

    /// 这件事发生了一次，并记下它花了多久。
    @inline(__always)
    static func time<T>(_ event: Event, _ body: () throws -> T) rethrows -> T {
        let start = DispatchTime.now().uptimeNanoseconds
        defer { record(event, DispatchTime.now().uptimeNanoseconds &- start) }
        return try body()
    }

    /// 自上一次清零以来各项的次数与总耗时（没发生过的项也有，次数是 0）。
    static func snapshot() -> [Event: Sample] {
        ledger.lock.lock()
        defer { ledger.lock.unlock() }
        var result: [Event: Sample] = [:]
        for event in Event.allCases {
            result[event] = Sample(
                count: ledger.counts[event.rawValue], nanoseconds: ledger.nanoseconds[event.rawValue],
                mainThreadCount: ledger.mainCounts[event.rawValue], mainThreadNanoseconds: ledger.mainNanoseconds[event.rawValue]
            )
        }
        return result
    }

    /// 清零。
    static func reset() {
        ledger.lock.lock()
        ledger.counts = [Int](repeating: 0, count: Event.allCases.count)
        ledger.nanoseconds = [UInt64](repeating: 0, count: Event.allCases.count)
        ledger.mainCounts = [Int](repeating: 0, count: Event.allCases.count)
        ledger.mainNanoseconds = [UInt64](repeating: 0, count: Event.allCases.count)
        ledger.lock.unlock()
    }

    /// 打成一行里读得动的样子：只列发生过的，按次数从多到少。
    static func report() -> String {
        snapshot()
            .filter { $0.value.count > 0 }
            .sorted { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key.rawValue < $1.key.rawValue }
            .map { "\($0.key) ×\($0.value.count)" + ($0.value.nanoseconds > 0 ? String(format: " %.2fms", $0.value.milliseconds) : "") }
            .joined(separator: "，")
    }
}
