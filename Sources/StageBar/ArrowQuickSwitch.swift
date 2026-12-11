import AppKit
import CoreGraphics

/// 方向键快速切换的纯逻辑，离线测试直接调用。
enum ArrowQuickSwitchLogic {
    /// 第一次按方向键时的起点：从当前活跃应用的下一项 / 上一项开始；
    /// 活跃应用不在列表里时，向下从第一项、向上从最后一项开始。
    static func startIndex(anchor: Int?, count: Int, step: Int) -> Int {
        guard count > 0 else { return 0 }
        guard let anchor, anchor >= 0, anchor < count else { return step > 0 ? 0 : count - 1 }
        return (anchor + step + count) % count
    }

    /// 预览期间移动高亮：到头后循环。
    static func moved(from index: Int, by step: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return (index + step + count) % count
    }

    /// 这组修饰键是否仍然全部按着。只看与设备无关的那几位，Caps Lock / Fn 之类不算数。
    static func allHeld(_ flags: NSEvent.ModifierFlags, required: NSEvent.ModifierFlags) -> Bool {
        !required.isEmpty && flags.intersection(.deviceIndependentFlagsMask).contains(required)
    }

    // MARK: 预览态提示的文字

    /// 预览态提示的详略：越窄的停靠栏给的文字越短。
    enum HintStyle: Equatable {
        /// 58px 的精简竖条：只放得下四个字。
        case minimal
        /// 横向条（盖在右侧设置按钮组上）：省略 Esc。
        case short
        /// 展开的竖向侧栏 / 弹出面板：完整的一句；`nameLimit` 是应用名最多占的显示宽度（格）。
        case full(nameLimit: Int)
    }

    static func hintText(style: HintStyle, appName: String, modifierSymbol: String) -> String {
        switch style {
        case .minimal:
            return "松开即切"
        case .short:
            return "松开 \(modifierSymbol) 切到「\(shortenedName(appName, maxUnits: 8))」"
        case .full(let nameLimit):
            return "松开 \(modifierSymbol) 切换到「\(shortenedName(appName, maxUnits: nameLimit))」 · Esc 取消"
        }
    }

    /// 按显示宽度裁剪应用名（中文 / 全角算 2 格，其余算 1 格）：超过 `maxUnits` 时保留开头并换成省略号，
    /// 这样提示条不会被一个很长的应用名撑破，省掉的永远只是名字中间的部分。
    static func shortenedName(_ name: String, maxUnits: Int) -> String {
        guard maxUnits >= 4, name.unicodeScalars.reduce(0, { $0 + displayUnits($1) }) > maxUnits else { return name }
        var kept = ""
        var used = 0
        for scalar in name.unicodeScalars {
            let width = displayUnits(scalar)
            // 省略号本身按 2 格算
            if used + width > maxUnits - 2 { break }
            kept.unicodeScalars.append(scalar)
            used += width
        }
        return kept.trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func displayUnits(_ scalar: Unicode.Scalar) -> Int {
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFF00...0xFF60, 0xFFE0...0xFFE6:
            return 2
        default:
            return 1
        }
    }
}

/// 预览态期间盯着修饰键：任一松开就回调一次。
///
/// 两路检测同时开着：
/// - `flagsChanged` 的全局 + 本地监听：事件一到立刻响应，且只观察、不改动事件；
/// - 每 50 ms 读一次 `CGEventSource.flagsState`：不需要任何权限。全局监听在个别环境里收不到修饰键
///   事件，或者松开得比安装监听还快时，由它兜底。
///
/// 只在预览态期间存在，预览结束即全部拆除——之后普通地按 `⇧` / `⌥` 不会再触发任何切换。
@MainActor
final class ArrowQuickSwitchReleaseWatcher {
    /// 读取当前修饰键状态；留作注入口，离线测试用。
    var currentFlags: () -> NSEvent.ModifierFlags = { ArrowQuickSwitchReleaseWatcher.systemModifierFlags() }

    private(set) var isWatching = false
    /// 诊断用：由轮询（而不是监听）发现松开的次数。
    private(set) var pollingDetections = 0

    private var required: NSEvent.ModifierFlags = []
    private var onRelease: (() -> Void)?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var pollTimer: Timer?
    private let pollInterval: TimeInterval

    init(pollInterval: TimeInterval = 0.05) {
        self.pollInterval = pollInterval
    }

    deinit {
        MainActor.assumeIsolated {
            pollTimer?.invalidate()
            if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
            if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        }
    }

    func start(required modifiers: NSEvent.ModifierFlags, onRelease: @escaping () -> Void) {
        stop()
        guard !modifiers.isEmpty else { return }
        required = modifiers
        self.onRelease = onRelease
        isWatching = true

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags
            DispatchQueue.main.async { [weak self] in
                self?.note(flags)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.note(event.modifierFlags)
            return event
        }

        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.poll()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer

        // 松开得比安装监听还快（极短促地点按）：第一次读取就发现修饰键已经不在了
        poll()
    }

    func stop() {
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        pollTimer?.invalidate()
        pollTimer = nil
        required = []
        onRelease = nil
        isWatching = false
    }

    private func note(_ flags: NSEvent.ModifierFlags) {
        guard isWatching, !ArrowQuickSwitchLogic.allHeld(flags, required: required) else { return }
        fire()
    }

    private func poll() {
        guard isWatching, !ArrowQuickSwitchLogic.allHeld(currentFlags(), required: required) else { return }
        pollingDetections += 1
        fire()
    }

    /// 只回调一次：先把监听与定时器全部拆掉，再回调。回调里切应用会引出新事件，不能再次进入这里。
    private func fire() {
        guard isWatching, let callback = onRelease else { return }
        stop()
        callback()
    }

    /// 当前按着的修饰键。`CGEventFlags` 与 `NSEvent.ModifierFlags` 在与设备无关的那几位上取值相同。
    nonisolated private static func systemModifierFlags() -> NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: UInt(CGEventSource.flagsState(.hidSystemState).rawValue))
    }
}
