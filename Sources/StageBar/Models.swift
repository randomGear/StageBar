import AppKit
import Foundation
import ServiceManagement

struct ManagedApp: Identifiable, Codable, Equatable, Hashable {
    var id: String { bundleIdentifier }
    let bundleIdentifier: String
    var name: String
    var appPath: String

    var icon: NSImage {
        if !appPath.isEmpty && FileManager.default.fileExists(atPath: appPath) {
            return NSWorkspace.shared.icon(forFile: appPath)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSWorkspace.shared.icon(for: .applicationBundle)
    }
}

/// 「全桌面运行中」抽屉里的未接管应用：正在运行、但既不在主列表也不在忽略列表里的常规应用。
struct UnmanagedRunningApp: Identifiable, Equatable {
    var id: String { bundleIdentifier }
    let bundleIdentifier: String
    var name: String
    var appPath: String

    /// 复用 `ProcessMonitor` 与 `WindowController` 既有的 `ManagedApp` 接口，避免再写一套采样 / 探测逻辑。
    var asManaged: ManagedApp {
        ManagedApp(bundleIdentifier: bundleIdentifier, name: name, appPath: appPath)
    }

    var icon: NSImage {
        asManaged.icon
    }
}

/// 未接管应用的 AX 细节（由后台队列探测，见 `WindowController.axSpaceDetails`）。
struct UnmanagedSpaceDetail: Equatable, Sendable {
    /// 探测时的主进程 PID；应用重启后结果即失效。
    let pid: pid_t
    let isFullScreen: Bool
    let allStandardMinimized: Bool
}

/// 「全桌面运行中」抽屉的筛选方式。
enum RunningDrawerFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case offSpace = "仅异屏"
    case byMemory = "按内存排序"

    var id: String { rawValue }
}

enum AppSpaceStatus: Equatable {
    case notRunning
    case onCurrentSpace
    case onOtherSpace
    case inNativeFullScreen
    case hiddenOrNoWindow
}

enum DockPosition: String, CaseIterable, Codable {
    case left = "左侧"
    case right = "右侧"
    case top = "顶部"
    case bottom = "底部"
    case popover = "弹出"

    var isHorizontal: Bool { self == .top || self == .bottom }
    var isVerticalEdge: Bool { self == .left || self == .right }
    var isEdgeDocked: Bool { self != .popover }

    var symbolName: String {
        switch self {
        case .left: return "sidebar.left"
        case .right: return "sidebar.right"
        case .top: return "dock.arrow.up.rectangle"
        case .bottom: return "dock.arrow.down.rectangle"
        case .popover: return "macwindow"
        }
    }
}

struct HoverTooltipInfo: Equatable {
    let title: String
    let detail: String
    /// 标题下面单独一行显示的 Agent 工作状态；没有信号时为 nil。
    var agentSignal: AgentSignalSnapshot? = nil
}

/// 偏好设置窗口里的一个 Tab（通用 / 快捷键 / 工作区 / AI 协作）。
/// 侧边栏右键的「开启工作状态灯…」等入口会直接定位到 `.aiCollaboration`。
enum SettingsTab: Hashable {
    case general
    case hotKeys
    case workspace
    case aiCollaboration
}

struct AppMetrics: Equatable {
    var isRunning: Bool = false
    var isFrontmost: Bool = false
    var pid: pid_t? = nil
    var processCount: Int = 0
    var memoryBytes: UInt64 = 0
    var cpuPercent: Double = 0.0
    var activeSecondsToday: TimeInterval = 0
    var spaceStatus: AppSpaceStatus = .notRunning

    var memoryMB: Double {
        Double(memoryBytes) / (1024.0 * 1024.0)
    }

    var memoryGB: Double {
        memoryMB / 1024.0
    }

    var formattedMemory: String {
        if !isRunning { return "未运行" }
        if memoryGB >= 1.0 {
            return String(format: "%.1f GB", memoryGB)
        } else {
            return String(format: "%.0f MB", max(1, memoryMB))
        }
    }

    var compactMemory: String {
        if !isRunning { return "未运行" }
        if memoryGB >= 1.0 {
            return String(format: "%.1fG", memoryGB)
        } else {
            return String(format: "%.0fM", max(1, memoryMB))
        }
    }

    var formattedCPU: String {
        if !isRunning { return "-" }
        if cpuPercent >= 10 {
            return String(format: "%.0f%%", cpuPercent)
        } else {
            return String(format: "%.1f%%", cpuPercent)
        }
    }

    var formattedDuration: String {
        let totalMinutes = Int(activeSecondsToday) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else if minutes > 0 {
            return "\(minutes)m"
        } else if activeSecondsToday >= 10 {
            return "<1m"
        } else {
            return ""
        }
    }

    var memoryBarRatio: Double {
        guard isRunning else { return 0 }
        return min(1.0, max(0.03, memoryGB / 4.0))
    }
}

enum AppSortMode: String, CaseIterable, Codable {
    case manual = "默认"
    case memory = "内存"
    case cpu = "CPU"
    case duration = "时长"
}

/// 一键双窗并排分屏的左右宽度比例。
enum SplitRatio: String, CaseIterable, Codable {
    case half
    case primaryWide
    case secondaryWide

    var label: String {
        switch self {
        case .half: return "50 / 50（均分）"
        case .primaryWide: return "60 / 40（左主右辅）"
        case .secondaryWide: return "40 / 60（左辅右主）"
        }
    }

    var shortLabel: String {
        switch self {
        case .half: return "50/50"
        case .primaryWide: return "60/40"
        case .secondaryWide: return "40/60"
        }
    }

    var leftFraction: CGFloat {
        switch self {
        case .half: return 0.5
        case .primaryWide: return 0.6
        case .secondaryWide: return 0.4
        }
    }
}

/// 当前激活的双窗并排分屏会话。
struct ActiveSplitPair: Equatable {
    let leftBundleID: String
    let rightBundleID: String
    let ratio: SplitRatio

    func contains(_ bundleID: String) -> Bool {
        bundleID == leftBundleID || bundleID == rightBundleID
    }
}

/// 多舞台场景分组（如「默认」「工作」「创作」「日常」）：每组独立保存自己的受管应用列表与顺序。
struct StagePreset: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    /// SF Symbol 名称（例如 `square.stack.3d.up.fill`、`laptopcomputer`、`paintbrush.fill`）。
    var icon: String
    var apps: [ManagedApp]

    static let defaultID = "default"

    static let iconChoices: [(symbol: String, label: String)] = [
        ("square.stack.3d.up.fill", "默认"),
        ("laptopcomputer", "工作"),
        ("paintbrush.fill", "创作"),
        ("cup.and.saucer.fill", "日常"),
        ("terminal.fill", "开发"),
        ("book.fill", "阅读"),
        ("sparkles", "专注"),
        ("gamecontroller.fill", "娱乐")
    ]

    static let templates: [(name: String, icon: String)] = [
        ("工作", "laptopcomputer"),
        ("创作", "paintbrush.fill"),
        ("日常", "cup.and.saucer.fill"),
        ("开发", "terminal.fill"),
        ("专注", "sparkles")
    ]
}

/// 高内存小人提醒的状态载荷。
struct MemoryAlertInfo: Equatable {
    let bundleIdentifier: String
    let appName: String
    let appPath: String
    let memoryBytes: UInt64
    let thresholdGB: Double
    let isManaged: Bool
    var isPreview: Bool = false

    var memoryGB: Double {
        Double(memoryBytes) / (1024.0 * 1024.0 * 1024.0)
    }

    var formattedMemory: String {
        String(format: "%.1f GB", memoryGB)
    }

    var icon: NSImage {
        ManagedApp(bundleIdentifier: bundleIdentifier, name: appName, appPath: appPath).icon
    }
}

/// 切换应用时的过场动画（见 `TransitionOverlayController`）。
enum SwitchTransitionStyle: String, CaseIterable, Codable {
    /// 关闭：极速瞬切。
    case none
    /// 窗口聚焦微光：免权限、零切换延迟，目标窗口外框短暂亮起强调色微光。
    case focusGlow
    /// 小人拖入：需要屏幕录制权限；截下旧画面与目标画面，由 StageBar 小人冒汗把新画面从左往右拖入，落位后擦汗退场。未授权时退回 `focusGlow`。
    case mascotPull

    var label: String {
        switch self {
        case .none: return "关闭（极速瞬切）"
        case .focusGlow: return "窗口聚焦微光"
        case .mascotPull: return "小人拖入"
        }
    }
}

/// 屏幕录制权限，仅「小人拖入」过场使用。
enum ScreenCapturePermission {
    /// 只查询、不弹窗，可以随时调用。
    static var isGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// 只在用户主动点击设置页的按钮时调用：系统会弹出授权请求，并打开「系统设置 › 隐私与安全性 › 屏幕录制」。
    /// **不要在应用启动时调用**——会在用户毫不知情时弹出授权框。
    static func request() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 应用外观：跟随系统 / 强制浅色 / 强制深色。
enum AppAppearanceMode: String, CaseIterable, Codable {
    case system
    case light
    case dark

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    /// `.system` → `nil`（跟随系统），其余返回对应的 `NSAppearance`。
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// 系统菜单栏图标的显示档位。
enum MenuBarDisplayMode: String, CaseIterable, Codable {
    case iconAndFullStats
    case iconAndMemory
    case iconOnly

    var label: String {
        switch self {
        case .iconAndFullStats: return "图标 + 内存 + CPU"
        case .iconAndMemory: return "图标 + 内存"
        case .iconOnly: return "仅图标"
        }
    }

    /// 停靠栏上的菜单栏按钮按此顺序循环切换。
    var next: MenuBarDisplayMode {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// 全局快捷键的修饰键方案（数字键 1~9 与 ` 保持不变，只换修饰键）。
enum HotKeyModifierScheme: String, CaseIterable, Codable {
    case option
    case control
    case commandShift
    case disabled

    var label: String {
        switch self {
        case .option: return "⌥ Option（默认）"
        case .control: return "⌃ Control"
        case .commandShift: return "⌘⇧ Command + Shift"
        case .disabled: return "关闭全局快捷键"
        }
    }
}

/// 方向键快速切换（松开即切）用的修饰键。与槽位快捷键的修饰键相互独立：
/// `⇧⌥ + 方向键` 在编辑器里是按词移动 / 选中，习惯这么用的用户可以换成 `⌃⌥` 或关闭。
enum ArrowQuickSwitchScheme: String, CaseIterable, Codable, Identifiable {
    case off
    case shiftOption
    case controlOption

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "关闭"
        case .shiftOption: return "Shift + Option（默认）"
        case .controlOption: return "Control + Option"
        }
    }

    /// 修饰键符号，如 `⇧⌥`；关闭时为空串。
    var symbol: String {
        switch self {
        case .off: return ""
        case .shiftOption: return "⇧⌥"
        case .controlOption: return "⌃⌥"
        }
    }

    /// 预览期间必须一直按住的修饰键；任一松开即切换。
    var requiredModifierFlags: NSEvent.ModifierFlags {
        switch self {
        case .off: return []
        case .shiftOption: return [.shift, .option]
        case .controlOption: return [.control, .option]
        }
    }
}

/// 方向键快速切换里按下的方向键。两种停靠方向下语义相同：`→` / `↓` 下一个，`←` / `↑` 上一个。
enum ArrowKey: Int, CaseIterable {
    case left
    case right
    case up
    case down

    var symbol: String {
        switch self {
        case .left: return "←"
        case .right: return "→"
        case .up: return "↑"
        case .down: return "↓"
        }
    }

    /// 「下一个 / 上一个」的步进：+1 或 -1。
    var step: Int {
        self == .right || self == .down ? 1 : -1
    }
}

/// 开机自启（`SMAppService.mainApp`）的状态。
enum LoginItemStatus: Equatable {
    case enabled
    case disabled
    /// 已登记但被系统挂起，需用户在「系统设置 › 登录项」里手动批准。
    case requiresApproval
    /// 系统找不到可登记的主应用 Bundle。
    case unavailable
}

struct LoginItemError: LocalizedError {
    let description: String
    var errorDescription: String? { description }
}

/// 开机自启的最小封装：读取状态、登记 / 移除登录项，并把系统拒绝的原因翻译成可读文案。
enum LoginItemController {
    static var status: LoginItemStatus {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notFound: return .unavailable
        case .notRegistered: return .disabled
        @unknown default: return .disabled
        }
    }

    /// macOS 通常只允许把位于「应用程序」文件夹中的主应用登记为登录项；登记被拒时据此给出更有针对性的提示。
    static var isInstalledInApplications: Bool {
        Bundle.main.bundleURL.path.hasPrefix("/Applications/")
    }

    static func setEnabled(_ enabled: Bool) throws {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            throw LoginItemError(description: message(for: error, enabling: enabled))
        }
    }

    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private static func message(for error: Error, enabling: Bool) -> String {
        if enabling && !isInstalledInApplications {
            return "系统未允许登记：请先把 StageBar.app 拖入「应用程序」文件夹，再回到这里开启开机自启。"
        }
        let action = enabling ? "登记" : "移除"
        return "系统未允许\(action)开机自启（\(error.localizedDescription)）。若运行的是 ad-hoc 签名的开发构建，请改用 Release 安装到「应用程序」后重试。"
    }
}

struct DailyUsageRecord: Codable {
    var dateKey: String
    var secondsByBundleID: [String: TimeInterval]
}

enum AppStorage {
    /// 偏好设置的读写都经过这里。正式运行用的是 `UserDefaults.standard`；离线自测会换成只存在内存里的实例——
    /// 不带 bundle 的测试二进制照样会把偏好设置写进用户真实的 `~/Library/Preferences`，改 `HOME` 也拦不住。
    nonisolated(unsafe) static var defaults: UserDefaults = .standard

    private static let appsKey = "StageBar.managedApps.v1"
    private static let focusModeKey = "StageBar.focusMode.v2"
    private static let sameSpaceModeKey = "StageBar.sameSpaceMode.v1"
    private static let sortModeKey = "StageBar.sortMode.v1"
    /// 旧版布尔键，仅保留用于向 `menuBarDisplayModeKey` 迁移。
    private static let showMenuBarStatsKey = "StageBar.showMenuBarStats.v1"
    private static let menuBarDisplayModeKey = "StageBar.menuBarDisplayMode.v1"
    private static let hotKeySchemeKey = "StageBar.hotKeyScheme.v1"
    private static let toggleHotKeyEnabledKey = "StageBar.toggleHotKeyEnabled.v1"
    private static let arrowQuickSwitchSchemeKey = "StageBar.arrowQuickSwitchScheme.v1"
    private static let showSlotNumberBadgeKey = "StageBar.showSlotNumberBadge.v1"
    private static let acpDefaultDirectoryKey = "StageBar.acpDefaultDirectory.v1"
    private static let showACPEntryKey = "StageBar.showACPEntry.v1"
    private static let ignoredRunningAppsKey = "StageBar.ignoredRunningApps.v1"
    private static let showRunningDrawerEntryKey = "StageBar.showRunningDrawerEntry.v1"
    private static let dockPositionKey = "StageBar.dockPosition.v1"
    private static let compactEdgeKey = "StageBar.compactEdge.v2"
    private static let acpExpandedKey = "StageBar.acpExpanded.v1"
    private static let usageKey = "StageBar.dailyUsage.v1"
    private static let appearanceModeKey = "StageBar.appearanceMode.v1"
    private static let switchTransitionStyleKey = "StageBar.switchTransitionStyle.v1"
    private static let transitionSpeedKey = "StageBar.transitionSpeed.v1"
    private static let splitRatioKey = "StageBar.splitRatio.v1"
    private static let stagePresetsKey = "StageBar.stagePresets.v1"
    private static let activeStageIDKey = "StageBar.activeStageID.v1"
    private static let memoryAlertEnabledKey = "StageBar.memoryAlertEnabled.v1"
    private static let memoryAlertThresholdGBKey = "StageBar.memoryAlertThresholdGB.v1"
    private static let geminiAXObservingEnabledKey = "StageBar.geminiAXObservingEnabled.v1"
    private static let agentMCPEnabledKey = "StageBar.agentMCPEnabled.v1"
    private static let agentMCPPortKey = "StageBar.agentMCPPort.v1"
    private static let agentMailViewModeKey = "StageBar.agentMailViewMode.v1"
    private static let disabledACPMailAgentsKey = "StageBar.disabledACPMailAgents.v1"
    private static let agentMailAutoSubmitKey = "StageBar.agentMailAutoSubmit.v1"
    private static let agentMailSubmitKeyOverridesKey = "StageBar.agentMailSubmitKeyOverrides.v1"
    private static let agentMailSingleWindowDirectFillKey = "StageBar.agentMailSingleWindowDirectFill.v1"
    private static let desktopMCPEnabledKey = "StageBar.desktopMCPEnabled.v1"

    static func todayKey() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    static func loadManagedApps() -> [ManagedApp] {
        if let data = defaults.data(forKey: appsKey),
           let decoded = try? JSONDecoder().decode([ManagedApp].self, from: data) {
            return decoded
        }
        return defaultStarterApps()
    }

    static func saveManagedApps(_ apps: [ManagedApp]) {
        if let data = try? JSONEncoder().encode(apps) {
            defaults.set(data, forKey: appsKey)
        }
    }

    static func loadFocusMode() -> Bool {
        if defaults.object(forKey: focusModeKey) == nil {
            return false
        }
        return defaults.bool(forKey: focusModeKey)
    }

    static func saveFocusMode(_ enabled: Bool) {
        defaults.set(enabled, forKey: focusModeKey)
    }

    static func loadSameSpaceMode() -> Bool {
        if defaults.object(forKey: sameSpaceModeKey) == nil {
            return true
        }
        return defaults.bool(forKey: sameSpaceModeKey)
    }

    static func saveSameSpaceMode(_ enabled: Bool) {
        defaults.set(enabled, forKey: sameSpaceModeKey)
    }

    static func loadSortMode() -> AppSortMode {
        if let raw = defaults.string(forKey: sortModeKey),
           let mode = AppSortMode(rawValue: raw) {
            return mode
        }
        return .manual
    }

    static func saveSortMode(_ mode: AppSortMode) {
        defaults.set(mode.rawValue, forKey: sortModeKey)
    }

    /// 菜单栏显示档位；首次读取时从旧的 `showMenuBarStats` 布尔键平滑迁移。
    static func loadMenuBarDisplayMode() -> MenuBarDisplayMode {
        if let raw = defaults.string(forKey: menuBarDisplayModeKey),
           let mode = MenuBarDisplayMode(rawValue: raw) {
            return mode
        }
        let legacyHidesStats = defaults.object(forKey: showMenuBarStatsKey) != nil
            && !defaults.bool(forKey: showMenuBarStatsKey)
        let migrated: MenuBarDisplayMode = legacyHidesStats ? .iconOnly : .iconAndFullStats
        saveMenuBarDisplayMode(migrated)
        return migrated
    }

    static func saveMenuBarDisplayMode(_ mode: MenuBarDisplayMode) {
        defaults.set(mode.rawValue, forKey: menuBarDisplayModeKey)
    }

    static func loadHotKeyScheme() -> HotKeyModifierScheme {
        if let raw = defaults.string(forKey: hotKeySchemeKey),
           let scheme = HotKeyModifierScheme(rawValue: raw) {
            return scheme
        }
        return .option
    }

    static func saveHotKeyScheme(_ scheme: HotKeyModifierScheme) {
        defaults.set(scheme.rawValue, forKey: hotKeySchemeKey)
    }

    static func loadToggleHotKeyEnabled() -> Bool {
        if defaults.object(forKey: toggleHotKeyEnabledKey) == nil {
            return true
        }
        return defaults.bool(forKey: toggleHotKeyEnabledKey)
    }

    static func saveToggleHotKeyEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: toggleHotKeyEnabledKey)
    }

    /// 方向键快速切换的修饰键方案（默认 `Shift + Option`）；存了无法识别的值时回到默认。
    static func loadArrowQuickSwitchScheme() -> ArrowQuickSwitchScheme {
        if let raw = defaults.string(forKey: arrowQuickSwitchSchemeKey),
           let scheme = ArrowQuickSwitchScheme(rawValue: raw) {
            return scheme
        }
        return .shiftOption
    }

    static func saveArrowQuickSwitchScheme(_ scheme: ArrowQuickSwitchScheme) {
        defaults.set(scheme.rawValue, forKey: arrowQuickSwitchSchemeKey)
    }

    /// 应用图标左下角的槽位序号（快捷键槽位号，默认开启）。
    static func loadShowSlotNumberBadge() -> Bool {
        if defaults.object(forKey: showSlotNumberBadgeKey) == nil {
            return true
        }
        return defaults.bool(forKey: showSlotNumberBadgeKey)
    }

    static func saveShowSlotNumberBadge(_ enabled: Bool) {
        defaults.set(enabled, forKey: showSlotNumberBadgeKey)
    }

    /// 默认 ACP 项目目录；空字符串表示自动选择（`~/application/workspace`，不存在则用主目录）。
    static func loadACPDefaultDirectory() -> String {
        defaults.string(forKey: acpDefaultDirectoryKey) ?? ""
    }

    static func saveACPDefaultDirectory(_ path: String) {
        defaults.set(path, forKey: acpDefaultDirectoryKey)
    }

    /// 停靠栏上是否显示 ACP AI 入口，默认开启；关闭后 `⌥1` 自动还给第一个 GUI 应用。
    static func loadShowACPEntry() -> Bool {
        if defaults.object(forKey: showACPEntryKey) == nil {
            return true
        }
        return defaults.bool(forKey: showACPEntryKey)
    }

    static func saveShowACPEntry(_ enabled: Bool) {
        defaults.set(enabled, forKey: showACPEntryKey)
    }

    /// 「全桌面运行中」抽屉里被忽略的应用 bundleID。持久化为排序后的数组。
    static func loadIgnoredRunningApps() -> Set<String> {
        Set(defaults.stringArray(forKey: ignoredRunningAppsKey) ?? [])
    }

    static func saveIgnoredRunningApps(_ bundleIDs: Set<String>) {
        defaults.set(bundleIDs.sorted(), forKey: ignoredRunningAppsKey)
    }

    /// 停靠栏上是否显示「全桌面运行中」的折叠入口，默认开启。
    static func loadShowRunningDrawerEntry() -> Bool {
        if defaults.object(forKey: showRunningDrawerEntryKey) == nil {
            return true
        }
        return defaults.bool(forKey: showRunningDrawerEntryKey)
    }

    static func saveShowRunningDrawerEntry(_ enabled: Bool) {
        defaults.set(enabled, forKey: showRunningDrawerEntryKey)
    }

    static func loadDockPosition() -> DockPosition {
        if let raw = defaults.string(forKey: dockPositionKey),
           let pos = DockPosition(rawValue: raw) {
            return pos
        }
        return .left
    }

    static func saveDockPosition(_ position: DockPosition) {
        defaults.set(position.rawValue, forKey: dockPositionKey)
    }

    static func loadCompactEdge() -> Bool {
        if defaults.object(forKey: compactEdgeKey) == nil {
            return true
        }
        return defaults.bool(forKey: compactEdgeKey)
    }

    static func saveCompactEdge(_ compact: Bool) {
        defaults.set(compact, forKey: compactEdgeKey)
    }

    static func loadACPExpanded() -> Bool {
        defaults.bool(forKey: acpExpandedKey)
    }

    static func saveACPExpanded(_ expanded: Bool) {
        defaults.set(expanded, forKey: acpExpandedKey)
    }

    static func loadAppearanceMode() -> AppAppearanceMode {
        if let raw = defaults.string(forKey: appearanceModeKey),
           let mode = AppAppearanceMode(rawValue: raw) {
            return mode
        }
        return .system
    }

    static func saveAppearanceMode(_ mode: AppAppearanceMode) {
        defaults.set(mode.rawValue, forKey: appearanceModeKey)
    }

    /// 切换应用的过场动画，默认窗口聚焦微光（免权限、零延迟）；平滑迁移旧版键值。
    static func loadSwitchTransitionStyle() -> SwitchTransitionStyle {
        guard let raw = defaults.string(forKey: switchTransitionStyleKey) else {
            return .focusGlow
        }
        if let style = SwitchTransitionStyle(rawValue: raw) {
            return style
        }
        switch raw {
        case "frostedPulse":
            saveSwitchTransitionStyle(.focusGlow)
            return .focusGlow
        case "snapshotCrossfade":
            saveSwitchTransitionStyle(.mascotPull)
            return .mascotPull
        default:
            return .focusGlow
        }
    }

    static func saveSwitchTransitionStyle(_ style: SwitchTransitionStyle) {
        defaults.set(style.rawValue, forKey: switchTransitionStyleKey)
    }

    /// 小人拖入过场的播放倍率（`0.5` 最慢 ~ `2.0` 最快，默认 `1.0`）。
    static func loadTransitionSpeed() -> Double {
        guard defaults.object(forKey: transitionSpeedKey) != nil else {
            return 1.0
        }
        let raw = defaults.double(forKey: transitionSpeedKey)
        return min(2.0, max(0.5, raw))
    }

    static func saveTransitionSpeed(_ speed: Double) {
        let clamped = min(2.0, max(0.5, (speed * 10).rounded() / 10))
        defaults.set(clamped, forKey: transitionSpeedKey)
    }

    /// 默认分屏左右比例（`⇧ + 点击` 时生效，默认 `50 / 50`）。
    static func loadSplitRatio() -> SplitRatio {
        if let raw = defaults.string(forKey: splitRatioKey),
           let ratio = SplitRatio(rawValue: raw) {
            return ratio
        }
        return .half
    }

    static func saveSplitRatio(_ ratio: SplitRatio) {
        defaults.set(ratio.rawValue, forKey: splitRatioKey)
    }

    /// 多舞台场景分组；首次升级时自动把既有的 `managedApps` 迁移为「默认」舞台，老用户列表零丢失。
    static func loadStagePresets() -> [StagePreset] {
        if let data = defaults.data(forKey: stagePresetsKey),
           let decoded = try? JSONDecoder().decode([StagePreset].self, from: data),
           !decoded.isEmpty {
            return decoded
        }
        let legacyApps = loadManagedApps()
        let initial = [
            StagePreset(
                id: StagePreset.defaultID,
                name: "默认",
                icon: "square.stack.3d.up.fill",
                apps: legacyApps
            )
        ]
        saveStagePresets(initial)
        return initial
    }

    static func saveStagePresets(_ presets: [StagePreset]) {
        guard !presets.isEmpty else { return }
        if let data = try? JSONEncoder().encode(presets) {
            defaults.set(data, forKey: stagePresetsKey)
        }
    }

    static func loadActiveStageID() -> String {
        defaults.string(forKey: activeStageIDKey) ?? StagePreset.defaultID
    }

    static func saveActiveStageID(_ id: String) {
        defaults.set(id, forKey: activeStageIDKey)
    }

    /// 高内存小人提醒开关（默认开启）。
    static func loadMemoryAlertEnabled() -> Bool {
        if defaults.object(forKey: memoryAlertEnabledKey) == nil {
            return true
        }
        return defaults.bool(forKey: memoryAlertEnabledKey)
    }

    static func saveMemoryAlertEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: memoryAlertEnabledKey)
    }

    /// Gemini 的只读窗口探测开关（默认关闭，需要用户明确打开）。
    static func loadGeminiAXObservingEnabled() -> Bool {
        defaults.bool(forKey: geminiAXObservingEnabledKey)
    }

    static func saveGeminiAXObservingEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: geminiAXObservingEnabledKey)
    }

    /// 高内存警戒阈值（单位 GB，默认 4.0 GB，范围 1.0 ~ 16.0 GB）。
    static func loadMemoryAlertThresholdGB() -> Double {
        guard defaults.object(forKey: memoryAlertThresholdGBKey) != nil else {
            return 4.0
        }
        let raw = defaults.double(forKey: memoryAlertThresholdGBKey)
        return min(16.0, max(1.0, (raw * 2).rounded() / 2))
    }

    static func saveMemoryAlertThresholdGB(_ gb: Double) {
        let clamped = min(16.0, max(1.0, (gb * 2).rounded() / 2))
        defaults.set(clamped, forKey: memoryAlertThresholdGBKey)
    }

    /// 本地 Agent 邮局 MCP Server 开关（默认开启）。
    static func loadAgentMCPEnabled() -> Bool {
        if defaults.object(forKey: agentMCPEnabledKey) == nil {
            return true
        }
        return defaults.bool(forKey: agentMCPEnabledKey)
    }

    static func saveAgentMCPEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: agentMCPEnabledKey)
    }

    /// 本地 Agent 邮局 MCP Server 端口（默认 18421，范围 1024 ~ 65535）。
    static func loadAgentMCPPort() -> Int {
        guard defaults.object(forKey: agentMCPPortKey) != nil else {
            return AgentMCPServer.defaultPort
        }
        let raw = defaults.integer(forKey: agentMCPPortKey)
        if raw >= 1024 && raw <= 65535 {
            return raw
        }
        return AgentMCPServer.defaultPort
    }

    static func saveAgentMCPPort(_ port: Int) {
        let clamped = (port >= 1024 && port <= 65535) ? port : AgentMCPServer.defaultPort
        defaults.set(clamped, forKey: agentMCPPortKey)
    }

    /// 协作台中栏的列表形态（动态 / 协作单）。没存过、或存的是认不出的值时用「动态」。
    static func loadAgentMailViewMode() -> MailListViewMode {
        guard let raw = defaults.string(forKey: agentMailViewModeKey),
              let mode = MailListViewMode(rawValue: raw) else {
            return .messages
        }
        return mode
    }

    static func saveAgentMailViewMode(_ mode: MailListViewMode) {
        defaults.set(mode.rawValue, forKey: agentMailViewModeKey)
    }

    /// 「去处理」把指令填进目标 App 的输入框之后，要不要自动按回车发送。没存过 = 开。
    static func loadAgentMailAutoSubmit() -> Bool {
        if defaults.object(forKey: agentMailAutoSubmitKey) == nil {
            return true
        }
        return defaults.bool(forKey: agentMailAutoSubmitKey)
    }

    static func saveAgentMailAutoSubmit(_ enabled: Bool) {
        defaults.set(enabled, forKey: agentMailAutoSubmitKey)
    }

    /// 「去处理」用哪个键提交，按 App 覆盖：键是 Bundle ID，值是 `AgentSubmitKey` 的 rawValue。
    static func loadAgentMailSubmitKeyOverrides() -> [String: String] {
        defaults.dictionary(forKey: agentMailSubmitKeyOverridesKey) as? [String: String] ?? [:]
    }

    static func saveAgentMailSubmitKeyOverrides(_ overrides: [String: String]) {
        if overrides.isEmpty {
            defaults.removeObject(forKey: agentMailSubmitKeyOverridesKey)
        } else {
            defaults.set(overrides, forKey: agentMailSubmitKeyOverridesKey)
        }
    }

    /// 单窗口多会话的 App 里，当前对话看不出属于哪个项目时，「去处理」要不要照样直接填入。没存过 = 关（只切过去 + 复制指令）。
    static func loadAgentMailSingleWindowDirectFill() -> Bool {
        if defaults.object(forKey: agentMailSingleWindowDirectFillKey) == nil {
            return false
        }
        return defaults.bool(forKey: agentMailSingleWindowDirectFillKey)
    }

    static func saveAgentMailSingleWindowDirectFill(_ enabled: Bool) {
        defaults.set(enabled, forKey: agentMailSingleWindowDirectFillKey)
    }

    /// `/desktop-mcp`（桌面感知，只读）的总开关。没存过 = 关。P0-A 没有设置页，
    /// 只能用 `defaults write com.stagebar.app StageBar.desktopMCPEnabled.v1 -bool true` 打开后重启。
    static func loadDesktopMCPEnabled() -> Bool {
        if defaults.object(forKey: desktopMCPEnabledKey) == nil {
            return false
        }
        return defaults.bool(forKey: desktopMCPEnabledKey)
    }

    static func saveDesktopMCPEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: desktopMCPEnabledKey)
    }

    /// 显式关闭了「新建 ACP 会话自动携带本地邮局 MCP」的 ACP 代理 ID 集合；默认空集（全部开启）。
    static func loadDisabledACPMailAgents() -> Set<String> {
        Set(defaults.stringArray(forKey: disabledACPMailAgentsKey) ?? [])
    }

    static func saveDisabledACPMailAgents(_ ids: Set<String>) {
        defaults.set(ids.sorted(), forKey: disabledACPMailAgentsKey)
    }

    static func loadTodayUsage() -> [String: TimeInterval] {
        guard let data = defaults.data(forKey: usageKey),
              let record = try? JSONDecoder().decode(DailyUsageRecord.self, from: data),
              record.dateKey == todayKey() else {
            return [:]
        }
        return record.secondsByBundleID
    }

    static func saveTodayUsage(_ map: [String: TimeInterval]) {
        let record = DailyUsageRecord(dateKey: todayKey(), secondsByBundleID: map)
        if let data = try? JSONEncoder().encode(record) {
            defaults.set(data, forKey: usageKey)
        }
    }

    private static func defaultStarterApps() -> [ManagedApp] {
        let selfBundle = Bundle.main.bundleIdentifier ?? "com.stagebar.app"
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .filter { $0.bundleIdentifier != nil && $0.bundleIdentifier != selfBundle }

        var result: [ManagedApp] = []
        var seen = Set<String>()

        for app in running {
            guard let bid = app.bundleIdentifier, !seen.contains(bid) else { continue }
            let name = app.localizedName ?? bid
            let path = app.bundleURL?.path ?? ""
            result.append(ManagedApp(bundleIdentifier: bid, name: name, appPath: path))
            seen.insert(bid)
            if result.count >= 6 { break }
        }

        if result.isEmpty {
            let candidates = [
                "com.apple.Safari",
                "com.apple.Terminal",
                "com.apple.Notes",
                "com.apple.finder"
            ]
            for bid in candidates {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                    let name = FileManager.default.displayName(atPath: url.path)
                        .replacingOccurrences(of: ".app", with: "")
                    result.append(ManagedApp(bundleIdentifier: bid, name: name, appPath: url.path))
                }
            }
        }
        return result
    }
}
