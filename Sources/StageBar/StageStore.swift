import AppKit
import Combine
import Foundation
import OSLog

/// Agent 池同步失败的日志。全局常量：后台队列的闭包要用，挂在 `@MainActor` 类型上会报隔离警告。
private let agentPoolLogger = Logger(subsystem: "com.stagebar.app", category: "AgentPool")

/// 供 `HeadlessACPRunner` 的 `runnerQueue` 无锁竞争地读取 `@MainActor` 上的 `isACPWorkspaceVisible` 实时快照。
private final class LockedBoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) {
        self.value = initial
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ next: Bool) {
        lock.lock()
        value = next
        lock.unlock()
    }
}

@MainActor
final class StageStore: ObservableObject {
    @Published var managedApps: [ManagedApp] = []
    @Published var stagePresets: [StagePreset] = []
    @Published var activeStageID: String = StagePreset.defaultID
    @Published var splitRatio: SplitRatio
    @Published var activeSplitPair: ActiveSplitPair? = nil
    @Published var memoryAlertEnabled: Bool
    @Published var memoryAlertThresholdGB: Double
    @Published var activeMemoryAlert: MemoryAlertInfo? = nil
    @Published var metricsByBundleID: [String: AppMetrics] = [:]
    @Published var spaceStatusByBundleID: [String: AppSpaceStatus] = [:]
    @Published var acpSessions: [ACPSessionController] = []
    @Published var activeACPSessionID: String? = nil
    private let acpWorkspaceVisibleBox = LockedBoolBox(false)
    private var isCollabWindowOpen: Bool = false
    private var activeCollabWindowMode: MailWindowMode = .board
    @Published var isACPWorkspaceVisible: Bool = false {
        didSet { acpWorkspaceVisibleBox.set(isACPWorkspaceVisible) }
    }
    @Published var isACPExpanded: Bool
    @Published var focusMode: Bool
    @Published var sameSpaceMode: Bool
    @Published var hasAccessibilityPermission: Bool = false
    @Published var sortMode: AppSortMode
    @Published var menuBarDisplayMode: MenuBarDisplayMode
    @Published var dockPosition: DockPosition
    @Published var isCompactEdge: Bool
    @Published var appearanceMode: AppAppearanceMode
    @Published var hotKeyScheme: HotKeyModifierScheme
    @Published var toggleHotKeyEnabled: Bool
    @Published var hotKeyConflictMessage: String? = nil
    @Published var launchAtLogin: LoginItemStatus = .disabled
    @Published var launchAtLoginMessage: String? = nil
    @Published var acpDefaultDirectory: String
    @Published var defaultACPPermissionPolicy: HeadlessPermissionPolicy
    @Published var showACPEntry: Bool
    @Published var agentMCPEnabled: Bool
    @Published var agentMCPPort: Int
    @Published var agentMCPStatus: AgentMCPServerStatus = .stopped
    @Published var mailProjects: [MailProjectSummary] = []
    @Published var totalUnreadMailCount: Int = 0
    @Published var unreadMailCountByBundleID: [String: Int] = [:]
    /// 协作台中栏的列表形态（动态 / 协作单）。默认「动态」，用户切换后记住。
    @Published var mailListViewMode: MailListViewMode = .messages {
        didSet { AppStorage.saveAgentMailViewMode(mailListViewMode) }
    }
    /// 等待邮局窗口处理的定位请求。每次都是新值（带 nonce），同一个定位连点两次也会各触发一次。
    @Published private(set) var pendingMailFocus: MailFocusRequest?
    /// 供统一协作台窗口响应外部切换视图请求（如 `⌥1` / `start_project_roles` 直达 `.acp`）。
    @Published var pendingMailWindowMode: MailWindowMode? = nil
    /// ACP 实例列表或待审批数量变更时的轻量脉冲（供协作台顶栏实时刷新徽章，避免观察整个 StageStore）。
    @Published private(set) var acpOverviewTick: UInt64 = 0
    /// 邮局里每有一次写入就加一。任务看板靠它知道该重新读任务、事件和 Agent 池了——
    /// 快照（`mailProjects`）只在内容真变了的时候才发布，带不动的变化（同一个数的增减、只调依赖）靠它补上。
    @Published private(set) var agentCollaborationTick: UInt64 = 0
    /// 「AI 协作」速览浮层里选中的项目；nil 或项目已不存在时取默认项目（见 `agentOverviewProject`）。
    @Published var agentOverviewProjectID: String?
    /// Owner 新收件与 ACP 待审批系统提示音开关（默认开启）。
    @Published var collaborationSoundEnabled: Bool {
        didSet {
            AppStorage.saveCollaborationSoundEnabled(collaborationSoundEnabled)
        }
    }
    @Published private(set) var agentMCPConfigStates: [SupportedAgentKind: AgentMCPConfigInstaller.SetupState] = [:]
    @Published private(set) var agentPoolRecords: [AgentRecord] = []
    @Published private(set) var allAgentPoolRecords: [AgentRecord] = []
    /// 第 1 层（本机 ACP CLI 环境只读扫描，不自动写库）
    @Published private(set) var discoveredACPCatalog: [DiscoveredACPCatalogItem] = []
    @Published private(set) var verifyingAgentIDs: Set<String> = []
    @Published private(set) var agentVerificationReports: [String: AgentConnectivityReport] = [:]
    /// 各 ACP Agent 实时探测到的可用模型与模式缓存（供设置页选默认模型与工作台展示）。
    @Published private(set) var cachedModelsByAgentID: [String: ACPSessionModelCatalog] = [:]
    @Published private(set) var fetchingModelsAgentIDs: Set<String> = []
    @Published var disabledACPMailAgentIDs: Set<String>
    @Published var isPinned: Bool = false
    @Published var frontmostBundleID: String?
    @Published var searchText: String = ""
    @Published var selectedIndex: Int = 0
    @Published var recentSpaceSwitchWarning: String? = nil

    var workspaceRectProvider: (() -> NSRect)?
    /// 停靠栏是否可见；为 nil 时按「可见」处理（可见 = 需要全速轮询）。
    var isPanelVisibleProvider: (() -> Bool)?
    var onDockLayoutChanged: (() -> Void)?
    var onMenuBarTitleUpdated: ((String) -> Void)?
    var onDidSwitchApp: (() -> Void)?
    var onTooltipChanged: ((HoverTooltipInfo?) -> Void)?
    var onOpenACPWorkspace: (() -> Void)?
    var onHideACPWorkspace: (() -> Void)?
    var onAppearanceChanged: (() -> Void)?
    var onHotKeysChanged: (() -> Void)?
    /// 切换应用前的过场（由 `TransitionOverlayController` 提供）。第二个参数负责真正切换，保证恰好调用一次。
    var onSwitchTransition: ((_ request: SwitchTransitionRequest, _ switching: @escaping (_ onActivated: (() -> Void)?) -> Void) -> Void)?
    /// 高内存小人提醒状态变化回调（由 `AppDelegate` 控制贴边浮窗显示与隐藏）。
    var onMemoryAlertChanged: ((MemoryAlertInfo?) -> Void)?
    /// 打开原生「Agent 邮局」窗口回调；参数是定位请求（选中项目并落到某个角色上），nil 表示不定位。
    var onOpenAgentMail: ((MailFocusRequest?) -> Void)?
    /// 未读 Agent 邮件总数变更回调（仅在数字变化时触发，用于刷新菜单栏右键菜单标题）。
    var onMailUnreadCountChanged: (() -> Void)?

    private var agentMailStore: AgentMailStore?
    private var agentMCPServer: AgentMCPServer?
    private let mailRefreshQueue = DispatchQueue(label: "com.stagebar.mail.refresh", qos: .userInitiated)
    private var mailSnapshotGeneration: UInt64 = 0
    private var hasLoadedInitialMailSnapshot = false
    private var lastCollaborationSoundAt: Date = .distantPast

    private let processMonitor = ProcessMonitor()
    private let monitorQueue = DispatchQueue(label: "com.stagebar.monitor", qos: .utility)
    private var monitorTimer: Timer?
    private var isSampling = false
    private var isLoginItemBusy = false

    private var lastActiveNonSelfBundleID: String? = nil
    private var consecutiveHighMemoryTicks: [String: Int] = [:]
    private var snoozedMemoryAlertUntil: [String: Date] = [:]
    private var dismissedMemoryAlertPID: [String: pid_t] = [:]

    private var knownOnCurrentSpaceBundleIDs = Set<String>()
    /// 记录已处于「铺满剩余工作区」托管态的应用 Bundle ID（含右键「切换到前台并铺满剩余区域」或自动铺满进入的窗口）：
    /// 即使之后用户临时关掉了全局自动铺满开关，已贴合工作区的窗口在切换精简/列表模式时仍会跟随侧边栏自动伸缩。
    private var workspaceFittedBundleIDs = Set<String>()
    private var dockResizeRefitGeneration: UInt64 = 0
    private var lastStageBarSwitch: (appName: String, timestamp: Date)? = nil
    private var warningClearWorkItem: DispatchWorkItem? = nil

    private var usageToday: [String: TimeInterval] = [:]
    private var usageDateKey: String = AppStorage.todayKey()
    private var lastSampleDate: Date = Date()
    private var ticksSinceSave: Int = 0
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isDisplayAsleep = false
    private var isScreenLocked = false
    private var powerObserverRemovals: [() -> Void] = []
    /// 见 `init(startsBackgroundServices:)`：为假时连协作框架的 Agent 池也不写（离线自测会挂一个自己的邮局进来）。
    private let startsBackgroundServices: Bool

    /// `startsBackgroundServices == false` 只给离线自测用：不扫描 ACP（不拉起任何 ACP CLI 做握手）、不启动采样与
    /// Agent 信号监听，所以既不起进程也不读写 `~/.stagebar`。状态与行为逻辑和正式启动完全一致。
    init(startsBackgroundServices: Bool = true) {
        self.startsBackgroundServices = startsBackgroundServices
        let loadedPresets = AppStorage.loadStagePresets()
        let savedActiveStageID = AppStorage.loadActiveStageID()
        let resolvedActiveStage = loadedPresets.first(where: { $0.id == savedActiveStageID }) ?? loadedPresets[0]
        self.stagePresets = loadedPresets
        self.activeStageID = resolvedActiveStage.id
        self.managedApps = resolvedActiveStage.apps
        self.splitRatio = AppStorage.loadSplitRatio()
        self.memoryAlertEnabled = AppStorage.loadMemoryAlertEnabled()
        self.memoryAlertThresholdGB = AppStorage.loadMemoryAlertThresholdGB()
        self.focusMode = AppStorage.loadFocusMode()
        self.sameSpaceMode = AppStorage.loadSameSpaceMode()
        self.sortMode = AppStorage.loadSortMode()
        self.menuBarDisplayMode = AppStorage.loadMenuBarDisplayMode()
        self.dockPosition = AppStorage.loadDockPosition()
        self.isCompactEdge = AppStorage.loadCompactEdge()
        self.isACPExpanded = AppStorage.loadACPExpanded()
        self.appearanceMode = AppStorage.loadAppearanceMode()
        self.hotKeyScheme = AppStorage.loadHotKeyScheme()
        self.toggleHotKeyEnabled = AppStorage.loadToggleHotKeyEnabled()
        self.arrowQuickSwitchScheme = AppStorage.loadArrowQuickSwitchScheme()
        self.showSlotNumberBadge = AppStorage.loadShowSlotNumberBadge()
        self.acpDefaultDirectory = AppStorage.loadACPDefaultDirectory()
        self.defaultACPPermissionPolicy = AppStorage.loadDefaultACPPermissionPolicy()
        self.showACPEntry = AppStorage.loadShowACPEntry()
        self.agentMCPEnabled = AppStorage.loadAgentMCPEnabled()
        self.agentMCPPort = AppStorage.loadAgentMCPPort()
        self.mailListViewMode = AppStorage.loadAgentMailViewMode()
        self.collaborationSoundEnabled = AppStorage.loadCollaborationSoundEnabled()
        self.disabledACPMailAgentIDs = AppStorage.loadDisabledACPMailAgents()
        self.ignoredRunningAppIDs = AppStorage.loadIgnoredRunningApps()
        self.showRunningDrawerEntry = AppStorage.loadShowRunningDrawerEntry()
        self.switchTransitionStyle = AppStorage.loadSwitchTransitionStyle()
        self.transitionSpeed = AppStorage.loadTransitionSpeed()
        self.launchAtLogin = LoginItemController.status
        self.usageToday = AppStorage.loadTodayUsage()
        self.hasAccessibilityPermission = WindowController.isAccessibilityTrusted()
        self.hasScreenCapturePermission = ScreenCapturePermission.isGranted
        self.frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if let front = self.frontmostBundleID, front != Bundle.main.bundleIdentifier {
            self.lastActiveNonSelfBundleID = front
        }

        setupWorkspaceObservers()
        refreshSpaceStatuses()
        guard startsBackgroundServices else { return }
        rescanACPAgents()
        startMonitoring()
        refreshAgentApps()
        setupAgentMail()
    }

    deinit {
        monitorTimer?.invalidate()
        let center = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            center.removeObserver(obs)
        }
        powerObserverRemovals.forEach { $0() }
    }

    var displayedApps: [ManagedApp] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [ManagedApp]
        if query.isEmpty {
            filtered = managedApps
        } else {
            filtered = managedApps.filter {
                $0.name.localizedCaseInsensitiveContains(query) ||
                $0.bundleIdentifier.localizedCaseInsensitiveContains(query)
            }
        }

        switch sortMode {
        case .manual:
            return filtered
        case .memory:
            return filtered.sorted { metrics(for: $0).memoryBytes > metrics(for: $1).memoryBytes }
        case .cpu:
            return filtered.sorted { metrics(for: $0).cpuPercent > metrics(for: $1).cpuPercent }
        case .duration:
            return filtered.sorted { metrics(for: $0).activeSecondsToday > metrics(for: $1).activeSecondsToday }
        }
    }

    /// 第 2 层「我的 Agent Pool」中所有启用且非归档的 ACP 模板（供按项目新建多实例与配置使用）。
    var availableACPPoolTemplates: [AgentRecord] {
        agentPoolRecords
            .filter { $0.channelType == .acp && !$0.commandPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    var hasACPSlot: Bool {
        showACPEntry && (!acpSessions.isEmpty || !availableACPPoolTemplates.isEmpty)
    }

    var activeACPSession: ACPSessionController? {
        if let id = activeACPSessionID, let match = acpSessions.first(where: { $0.id == id }) {
            return match
        }
        return acpSessions.first
    }

    var aggregateACPState: ACPAgentRunState {
        if acpSessions.contains(where: { $0.isAwaitingApproval }) { return .needsApproval }
        if acpSessions.contains(where: { $0.runState == .thinking }) { return .thinking }
        if acpSessions.contains(where: { $0.runState == .connecting }) { return .connecting }
        if acpSessions.contains(where: { $0.runState == .ready }) { return .ready }
        if let errSession = acpSessions.first(where: {
            if case .error = $0.runState { return true }
            return false
        }) {
            return errSession.runState
        }
        return .disconnected
    }

    /// 停靠栏「ACP 工作台」仅展示正在运行或需人工介入（待审批 / 异常）的实例，不展示空闲实例避免刷屏。
    var runningSidebarACPSessions: [ACPSessionController] {
        _ = acpOverviewTick
        return acpSessions.filter { session in
            if session.pendingPermission != nil { return true }
            switch session.runState {
            case .connecting, .thinking, .needsApproval, .error:
                return true
            case .ready, .disconnected:
                return false
            }
        }
    }

    var acpApprovalCount: Int {
        _ = acpOverviewTick
        return acpSessions.filter { $0.runState == .needsApproval || $0.pendingPermission != nil }.count
    }

    var acpTotalMemoryBytes: UInt64 {
        acpSessions.reduce(0) { $0 &+ $1.memoryBytes }
    }

    var acpRunningMemoryBytes: UInt64 {
        runningSidebarACPSessions.reduce(0) { $0 &+ $1.memoryBytes }
    }

    var acpRunningCompactMemory: String {
        let bytes = acpRunningMemoryBytes
        guard bytes > 0 else { return "" }
        let gb = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
        if gb >= 1.0 { return String(format: "%.1fG", gb) }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.0fM", max(1, mb))
    }

    var acpCompactMemory: String {
        let bytes = acpTotalMemoryBytes
        guard bytes > 0 else {
            return acpSessions.isEmpty ? "ACP" : "\(acpSessions.count)实例"
        }
        let gb = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
        if gb >= 1.0 { return String(format: "%.1fG", gb) }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.0fM", max(1, mb))
    }

    func toggleACPExpanded() {
        isACPExpanded.toggle()
        AppStorage.saveACPExpanded(isACPExpanded)
    }

    var offSpaceApps: [ManagedApp] {
        managedApps.filter { app in
            let status = spaceStatusByBundleID[app.bundleIdentifier] ?? .notRunning
            return status == .onOtherSpace || status == .inNativeFullScreen
        }
    }

    var onCurrentSpaceCount: Int {
        managedApps.filter { app in
            spaceStatusByBundleID[app.bundleIdentifier] == .onCurrentSpace
        }.count
    }

    var allRunningOnCurrentSpace: Bool {
        runningCount > 0 && offSpaceApps.isEmpty
    }

    var runningCount: Int {
        managedApps.filter { metricsByBundleID[$0.bundleIdentifier]?.isRunning == true }.count
    }

    var totalMemoryBytes: UInt64 {
        managedApps.reduce(0) { partial, app in
            partial &+ (metricsByBundleID[app.bundleIdentifier]?.memoryBytes ?? 0)
        }
    }

    var totalCPUPercent: Double {
        managedApps.reduce(0.0) { partial, app in
            partial + (metricsByBundleID[app.bundleIdentifier]?.cpuPercent ?? 0.0)
        }
    }

    var formattedTotalMemory: String {
        let gb = Double(totalMemoryBytes) / (1024.0 * 1024.0 * 1024.0)
        if gb >= 1.0 {
            return String(format: "%.1f GB", gb)
        }
        let mb = Double(totalMemoryBytes) / (1024.0 * 1024.0)
        return String(format: "%.0f MB", mb)
    }

    var compactTotalMemory: String {
        let gb = Double(totalMemoryBytes) / (1024.0 * 1024.0 * 1024.0)
        if gb >= 1.0 {
            return String(format: "%.1fG", gb)
        }
        let mb = Double(totalMemoryBytes) / (1024.0 * 1024.0)
        return String(format: "%.0fM", mb)
    }

    var compactMenuBarText: String {
        switch menuBarDisplayMode {
        case .iconAndFullStats:
            return " \(compactTotalMemory) · \(formattedTotalCPU)"
        case .iconAndMemory:
            return " \(compactTotalMemory)"
        case .iconOnly:
            return ""
        }
    }

    var formattedTotalCPU: String {
        String(format: "%.0f%%", totalCPUPercent)
    }

    func metrics(for app: ManagedApp) -> AppMetrics {
        var m = metricsByBundleID[app.bundleIdentifier] ?? AppMetrics()
        m.isFrontmost = (frontmostBundleID == app.bundleIdentifier) && m.isRunning
        m.activeSecondsToday = usageToday[app.bundleIdentifier] ?? 0
        m.spaceStatus = spaceStatusByBundleID[app.bundleIdentifier] ?? (m.isRunning ? .hiddenOrNoWindow : .notRunning)
        return m
    }

    func slotIndex(for app: ManagedApp) -> Int? {
        let offset = hasACPSlot ? 1 : 0
        guard let idx = managedApps.firstIndex(of: app) else { return nil }
        let slot = idx + 1 + offset
        return slot <= 9 ? slot : nil
    }

    /// 槽位对应的快捷键徽标（如 `⌥2`）；全局快捷键关闭时为 nil。
    func slotBadge(for app: ManagedApp) -> String? {
        slotIndex(for: app).flatMap { hotKeyScheme.slotBadge($0) }
    }

    /// 槽位快捷键当前是否生效（方案不是「关闭」；与「呼出 / 隐藏停靠栏」那个开关无关）。
    /// 图标左下角的槽位序号只在它为真时显示——快捷键关着时这个数字没有意义。
    var areSlotHotKeysActive: Bool {
        hotKeyScheme != .disabled
    }

    private func currentWorkspaceRect() -> NSRect {
        if let rect = workspaceRectProvider?() {
            return rect
        }
        return (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
    }

    // MARK: - Actions

    func showTooltip(_ info: HoverTooltipInfo?) {
        onTooltipChanged?(info)
    }

    /// 停靠栏应用按钮点击入口：按住 `⇧ Shift` 时触发与当前应用的一键双窗并排分屏，否则普通切应用。
    func handleAppClick(_ app: ManagedApp) {
        // 预览态里用鼠标点了某个应用：以点击为准。此时用户还按着 ⇧，不能走「⇧ + 点击 = 分屏」
        if quickSwitchPreviewApp != nil {
            endQuickSwitchPreview()
            selectApp(app)
            return
        }
        if NSEvent.modifierFlags.contains(.shift) {
            splitWithApp(app)
        } else {
            selectApp(app)
        }
    }

    /// 右键「切换到前台并铺满剩余区域」：显式开启/进入铺满模式，将目标应用切到前台并立即贴合剩余工作区，
    /// 后续在精简模式与列表模式之间切换时也会持续跟随侧边栏宽度自动伸缩。
    func selectAppAndFillWorkspace(_ app: ManagedApp) {
        if !sameSpaceMode {
            sameSpaceMode = true
            AppStorage.saveSameSpaceMode(true)
        }
        workspaceFittedBundleIDs.insert(app.bundleIdentifier)
        selectApp(app)
    }

    func selectApp(_ app: ManagedApp) {
        onTooltipChanged?(nil)
        activeSplitPair = nil
        lastStageBarSwitch = (app.name, Date())
        if sameSpaceMode {
            workspaceFittedBundleIDs.insert(app.bundleIdentifier)
        }
        if focusMode && isACPWorkspaceVisible {
            onHideACPWorkspace?()
        }

        let switchApp: (_ onActivated: (() -> Void)?) -> Void = { [weak self] onActivated in
            guard let self else { return }
            WindowController.switchTo(
                target: app,
                allManaged: self.managedApps,
                workspaceRect: self.currentWorkspaceRect(),
                focusMode: self.focusMode,
                sameSpaceMode: self.sameSpaceMode,
                onActivated: onActivated
            )
            self.frontmostBundleID = app.bundleIdentifier
            if app.bundleIdentifier != Bundle.main.bundleIdentifier {
                self.lastActiveNonSelfBundleID = app.bundleIdentifier
            }
            self.onDidSwitchApp?()
            self.triggerImmediateSample()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.refreshSpaceStatuses()
            }
        }

        if let onSwitchTransition {
            onSwitchTransition(
                SwitchTransitionRequest(
                    app: app,
                    spaceStatus: spaceStatusByBundleID[app.bundleIdentifier] ?? .notRunning,
                    isFrontmost: frontmostBundleID == app.bundleIdentifier,
                    style: switchTransitionStyle,
                    speed: transitionSpeed,
                    dockPosition: dockPosition
                ),
                switchApp
            )
        } else {
            switchApp(nil)
        }
    }

    // MARK: - Split-Screen Side by Side（一键双窗并排分屏）

    func setSplitRatio(_ ratio: SplitRatio) {
        guard splitRatio != ratio else { return }
        splitRatio = ratio
        AppStorage.saveSplitRatio(ratio)
        if let pair = activeSplitPair {
            activeSplitPair = ActiveSplitPair(leftBundleID: pair.leftBundleID, rightBundleID: pair.rightBundleID, ratio: ratio)
            refitActiveSplitPair()
        }
    }

    /// 把当前活跃应用留在左半区，把 `app` 唤起并贴合到右半区。若找不到搭档应用，则退回常规切应用。
    func splitWithApp(_ app: ManagedApp, ratio: SplitRatio? = nil) {
        onTooltipChanged?(nil)
        let selfBundle = Bundle.main.bundleIdentifier
        let partnerID = resolveSplitPartnerBundleID(excluding: app.bundleIdentifier, selfBundle: selfBundle)
        guard let partnerID else {
            selectApp(app)
            return
        }

        let chosenRatio = ratio ?? splitRatio
        if focusMode && isACPWorkspaceVisible {
            onHideACPWorkspace?()
        }

        activeSplitPair = ActiveSplitPair(
            leftBundleID: partnerID,
            rightBundleID: app.bundleIdentifier,
            ratio: chosenRatio
        )
        workspaceFittedBundleIDs.insert(partnerID)
        workspaceFittedBundleIDs.insert(app.bundleIdentifier)
        lastStageBarSwitch = (app.name, Date())

        WindowController.splitSideBySide(
            primaryBundleID: partnerID,
            secondary: app,
            workspaceRect: currentWorkspaceRect(),
            ratio: chosenRatio,
            allManaged: managedApps,
            focusMode: focusMode
        )

        frontmostBundleID = app.bundleIdentifier
        if app.bundleIdentifier != selfBundle {
            lastActiveNonSelfBundleID = app.bundleIdentifier
        }
        onDidSwitchApp?()
        triggerImmediateSample()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.refreshSpaceStatuses()
        }
    }

    func exitSplitMode() {
        guard activeSplitPair != nil else { return }
        activeSplitPair = nil
        realignFrontmostApp()
    }

    private func resolveSplitPartnerBundleID(excluding targetID: String, selfBundle: String?) -> String? {
        if let pair = activeSplitPair {
            if pair.leftBundleID != targetID && isRunningApp(bundleID: pair.leftBundleID) {
                return pair.leftBundleID
            }
            if pair.rightBundleID != targetID && isRunningApp(bundleID: pair.rightBundleID) {
                return pair.rightBundleID
            }
        }
        if let front = frontmostBundleID,
           front != targetID,
           front != selfBundle,
           isRunningApp(bundleID: front) {
            return front
        }
        if let recent = lastActiveNonSelfBundleID,
           recent != targetID,
           recent != selfBundle,
           isRunningApp(bundleID: recent) {
            return recent
        }
        return managedApps.first(where: {
            $0.bundleIdentifier != targetID && (metricsByBundleID[$0.bundleIdentifier]?.isRunning == true)
        })?.bundleIdentifier
    }

    private func isRunningApp(bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    private func refitActiveSplitPair() {
        guard sameSpaceMode, let pair = activeSplitPair else { return }
        let rects = WindowController.splitRects(in: currentWorkspaceRect(), leftFraction: pair.ratio.leftFraction)
        WindowController.fitRunningApp(bundleID: pair.leftBundleID, to: rects.left)
        WindowController.fitRunningApp(bundleID: pair.rightBundleID, to: rects.right)
    }

    // MARK: - Stage Presets（多舞台场景分组）

    var activeStage: StagePreset {
        stagePresets.first(where: { $0.id == activeStageID }) ?? stagePresets[0]
    }

    func selectStage(_ id: String) {
        guard id != activeStageID,
              let target = stagePresets.first(where: { $0.id == id }) else { return }
        onTooltipChanged?(nil)
        activeStageID = target.id
        AppStorage.saveActiveStageID(target.id)
        activeSplitPair = nil
        // 换了舞台，预览里高亮的应用已经不在列表里：结束预览（不切换）
        cancelArrowQuickSwitch()
        managedApps = target.apps
        AppStorage.saveManagedApps(managedApps)
        selectedIndex = 0
        refreshSpaceStatuses()
        triggerImmediateSample()
        notifyMenuBar()
    }

    func cycleNextStage() {
        guard stagePresets.count > 1,
              let idx = stagePresets.firstIndex(where: { $0.id == activeStageID }) else { return }
        let next = stagePresets[(idx + 1) % stagePresets.count]
        selectStage(next.id)
    }

    @discardableResult
    func createStage(name: String, icon: String, copyingCurrentApps: Bool = false) -> StagePreset {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "舞台 \(stagePresets.count + 1)" : trimmed
        let preset = StagePreset(
            id: UUID().uuidString,
            name: finalName,
            icon: icon.isEmpty ? "square.stack.3d.up.fill" : icon,
            apps: copyingCurrentApps ? managedApps : []
        )
        stagePresets.append(preset)
        AppStorage.saveStagePresets(stagePresets)
        selectStage(preset.id)
        return preset
    }

    func renameStage(id: String, name: String, icon: String? = nil) {
        guard let idx = stagePresets.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            stagePresets[idx].name = trimmed
        }
        if let icon, !icon.isEmpty {
            stagePresets[idx].icon = icon
        }
        AppStorage.saveStagePresets(stagePresets)
    }

    func deleteStage(id: String) {
        guard stagePresets.count > 1,
              let idx = stagePresets.firstIndex(where: { $0.id == id }) else { return }
        let wasActive = (stagePresets[idx].id == activeStageID)
        stagePresets.remove(at: idx)
        AppStorage.saveStagePresets(stagePresets)
        if wasActive, let fallback = stagePresets.first {
            activeStageID = fallback.id
            AppStorage.saveActiveStageID(fallback.id)
            activeSplitPair = nil
            managedApps = fallback.apps
            AppStorage.saveManagedApps(managedApps)
            selectedIndex = 0
            refreshSpaceStatuses()
            triggerImmediateSample()
            notifyMenuBar()
        }
    }

    /// 把应用复制加入到其它舞台（已存在则忽略）。
    func addApp(_ app: ManagedApp, toStageID stageID: String) {
        guard let idx = stagePresets.firstIndex(where: { $0.id == stageID }) else { return }
        if stageID == activeStageID {
            addApp(app)
            return
        }
        guard !stagePresets[idx].apps.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) else { return }
        stagePresets[idx].apps.append(app)
        AppStorage.saveStagePresets(stagePresets)
    }

    private func syncManagedAppsToActiveStage() {
        if let idx = stagePresets.firstIndex(where: { $0.id == activeStageID }) {
            stagePresets[idx].apps = managedApps
            AppStorage.saveStagePresets(stagePresets)
        }
        AppStorage.saveManagedApps(managedApps)
    }

    // MARK: - High-Memory Mascot Alert（高内存小人提醒 & 一键减负）

    func isOverMemoryThreshold(_ metrics: AppMetrics) -> Bool {
        memoryAlertEnabled && metrics.isRunning && metrics.memoryGB >= memoryAlertThresholdGB
    }

    func setMemoryAlertEnabled(_ enabled: Bool) {
        guard memoryAlertEnabled != enabled else { return }
        memoryAlertEnabled = enabled
        AppStorage.saveMemoryAlertEnabled(enabled)
        if !enabled {
            clearMemoryAlert()
        }
    }

    func setMemoryAlertThresholdGB(_ gb: Double) {
        let clamped = min(16.0, max(1.0, (gb * 2).rounded() / 2))
        guard abs(memoryAlertThresholdGB - clamped) > 0.01 else { return }
        memoryAlertThresholdGB = clamped
        AppStorage.saveMemoryAlertThresholdGB(clamped)
        consecutiveHighMemoryTicks.removeAll()
    }

    /// 在贴边位置立即弹出一条预览卡片，方便用户测试新小人表情与视觉位置（不会真的重启应用）。
    func showMemoryAlertPreview() {
        let heaviestManaged = managedApps
            .compactMap { app -> (ManagedApp, AppMetrics)? in
                guard let m = metricsByBundleID[app.bundleIdentifier], m.isRunning else { return nil }
                return (app, m)
            }
            .max(by: { $0.1.memoryBytes < $1.1.memoryBytes })

        let previewBytes = max(
            UInt64((memoryAlertThresholdGB + 1.8) * 1024 * 1024 * 1024),
            heaviestManaged?.1.memoryBytes ?? 0
        )
        let preview = MemoryAlertInfo(
            bundleIdentifier: heaviestManaged?.0.bundleIdentifier ?? "com.google.Chrome",
            appName: heaviestManaged?.0.name ?? "Google Chrome",
            appPath: heaviestManaged?.0.appPath ?? "",
            memoryBytes: previewBytes,
            thresholdGB: memoryAlertThresholdGB,
            isManaged: true,
            isPreview: true
        )
        publishMemoryAlert(preview)
    }

    func snoozeMemoryAlert(minutes: Int = 30) {
        guard let alert = activeMemoryAlert else { return }
        if !alert.isPreview {
            snoozedMemoryAlertUntil[alert.bundleIdentifier] = Date().addingTimeInterval(TimeInterval(minutes * 60))
        }
        clearMemoryAlert()
    }

    func dismissMemoryAlert() {
        guard let alert = activeMemoryAlert else { return }
        if !alert.isPreview,
           let pid = WindowController.primaryRunningApp(for: alert.bundleIdentifier)?.processIdentifier {
            dismissedMemoryAlertPID[alert.bundleIdentifier] = pid
        }
        clearMemoryAlert()
    }

    func politeRestartForMemoryRelief(_ alert: MemoryAlertInfo) {
        clearMemoryAlert()
        consecutiveHighMemoryTicks[alert.bundleIdentifier] = nil
        snoozedMemoryAlertUntil[alert.bundleIdentifier] = nil
        dismissedMemoryAlertPID[alert.bundleIdentifier] = nil

        guard !alert.isPreview else { return }

        let target = managedApps.first(where: { $0.bundleIdentifier == alert.bundleIdentifier })
            ?? ManagedApp(bundleIdentifier: alert.bundleIdentifier, name: alert.appName, appPath: alert.appPath)
        WindowController.restartApp(
            target: target,
            allManaged: alert.isManaged ? managedApps : [],
            workspaceRect: currentWorkspaceRect(),
            focusMode: false,
            sameSpaceMode: sameSpaceMode && alert.isManaged,
            activateAfter: frontmostBundleID == alert.bundleIdentifier
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            self?.refreshSpaceStatuses()
            self?.triggerImmediateSample()
        }
    }

    /// 每次进程采样结束后评估是否有应用持续超过内存警戒线（连续 2 个节拍约 4 秒以上才触发，防瞬时尖峰误报）。
    func evaluateMemoryAlerts(
        sampled: [String: AppMetrics],
        managedApps: [ManagedApp],
        unmanagedApps: [UnmanagedRunningApp],
        now: Date = Date()
    ) {
        guard memoryAlertEnabled else {
            if activeMemoryAlert?.isPreview != true {
                clearMemoryAlert()
            }
            return
        }
        if activeMemoryAlert?.isPreview == true {
            return
        }

        let thresholdBytes = UInt64(memoryAlertThresholdGB * 1024.0 * 1024.0 * 1024.0)
        var offenderIDs = Set<String>()
        var candidates: [MemoryAlertInfo] = []

        let managedByID = Dictionary(uniqueKeysWithValues: managedApps.map { ($0.bundleIdentifier, $0) })
        let unmanagedByID = Dictionary(uniqueKeysWithValues: unmanagedApps.map { ($0.bundleIdentifier, $0) })

        for (bid, metric) in sampled where metric.isRunning && metric.memoryBytes >= thresholdBytes {
            offenderIDs.insert(bid)
            let ticks = (consecutiveHighMemoryTicks[bid] ?? 0) + 1
            consecutiveHighMemoryTicks[bid] = ticks

            guard ticks >= 2 else { continue }
            if let snoozeUntil = snoozedMemoryAlertUntil[bid], now < snoozeUntil {
                continue
            }
            if let dismissedPID = dismissedMemoryAlertPID[bid],
               let currentPID = metric.pid,
               dismissedPID == currentPID {
                continue
            }

            if let app = managedByID[bid] {
                candidates.append(MemoryAlertInfo(
                    bundleIdentifier: bid,
                    appName: app.name,
                    appPath: app.appPath,
                    memoryBytes: metric.memoryBytes,
                    thresholdGB: memoryAlertThresholdGB,
                    isManaged: true
                ))
            } else if let app = unmanagedByID[bid] {
                candidates.append(MemoryAlertInfo(
                    bundleIdentifier: bid,
                    appName: app.name,
                    appPath: app.appPath,
                    memoryBytes: metric.memoryBytes,
                    thresholdGB: memoryAlertThresholdGB,
                    isManaged: false
                ))
            }
        }

        // 清掉已回落到阈值以下的应用计数
        for existingID in Array(consecutiveHighMemoryTicks.keys) where !offenderIDs.contains(existingID) {
            consecutiveHighMemoryTicks.removeValue(forKey: existingID)
        }

        if let top = candidates.max(by: { $0.memoryBytes < $1.memoryBytes }) {
            publishMemoryAlert(top)
        } else {
            clearMemoryAlert()
        }
    }

    private func publishMemoryAlert(_ alert: MemoryAlertInfo) {
        guard activeMemoryAlert != alert else { return }
        activeMemoryAlert = alert
        onMemoryAlertChanged?(alert)
    }

    private func clearMemoryAlert() {
        guard activeMemoryAlert != nil else { return }
        activeMemoryAlert = nil
        onMemoryAlertChanged?(nil)
    }

    // MARK: - ACP Agent Management

    /// 未单独指定工作目录的 ACP 会话使用的目录（`~/application/workspace`，不存在则用主目录）。
    var resolvedACPWorkingDirectory: String {
        if !acpDefaultDirectory.isEmpty {
            return acpDefaultDirectory
        }
        let workspace = NSHomeDirectory() + "/application/workspace"
        return FileManager.default.fileExists(atPath: workspace) ? workspace : NSHomeDirectory()
    }

    /// 第 1 层只读扫描：刷新本机支持的 ACP CLI 工具定位结果，**不自动写入** Agent Pool。
    func rescanLocalCatalog() {
        discoveredACPCatalog = ACPDiscovery.scanACPCatalog()
    }

    /// 规范化某个 ACP Agent Pool 记录对应的 MCP 注入开关偏好键（`acp:claude-code-acp` → `claude-code-acp`）。
    func acpMCPPreferenceKey(forPoolAgentID poolAgentID: String) -> String {
        poolAgentID.hasPrefix(AgentID.acpPrefix)
            ? String(poolAgentID.dropFirst(AgentID.acpPrefix.count))
            : poolAgentID
    }

    /// 同步项目实例列表与 Agent Pool 模板：
    /// 不再自动平铺全局模板标签；仅移除所属模板已被删除/归档的未连接空实例，并同步运行中实例的展示信息。
    func rebuildACPSessionsFromPool() {
        let activePoolByID = Dictionary(uniqueKeysWithValues: availableACPPoolTemplates.map { ($0.agentID, $0) })
        let updated = acpSessions.filter { session in
            if session.isDispatchedSession { return true }
            if activePoolByID[session.poolAgentID] != nil { return true }
            // 模板已从 Pool 移出：若实例已断开则顺手清理；仍在运行则留给用户手动关闭
            return session.childPID != nil
        }
        if updated.count != acpSessions.count {
            acpSessions = updated
        }
        if activeACPSessionID == nil || !acpSessions.contains(where: { $0.id == activeACPSessionID }) {
            activeACPSessionID = acpSessions.first?.id
        }
    }

    /// 后台探测某个 ACP Agent 的真实可用模型列表并写入 `cachedModelsByAgentID`（供设置页「默认模型」下拉选择）。
    func fetchAvailableModels(forAgentID agentID: String) {
        guard !fetchingModelsAgentIDs.contains(agentID) else { return }
        guard let record = allAgentPoolRecords.first(where: { $0.agentID == agentID }),
              record.channelType == .acp,
              let spec = HeadlessCommandResolver.resolve(agent: record) else {
            return
        }
        fetchingModelsAgentIDs.insert(agentID)
        let cwd = mailProjects.first?.project.rootPath ?? resolvedACPWorkingDirectory
        DispatchQueue.global(qos: .userInitiated).async {
            let result = ACPDiscovery.probeSessionModels(
                executablePath: spec.executablePath,
                arguments: spec.arguments,
                cwd: cwd
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.fetchingModelsAgentIDs.remove(agentID)
                if case .success(let catalog) = result {
                    self.cachedModelsByAgentID[agentID] = catalog
                }
            }
        }
    }

    /// 供 MCP `start_project_roles`（及界面一键启动）调用：按项目配置一键启动指定或全部已绑定角色的运行实例。
    /// - ACP 角色：在「ACP AI 工作台」对应项目节点下拉起或复用独立 ACP 会话进程（支持 `forceNew` 多开与 `prompt` 就绪后自动发送）；
    /// - GUI 角色：若桌面应用未运行则拉起应用（不强行抢焦点）。
    func startProjectRoles(_ request: StartProjectRolesRequest) throws -> StartProjectRolesResult {
        guard let mailStore = agentMailStore else {
            throw AgentCollaborationError(code: "store_unavailable", message: "协作台存储尚未就绪")
        }
        guard let norm = AgentMailNormalizer.normalizeProject(request.project) else {
            throw AgentCollaborationError.invalid("项目名称不合法：「\(request.project)」")
        }
        var overview = try mailStore.fetchOverviewSnapshot()
        var projectSummary = overview.projects.first(where: { $0.project.id == norm.id })
        var configuredRoles = (try? mailStore.projectRoles(projectID: norm.id)) ?? []

        // 若项目尚未创建或尚未配置角色，按指定模板（或默认模板）自动一键初始化角色
        if projectSummary == nil || configuredRoles.isEmpty {
            let templateKey = request.template?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTemplateKey = (templateKey?.isEmpty == false) ? templateKey! : "default"
            if let resolved = try? mailStore.resolveRoleInputs(fromTemplate: resolvedTemplateKey) {
                let targetRoot = request.rootPath ?? projectSummary?.project.rootPath
                let configResult = try mailStore.configureProject(
                    project: request.project,
                    rootPath: targetRoot,
                    agents: [],
                    roles: resolved.roles
                )
                configuredRoles = configResult.roles
                overview = try mailStore.fetchOverviewSnapshot()
                projectSummary = overview.projects.first(where: { $0.project.id == configResult.project.id })
            }
        }

        guard let projectSummary else {
            throw AgentMailError.projectNotFound(norm.id)
        }
        // 确保内存中的项目列表与 Agent Pool 同步最新
        if mailProjects != overview.projects {
            mailProjects = overview.projects
        }
        let allAgents = try mailStore.listAgents(includeArchived: true)
        let activeAgents = allAgents.filter { !$0.archived }
        if allAgentPoolRecords != allAgents {
            allAgentPoolRecords = allAgents
        }
        if agentPoolRecords != activeAgents {
            agentPoolRecords = activeAgents
        }

        if configuredRoles.isEmpty {
            configuredRoles = try mailStore.projectRoles(projectID: projectSummary.project.id)
        }
        guard !configuredRoles.isEmpty else {
            throw AgentCollaborationError(
                code: "roles_not_configured",
                message: "项目「\(projectSummary.project.displayName)」还没有配置任何角色，请先调用 configure_project 或配置默认角色模板"
            )
        }

        let requestedRoleSet: Set<String>? = {
            guard let raw = request.roles, !raw.isEmpty else { return nil }
            return Set(raw.compactMap { AgentMailNormalizer.normalizeRole($0) })
        }()

        let targetRoles: [ProjectRoleRecord]
        if let wanted = requestedRoleSet {
            let byName = Dictionary(uniqueKeysWithValues: configuredRoles.map { ($0.role, $0) })
            let missing = wanted.filter { byName[$0] == nil }.sorted()
            if !missing.isEmpty {
                throw AgentCollaborationError(
                    code: "role_not_configured",
                    message: "项目「\(projectSummary.project.displayName)」未配置角色：\(missing.joined(separator: ", "))"
                )
            }
            targetRoles = configuredRoles.filter { wanted.contains($0.role) }
        } else {
            targetRoles = configuredRoles.filter { $0.agentID != nil }
        }

        let rawRoot = projectSummary.project.rootPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cwd = rawRoot.isEmpty ? resolvedACPWorkingDirectory : rawRoot
        let agentsByID = Dictionary(uniqueKeysWithValues: allAgents.map { ($0.agentID, $0) })

        var outcomes: [StartProjectRoleOutcome] = []
        var startedAnyACP = false

        for roleRecord in targetRoles {
            guard let agentID = roleRecord.agentID, !agentID.isEmpty else {
                outcomes.append(StartProjectRoleOutcome(
                    role: roleRecord.role,
                    agentID: nil,
                    displayName: "",
                    channelType: "unassigned",
                    state: "skipped",
                    sessionID: nil,
                    instanceTitle: nil,
                    modelID: nil,
                    detail: "该角色尚未绑定 Agent"
                ))
                continue
            }
            guard let agent = agentsByID[agentID] else {
                outcomes.append(StartProjectRoleOutcome(
                    role: roleRecord.role,
                    agentID: agentID,
                    displayName: agentID,
                    channelType: "unknown",
                    state: "error",
                    sessionID: nil,
                    instanceTitle: nil,
                    modelID: nil,
                    detail: "Agent Pool 中找不到 \(agentID)"
                ))
                continue
            }
            if agent.archived {
                outcomes.append(StartProjectRoleOutcome(
                    role: roleRecord.role,
                    agentID: agentID,
                    displayName: agent.displayName,
                    channelType: agent.channelType.rawValue,
                    state: "skipped",
                    sessionID: nil,
                    instanceTitle: nil,
                    modelID: agent.modelID.isEmpty ? nil : agent.modelID,
                    detail: "Agent「\(agent.displayName)」已归档，请先恢复启用"
                ))
                continue
            }

            // 模型优先级：role_models[role] > model_id > Agent Pool 配置的默认模型
            let effectiveModelID: String? = {
                if let m = request.roleModels[roleRecord.role]?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
                    return m
                }
                if let m = request.modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
                    return m
                }
                let def = agent.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
                return def.isEmpty ? nil : def
            }()

            switch agent.channelType {
            case .acp:
                guard HeadlessCommandResolver.resolve(agent: agent) != nil else {
                    outcomes.append(StartProjectRoleOutcome(
                        role: roleRecord.role,
                        agentID: agentID,
                        displayName: agent.displayName,
                        channelType: "acp",
                        state: "error",
                        sessionID: nil,
                        instanceTitle: nil,
                        modelID: effectiveModelID,
                        detail: "可执行文件不可用或未通过安全校验：\(agent.commandPath)"
                    ))
                    continue
                }
                if !request.forceNew,
                   let existing = acpSessions.first(where: {
                       $0.projectID == projectSummary.project.id
                           && $0.roleName == roleRecord.role
                           && $0.poolAgentID == agent.agentID
                           && !$0.isDispatchedSession
                   }) {
                    if let targetModel = effectiveModelID, targetModel != existing.currentModelID {
                        existing.setModel(targetModel)
                    }
                    if case .disconnected = existing.runState {
                        existing.connect(cwd: cwd)
                    } else if case .error = existing.runState {
                        existing.connect(cwd: cwd)
                    }
                    if let prompt = request.prompt {
                        existing.enqueuePromptWhenReady(prompt)
                    }
                    activeACPSessionID = existing.id
                    startedAnyACP = true
                    outcomes.append(StartProjectRoleOutcome(
                        role: roleRecord.role,
                        agentID: agentID,
                        displayName: agent.displayName,
                        channelType: "acp",
                        state: "reused",
                        sessionID: existing.id,
                        instanceTitle: existing.instanceTitle,
                        modelID: effectiveModelID ?? existing.currentModelID,
                        detail: "已复用「\(projectSummary.project.displayName)」下现有的 \(existing.instanceTitle) 实例"
                    ))
                } else {
                    let session = createProjectACPSession(
                        projectID: projectSummary.project.id,
                        projectName: projectSummary.project.displayName,
                        workingDirectory: cwd,
                        agentRecord: agent,
                        roleName: roleRecord.role,
                        rolePermissionMode: roleRecord.permissionMode,
                        modelID: effectiveModelID,
                        autoConnect: true,
                        openWorkspace: false
                    )
                    if let prompt = request.prompt {
                        session.enqueuePromptWhenReady(prompt)
                    }
                    startedAnyACP = true
                    outcomes.append(StartProjectRoleOutcome(
                        role: roleRecord.role,
                        agentID: agentID,
                        displayName: agent.displayName,
                        channelType: "acp",
                        state: "started",
                        sessionID: session.id,
                        instanceTitle: session.instanceTitle,
                        modelID: effectiveModelID,
                        detail: "已在「\(projectSummary.project.displayName)」下启动 \(session.instanceTitle)（cwd: \(cwd)）"
                    ))
                }

            case .gui:
                let bundleID = agent.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                let running = !bundleID.isEmpty && NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains { !$0.isTerminated }
                if running {
                    outcomes.append(StartProjectRoleOutcome(
                        role: roleRecord.role,
                        agentID: agentID,
                        displayName: agent.displayName,
                        channelType: "gui",
                        state: "already_running",
                        sessionID: nil,
                        instanceTitle: nil,
                        modelID: effectiveModelID,
                        detail: "桌面应用「\(agent.displayName)」已在运行中"
                    ))
                } else if !bundleID.isEmpty, let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = false
                    NSWorkspace.shared.openApplication(at: appURL, configuration: config)
                    outcomes.append(StartProjectRoleOutcome(
                        role: roleRecord.role,
                        agentID: agentID,
                        displayName: agent.displayName,
                        channelType: "gui",
                        state: "launched_app",
                        sessionID: nil,
                        instanceTitle: nil,
                        modelID: effectiveModelID,
                        detail: "已拉起桌面应用「\(agent.displayName)」"
                    ))
                } else {
                    outcomes.append(StartProjectRoleOutcome(
                        role: roleRecord.role,
                        agentID: agentID,
                        displayName: agent.displayName,
                        channelType: "gui",
                        state: "error",
                        sessionID: nil,
                        instanceTitle: nil,
                        modelID: effectiveModelID,
                        detail: "本机未找到桌面应用：\(bundleID)"
                    ))
                }

            case .cli:
                outcomes.append(StartProjectRoleOutcome(
                    role: roleRecord.role,
                    agentID: agentID,
                    displayName: agent.displayName,
                    channelType: "cli",
                    state: "skipped",
                    sessionID: nil,
                    instanceTitle: nil,
                    modelID: effectiveModelID,
                    detail: "普通 CLI 通道不支持常驻工作台会话"
                ))
            }
        }

        if request.openWorkspace && startedAnyACP {
            onOpenACPWorkspace?()
        }

        return StartProjectRolesResult(
            projectID: projectSummary.project.id,
            projectName: projectSummary.project.displayName,
            rootPath: cwd,
            outcomes: outcomes
        )
    }

    /// 在指定项目（或独立目录）下新建一个独立 ACP 实例（对应 TUI Agent 的单个独立会话进程）。
    /// 支持在同一项目下多次调用，为同一个 ACP 模板（例如 Claude Code）开出 `#1`、`#2`… 并行实例。
    func effectivePermissionPolicy(for agentRecord: AgentRecord?) -> HeadlessPermissionPolicy {
        agentRecord?.permissionPolicyOverride ?? defaultACPPermissionPolicy
    }

    func effectivePermissionPolicy(forPoolAgentID poolAgentID: String) -> HeadlessPermissionPolicy {
        let matched = allAgentPoolRecords.first(where: { $0.agentID == poolAgentID })
        return matched?.permissionPolicyOverride ?? defaultACPPermissionPolicy
    }

    func setDefaultACPPermissionPolicy(_ policy: HeadlessPermissionPolicy) {
        guard defaultACPPermissionPolicy != policy else { return }
        defaultACPPermissionPolicy = policy
        AppStorage.saveDefaultACPPermissionPolicy(policy)
        let overriddenIDs = Set(allAgentPoolRecords.filter { $0.permissionPolicyOverride != nil }.map(\.agentID))
        for session in acpSessions where !overriddenIDs.contains(session.poolAgentID) {
            session.setPermissionPolicy(policy)
        }
        headlessACPRunner?.applyPermissionPolicy(policy, excludingAgentIDs: overriddenIDs)
    }

    /// 单独修改某个 Agent 的权限审批策略（`nil` = 跟随全局默认策略），并实时同步给该 Agent 的存活交互与无头会话。
    @discardableResult
    func setAgentPermissionPolicy(agentID: String, policyOverride: HeadlessPermissionPolicy?) throws -> AgentRecord {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        let updated = try mailStore.setAgentPermissionPolicy(agentID: agentID, policyOverride: policyOverride)
        if let idx = agentPoolRecords.firstIndex(where: { $0.agentID == agentID }) {
            agentPoolRecords[idx] = updated
        }
        if let idx = allAgentPoolRecords.firstIndex(where: { $0.agentID == agentID }) {
            allAgentPoolRecords[idx] = updated
        }
        let effective = policyOverride ?? defaultACPPermissionPolicy
        for session in acpSessions where session.poolAgentID == agentID {
            session.setPermissionPolicy(effective)
        }
        headlessACPRunner?.applyPermissionPolicy(effective, forAgentID: agentID)
        refreshAgentMailSnapshot()
        return updated
    }

    @discardableResult
    func createProjectACPSession(
        projectID: String?,
        projectName: String?,
        workingDirectory: String,
        agentRecord: AgentRecord,
        roleName: String? = nil,
        rolePermissionMode: RolePermissionMode = .readWrite,
        modelID: String? = nil,
        autoConnect: Bool = true,
        openWorkspace: Bool = true
    ) -> ACPSessionController {
        let prefKey = acpMCPPreferenceKey(forPoolAgentID: agentRecord.agentID)
        let spec = ACPDiscovery.knownSpecs.first(where: { $0.id == prefKey })
        let resolvedSpec = HeadlessCommandResolver.resolve(agent: agentRecord)
        let commandPath = resolvedSpec?.executablePath ?? agentRecord.commandPath
        let arguments = resolvedSpec?.arguments ?? agentRecord.commandArgs

        let probeStatus: ACPProbeStatus = agentRecord.isConnectivityVerified
            ? .verified(protocolVersion: 1, title: agentRecord.displayName, version: "")
            : .probing

        let instanceID = "inst-\(UUID().uuidString.lowercased())"
        let discovered = DiscoveredACPAgent(
            id: prefKey,
            displayName: agentRecord.displayName,
            commandPath: commandPath,
            arguments: arguments,
            symbolName: spec?.symbolName ?? "terminal.fill",
            accentHex: spec?.accentHex ?? "4F9CF9",
            probeStatus: probeStatus
        )

        // 同项目内同模板多实例自动编号（第 1 个不加 #1；出现第 2 个时把第 1 个补成 #1、新实例标 #2）
        let siblings = acpSessions.filter {
            $0.projectID == projectID && $0.poolAgentID == agentRecord.agentID && !$0.isDispatchedSession
        }
        let instanceTitle: String
        if siblings.isEmpty {
            instanceTitle = agentRecord.displayName
        } else {
            if siblings.count == 1, siblings[0].instanceTitle == agentRecord.displayName {
                siblings[0].instanceTitle = "\(agentRecord.displayName) #1"
            }
            instanceTitle = "\(agentRecord.displayName) #\(siblings.count + 1)"
        }

        let effectiveModel: String? = {
            if let explicit = modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
                return explicit
            }
            let def = agentRecord.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            return def.isEmpty ? nil : def
        }()

        let session = ACPSessionController(
            agent: discovered,
            workingDirectory: workingDirectory,
            idOverride: instanceID,
            poolAgentID: agentRecord.agentID,
            projectID: projectID,
            projectDisplayName: projectName,
            roleName: roleName,
            instanceTitle: instanceTitle,
            desiredModelID: effectiveModel,
            permissionPolicy: effectivePermissionPolicy(for: agentRecord),
            rolePermissionMode: rolePermissionMode
        )
        session.mcpServersProvider = { [weak self, prefKey] supportsHTTP in
            guard let self else { return [] }
            return self.acpMCPServers(for: prefKey, supportsHTTP: supportsHTTP)
        }
        session.onAgentVerified = { [weak self] in self?.syncAgentPool() }
        session.onModelsDiscovered = { [weak self, agentID = agentRecord.agentID] catalog in
            self?.cachedModelsByAgentID[agentID] = catalog
        }
        session.onApprovalStateChanged = { [weak self, weak session] in
            guard let self else { return }
            self.acpOverviewTick &+= 1
            if session?.runState == .needsApproval {
                self.playCollaborationSound(.acpApproval)
            }
        }
        session.onRunStateChanged = { [weak self] in
            self?.acpOverviewTick &+= 1
        }

        acpSessions.append(session)
        activeACPSessionID = session.id
        if autoConnect {
            session.connect(cwd: workingDirectory)
        }
        if openWorkspace {
            if focusMode {
                WindowController.hideOtherManagedApps(except: "__stagebar_acp__", allManaged: managedApps)
            }
            onOpenACPWorkspace?()
        }
        return session
    }

    /// 在某项目下按角色启动（或直接切到已存在的同角色交互实例）对应的 ACP 实例。
    @discardableResult
    func launchACPRoleSession(project summary: MailProjectSummary, role: ProjectRoleRecord, forceNew: Bool = false) -> ACPSessionController? {
        guard let targetAgentID = role.agentID,
              let record = availableACPPoolTemplates.first(where: { $0.agentID == targetAgentID }) else {
            return nil
        }
        if !forceNew,
           let existing = acpSessions.first(where: {
               $0.projectID == summary.id && $0.roleName == role.role && $0.poolAgentID == record.agentID
           }) {
            selectACPSession(existing.id)
            return existing
        }
        let rawRoot = summary.project.rootPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cwd = rawRoot.isEmpty ? resolvedACPWorkingDirectory : rawRoot
        return createProjectACPSession(
            projectID: summary.id,
            projectName: summary.project.displayName,
            workingDirectory: cwd,
            agentRecord: record,
            roleName: role.role,
            rolePermissionMode: role.permissionMode,
            autoConnect: true
        )
    }

    /// 从任务看板点击「查看 ACP 会话」：优先切到同 `(projectID, role, agentID)` 已挂载的派发/交互会话，若无则按角色拉起。
    func openACPSessionForDispatch(_ dispatch: TaskDispatchRecord) {
        if !dispatch.acpSessionID.isEmpty,
           let bySID = acpSessions.first(where: { $0.sessionID == dispatch.acpSessionID }) {
            selectACPSession(bySID.id)
            return
        }
        if let byRole = acpSessions.first(where: {
            $0.projectID == dispatch.projectID && $0.roleName == dispatch.role && $0.poolAgentID == dispatch.agentID
        }) {
            selectACPSession(byRole.id)
            return
        }
        if let summary = mailProjects.first(where: { $0.id == dispatch.projectID }),
           let roleRecord = fetchProjectRoles(projectID: dispatch.projectID).first(where: { $0.role == dispatch.role }) {
            _ = launchACPRoleSession(project: summary, role: roleRecord)
            return
        }
        if let record = availableACPPoolTemplates.first(where: { $0.agentID == dispatch.agentID }) {
            openACPWorkspace(forPoolAgent: record)
        }
    }

    /// 从设置页「在 ACP 工作台打开」某个模板：若已有运行实例则切过去，否则在首个项目下新建实例。
    func openACPWorkspace(forPoolAgent record: AgentRecord) {
        if let existing = acpSessions.first(where: { $0.poolAgentID == record.agentID }) {
            selectACPSession(existing.id)
            return
        }
        let picked = mailProjects.first(where: { summary in
            !(summary.project.rootPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }) ?? mailProjects.first
        if let summary = picked {
            let rawRoot = summary.project.rootPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cwd = rawRoot.isEmpty ? resolvedACPWorkingDirectory : rawRoot
            _ = createProjectACPSession(
                projectID: summary.id,
                projectName: summary.project.displayName,
                workingDirectory: cwd,
                agentRecord: record,
                roleName: nil,
                autoConnect: true
            )
        } else {
            _ = createProjectACPSession(
                projectID: nil,
                projectName: nil,
                workingDirectory: resolvedACPWorkingDirectory,
                agentRecord: record,
                roleName: nil,
                autoConnect: true
            )
        }
    }

    func rescanACPAgents() {
        rescanLocalCatalog()
        rebuildACPSessionsFromPool()
        syncAgentPool()
    }

    func selectACPSession(_ id: String) {
        onTooltipChanged?(nil)
        activeACPSessionID = id
        if let session = acpSessions.first(where: { $0.id == id }) {
            if session.runState == .disconnected && !session.isDispatchedSession {
                session.connect()
            }
        }
        if focusMode {
            WindowController.hideOtherManagedApps(except: "__stagebar_acp__", allManaged: managedApps)
        }
        onOpenACPWorkspace?()
    }

    func openDefaultACPWorkspace() {
        if let pending = acpSessions.first(where: { $0.runState == .needsApproval || $0.pendingPermission != nil }) {
            selectACPSession(pending.id)
        } else if let id = activeACPSessionID ?? runningSidebarACPSessions.first?.id ?? acpSessions.first?.id {
            selectACPSession(id)
        } else {
            onOpenACPWorkspace?()
        }
    }

    func shutdownAllACPSessions() {
        for session in acpSessions {
            session.disconnect()
        }
        agentRegistry?.shutdownAll()
    }

    /// 关闭并销毁任意 ACP 实例（交互式或后台派发），立即回收对应子进程与内存。
    func closeACPSession(_ id: String) {
        guard let idx = acpSessions.firstIndex(where: { $0.id == id }) else { return }
        let session = acpSessions[idx]
        let prevProjectID = session.projectID
        session.disconnect()
        acpSessions.remove(at: idx)
        if activeACPSessionID == id {
            activeACPSessionID = acpSessions.first(where: { $0.projectID == prevProjectID })?.id
                ?? acpSessions.first?.id
        }
        acpOverviewTick &+= 1
    }

    /// 关闭一个已结束（或手动断开）的后台派发 ACP 会话标签。
    func closeDispatchedACPSession(_ id: String) {
        closeACPSession(id)
    }

    private func findDispatchedSession(tabID: String) -> ACPSessionController? {
        acpSessions.first(where: { $0.dispatchedTabID == tabID || $0.id == tabID })
    }

    private func wireDispatchedCallbacks(on tab: ACPSessionController, tabID: String) {
        tab.dispatchedTabID = tabID
        tab.onRunStateChanged = { [weak self] in
            self?.acpOverviewTick &+= 1
        }
        tab.onApprovalStateChanged = { [weak self] in
            self?.acpOverviewTick &+= 1
        }
        tab.onDispatchedSendPrompt = { [weak self] prompt in
            self?.headlessACPRunner?.sendInteractiveFollowUp(tabID: tabID, prompt: prompt)
        }
        tab.onDispatchedCancel = { [weak self] in
            self?.headlessACPRunner?.cancelInteractiveSession(tabID: tabID)
            self?.acpOverviewTick &+= 1
        }
        tab.onDispatchedPermissionRespond = { [weak self] option in
            self?.headlessACPRunner?.respondToInteractivePermission(tabID: tabID, optionID: option.optionId)
            self?.acpOverviewTick &+= 1
        }
        tab.onDispatchedPermissionCancel = { [weak self] in
            self?.headlessACPRunner?.respondToInteractivePermission(tabID: tabID, optionID: nil)
            self?.acpOverviewTick &+= 1
        }
        tab.onDispatchedDisconnect = { [weak self] in
            self?.headlessACPRunner?.disconnectInteractiveSession(tabID: tabID)
            self?.acpOverviewTick &+= 1
        }
    }

    /// 将 `HeadlessACPRunner` 的实时事件流同步到 `ACPWorkspaceView` 项目层级树（同项目同角色原地唤醒复用 + 权限审批闭环）。
    private func handleHeadlessACPStreamEvent(_ event: HeadlessACPStreamEvent) {
        switch event {
        case .sessionReady(
            let tabID, let agentID, let agentDisplayName, let commandPath, let arguments,
            let role, let projectName, _, let taskTitle, let cwd, let childPID, let acpSessionID, let supportsHTTPMCP
        ):
            let matchedProject = mailProjects.first(where: { summary in
                if summary.project.displayName.caseInsensitiveCompare(projectName) == .orderedSame { return true }
                if summary.id.caseInsensitiveCompare(projectName) == .orderedSame { return true }
                if let root = summary.project.rootPath, !root.isEmpty, root == cwd { return true }
                return false
            })
            let roleTag = "调度 · \(role)"
            // 优先命中相同 tabID；否则原地复用同一 (project, role, agentID) 的空闲会话卡片，绝不堆叠历史断开空壳
            let reusableIdle = acpSessions.first(where: { s in
                let sameProject: Bool = {
                    if let pid = matchedProject?.id, let spid = s.projectID { return pid == spid }
                    return s.projectDisplayName?.caseInsensitiveCompare(projectName) == .orderedSame
                }()
                let isIdle = (s.childPID == nil) && (s.runState == .disconnected || s.runState == .ready)
                return sameProject && s.roleName == role && s.poolAgentID == agentID && isIdle
            })
            if let existing = findDispatchedSession(tabID: tabID) ?? reusableIdle {
                existing.dispatchedRoleTag = roleTag
                existing.roleName = role
                existing.projectDisplayName = matchedProject?.project.displayName ?? projectName
                existing.setPermissionPolicy(effectivePermissionPolicy(forPoolAgentID: agentID))
                wireDispatchedCallbacks(on: existing, tabID: tabID)
                existing.ingestDispatchedReady(
                    cwd: cwd, pid: childPID, acpSessionID: acpSessionID,
                    supportsHTTP: supportsHTTPMCP, taskTitle: taskTitle
                )
                acpOverviewTick &+= 1
            } else {
                let discovered = DiscoveredACPAgent(
                    id: agentID,
                    displayName: agentDisplayName,
                    commandPath: commandPath,
                    arguments: arguments,
                    symbolName: "terminal",
                    accentHex: "4F9CF9",
                    probeStatus: .verified(protocolVersion: 1, title: agentDisplayName, version: "")
                )
                let tab = ACPSessionController(
                    agent: discovered,
                    workingDirectory: cwd,
                    idOverride: tabID,
                    poolAgentID: agentID,
                    projectID: matchedProject?.id,
                    projectDisplayName: matchedProject?.project.displayName ?? projectName,
                    roleName: role,
                    instanceTitle: agentDisplayName,
                    permissionPolicy: effectivePermissionPolicy(forPoolAgentID: agentID),
                    dispatchedRoleTag: roleTag,
                    dispatchedTaskTitle: taskTitle
                )
                tab.onRunStateChanged = { [weak self] in
                    self?.acpOverviewTick &+= 1
                }
                wireDispatchedCallbacks(on: tab, tabID: tabID)
                tab.ingestDispatchedReady(
                    cwd: cwd, pid: childPID, acpSessionID: acpSessionID,
                    supportsHTTP: supportsHTTPMCP, taskTitle: taskTitle
                )
                acpSessions.append(tab)
                if activeACPSessionID == nil {
                    activeACPSessionID = tab.id
                }
                acpOverviewTick &+= 1
            }

        case .turnStarted(let tabID, _, let prompt, let taskTitle):
            findDispatchedSession(tabID: tabID)?.ingestDispatchedTurnStart(prompt: prompt, taskTitle: taskTitle)
            acpOverviewTick &+= 1

        case .messageChunk(let tabID, let text):
            findDispatchedSession(tabID: tabID)?.ingestDispatchedMessageChunk(text)

        case .thoughtChunk(let tabID, let text):
            findDispatchedSession(tabID: tabID)?.ingestDispatchedThoughtChunk(text)

        case .toolCall(let tabID, let id, let title, let status, let detail):
            findDispatchedSession(tabID: tabID)?.ingestDispatchedToolCall(id: id, title: title, status: status, detail: detail)

        case .permissionRequested(let tabID, _, let request, _):
            findDispatchedSession(tabID: tabID)?.ingestDispatchedPermission(request)
            acpOverviewTick &+= 1
            playCollaborationSound(.acpApproval)

        case .turnFinished(let tabID, _, let error):
            findDispatchedSession(tabID: tabID)?.ingestDispatchedTurnFinish(error: error)
            acpOverviewTick &+= 1

        case .sessionExited(let tabID, let status, let stderr):
            findDispatchedSession(tabID: tabID)?.ingestDispatchedExit(status: status, stderr: stderr)
            acpOverviewTick &+= 1
        }
    }

    /// 设置是否在停靠栏显示 ACP AI 入口；关闭后 `⌥1` 会直接还给第一个受管 GUI 应用。
    func setShowACPEntry(_ enabled: Bool) {
        guard showACPEntry != enabled else { return }
        showACPEntry = enabled
        AppStorage.saveShowACPEntry(enabled)
        onTooltipChanged?(nil)
    }

    /// 设置默认项目目录；仅更新尚未建立进程的会话，已连接的会话保持其当前工作目录。
    func setACPDefaultDirectory(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard acpDefaultDirectory != trimmed else { return }
        acpDefaultDirectory = trimmed
        AppStorage.saveACPDefaultDirectory(trimmed)
        let resolved = resolvedACPWorkingDirectory
        for session in acpSessions where session.childPID == nil {
            session.workingDirectory = resolved
        }
    }

    func selectSlot(_ index: Int) {
        if hasACPSlot {
            if index == 0 {
                openDefaultACPWorkspace()
                return
            }
            let appIndex = index - 1
            guard appIndex >= 0 && appIndex < managedApps.count else { return }
            selectApp(managedApps[appIndex])
        } else {
            guard index >= 0 && index < managedApps.count else { return }
            selectApp(managedApps[index])
        }
    }

    func selectDisplayed(at index: Int) {
        // 预览态里按了回车 / 数字键（弹出模式下面板是 key 窗口时可能发生）：以这次按键为准，
        // 先结束预览，免得松开修饰键时又切一次
        if quickSwitchPreviewApp != nil {
            endQuickSwitchPreview()
        }
        if hasACPSlot && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if index == 0 {
                openDefaultACPWorkspace()
                return
            }
            let apps = displayedApps
            let appIndex = index - 1
            guard appIndex >= 0 && appIndex < apps.count else { return }
            selectApp(apps[appIndex])
        } else {
            let apps = displayedApps
            guard index >= 0 && index < apps.count else { return }
            selectApp(apps[index])
        }
    }

    func selectHighlighted() {
        selectDisplayed(at: selectedIndex)
    }

    func moveSelection(by delta: Int) {
        let count = displayedApps.count
        guard count > 0 else {
            selectedIndex = 0
            return
        }
        selectedIndex = (selectedIndex + delta + count) % count
    }

    func resetSelection() {
        selectedIndex = 0
    }

    func setDockPosition(_ pos: DockPosition) {
        guard dockPosition != pos else { return }
        let previousRect = currentWorkspaceRect()
        onTooltipChanged?(nil)
        dockPosition = pos
        AppStorage.saveDockPosition(pos)
        onDockLayoutChanged?()
        scheduleDockResizeRefit(previousWorkspaceRect: previousRect)
    }

    func toggleCompactEdge() {
        let previousRect = currentWorkspaceRect()
        onTooltipChanged?(nil)
        isCompactEdge.toggle()
        AppStorage.saveCompactEdge(isCompactEdge)
        onDockLayoutChanged?()
        scheduleDockResizeRefit(previousWorkspaceRect: previousRect)
    }

    /// 停靠栏切换「精简 58px ↔ 列表 232px」或切换停靠边后的双拍窗口同步伸缩：
    /// 第 1 拍（0.02s）立即推动前台窗口跟随；第 2 拍（0.22s）在动画落定后兜底校准，兼容 Electron / Chromium 异步窗口桥。
    private func scheduleDockResizeRefit(previousWorkspaceRect: NSRect) {
        let candidatesToRefit = resolveDockResizeTargetApps(previousWorkspaceRect: previousWorkspaceRect)
        guard sameSpaceMode || activeSplitPair != nil || !candidatesToRefit.isEmpty else { return }

        dockResizeRefitGeneration &+= 1
        let generation = dockResizeRefitGeneration
        for delay in [0.02, 0.22] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.dockResizeRefitGeneration == generation else { return }
                if self.sameSpaceMode {
                    self.realignAllVisibleApps()
                } else if self.activeSplitPair != nil {
                    self.realignAllVisibleApps(force: true)
                } else if !candidatesToRefit.isEmpty {
                    WindowController.fitAllVisibleManagedApps(
                        candidatesToRefit,
                        prioritizing: self.frontmostBundleID,
                        to: self.currentWorkspaceRect()
                    )
                }
            }
        }
    }

    /// 当 `sameSpaceMode == false` 时，仅对显式进入铺满/分屏托管态的窗口跟随侧边栏伸缩，不误改自由悬浮小窗。
    private func resolveDockResizeTargetApps(previousWorkspaceRect _: NSRect) -> [ManagedApp] {
        guard !sameSpaceMode else { return managedApps }
        return managedApps.filter { workspaceFittedBundleIDs.contains($0.bundleIdentifier) }
    }

    func realignFrontmostApp() {
        guard sameSpaceMode,
              let bid = frontmostBundleID else { return }
        if let pair = activeSplitPair, pair.contains(bid) {
            let rects = WindowController.splitRects(in: currentWorkspaceRect(), leftFraction: pair.ratio.leftFraction)
            let rect = (bid == pair.leftBundleID) ? rects.left : rects.right
            WindowController.fitRunningApp(bundleID: bid, to: rect)
            return
        }
        guard managedApps.contains(where: { $0.bundleIdentifier == bid }) else { return }
        workspaceFittedBundleIDs.insert(bid)
        WindowController.fitRunningApp(bundleID: bid, to: currentWorkspaceRect())
    }

    func realignAllVisibleApps(force: Bool = false) {
        guard sameSpaceMode || force else { return }
        let targetRect = currentWorkspaceRect()
        if let pair = activeSplitPair {
            let rects = WindowController.splitRects(in: targetRect, leftFraction: pair.ratio.leftFraction)
            WindowController.fitRunningApp(bundleID: pair.leftBundleID, to: rects.left)
            WindowController.fitRunningApp(bundleID: pair.rightBundleID, to: rects.right)
            workspaceFittedBundleIDs.insert(pair.leftBundleID)
            workspaceFittedBundleIDs.insert(pair.rightBundleID)
            let others = managedApps.filter { !pair.contains($0.bundleIdentifier) }
            WindowController.fitAllVisibleManagedApps(others, prioritizing: frontmostBundleID, to: targetRect)
            return
        }
        for app in managedApps where metricsByBundleID[app.bundleIdentifier]?.isRunning == true {
            workspaceFittedBundleIDs.insert(app.bundleIdentifier)
        }
        WindowController.fitAllVisibleManagedApps(managedApps, prioritizing: frontmostBundleID, to: targetRect)
    }

    func gatherAppToCurrentSpace(_ app: ManagedApp) {
        onTooltipChanged?(nil)
        WindowController.gatherToCurrentSpace(
            target: app,
            allManaged: managedApps,
            workspaceRect: currentWorkspaceRect(),
            focusMode: focusMode,
            sameSpaceMode: sameSpaceMode,
            activateAfter: true
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.refreshSpaceStatuses()
            self?.triggerImmediateSample()
        }
    }

    func gatherAllOffSpaceApps() {
        onTooltipChanged?(nil)
        let targets = offSpaceApps
        guard !targets.isEmpty else { return }
        WindowController.gatherAllToCurrentSpace(
            targets: targets,
            allManaged: managedApps,
            workspaceRect: currentWorkspaceRect(),
            focusMode: focusMode,
            sameSpaceMode: sameSpaceMode
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refreshSpaceStatuses()
            self?.triggerImmediateSample()
        }
    }

    func restartApp(_ app: ManagedApp) {
        onTooltipChanged?(nil)
        WindowController.restartApp(
            target: app,
            allManaged: managedApps,
            workspaceRect: currentWorkspaceRect(),
            focusMode: focusMode,
            sameSpaceMode: sameSpaceMode
        )
    }

    func quitApp(_ app: ManagedApp, force: Bool = false) {
        quitBundle(identifier: app.bundleIdentifier, force: force)
    }

    private func quitBundle(identifier: String, force: Bool) {
        onTooltipChanged?(nil)
        WindowController.quitApp(bundleID: identifier, force: force)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refreshSpaceStatuses()
            self?.triggerImmediateSample()
        }
    }

    func addApp(_ app: ManagedApp) {
        guard !managedApps.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) else { return }
        managedApps.append(app)
        syncManagedAppsToActiveStage()
        refreshSpaceStatuses()
        triggerImmediateSample()
    }

    func removeApp(_ app: ManagedApp) {
        managedApps.removeAll { $0.bundleIdentifier == app.bundleIdentifier }
        syncManagedAppsToActiveStage()
        refreshSpaceStatuses()
        notifyMenuBar()
    }

    func moveUp(_ app: ManagedApp) {
        guard let idx = managedApps.firstIndex(of: app), idx > 0 else { return }
        managedApps.swapAt(idx, idx - 1)
        commitManualReorder()
    }

    func moveDown(_ app: ManagedApp) {
        guard let idx = managedApps.firstIndex(of: app), idx < managedApps.count - 1 else { return }
        managedApps.swapAt(idx, idx + 1)
        commitManualReorder()
    }

    /// 拖拽排序的落点：把 `sourceID` 对应的应用挪到 `targetID` 对应应用所在的位置——
    /// 向上拖（source 在 target 下方）排在 target **之前**，向下拖排在 target **之后**，拖到末项即排到最后一位。
    /// 拖拽途中每一格都会实时让位，进入相邻的一格同样会交换，所以没有「已在原处」的空操作。
    func moveApp(fromID sourceID: String, toBeforeID targetID: String) {
        guard sourceID != targetID,
              let sourceIndex = managedApps.firstIndex(where: { $0.bundleIdentifier == sourceID }),
              let targetIndex = managedApps.firstIndex(where: { $0.bundleIdentifier == targetID }) else { return }
        // `toOffset` 是相对「移动前」数组的位置下标：向上拖取 target 的原位置（排在它之前），向下拖取其后一位（排在它之后）
        let destination = sourceIndex < targetIndex ? targetIndex + 1 : targetIndex
        managedApps.move(fromOffsets: IndexSet(integer: sourceIndex), toOffset: destination)
        commitManualReorder()
    }

    func moveAppToFront(_ app: ManagedApp) {
        guard managedApps.first != app, let idx = managedApps.firstIndex(of: app) else { return }
        managedApps.move(fromOffsets: IndexSet(integer: idx), toOffset: 0)
        commitManualReorder()
    }

    func moveAppToLast(_ app: ManagedApp) {
        guard managedApps.last != app, let idx = managedApps.firstIndex(of: app) else { return }
        managedApps.move(fromOffsets: IndexSet(integer: idx), toOffset: managedApps.count)
        commitManualReorder()
    }

    /// 手动重排的收尾：按内存 / CPU / 时长排序时界面并不反映 `managedApps` 的顺序，移动会「看起来没反应」，
    /// 所以一律切回「默认」排序再持久化。
    private func commitManualReorder() {
        if sortMode != .manual {
            setSortMode(.manual)
        }
        syncManagedAppsToActiveStage()
    }

    func setSortMode(_ mode: AppSortMode) {
        sortMode = mode
        AppStorage.saveSortMode(mode)
        selectedIndex = 0
    }

    func toggleFocusMode() {
        focusMode.toggle()
        AppStorage.saveFocusMode(focusMode)
    }

    func toggleSameSpaceMode() {
        sameSpaceMode.toggle()
        AppStorage.saveSameSpaceMode(sameSpaceMode)
        if sameSpaceMode {
            realignAllVisibleApps()
        } else {
            workspaceFittedBundleIDs.removeAll()
        }
    }

    func setMenuBarDisplayMode(_ mode: MenuBarDisplayMode) {
        guard menuBarDisplayMode != mode else { return }
        menuBarDisplayMode = mode
        AppStorage.saveMenuBarDisplayMode(mode)
        notifyMenuBar()
        reconcileMonitorCadence()
    }

    func cycleMenuBarDisplayMode() {
        setMenuBarDisplayMode(menuBarDisplayMode.next)
    }

    func setHotKeyScheme(_ scheme: HotKeyModifierScheme) {
        guard hotKeyScheme != scheme else { return }
        hotKeyScheme = scheme
        AppStorage.saveHotKeyScheme(scheme)
        onTooltipChanged?(nil)
        onHotKeysChanged?()
    }

    func setToggleHotKeyEnabled(_ enabled: Bool) {
        guard toggleHotKeyEnabled != enabled else { return }
        toggleHotKeyEnabled = enabled
        AppStorage.saveToggleHotKeyEnabled(enabled)
        onHotKeysChanged?()
    }

    // MARK: - 方向键快速切换（松开即切）

    @Published private(set) var arrowQuickSwitchScheme: ArrowQuickSwitchScheme
    /// 应用图标左下角是否显示槽位序号（1~9，快捷键槽位号）；全局快捷键关闭时不显示。
    @Published private(set) var showSlotNumberBadge: Bool
    /// 预览态里正在高亮的应用；不在预览态时为 nil。
    @Published private(set) var quickSwitchPreviewApp: ManagedApp?
    /// 预览态开始（非 nil）与结束（nil）时回调；`AppDelegate` 借此临时显示 / 重新隐藏停靠栏。
    var onQuickSwitchPreviewChanged: ((ManagedApp?) -> Void)?

    /// 不设为 private：离线自测通过它的 `currentFlags` 注入「修饰键还按着 / 已松开」，不必真的按键。
    let quickSwitchReleaseWatcher = ArrowQuickSwitchReleaseWatcher()

    func setArrowQuickSwitchScheme(_ scheme: ArrowQuickSwitchScheme) {
        guard arrowQuickSwitchScheme != scheme else { return }
        // 正在预览时换了方案：之前按着的那组修饰键不再作数，直接取消预览，不替用户切换
        cancelArrowQuickSwitch()
        arrowQuickSwitchScheme = scheme
        AppStorage.saveArrowQuickSwitchScheme(scheme)
        onHotKeysChanged?()
    }

    func setShowSlotNumberBadge(_ enabled: Bool) {
        guard showSlotNumberBadge != enabled else { return }
        showSlotNumberBadge = enabled
        AppStorage.saveShowSlotNumberBadge(enabled)
    }

    /// 全局热键（修饰键 + 方向键）入口。第一次按下进入预览态：从当前活跃应用的下一项 / 上一项开始高亮；
    /// 之后每按一次移动一格，到头循环。只移动高亮，不切换。
    func handleArrowQuickSwitch(_ key: ArrowKey) {
        guard arrowQuickSwitchScheme != .off else { return }
        let apps = displayedApps
        guard !apps.isEmpty else { return }

        let step = key.step
        let targetIndex: Int
        if let current = quickSwitchPreviewApp, let index = apps.firstIndex(where: { $0.id == current.id }) {
            targetIndex = ArrowQuickSwitchLogic.moved(from: index, by: step, count: apps.count)
        } else {
            targetIndex = ArrowQuickSwitchLogic.startIndex(
                anchor: apps.firstIndex { $0.bundleIdentifier == quickSwitchAnchorBundleID },
                count: apps.count,
                step: step
            )
        }
        let target = apps[targetIndex]
        let isStarting = quickSwitchPreviewApp == nil
        // 高亮的出现 / 移动由行视图里的 `.animation(_:value:)` 负责淡入淡出；这里只改状态。
        // 预览结束（endQuickSwitchPreview）时不做动画，免得切换过场已经开始，旧目标上还残留一圈正在淡出的描边
        quickSwitchPreviewApp = target
        guard isStarting else { return }

        // 先让界面把高亮和停靠栏亮出来，再开始盯着修饰键
        onQuickSwitchPreviewChanged?(target)
        quickSwitchReleaseWatcher.start(required: arrowQuickSwitchScheme.requiredModifierFlags) { [weak self] in
            self?.commitArrowQuickSwitch()
        }
    }

    /// 松开修饰键：退出预览态并切到高亮的应用。走和点击图标一样的切换链路（过场动画、同桌面避让）。
    func commitArrowQuickSwitch() {
        guard let target = quickSwitchPreviewApp else { return }
        endQuickSwitchPreview()
        // 预览期间它被移出列表了（比如换了舞台）：没有可切的对象，就当作取消
        guard displayedApps.contains(where: { $0.id == target.id }) else { return }
        selectApp(target)
    }

    /// 预览期间按 Esc（修饰键 + Esc）：只退出预览态，不切换。
    func cancelArrowQuickSwitch() {
        endQuickSwitchPreview()
    }

    /// 退出 StageBar 前的清理：拆掉监听、清掉预览态（不切换）。
    func stopArrowQuickSwitch() {
        endQuickSwitchPreview()
    }

    private func endQuickSwitchPreview() {
        quickSwitchReleaseWatcher.stop()
        guard quickSwitchPreviewApp != nil else { return }
        quickSwitchPreviewApp = nil
        onQuickSwitchPreviewChanged?(nil)
    }

    /// 预览的起点，依次是：当前在前台的应用 → 弹出模式下面板里键盘当前选中的那一项 →
    /// 上一个活跃的应用（前台是 StageBar 自己，比如偏好设置开着时）。都不在列表里时从第一项 / 最后一项开始。
    private var quickSwitchAnchorBundleID: String? {
        let displayedIDs = displayedApps.map(\.bundleIdentifier)
        if let front = frontmostBundleID, displayedIDs.contains(front) { return front }
        // 键盘选中态只在弹出模式下面板里画出来；别的停靠方式下 selectedIndex 是旧值，不能当起点
        if !dockPosition.isEdgeDocked,
           selectedIndex >= 0, selectedIndex < displayedIDs.count {
            return displayedIDs[selectedIndex]
        }
        if let recent = lastActiveNonSelfBundleID, displayedIDs.contains(recent) { return recent }
        return nil
    }

    func refreshAccessibilityPermission() {
        let trusted = WindowController.isAccessibilityTrusted()
        guard trusted != hasAccessibilityPermission else { return }
        hasAccessibilityPermission = trusted
        syncAgentPool()
    }

    // MARK: - Switch Transition（切换应用的过场动画）

    @Published var switchTransitionStyle: SwitchTransitionStyle
    /// 小人拖入动画速度倍率（0.5× ~ 2.0×，数值越大越快）。
    @Published var transitionSpeed: Double
    /// 屏幕录制权限，仅「小人拖入」需要；只查询、从不在这里弹窗。
    @Published var hasScreenCapturePermission: Bool = false

    func setSwitchTransitionStyle(_ style: SwitchTransitionStyle) {
        guard switchTransitionStyle != style else { return }
        switchTransitionStyle = style
        AppStorage.saveSwitchTransitionStyle(style)
    }

    func setTransitionSpeed(_ speed: Double) {
        let clamped = min(2.0, max(0.5, (speed * 10).rounded() / 10))
        guard abs(transitionSpeed - clamped) > 0.001 else { return }
        transitionSpeed = clamped
        AppStorage.saveTransitionSpeed(clamped)
    }

    func refreshScreenCapturePermission() {
        hasScreenCapturePermission = ScreenCapturePermission.isGranted
    }

    /// 只由设置页的按钮触发：系统会弹出授权请求并打开「屏幕录制」设置面板。
    func requestScreenCapturePermission() {
        ScreenCapturePermission.request()
        refreshScreenCapturePermission()
    }

    // MARK: - Running Apps Drawer（全桌面运行中 · 未接管应用）

    /// 尚未接管、也不在忽略列表里的运行中常规应用；已在主列表里的应用不会出现在这里。
    /// 与 `managedApps` / `metricsByBundleID` / `spaceStatusByBundleID` 一样由采样流程整体替换，视图只读。
    @Published var unmanagedRunningApps: [UnmanagedRunningApp] = []
    @Published var unmanagedMetricsByBundleID: [String: AppMetrics] = [:]
    @Published var unmanagedSpaceStatusByBundleID: [String: AppSpaceStatus] = [:]
    @Published private(set) var ignoredRunningAppIDs: Set<String>
    @Published var showRunningDrawerEntry: Bool
    @Published var runningDrawerFilter: RunningDrawerFilter = .all
    /// 「全桌面运行中」抽屉是否展开；面板本身由 AppDelegate 持有，经 `onRunningDrawerToggle` 同步。
    @Published var isRunningDrawerOpen = false {
        didSet {
            guard oldValue != isRunningDrawerOpen else { return }
            onTooltipChanged?(nil)
            onRunningDrawerToggle?(isRunningDrawerOpen)
        }
    }
    var onRunningDrawerToggle: ((Bool) -> Void)?

    /// 后台 AX 探测得到的细节缓存：只在抽屉展开期间刷新，切换桌面时清空。
    private var managedSpaceDetails: [String: UnmanagedSpaceDetail] = [:]
    private var isManagedSpaceProbeInFlight = false
    private var unmanagedSpaceDetails: [String: UnmanagedSpaceDetail] = [:]
    private let spaceProbeQueue = DispatchQueue(label: "com.stagebar.spaceprobe", qos: .utility)
    private var isUnmanagedSpaceProbeInFlight = false

    static func isOffSpace(_ status: AppSpaceStatus?) -> Bool {
        status == .onOtherSpace || status == .inNativeFullScreen
    }

    /// 未接管应用中位于其它桌面或原生全屏的部分：折叠入口角标转橙与「一键收拢异屏」的依据。
    var unmanagedOffSpaceApps: [UnmanagedRunningApp] {
        unmanagedRunningApps.filter { Self.isOffSpace(unmanagedSpaceStatusByBundleID[$0.bundleIdentifier]) }
    }

    /// 抽屉按当前筛选实际显示的应用；面板高度据此计算（见 `RunningDrawerMetrics`）。
    var visibleRunningDrawerApps: [UnmanagedRunningApp] {
        switch runningDrawerFilter {
        case .all:
            return unmanagedRunningApps
        case .offSpace:
            return unmanagedOffSpaceApps
        case .byMemory:
            return unmanagedRunningApps.sorted {
                (unmanagedMetricsByBundleID[$0.bundleIdentifier]?.memoryBytes ?? 0)
                    > (unmanagedMetricsByBundleID[$1.bundleIdentifier]?.memoryBytes ?? 0)
            }
        }
    }

    func unmanagedMetrics(for app: UnmanagedRunningApp) -> AppMetrics {
        var m = unmanagedMetricsByBundleID[app.bundleIdentifier] ?? AppMetrics(isRunning: true)
        m.isFrontmost = (frontmostBundleID == app.bundleIdentifier)
        m.spaceStatus = unmanagedSpaceStatusByBundleID[app.bundleIdentifier] ?? .hiddenOrNoWindow
        return m
    }

    func toggleRunningDrawer() {
        // 折叠入口只存在于边缘停靠栏上
        guard dockPosition.isEdgeDocked else { return }
        isRunningDrawerOpen.toggle()
    }

    func setRunningDrawerFilter(_ filter: RunningDrawerFilter) {
        runningDrawerFilter = filter
    }

    func setShowRunningDrawerEntry(_ enabled: Bool) {
        guard showRunningDrawerEntry != enabled else { return }
        showRunningDrawerEntry = enabled
        AppStorage.saveShowRunningDrawerEntry(enabled)
        if !enabled {
            isRunningDrawerOpen = false
        }
    }

    /// 一键接管：加入主列表（立即获得快捷键槽位，已在当前桌面可见时顺带贴合到剩余工作区），同时移出抽屉与忽略列表。
    func adoptRunningApp(_ app: UnmanagedRunningApp) {
        guard !managedApps.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) else { return }
        onTooltipChanged?(nil)
        if ignoredRunningAppIDs.remove(app.bundleIdentifier) != nil {
            AppStorage.saveIgnoredRunningApps(ignoredRunningAppIDs)
        }
        addApp(app.asManaged)
        realignAllVisibleApps()
    }

    func ignoreRunningApp(_ app: UnmanagedRunningApp) {
        onTooltipChanged?(nil)
        ignoredRunningAppIDs.insert(app.bundleIdentifier)
        AppStorage.saveIgnoredRunningApps(ignoredRunningAppIDs)
        refreshUnmanagedRunningApps(NSWorkspace.shared.runningApplications)
    }

    /// 清空忽略列表；其中仍在运行的应用会重新出现在抽屉里。
    func clearIgnoredRunningApps() {
        guard !ignoredRunningAppIDs.isEmpty else { return }
        ignoredRunningAppIDs = []
        AppStorage.saveIgnoredRunningApps(ignoredRunningAppIDs)
        refreshUnmanagedRunningApps(NSWorkspace.shared.runningApplications)
    }

    /// 切换到未接管的应用：不做窗口贴合，也不参与专注模式隐藏；切换后收起抽屉。
    func selectUnmanagedApp(_ app: UnmanagedRunningApp) {
        onTooltipChanged?(nil)
        WindowController.switchTo(
            target: app.asManaged,
            allManaged: [],
            workspaceRect: currentWorkspaceRect(),
            focusMode: false,
            sameSpaceMode: false
        )
        frontmostBundleID = app.bundleIdentifier
        isRunningDrawerOpen = false
        triggerImmediateSample()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refreshSpaceStatuses()
        }
    }

    /// 把未接管的应用收拢到当前桌面。它不是受管对象：只有开启了「自动避让」才顺带贴合窗口。
    func gatherUnmanagedApp(_ app: UnmanagedRunningApp) {
        onTooltipChanged?(nil)
        WindowController.gatherToCurrentSpace(
            target: app.asManaged,
            allManaged: [],
            workspaceRect: currentWorkspaceRect(),
            focusMode: false,
            sameSpaceMode: sameSpaceMode,
            fitsToWorkspace: sameSpaceMode
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.refreshSpaceStatuses()
            self?.triggerImmediateSample()
        }
    }

    func gatherAllOffSpaceUnmanagedApps() {
        onTooltipChanged?(nil)
        let targets = unmanagedOffSpaceApps.map(\.asManaged)
        guard !targets.isEmpty else { return }
        WindowController.gatherAllToCurrentSpace(
            targets: targets,
            allManaged: [],
            workspaceRect: currentWorkspaceRect(),
            focusMode: false,
            sameSpaceMode: sameSpaceMode,
            fitsToWorkspace: sameSpaceMode
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5 + Double(targets.count) * 0.22) { [weak self] in
            self?.refreshSpaceStatuses()
            self?.triggerImmediateSample()
        }
    }

    func quitUnmanagedApp(_ app: UnmanagedRunningApp, force: Bool = false) {
        quitBundle(identifier: app.bundleIdentifier, force: force)
    }

    // MARK: - Login Item (开机自启)

    func refreshLaunchAtLoginStatus() {
        launchAtLogin = LoginItemController.status
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard !isLoginItemBusy else { return }
        isLoginItemBusy = true
        launchAtLoginMessage = nil

        // register() / unregister() 可能阻塞上百毫秒，放到后台队列执行
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<Void, Error>
            do {
                try LoginItemController.setEnabled(enabled)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isLoginItemBusy = false
                self.launchAtLogin = LoginItemController.status
                if case .failure(let error) = outcome {
                    self.launchAtLoginMessage = error.localizedDescription
                }
            }
        }
    }

    func togglePin() {
        isPinned.toggle()
    }

    func setAppearanceMode(_ mode: AppAppearanceMode) {
        guard appearanceMode != mode else { return }
        appearanceMode = mode
        AppStorage.saveAppearanceMode(mode)
        onAppearanceChanged?()
    }

    func requestAccessibility() {
        WindowController.requestAccessibilityPermission()
    }

    func persistUsageNow() {
        AppStorage.saveTodayUsage(usageToday)
    }

    func refreshSpaceStatuses(triggerAXProbe: Bool = true) {
        applyManagedSpaceStatuses()
        if triggerAXProbe {
            probeManagedSpaceDetails()
        }

        refreshUnmanagedSpaceStatuses()
        // 需要 AX 的细节只在抽屉展开时于后台补充；收起时角标沿用窗口列表的分类与上次探测结果
        if isRunningDrawerOpen && triggerAXProbe {
            probeUnmanagedSpaceDetails()
        }
    }

    private func applyManagedSpaceStatuses() {
        let base = WindowController.detectSpaceStatuses(
            for: managedApps,
            knownOnCurrentSpace: knownOnCurrentSpaceBundleIDs,
            axDetail: false
        )

        var merged: [String: AppSpaceStatus] = [:]
        for app in managedApps {
            var status = base[app.bundleIdentifier] ?? .notRunning
            if let detail = managedSpaceDetails[app.bundleIdentifier],
               WindowController.primaryRunningApp(for: app.bundleIdentifier)?.processIdentifier == detail.pid {
                if detail.isFullScreen {
                    status = .inNativeFullScreen
                } else if status == .onOtherSpace, detail.allStandardMinimized {
                    status = .hiddenOrNoWindow
                }
            }
            merged[app.bundleIdentifier] = status
        }

        for (bid, status) in merged {
            if status == .onCurrentSpace {
                knownOnCurrentSpaceBundleIDs.insert(bid)
            } else if status == .onOtherSpace || status == .inNativeFullScreen || status == .notRunning {
                knownOnCurrentSpaceBundleIDs.remove(bid)
            }
        }
        if merged != spaceStatusByBundleID {
            spaceStatusByBundleID = merged
        }
    }

    /// 在后台队列探测受管应用的 AX 细节（原生全屏 / 全部最小化），避免卡死的应用阻塞主线程。
    private func probeManagedSpaceDetails() {
        guard !isManagedSpaceProbeInFlight, !managedApps.isEmpty else { return }

        var targets: [(bundleID: String, pid: pid_t)] = []
        for app in managedApps {
            guard let primary = WindowController.primaryRunningApp(for: app.bundleIdentifier),
                  !primary.isHidden else { continue }
            targets.append((app.bundleIdentifier, primary.processIdentifier))
        }
        guard !targets.isEmpty else {
            managedSpaceDetails.removeAll()
            return
        }

        isManagedSpaceProbeInFlight = true
        spaceProbeQueue.async { [weak self] in
            let details = WindowController.axSpaceDetails(for: targets)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isManagedSpaceProbeInFlight = false
                let identifiers = Set(self.managedApps.map(\.bundleIdentifier))
                self.managedSpaceDetails = details.filter { identifiers.contains($0.key) }
                self.applyManagedSpaceStatuses()
            }
        }
    }

    /// `NSWorkspace.runningApplications` 里偶尔残留着进程已不存在的记录（例如启动途中崩溃的应用）：
    /// 它们看起来「正在运行」，但读不到可执行路径，内存也只有 0。用 `kill(pid, 0)` 确认进程确实存在。
    private static func isProcessAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// 重算未接管列表：常规应用里剔除主列表、StageBar 自身、忽略列表与已不存在的进程，按名称排序。
    /// 每次采样前都会调用，所以新启动 / 退出的应用会在一个节拍内反映到折叠入口的角标上。
    private func refreshUnmanagedRunningApps(_ running: [NSRunningApplication]) {
        let managedIDs = Set(managedApps.map(\.bundleIdentifier))
        let selfIdentifier = Bundle.main.bundleIdentifier

        var apps: [UnmanagedRunningApp] = []
        var seen = Set<String>()
        for runningApp in running
        where runningApp.activationPolicy == .regular && !runningApp.isTerminated && Self.isProcessAlive(runningApp.processIdentifier) {
            guard let bundleID = runningApp.bundleIdentifier,
                  bundleID != selfIdentifier,
                  !seen.contains(bundleID),
                  !managedIDs.contains(bundleID),
                  !ignoredRunningAppIDs.contains(bundleID) else {
                continue
            }
            seen.insert(bundleID)
            let name = runningApp.localizedName.flatMap { $0.isEmpty ? nil : $0 } ?? bundleID
            apps.append(UnmanagedRunningApp(
                bundleIdentifier: bundleID,
                name: name,
                appPath: runningApp.bundleURL?.path ?? ""
            ))
        }
        apps.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        guard apps != unmanagedRunningApps else { return }
        unmanagedRunningApps = apps

        // 清掉已不在列表里的应用的采样结果与 AX 细节（被接管、被忽略或已退出）
        let identifiers = Set(apps.map(\.bundleIdentifier))
        let prunedMetrics = unmanagedMetricsByBundleID.filter { identifiers.contains($0.key) }
        if prunedMetrics.count != unmanagedMetricsByBundleID.count {
            unmanagedMetricsByBundleID = prunedMetrics
        }
        unmanagedSpaceDetails = unmanagedSpaceDetails.filter { identifiers.contains($0.key) }
        refreshUnmanagedSpaceStatuses()
    }

    /// 未接管应用的 Space 状态。基础分类只看窗口列表（不发 AX 调用，便宜且不会被卡死的应用拖住），
    /// 再用后台探测到的 AX 细节细化为 `.inNativeFullScreen` / `.hiddenOrNoWindow`。
    private func refreshUnmanagedSpaceStatuses() {
        let apps = unmanagedRunningApps
        guard !apps.isEmpty else {
            if !unmanagedSpaceStatusByBundleID.isEmpty {
                unmanagedSpaceStatusByBundleID = [:]
            }
            return
        }

        let base = WindowController.detectSpaceStatuses(for: apps.map(\.asManaged), axDetail: false)

        var merged: [String: AppSpaceStatus] = [:]
        for app in apps {
            var status = base[app.bundleIdentifier] ?? .notRunning
            // 应用重启（PID 变化）后旧的探测结果作废
            if let detail = unmanagedSpaceDetails[app.bundleIdentifier],
               WindowController.primaryRunningApp(for: app.bundleIdentifier)?.processIdentifier == detail.pid {
                if detail.isFullScreen {
                    status = .inNativeFullScreen
                } else if status == .onOtherSpace, detail.allStandardMinimized {
                    status = .hiddenOrNoWindow
                }
            }
            merged[app.bundleIdentifier] = status
        }

        if merged != unmanagedSpaceStatusByBundleID {
            unmanagedSpaceStatusByBundleID = merged
        }
    }

    /// 抽屉展开期间，在后台队列探测未接管应用的 AX 细节（原生全屏 / 标准窗口是否全部最小化）。
    /// AX 调用会被卡死的应用拖到超时，所以不能放进主线程；同一时刻只允许一轮探测在途，避免堆积。
    private func probeUnmanagedSpaceDetails() {
        guard isRunningDrawerOpen, !isUnmanagedSpaceProbeInFlight, !unmanagedRunningApps.isEmpty else { return }

        var targets: [(bundleID: String, pid: pid_t)] = []
        for app in unmanagedRunningApps {
            guard let primary = WindowController.primaryRunningApp(for: app.bundleIdentifier) else { continue }
            targets.append((app.bundleIdentifier, primary.processIdentifier))
        }
        guard !targets.isEmpty else { return }

        isUnmanagedSpaceProbeInFlight = true
        spaceProbeQueue.async { [weak self] in
            let details = WindowController.axSpaceDetails(for: targets)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isUnmanagedSpaceProbeInFlight = false
                // 探测期间抽屉可能已收起，或应用已退出：只保留仍在列表里的结果
                guard self.isRunningDrawerOpen else { return }
                let identifiers = Set(self.unmanagedRunningApps.map(\.bundleIdentifier))
                self.unmanagedSpaceDetails = details.filter { identifiers.contains($0.key) }
                self.refreshUnmanagedSpaceStatuses()
            }
        }
    }

    func dismissSpaceSwitchWarning() {
        warningClearWorkItem?.cancel()
        recentSpaceSwitchWarning = nil
    }

    private func notifyMenuBar() {
        onMenuBarTitleUpdated?(compactMenuBarText)
    }

    // MARK: - Agent Signals（GUI Agent 工作状态信号中心）

    // MARK: - 指挥端（Owner）MCP 一键接入与协作提示音

    enum CollaborationSoundKind {
        case ownerInbox
        case acpApproval
    }

    func playCollaborationSound(_ kind: CollaborationSoundKind) {
        guard startsBackgroundServices, collaborationSoundEnabled else { return }
        let now = Date()
        guard now.timeIntervalSince(lastCollaborationSoundAt) >= 1.2 else { return }
        lastCollaborationSoundAt = now

        let soundName: NSSound.Name = (kind == .acpApproval) ? "Ping" : "Glass"
        if let sound = NSSound(named: soundName) ?? NSSound(named: "Tink") {
            sound.play()
        } else {
            NSSound.beep()
        }
    }

    /// 本机检测到的指挥端应用位置；没检测到的不在字典里。
    @Published private(set) var agentAppURLs: [SupportedAgentKind: URL] = [:]
    /// 一键配置 / 移除 MCP 之后的一句话反馈。
    @Published private(set) var agentSignalNotices: [SupportedAgentKind: String] = [:]
    @Published private(set) var isAgentHookBusy = false
    @Published private(set) var agentSignalError: String?
    @Published var selectedSettingsTab: SettingsTab = .general
    var onOpenAgentSignalSettings: (() -> Void)?

    func shutdownAgentSignals() {}

    func refreshAgentApps() {
        let fallbackDirectories = ["/Applications", NSHomeDirectory() + "/Applications"]
        var found: [SupportedAgentKind: URL] = [:]
        for kind in SupportedAgentKind.allCases {
            if let url = kind.bundleIDs.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
                found[kind] = url
                continue
            }
            let candidates = fallbackDirectories.map {
                URL(fileURLWithPath: $0).appendingPathComponent("\(kind.displayName).app")
            }
            found[kind] = candidates.first { FileManager.default.fileExists(atPath: $0.path) }
        }
        agentAppURLs = found
    }

    func preferredAgentBundleID(for kind: SupportedAgentKind) -> String {
        kind.bundleIDs.first { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
            ?? kind.primaryBundleID
    }

    func isAgentAppRunning(_ kind: SupportedAgentKind) -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            guard let bundleID = app.bundleIdentifier else { return false }
            return kind.bundleIDs.contains(bundleID)
        }
    }

    func clearAgentSignalError() {
        agentSignalError = nil
    }

    private static func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    // MARK: - Monitoring & Observers

    private func setupWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter

        let activateObs = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let bid = app.bundleIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.frontmostBundleID = bid
                if let bid, bid != Bundle.main.bundleIdentifier {
                    self.lastActiveNonSelfBundleID = bid
                }
                self.refreshAccessibilityPermission()
                self.refreshScreenCapturePermission()
                // 有应用被激活说明图形会话里有活动：万一解锁通知丢失，借此兜底恢复轮询
                if self.isScreenLocked {
                    self.isScreenLocked = false
                    self.reconcileMonitorCadence()
                }
                self.refreshSpaceStatuses()
                if let bid,
                   self.sameSpaceMode,
                   self.dockPosition.isEdgeDocked {
                    if let pair = self.activeSplitPair, pair.contains(bid) {
                        let rects = WindowController.splitRects(
                            in: self.currentWorkspaceRect(),
                            leftFraction: pair.ratio.leftFraction
                        )
                        WindowController.fitRunningApp(
                            bundleID: bid,
                            to: bid == pair.leftBundleID ? rects.left : rects.right
                        )
                    } else if self.managedApps.contains(where: { $0.bundleIdentifier == bid }) {
                        WindowController.fitRunningApp(bundleID: bid, to: self.currentWorkspaceRect())
                    }
                }
            }
        }

        let spaceObs = center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 换了桌面，「是否原生全屏」的旧探测结果不再可信，重新探测
                self.managedSpaceDetails.removeAll()
                self.unmanagedSpaceDetails.removeAll()
                self.knownOnCurrentSpaceBundleIDs.removeAll()
                if let recent = self.lastStageBarSwitch,
                   Date().timeIntervalSince(recent.timestamp) <= 1.4 {
                    self.recentSpaceSwitchWarning = "刚才发生了切桌面：「\(recent.appName)」在别的桌面，点「一键收拢」可归到同一桌面"
                    self.warningClearWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.recentSpaceSwitchWarning = nil
                        }
                    }
                    self.warningClearWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 7.0, execute: work)
                }
                self.refreshSpaceStatuses()
            }
        }

        let launchObs = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshSpaceStatuses()
                self.triggerImmediateSample()
            }
        }

        let termObs = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshSpaceStatuses()
                self.triggerImmediateSample()
            }
        }

        workspaceObservers = [activateObs, spaceObs, launchObs, termObs]
    }

    // MARK: - Power-Aware Polling（锁屏 / 熄屏暂停，隐藏时降频）

    /// 轮询节拍：正常 2 秒；停靠栏隐藏且菜单栏为「仅图标」时降到 10 秒；熄屏 / 锁屏时暂停。
    enum MonitorCadence: Equatable {
        case active
        case reduced
        case paused

        var interval: TimeInterval? {
            switch self {
            case .active: return 2.0
            case .reduced: return 10.0
            case .paused: return nil
            }
        }

        /// `Timer.tolerance`：允许系统合并唤醒（Timer Coalescing）以省电。
        var tolerance: TimeInterval {
            self == .reduced ? 2.0 : 0.4
        }
    }

    /// 当前生效的轮询节拍（只读，便于测试与调试观察）。
    private(set) var monitorCadence: MonitorCadence = .active

    private func setupPowerObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        powerObserverRemovals = [
            observePowerEvent(workspace, NSWorkspace.screensDidSleepNotification) { $0.noteDisplayAsleep(true) },
            observePowerEvent(workspace, NSWorkspace.screensDidWakeNotification) { $0.noteDisplayAsleep(false) },
            // 锁屏 / 解锁由 loginwindow 通过分布式通知广播
            observePowerEvent(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.noteScreenLocked(true) },
            observePowerEvent(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.noteScreenLocked(false) }
        ]
    }

    private func observePowerEvent(
        _ center: NotificationCenter,
        _ name: Notification.Name,
        handler: @escaping @MainActor (StageStore) -> Void
    ) -> () -> Void {
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                handler(self)
            }
        }
        return { center.removeObserver(observer) }
    }

    func noteDisplayAsleep(_ asleep: Bool) {
        isDisplayAsleep = asleep
        reconcileMonitorCadence()
    }

    func noteScreenLocked(_ locked: Bool) {
        isScreenLocked = locked
        reconcileMonitorCadence()
    }

    /// 停靠栏显示 / 隐藏后调用：立即重新评估轮询节拍（面板打开时马上回到全速）。
    func monitoringContextDidChange() {
        reconcileMonitorCadence()
    }

    private var desiredCadence: MonitorCadence {
        if isDisplayAsleep || isScreenLocked {
            return .paused
        }
        // 停靠栏隐藏且菜单栏只剩图标时，没有任何界面在展示实时数据，可以大幅降频
        let isPanelVisible = isPanelVisibleProvider?() ?? true
        if !isPanelVisible && menuBarDisplayMode == .iconOnly {
            return .reduced
        }
        return .active
    }

    private func reconcileMonitorCadence() {
        let desired = desiredCadence
        guard desired != monitorCadence else { return }
        let previous = monitorCadence

        monitorCadence = desired
        monitorTimer?.invalidate()
        monitorTimer = nil

        if desired == .paused {
            persistUsageNow()
            return
        }

        if previous == .paused {
            lastSampleDate = Date()
            refreshSpaceStatuses()
        }
        // 回到全速时立即刷新一次：暂停恢复，或从降频态切回（此时上一次采样可能已是 10 秒前，例如在设置里改了菜单栏显示样式）
        if previous != .active {
            triggerImmediateSample()
        }
        if let interval = desired.interval {
            let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickMonitor()
                }
            }
            timer.tolerance = desired.tolerance
            monitorTimer = timer
        }
    }

    private func startMonitoring() {
        setupPowerObservers()
        // 以「暂停」为起点，由 reconcile 统一完成首次采样、排程与计时起点初始化
        monitorCadence = .paused
        reconcileMonitorCadence()
    }

    private func tickMonitor() {
        let now = Date()
        let interval = monitorCadence.interval ?? 2.0
        // 封顶避免把休眠 / 暂停期间的时间记入；降频节拍下随间隔同步放宽
        let delta = min(10.0 + interval - 2.0, max(0.0, now.timeIntervalSince(lastSampleDate)))
        lastSampleDate = now

        let today = AppStorage.todayKey()
        if today != usageDateKey {
            usageDateKey = today
            usageToday = [:]
            AppStorage.saveTodayUsage(usageToday)
        }

        if let front = frontmostBundleID,
           managedApps.contains(where: { $0.bundleIdentifier == front }) {
            usageToday[front, default: 0] += delta
        }

        ticksSinceSave += 1
        if ticksSinceSave >= 15 {
            ticksSinceSave = 0
            AppStorage.saveTodayUsage(usageToday)
        }

        let trusted = WindowController.isAccessibilityTrusted()
        if trusted != hasAccessibilityPermission {
            hasAccessibilityPermission = trusted
            if trusted && sameSpaceMode {
                realignAllVisibleApps()
            }
            // 权限变了，Gemini「在运行但没有信号」算空闲还是在线也跟着变，Agent 池同步一下
            syncAgentPool()
        }

        refreshSpaceStatuses()
        triggerImmediateSample()
        // 期间停靠栏显示状态或菜单栏档位可能已变化，顺带重新评估节拍
        reconcileMonitorCadence()
    }

    func triggerImmediateSample() {
        let running = NSWorkspace.shared.runningApplications
        let runningSnapshot: [(bundleID: String, pid: pid_t, bundlePath: String, isFrontmost: Bool)] =
            running.compactMap { app in
                guard let bid = app.bundleIdentifier else { return nil }
                return (bid, app.processIdentifier, app.bundleURL?.path ?? "", app.isActive)
            }

        // 未接管列表每次都刷新：即使这一轮采样因上一轮尚未完成而被跳过，新启动 / 退出的应用也要立刻反映到角标
        refreshUnmanagedRunningApps(running)

        guard !isSampling else { return }
        isSampling = true

        let appsSnapshot = managedApps
        let managedIDs = Set(appsSnapshot.map(\.bundleIdentifier))
        // 未接管应用并入同一次采样、再按 bundleID 拆分：ProcessMonitor 以「上一次调用」为 CPU 基线，
        // 同一个节拍里调用两次会让第二次的 CPU 全部归零
        let unmanagedSnapshot = unmanagedRunningApps.map(\.asManaged)

        let headlessPIDs = headlessACPRunner?.activeChildPIDs() ?? []
        let acpRootPIDs: [pid_t] = Array(Set(acpSessions.compactMap(\.childPID) + headlessPIDs))
        let monitor = self.processMonitor
        monitorQueue.async { [weak self] in
            let sampled = monitor.sample(
                managedApps: appsSnapshot + unmanagedSnapshot,
                runningAppsSnapshot: runningSnapshot
            )
            let acpSampled = monitor.sampleSubprocessTrees(rootPIDs: acpRootPIDs)
            DispatchQueue.main.async {
                guard let self else { return }
                self.metricsByBundleID = sampled.filter { managedIDs.contains($0.key) }
                self.unmanagedMetricsByBundleID = sampled.filter { !managedIDs.contains($0.key) }
                self.evaluateMemoryAlerts(
                    sampled: sampled,
                    managedApps: self.managedApps,
                    unmanagedApps: self.unmanagedRunningApps
                )
                for session in self.acpSessions {
                    if let pid = session.childPID, let stats = acpSampled[pid] {
                        session.memoryBytes = stats.memoryBytes
                        session.cpuPercent = stats.cpuPercent
                    }
                }
                self.headlessACPRunner?.updateResourceUsage(acpSampled)
                self.isSampling = false
                self.notifyMenuBar()
            }
        }
    }

    // MARK: - Agent Mail, Local MCP Server & Unified Integration

    var agentMailDatabasePath: String {
        agentMailStore?.databaseURL.path ?? AgentMailStore.defaultDatabaseURL.path
    }

    private(set) var headlessACPRunner: HeadlessACPRunner?
    private(set) var agentRegistry: AgentRegistry?
    private(set) var taskDispatchRouter: TaskDispatchRouter?

    private func setupAgentMail() {
        refreshAgentMCPConfigStates()
        do {
            let mailStore = try AgentMailStore()
            _ = try? mailStore.recoverStaleRunningDispatches()

            final class PortBox: @unchecked Sendable {
                weak var server: AgentMCPServer?
                var fallbackPort: Int
                init(fallbackPort: Int) { self.fallbackPort = fallbackPort }
            }
            let portBox = PortBox(fallbackPort: agentMCPPort)
            let runner = HeadlessACPRunner(
                mailStore: mailStore,
                mcpServersProvider: { _, supportsHTTP in
                    let activePort = portBox.server?.boundPort ?? portBox.fallbackPort
                    return [AgentMCPServer.acpSessionMCPServerConfig(port: activePort, supportsHTTP: supportsHTTP)]
                }
            )
            acpWorkspaceVisibleBox.set(isACPWorkspaceVisible)
            runner.canPresentInteractivePermission = { [visibleBox = acpWorkspaceVisibleBox] in
                visibleBox.get()
            }
            runner.onStreamEvent = { [weak self] event in
                DispatchQueue.main.async {
                    self?.handleHeadlessACPStreamEvent(event)
                }
            }
            let registry = AgentRegistry(
                mailStore: mailStore,
                sharedACPRunner: runner
            )
            let router = TaskDispatchRouter(registry: registry)
            let server = AgentMCPServer(
                mailStore: mailStore,
                desktopMCP: DesktopMCPService(
                    backend: MacOSDesktopSurface(environment: .live),
                    isEnabled: { AppStorage.loadDesktopMCPEnabled() }
                ),
                dispatchRouter: router,
                agentRegistry: registry,
                projectRoleStarter: { [weak self] request, completion in
                    Task { @MainActor [weak self] in
                        guard let self else {
                            completion(.failure(AgentCollaborationError(code: "store_unavailable", message: "StageBar 未就绪")))
                            return
                        }
                        do {
                            let res = try self.startProjectRoles(request)
                            completion(.success(res))
                        } catch {
                            completion(.failure(error))
                        }
                    }
                }
            )
            portBox.server = server
            self.headlessACPRunner = runner
            self.agentRegistry = registry
            self.taskDispatchRouter = router
            self.agentMailStore = mailStore
            self.agentMCPServer = server

            mailStore.onChange = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.mailStoreDidChange()
                }
            }
            server.onStatusChanged = { [weak self] status in
                Task { @MainActor [weak self] in
                    self?.agentMCPStatus = status
                }
            }

            refreshAgentMailSnapshot { [weak self] in
                self?.syncAgentPool()
            }
            if agentMCPEnabled {
                server.start(port: agentMCPPort)
            } else {
                agentMCPStatus = .stopped
            }
        } catch {
            agentMCPStatus = .failed("初始化协作台数据库失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 物理 ACP Agent 池

    private static let agentPoolSyncInterval: TimeInterval = 1
    private var agentPoolSyncLastRun: Date?
    private var agentPoolSyncPending: DispatchWorkItem?
    private let agentPoolSyncQueue = DispatchQueue(label: "com.stagebar.agentmail.pool", qos: .utility)

    func syncAgentPool() {
        guard startsBackgroundServices, hasLoadedInitialMailSnapshot, agentMailStore != nil else { return }
        let now = Date()
        if let last = agentPoolSyncLastRun, now.timeIntervalSince(last) < Self.agentPoolSyncInterval {
            guard agentPoolSyncPending == nil else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.agentPoolSyncPending = nil
                self.syncAgentPool()
            }
            agentPoolSyncPending = item
            let remaining = Self.agentPoolSyncInterval - now.timeIntervalSince(last)
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: item)
            return
        }
        agentPoolSyncLastRun = now
        let updates = currentAgentPoolUpdates()
        guard let mailStore = agentMailStore else { return }
        agentPoolSyncQueue.async {
            do {
                try mailStore.syncDiscoveredAgents(updates, insertMissing: false)
            } catch {
                agentPoolLogger.error("agent pool sync failed: \(error.localizedDescription)")
            }
        }
    }

    func currentAgentPoolUpdates() -> [DiscoveredAgentUpdate] {
        var updates: [DiscoveredAgentUpdate] = []
        for record in availableACPPoolTemplates where record.source == .discovered && record.agentID.hasPrefix(AgentID.acpPrefix) {
            let strippedID = String(record.agentID.dropFirst(AgentID.acpPrefix.count))
            let hasLiveSession = acpSessions.contains {
                $0.poolAgentID == record.agentID && ($0.agent.isVerified || $0.childPID != nil)
            }
            let resolvedSpec = HeadlessCommandResolver.resolve(agent: record)
            let executableReady = (resolvedSpec != nil)
            let isOnline = executableReady && (record.isConnectivityVerified || hasLiveSession || record.status == .online)
            updates.append(AgentPoolMapping.acpUpdate(
                agentID: strippedID,
                displayName: record.displayName,
                commandPath: resolvedSpec?.executablePath ?? record.commandPath,
                commandArgs: resolvedSpec?.arguments ?? record.commandArgs,
                isVerified: isOnline
            ))
        }
        return updates
    }

    func setAgentMCPEnabled(_ enabled: Bool) {
        guard agentMCPEnabled != enabled else { return }
        agentMCPEnabled = enabled
        AppStorage.saveAgentMCPEnabled(enabled)
        if enabled {
            if agentMCPServer == nil {
                setupAgentMail()
            } else {
                agentMCPServer?.start(port: agentMCPPort)
            }
        } else {
            agentMCPServer?.stop()
        }
    }

    func setAgentMCPPort(_ port: Int) {
        guard port >= 1024 && port <= 65535 else { return }
        let changed = (agentMCPPort != port)
        agentMCPPort = port
        AppStorage.saveAgentMCPPort(port)
        if agentMCPEnabled && (changed || !agentMCPStatus.isRunning) {
            agentMCPServer?.start(port: port)
        }
        if changed {
            Task { [weak self] in
                let home = FileManager.default.homeDirectoryForCurrentUser
                let stageBar = AgentMCPConfigInstaller.defaultStageBarDirectory()
                let report = await Task.detached(priority: .utility) {
                    AgentMCPConfigInstaller.syncPortIfInstalledWithReport(port: port, homeDirectory: home, stageBarDirectory: stageBar)
                }.value
                await MainActor.run {
                    guard let self else { return }
                    self.refreshAgentMCPConfigStates()
                    for kind in report.updated {
                        self.agentSignalNotices[kind] = "已同步更新 \(kind.displayName) 的 MCP 端口至 \(port)"
                    }
                    if !report.failed.isEmpty {
                        let details = report.failed
                            .sorted { $0.key.displayName < $1.key.displayName }
                            .map { "\($0.key.displayName)：\($0.value)" }
                            .joined(separator: "\n")
                        for (kind, reason) in report.failed {
                            self.agentSignalNotices[kind] = "端口同步失败：\(reason)"
                        }
                        self.agentSignalError = "部分客户端的 MCP 端口未能自动同步至 \(port)，请检查配置文件：\n\(details)"
                    }
                }
            }
        }
    }

    func restartAgentMCPServer() {
        guard agentMCPEnabled else { return }
        if agentMCPServer == nil {
            setupAgentMail()
        } else {
            agentMCPServer?.start(port: agentMCPPort)
        }
    }

    func shutdownAgentMCPServer() {
        agentMCPServer?.stop()
    }

    /// 打开邮局窗口。`focus` 非空时选中它的项目并落到那个角色上（收件箱或发信）。
    /// 定位请求由 AppDelegate 在窗口已经到前台之后再发布（`requestMailFocus`）：窗口已存在时视图不会再次
    /// `onAppear`，只靠 `pendingMailFocus` 的变化来响应。
    /// 在统一「AI 协作台」窗口中直接切到「ACP 会话」页签，并按需定位到指定实例（未指定时优先落到待审批实例）。
    func openCollabACPView(sessionID: String? = nil) {
        if let sessionID {
            activeACPSessionID = sessionID
        } else if let pendingApproval = acpSessions.first(where: { $0.runState == .needsApproval }) {
            activeACPSessionID = pendingApproval.id
        }
        pendingMailWindowMode = .acp
        openAgentMailWindow()
    }

    /// 同步统一「AI 协作台」窗口在屏幕上的打开/最小化/关闭状态，以精确更新 `isACPWorkspaceVisible`。
    func setCollabWindowOpen(_ open: Bool) {
        guard isCollabWindowOpen != open else { return }
        isCollabWindowOpen = open
        syncACPWorkspaceVisibility()
    }

    /// 同步统一「AI 协作台」当前激活的页签模式（仅窗口打开且处于 `.acp` 页签时 `isACPWorkspaceVisible` 为 `true`）。
    func setActiveCollabWindowMode(_ mode: MailWindowMode) {
        if mode == .acp {
            let currentHasApproval = activeACPSession.map {
                $0.runState == .needsApproval || $0.pendingPermission != nil
            } ?? false
            if !currentHasApproval,
               let pending = acpSessions.first(where: { $0.runState == .needsApproval || $0.pendingPermission != nil }) {
                activeACPSessionID = pending.id
            }
        }
        guard activeCollabWindowMode != mode else { return }
        activeCollabWindowMode = mode
        syncACPWorkspaceVisibility()
    }

    private func syncACPWorkspaceVisibility() {
        let next = isCollabWindowOpen && (activeCollabWindowMode == .acp)
        if isACPWorkspaceVisible != next {
            isACPWorkspaceVisible = next
        }
    }

    func openAgentMailWindow(focus: MailFocusRequest? = nil) {
        if let focus, !mailProjects.contains(where: { $0.id == focus.projectID }) {
            refreshAgentMailSnapshot { [weak self] in
                self?.onOpenAgentMail?(focus)
            }
        } else {
            onOpenAgentMail?(focus)
            refreshAgentMailSnapshot()
        }
    }

    /// 给 Agent 的接入提示词（「复制接入提示词」用）：告诉它自己在哪个项目、是什么角色，以及邮局工具怎么用。
    /// 只含项目名、角色名、根目录与本机端点，不含任何本机之外的地址。
    func agentOnboardingPrompt(projectID: String, role: String? = nil) -> String {
        guard let project = mailProjects.first(where: { $0.id == projectID }) else { return "" }
        let name = project.project.displayName
        var lines: [String] = []
        lines.append("你在项目「\(name)」里通过本地 MCP 服务 stagebar-mail 与其它 AI 角色协作。")
        let roleName = role.map { "，role 填「\($0)」" } ?? "，role 填你的角色名"
        lines.append("- 开始工作前先调用 register_session：project 填「\(name)」\(roleName)，有会话 ID 时一并带上 session_id 与 cwd。")
        lines.append("- 之后用 check_inbox 查收件箱（project、role 与注册时一致）；读完用 ack_mail 标记 read，处理完标记 done。ack_mail 需要 message_id、status、project、role 四个参数，只有收件角色能确认。")
        lines.append("- 给别的角色发信用 send_mail（project、from_role、to_role、subject、body）；回复已有主题时带上 thread_id。")
        if let root = project.project.rootPath, !root.isEmpty {
            lines.append("- 项目根目录：\(root)")
        }
        lines.append("- MCP 端点：\(AgentMCPServer.endpointURL(port: agentMCPPort))（只在本机回环可达）。")
        return lines.joined(separator: "\n")
    }

    /// 邮局里有人写过一次（本进程的界面、别的进程的 MCP 请求都算）。等概览快照刷新完再给变更计数加一：
    /// 项目列表和变更计数落在同一拍里，任务看板只重读一次（以前各触发一次，一笔写入要读两遍）。
    func mailStoreDidChange() {
        refreshAgentMailSnapshot { [weak self] in
            self?.agentCollaborationTick &+= 1
        }
    }

    /// 发布（或用 nil 清掉）等待邮局窗口处理的定位请求。
    func requestMailFocus(_ focus: MailFocusRequest?) {
        pendingMailFocus = focus
    }

    /// 应用图标右上角的未读角标 / 右键入口用：这个应用在邮局里绑定的角色里，挑最近有未读的那个，
    /// 都没有未读时挑最近活跃的。应用没有绑定任何角色时为 nil（照常打开邮局，不定位）。
    func mailFocus(forUnreadMailOf bundleID: String) -> MailFocusRequest? {
        let bound = mailProjects.flatMap { project in
            project.roles.filter { $0.bundleID == bundleID }.map { (project: project, role: $0) }
        }
        let target = bound.filter { $0.role.unreadCount > 0 }.max(by: Self.moreRecentlyActive)
            ?? bound.max(by: Self.moreRecentlyActive)
        guard let target else { return nil }
        return MailFocusRequest(projectID: target.project.id, role: target.role.role, intent: .inbox)
    }

    /// 应用图标右键「查看该应用的未读 Agent 邮件」：打开邮局并定位到这个应用绑定的角色。
    func openAgentMailWindow(forUnreadMailOf bundleID: String) {
        openAgentMailWindow(focus: mailFocus(forUnreadMailOf: bundleID))
    }

    /// 速览浮层默认显示的项目：上次看过的，其次第一个有未读的，其次第一个。
    var agentOverviewProject: MailProjectSummary? {
        if let id = agentOverviewProjectID, let match = mailProjects.first(where: { $0.id == id }) {
            return match
        }
        return mailProjects.first(where: { $0.unreadCount > 0 }) ?? mailProjects.first
    }

    /// 切到某个角色关联的应用：它是受管应用就走和点击图标一样的切换链路（过场、同桌面避让），否则直接拉起。
    func activateApp(forMailRole role: MailRoleSummary) {
        guard let bundleID = role.bundleID else { return }
        if let app = managedApps.first(where: { $0.bundleIdentifier == bundleID }) {
            selectApp(app)
            return
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    private static func moreRecentlyActive(
        _ lhs: (project: MailProjectSummary, role: MailRoleSummary),
        _ rhs: (project: MailProjectSummary, role: MailRoleSummary)
    ) -> Bool {
        lhs.role.lastSeenAt < rhs.role.lastSeenAt
    }

    func refreshAgentMailSnapshot(completion: (@MainActor () -> Void)? = nil) {
        CollabPerf.note(.mailSnapshotRefresh)
        guard let mailStore = agentMailStore else {
            completion?()
            return
        }
        mailSnapshotGeneration &+= 1
        let generation = mailSnapshotGeneration
        mailRefreshQueue.async { [weak self] in
            let fetched = try? mailStore.fetchOverviewSnapshot()
            let fetchedAllAgents = ((try? mailStore.listAgents(includeArchived: true)) ?? []).filter { $0.channelType == .acp }
            let fetchedActiveAgents = fetchedAllAgents.filter { !$0.archived }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.mailSnapshotGeneration == generation else {
                    completion?()
                    return
                }
                let poolChanged = (self.agentPoolRecords != fetchedActiveAgents)
                if self.allAgentPoolRecords != fetchedAllAgents {
                    self.allAgentPoolRecords = fetchedAllAgents
                }
                if poolChanged {
                    self.agentPoolRecords = fetchedActiveAgents
                    self.rebuildACPSessionsFromPool()
                }
                if let snapshot = fetched {
                    let oldUnread = self.totalUnreadMailCount
                    let wasInitialized = self.hasLoadedInitialMailSnapshot
                    self.hasLoadedInitialMailSnapshot = true
                    if self.mailProjects != snapshot.projects {
                        self.mailProjects = snapshot.projects
                    }
                    if self.totalUnreadMailCount != snapshot.totalUnreadCount {
                        self.totalUnreadMailCount = snapshot.totalUnreadCount
                    }
                    if self.unreadMailCountByBundleID != snapshot.unreadByBundleID {
                        self.unreadMailCountByBundleID = snapshot.unreadByBundleID
                    }
                    if oldUnread != self.totalUnreadMailCount {
                        self.onMailUnreadCountChanged?()
                        if wasInitialized && snapshot.totalUnreadCount > oldUnread {
                            self.playCollaborationSound(.ownerInbox)
                        }
                    }
                }
                completion?()
            }
        }
    }

    func fetchOlderMailThreads(
        projectID: String,
        before thread: MailThread,
        limit: Int = 30,
        role: String? = nil,
        direction: MailRoleFilterDirection = .received,
        completion: @escaping @MainActor ([MailThreadSummary], Bool) -> Void
    ) {
        guard let mailStore = agentMailStore else {
            completion([], false)
            return
        }
        let updatedAt = thread.updatedAt
        let createdAt = thread.createdAt
        let threadID = thread.threadID
        mailRefreshQueue.async {
            let result: (threads: [MailThreadSummary], hasMore: Bool) = (try? mailStore.fetchOlderThreads(
                projectID: projectID,
                beforeUpdatedAt: updatedAt,
                beforeCreatedAt: createdAt,
                beforeThreadID: threadID,
                limit: limit,
                role: role,
                direction: direction
            )) ?? (threads: [], hasMore: false)
            Task { @MainActor in
                completion(result.threads, result.hasMore)
            }
        }
    }

    /// 一个协作单里的邮件（同步读，只给离线测试用）：界面里走 `loadMailMessages`。
    func fetchMailMessages(threadID: String) -> [MailMessage] {
        guard let mailStore = agentMailStore else { return [] }
        return (try? CollabPerf.time(.dbMailMessages) { try mailStore.fetchMessages(threadID: threadID) }) ?? []
    }

    // MARK: - 任务看板（Phase 1.5）

    /// 看板一屏的数据放到后台去读，读完回主线程。调用方带世代号丢弃过期的结果（见 `TaskBoardView`）。
    /// 界面里一律走这里：库被别的读写占着的时候主线程不用等（探针 `dbBoard*` 的主线程样本因此是 0）。
    func loadTaskBoard(projectID: String, taskID: String?, completion: @escaping @MainActor (TaskBoardSnapshot) -> Void) {
        guard let mailStore = agentMailStore else {
            completion(TaskBoardSnapshot())
            return
        }
        let runner = headlessACPRunner
        mailRefreshQueue.async {
            let snapshot = TaskBoardSnapshot.load(
                mailStore,
                projectID: projectID,
                taskID: taskID,
                resourceLookup: { pid in runner?.resourceUsage(forPID: pid) }
            )
            Task { @MainActor in completion(snapshot) }
        }
    }

    /// 看板右栏「停止」按钮：取消当前任务运行中的无头 ACP 派发。
    func cancelHeadlessDispatchFromBoard(
        projectID: String,
        taskID: String,
        completion: @escaping @MainActor (Result<TaskCancelDispatchResult, Error>) -> Void
    ) {
        guard let router = taskDispatchRouter else {
            completion(.failure(AgentCollaborationError(code: "agent_unavailable", message: "无头调度器未就绪")))
            return
        }
        let req = TaskCancelDispatchRequest(project: projectID, taskID: taskID, dispatchID: nil, reason: "用户在任务看板中手动停止")
        router.cancelDispatch(req) { result in
            Task { @MainActor in completion(result) }
        }
    }

    /// 重置协作台数据：在后台队列先停掉所有活跃的无头 ACP 派发（不阻塞主线程 UI），再清空项目/角色/任务/邮件（保留物理 Agent 池），
    /// 绝不删除磁盘上的项目代码目录；完成后同步刷新快照与物理 Agent 池。
    func resetCollaborationData(completion: @escaping @MainActor (Result<CollaborationResetResult, Error>) -> Void) {
        guard let mailStore = agentMailStore else {
            completion(.failure(AgentCollaborationError(code: "mail_store_unavailable", message: "协作台数据库还没有准备好")))
            return
        }
        let acpRunner = headlessACPRunner
        mailRefreshQueue.async { [weak self] in
            acpRunner?.shutdownAll()
            let result = Result { try mailStore.resetCollaborationData() }
            Task { @MainActor [weak self] in
                if case .success = result, let self {
                    let oldUnread = self.totalUnreadMailCount
                    self.mailProjects = []
                    self.totalUnreadMailCount = 0
                    self.unreadMailCountByBundleID = [:]
                    self.pendingMailFocus = nil
                    self.agentOverviewProjectID = nil
                    self.agentCollaborationTick &+= 1
                    if oldUnread != 0 {
                        self.onMailUnreadCountChanged?()
                    }
                    self.refreshAgentMailSnapshot()
                    self.syncAgentPool()
                }
                completion(result)
            }
        }
    }

    // 下面三个同步读只给离线测试和工具用（都是小查询，读不到就当空的，不弹错）；界面的刷新不要调它们。

    /// 项目里的全部任务（不带正文），按创建先后。
    func fetchTaskBoardTasks(projectID: String) -> [TaskRecord] {
        guard let mailStore = agentMailStore else { return [] }
        return (try? CollabPerf.time(.dbBoardTasks) { try mailStore.listTasks(project: projectID) }) ?? []
    }

    /// Agent 池（没归档的）。
    func fetchTaskBoardAgents() -> [AgentRecord] {
        guard let mailStore = agentMailStore else { return [] }
        return (try? CollabPerf.time(.dbBoardAgents) { try mailStore.listAgents() }) ?? []
    }

    /// 右栏一次要的数据：任务、执行图、图里各任务的事件、所在协作单里的邮件。任务已经不在了返回 nil。
    func fetchTaskBoardDetail(projectID: String, taskID: String) -> TaskBoardDetail? {
        guard let mailStore = agentMailStore else { return nil }
        return CollabPerf.time(.dbBoardDetail) {
            guard let detail = try? mailStore.taskDetail(project: projectID, taskID: taskID) else { return nil }
            let taskIDs = Set(detail.graph.nodes.map(\.taskID))
            let events = (try? mailStore.eventsForTasks(taskIDs: Array(taskIDs))) ?? [:]
            let messages = detail.task.threadID.map { fetchMailMessages(threadID: $0) } ?? []
            return TaskBoardDetail(task: detail.task, graph: detail.graph, eventsByTask: events, messages: messages)
        }
    }

    // MARK: - 协作台界面用的异步读（和上面几个同步读读的是同样的东西，只是放到后台去做）

    /// 一个协作单里的邮件，读完回主线程。
    func loadMailMessages(threadID: String, completion: @escaping @MainActor ([MailMessage]) -> Void) {
        guard let mailStore = agentMailStore else {
            completion([])
            return
        }
        mailRefreshQueue.async {
            let messages = CollabPerf.time(.dbMailMessages) { (try? mailStore.fetchMessages(threadID: threadID)) ?? [] }
            Task { @MainActor in completion(messages) }
        }
    }

    /// 几条协作单的概要（一次排队读完）：`threadID` → 概要，没有的那条不在字典里。
    func loadMailThreadSummaries(
        projectID: String, threadIDs: [String], completion: @escaping @MainActor ([String: MailThreadSummary]) -> Void
    ) {
        guard let mailStore = agentMailStore, !threadIDs.isEmpty else {
            completion([:])
            return
        }
        mailRefreshQueue.async {
            var summaries: [String: MailThreadSummary] = [:]
            for threadID in threadIDs {
                if let summary = CollabPerf.time(.dbThreadSummary, { try? mailStore.fetchThreadSummary(projectID: projectID, threadID: threadID) }) ?? nil {
                    summaries[threadID] = summary
                }
            }
            Task { @MainActor in completion(summaries) }
        }
    }

    /// 人工干预：把交给人的任务恢复到熔断前的阶段，可以顺带把上限调高。失败的原因原样抛给界面提示。
    func resumeTaskFromBoard(projectID: String, taskID: String, toStage: String?, maxRejections: Int?, maxTransitions: Int?) throws {
        guard let mailStore = agentMailStore else {
            throw AgentCollaborationError(code: "mail_store_unavailable", message: "协作台数据库还没有准备好")
        }
        var input = TaskResumeInput(project: projectID, taskID: taskID)
        input.toStage = toStage
        input.maxRejections = maxRejections
        input.maxTransitions = maxTransitions
        _ = try mailStore.resumeTask(input)
    }

    // MARK: - 邮局中栏：单封列表、按角色筛选、角色与 App 的绑定

    /// 除受管应用之外，本机可能装着的 AI 桌面应用（供手动「去处理」找不到应用时兜底提示）。
    private static let extraAIDesktopBundleIDs = [
        "com.google.antigravity",
        "com.anthropic.claudefordesktop",
        "com.todesktop.230313mzl4w4u92",
    ]

    /// 可关联 App 候选的缓存。
    private var mailBindingCandidateCache: (key: String, at: Date, candidates: [MailBindingCandidate])?
    private static let mailBindingCandidateCacheTTL: TimeInterval = 5
    /// Bundle ID → 应用名。只在主线程上读写。
    private static var installedAppNames: [String: String?] = [:]

    /// 本机已安装与受管的桌面应用候选（仅供手动「去处理」降级菜单使用；角色选型统一走 `agentPoolRecords`）。
    var mailBindingCandidates: [MailBindingCandidate] {
        let key = managedApps.map(\.bundleIdentifier).joined(separator: "|")
        if let cache = mailBindingCandidateCache, cache.key == key,
           Date().timeIntervalSince(cache.at) < Self.mailBindingCandidateCacheTTL {
            return cache.candidates
        }
        var candidates: [MailBindingCandidate] = []
        var seen = Set<String>()
        for app in managedApps where !seen.contains(app.bundleIdentifier) {
            seen.insert(app.bundleIdentifier)
            candidates.append(MailBindingCandidate(bundleID: app.bundleIdentifier, name: app.name, appPath: app.appPath, isManaged: true))
        }
        for bundleID in Self.extraAIDesktopBundleIDs + SupportedAgentKind.allCases.flatMap(\.bundleIDs) where !seen.contains(bundleID) {
            guard let name = Self.installedAppName(bundleID: bundleID) else { continue }
            seen.insert(bundleID)
            candidates.append(MailBindingCandidate(bundleID: bundleID, name: name, appPath: nil, isManaged: false))
        }
        mailBindingCandidateCache = (key, Date(), candidates)
        return candidates
    }

    /// 应用显示名：受管应用用它自己的名字，其余按 Bundle ID 找本机装的应用（去掉 `.app`）。找不到为 nil。
    func mailAppName(forBundleID bundleID: String) -> String? {
        if let app = managedApps.first(where: { $0.bundleIdentifier == bundleID }) {
            return app.name
        }
        return Self.installedAppName(bundleID: bundleID)
    }

    private static func installedAppName(bundleID: String) -> String? {
        if let cached = installedAppNames[bundleID] { return cached }
        let name = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?
            .deletingPathExtension().lastPathComponent
        installedAppNames[bundleID] = name
        return name
    }

    // MARK: - 统一 Agent Pool 角色选型与连通性验证

    /// 将项目中的角色直接分配给 Agent Pool 里的物理 Agent（`agentID == nil` 表示取消分配），
    /// 内部走 `configureProject` 完整校验（含唯一写权限与防自审互斥校验）。
    func assignRoleAgent(projectID: String, role: String, agentID: String?) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        let input = ProjectRoleInput(role: role, agentID: agentID, agentIDProvided: true)
        _ = try mailStore.configureProject(project: projectID, roles: [input])
        refreshAgentMailSnapshot()
    }

    /// 在任务看板/项目角色编辑器中创建或更新项目角色配置（角色名、职责、权限、物理 Agent、互斥角色一步完成）。
    func saveProjectRole(projectID: String, input: ProjectRoleInput) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        _ = try mailStore.configureProject(project: projectID, roles: [input])
        refreshAgentMailSnapshot()
    }

    /// 在 Agent Pool 管理界面手动登记一个自定义 Agent（`manual:<slug>`）。
    @discardableResult
    func createManualAgent(
        slug rawSlug: String,
        displayName: String,
        channelType: AgentChannelType,
        modelID: String,
        customCapabilities: [String],
        concurrencyMode: AgentConcurrencyMode,
        bundleID: String,
        commandPath: String,
        commandArgs: [String] = [],
        autoVerify: Bool = true
    ) throws -> AgentRecord {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        let cleanedSlug = rawSlug.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullID = cleanedSlug.lowercased().hasPrefix(AgentID.manualPrefix)
            ? cleanedSlug
            : AgentID.manualPrefix + cleanedSlug
        var input = AgentMetadataInput(agentID: fullID)
        input.displayName = displayName
        input.channelType = channelType
        input.modelID = modelID
        input.capabilities = customCapabilities.filter { !AgentCapabilityTokens.isSystemCapability($0) }
        input.concurrencyMode = concurrencyMode
        if channelType == .gui {
            input.bundleID = bundleID
        } else {
            input.commandPath = commandPath
            input.commandArgs = commandArgs
        }
        let created = try mailStore.upsertAgent(input)
        refreshAgentMailSnapshot()
        if autoVerify {
            verifyAgent(id: created.agentID)
        }
        return created
    }

    /// 第 1 层（本机扫描）→ 第 2 层（我的 ACP Agent Pool）：显式加入一个 ACP 目录项（支持直连二进制或 `npx` 桥接）。
    @discardableResult
    func addCatalogACPAgentToPool(
        _ item: DiscoveredACPCatalogItem,
        autoVerify: Bool = true
    ) throws -> AgentRecord {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        guard let commandPath = item.scanState.launchCommandPath else {
            throw AgentCollaborationError.invalid("\(item.displayName) 尚未在本机定位到可执行文件或 ACP 桥接")
        }
        let record = try mailStore.addCatalogAgentToPool(
            agentID: item.poolAgentID,
            displayName: item.displayName,
            channelType: .acp,
            commandPath: commandPath,
            commandArgs: item.scanState.launchArguments,
            concurrencyMode: .multiSession,
            status: .offline
        )
        refreshAgentMailSnapshot()
        if autoVerify {
            verifyAgent(id: record.agentID)
        }
        return record
    }

    /// 在 Agent Pool 管理界面编辑任意已有 Agent 的元数据（自动保留系统 `verified:*` / `cap:*` 能力标签）。
    @discardableResult
    func updateAgentPoolProfile(
        agentID: String,
        displayName: String,
        modelID: String,
        customCapabilities: [String],
        concurrencyMode: AgentConcurrencyMode,
        bundleID: String? = nil,
        commandPath: String? = nil,
        commandArgs: [String]? = nil,
        updatePermissionPolicy: Bool = false,
        permissionPolicyOverride: HeadlessPermissionPolicy? = nil
    ) throws -> AgentRecord {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        let updated = try mailStore.updateAgentProfile(
            agentID: agentID,
            displayName: displayName,
            modelID: modelID,
            customCapabilities: customCapabilities,
            concurrencyMode: concurrencyMode,
            bundleID: bundleID,
            commandPath: commandPath,
            commandArgs: commandArgs,
            updatePermissionPolicy: updatePermissionPolicy,
            permissionPolicyOverride: permissionPolicyOverride
        )
        if updatePermissionPolicy {
            let effective = permissionPolicyOverride ?? defaultACPPermissionPolicy
            for session in acpSessions where session.poolAgentID == agentID {
                session.setPermissionPolicy(effective)
            }
            headlessACPRunner?.applyPermissionPolicy(effective, forAgentID: agentID)
        }
        refreshAgentMailSnapshot()
        return updated
    }

    /// 归档或恢复 Agent Pool 中的条目。
    func setAgentArchived(agentID: String, archived: Bool) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        _ = try mailStore.setAgentArchived(agentID: agentID, archived: archived)
        refreshAgentMailSnapshot()
    }

    /// 从「我的 Agent Pool」中彻底移出未被项目角色绑定的任意 Agent（移出后不会再被后台扫描自动加回）。
    func removeAgentFromPool(agentID: String) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        try mailStore.removeAgentFromPool(agentID: agentID)
        refreshAgentMailSnapshot()
    }

    /// 删除未被项目角色引用的手动登记（`manual:*`）Agent。
    func deleteManualAgent(agentID: String) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        try mailStore.deleteManualAgent(agentID: agentID)
        refreshAgentMailSnapshot()
    }

    func openAICollaborationSettings() {
        selectedSettingsTab = .aiCollaboration
        onOpenAgentSignalSettings?()
    }

    func acpSession(for record: AgentRecord) -> ACPSessionController? {
        guard record.channelType == .acp else { return nil }
        let sessionID = record.agentID.hasPrefix(AgentID.acpPrefix)
            ? String(record.agentID.dropFirst(AgentID.acpPrefix.count))
            : record.agentID
        return acpSessions.first { !$0.isDispatchedSession && $0.id == sessionID }
    }

    func isCatalogACPAgentInPool(_ item: DiscoveredACPCatalogItem) -> Bool {
        agentPoolRecords.contains { $0.agentID == item.poolAgentID }
    }

    func poolRecord(forACPSessionID id: String) -> AgentRecord? {
        let target = AgentID.acp(id)
        return allAgentPoolRecords.first(where: { $0.agentID == target })
    }

    func rescanAndSyncAgentPool() {
        rescanACPAgents()
        refreshAgentApps()
        refreshAgentMCPConfigStates()
        syncAgentPool()
        refreshAgentMailSnapshot()
    }

    /// 读取全部全局角色协作模板（默认模板排首位）。
    func fetchRoleTemplates() -> [RoleTemplateRecord] {
        guard let mailStore = agentMailStore else { return [] }
        return (try? mailStore.listRoleTemplates()) ?? []
    }

    /// 把指定模板（或 `"default"`）一键套用到项目角色配置中。
    @discardableResult
    func applyRoleTemplate(project: String, rootPath: String? = nil, templateID: String = "default") throws -> ProjectConfigurationResult {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        let resolved = try mailStore.resolveRoleInputs(fromTemplate: templateID)
        let result = try mailStore.configureProject(
            project: project,
            rootPath: rootPath,
            agents: [],
            roles: resolved.roles
        )
        refreshAgentMailSnapshot()
        return result
    }

    /// 把某个项目的当前角色配置保存为全局默认角色模板。
    @discardableResult
    func saveProjectAsDefaultRoleTemplate(projectID: String, templateName: String) throws -> RoleTemplateRecord {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        let roles = try mailStore.projectRoles(projectID: projectID)
        guard !roles.isEmpty else {
            throw AgentCollaborationError(code: "roles_not_configured", message: "当前项目还没有配置任何角色，无法存为模板")
        }
        let slug = "tpl-\(projectID)-\(Int(Date().timeIntervalSince1970) % 10000)"
        let specs = roles.map { r in
            RoleTemplateRoleSpec(
                role: r.role,
                agentID: r.agentID,
                permissionMode: r.permissionMode,
                exclusiveWith: r.exclusiveWith,
                responsibility: r.responsibility,
                windowTitleHint: r.windowTitleHint
            )
        }
        let saved = try mailStore.saveRoleTemplate(
            templateID: slug,
            displayName: templateName,
            description: "由项目「\(projectID)」角色配置一键保存的默认模板",
            roles: specs,
            setAsDefault: true
        )
        refreshAgentMailSnapshot()
        return saved
    }

    /// 读取指定项目的完整角色配置列表（供项目角色编辑器使用）。
    func fetchProjectRoles(projectID: String) -> [ProjectRoleRecord] {
        guard let mailStore = agentMailStore else { return [] }
        return (try? mailStore.projectRoles(projectID: projectID)) ?? []
    }

    /// 验证单个物理 Agent 的连通性并写回 Agent Pool。
    func verifyAgent(id agentID: String, projectID: String? = nil) {
        guard let registry = agentRegistry else { return }
        guard !verifyingAgentIDs.contains(agentID) else { return }
        verifyingAgentIDs.insert(agentID)
        let context = verificationContext(forProjectID: projectID)
        Task {
            defer {
                Task { @MainActor [weak self] in
                    self?.verifyingAgentIDs.remove(agentID)
                }
            }
            if let report = try? await registry.verifyAgent(id: agentID, context: context) {
                await MainActor.run { [weak self] in
                    self?.agentVerificationReports[agentID] = report
                    self?.refreshAgentMailSnapshot()
                }
            }
        }
    }

    /// 依次验证 Agent Pool 中全部非归档的 ACP / GUI Agent。
    func verifyAllAgents(projectID: String? = nil) {
        guard let registry = agentRegistry else { return }
        let ids = agentPoolRecords.map(\.agentID)
        for id in ids { verifyingAgentIDs.insert(id) }
        let context = verificationContext(forProjectID: projectID)
        Task {
            let reports = await registry.verifyAll(context: context)
            await MainActor.run { [weak self] in
                guard let self else { return }
                for id in ids { self.verifyingAgentIDs.remove(id) }
                for report in reports {
                    self.agentVerificationReports[report.agentID] = report
                }
                self.refreshAgentMailSnapshot()
            }
        }
    }

    private func verificationContext(forProjectID projectID: String?) -> AgentVerificationContext {
        if let projectID, let project = mailProjects.first(where: { $0.id == projectID }) {
            return AgentVerificationContext(
                sampleProjectName: project.project.displayName,
                sampleRootPath: project.project.rootPath
            )
        }
        return AgentVerificationContext()
    }

    // MARK: - Owner 收件回切 & ACP 角色直接投递（零无障碍猜测）

    /// 可选为项目 `Owner App` 的桌面软件候选（停靠栏受管应用 + 本机已安装的常见桌面 AI/终端应用）。
    var ownerAppCandidates: [MailBindingCandidate] {
        mailBindingCandidates
    }

    /// 手动指定或清除某项目的指挥端（Owner App）Bundle ID。
    func setProjectOwnerApp(projectID: String, bundleID: String?) {
        try? agentMailStore?.setProjectOwnerApp(project: projectID, bundleID: bundleID)
        refreshAgentMailSnapshot()
    }

    /// 查询某项目下某个 ACP 角色的实时聚合运行状态（空闲 / 运行中 / 待审批 / 异常）以及对应会话 ID。
    func acpRoleRuntimeInfo(projectID: String, role: String) -> (state: ACPAgentRunState, sessionID: String?, memoryText: String?) {
        let sessions = acpSessions.filter { $0.projectID == projectID && $0.roleName == role }
        if let approval = sessions.first(where: { $0.runState == .needsApproval }) {
            return (.needsApproval, approval.id, nil)
        }
        if let running = sessions.first(where: { $0.runState == .thinking || $0.runState == .connecting }) {
            return (.thinking, running.id, running.childPID != nil ? running.formattedMemory : nil)
        }
        if let err = sessions.first(where: { if case .error = $0.runState { return true } else { return false } }) {
            return (err.runState, err.id, nil)
        }
        if let warm = sessions.first(where: { $0.childPID != nil }) {
            return (.ready, warm.id, warm.formattedMemory)
        }
        return (.disconnected, sessions.first?.id, nil)
    }

    func makeMailDispatchRequest(projectID: String, role: String, target: MailDispatchTarget) -> MailDispatchRequest? {
        guard let project = mailProjects.first(where: { $0.id == projectID }) else { return nil }
        let summary = project.roles.first(where: { $0.role == role })
        return MailDispatchRequest(
            projectID: projectID,
            projectDisplayName: project.project.displayName,
            rootPath: project.project.rootPath,
            toRole: role,
            target: target,
            ownerBundleID: project.project.ownerBundleID,
            agentID: summary?.agentID
        )
    }

    /// 统一处理「Owner 去收件」与「发入 ACP 会话」：
    /// - `owner`：复制单行收件指令到剪贴板，并（非 `copyOnly` 时）切回该项目对应的 Owner 桌面软件；
    /// - 执行角色（ACP）：直接拉起/复用该项目角色的 ACP 会话并投递或预填输入框，绝不弹“关联桌面软件”。
    func dispatchMail(_ request: MailDispatchRequest, mode: MailDispatchMode) {
        let instruction = MailDispatchInstruction.text(for: request)

        if mode == .copyOnly {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(instruction, forType: .string)
            MailDispatchToastController.shared.show(request.isOwnerRole ? "收件指令已复制到剪贴板" : "处理指令已复制到剪贴板")
            return
        }

        if request.isOwnerRole {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(instruction, forType: .string)
            let bid = request.ownerBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !bid.isEmpty {
                let appLabel = mailAppName(forBundleID: bid) ?? bid
                if let managed = managedApps.first(where: { $0.bundleIdentifier == bid }) {
                    selectApp(managed)
                } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    NSWorkspace.shared.openApplication(at: url, configuration: config)
                }
                MailDispatchToastController.shared.show("已切到 \(appLabel) 并复制收件指令，直接 ⌘V 回车即可")
            } else {
                MailDispatchToastController.shared.show("收件指令已复制（该项目尚未识别 Owner 软件，可在浮层点击指定）")
            }
            return
        }

        guard let agentID = request.agentID, !agentID.isEmpty else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(instruction, forType: .string)
            MailDispatchToastController.shared.show("「\(request.toRole)」尚未分配 ACP Agent（指令已复制）", isError: true)
            return
        }

        let promptToSend: String? = (mode == .fillAndSubmit) ? instruction : nil
        do {
            let result = try startProjectRoles(StartProjectRolesRequest(
                project: request.projectID,
                roles: [request.toRole],
                openWorkspace: false,
                prompt: promptToSend
            ))
            guard let outcome = result.outcomes.first(where: { $0.role == request.toRole }) ?? result.outcomes.first,
                  outcome.state != "error", outcome.state != "skipped",
                  let sid = outcome.sessionID,
                  let session = acpSessions.first(where: { $0.id == sid }) else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(instruction, forType: .string)
                MailDispatchToastController.shared.show("未能启动「\(request.toRole)」的 ACP 会话（指令已复制）", isError: true)
                return
            }
            if mode == .fillOnly {
                session.inputText = instruction
                openCollabACPView(sessionID: session.id)
                MailDispatchToastController.shared.show("指令已填入「\(request.toRole)」的 ACP 输入框")
            } else {
                openCollabACPView(sessionID: session.id)
                MailDispatchToastController.shared.show("已发送至「\(request.toRole)」的 ACP 会话")
            }
        } catch {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(instruction, forType: .string)
            let msg = (error as? AgentCollaborationError)?.message ?? error.localizedDescription
            MailDispatchToastController.shared.show("启动「\(request.toRole)」ACP 会话失败：\(msg)（指令已复制）", isError: true)
        }
    }

    func switchToOwnerApp(projectID: String) {
        guard let project = mailProjects.first(where: { $0.id == projectID }) else { return }
        let bid = project.project.ownerBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bid.isEmpty else { return }
        if let managed = managedApps.first(where: { $0.bundleIdentifier == bid }) {
            selectApp(managed)
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
    }

    /// 「单封」列表。结果回来时调用方要自己确认项目 / 筛选条件还没变（用 `isCurrent` 之类的世代标记）。
    func fetchMailMessageList(
        projectID: String,
        role: String?,
        direction: MailRoleFilterDirection,
        unreadOnly: Bool,
        completion: @escaping @MainActor ([MailMessageListItem]) -> Void
    ) {
        guard let mailStore = agentMailStore else {
            completion([])
            return
        }
        mailRefreshQueue.async {
            let items = (try? mailStore.fetchProjectMessages(
                projectID: projectID, role: role, direction: direction, unreadOnly: unreadOnly
            )) ?? []
            Task { @MainActor in completion(items) }
        }
    }

    /// 「主题」列表按角色筛选时的查询（不筛选时列表直接用快照里的 `recentThreads`，不走这里）。
    func fetchFilteredMailThreads(
        projectID: String,
        role: String,
        direction: MailRoleFilterDirection,
        completion: @escaping @MainActor ([MailThreadSummary]) -> Void
    ) {
        guard let mailStore = agentMailStore else {
            completion([])
            return
        }
        mailRefreshQueue.async {
            let threads = (try? mailStore.fetchFilteredThreads(projectID: projectID, role: role, direction: direction)) ?? []
            Task { @MainActor in completion(threads) }
        }
    }

    /// 单独取一条主题的概要（同步读，只给离线测试用）：点开一封不在已加载列表里的邮件时，右栏要知道它所属的主题。
    /// 界面里走上面的 `loadMailThreadSummaries`。
    func fetchMailThreadSummary(projectID: String, threadID: String) -> MailThreadSummary? {
        guard let mailStore = agentMailStore else { return nil }
        return CollabPerf.time(.dbThreadSummary) { try? mailStore.fetchThreadSummary(projectID: projectID, threadID: threadID) }
    }

    @discardableResult
    func sendOwnerMail(
        project: String,
        fromRole: String = "owner",
        toRole: String,
        subject: String,
        body: String,
        threadID: String? = nil,
        files: [String]? = nil
    ) throws -> MailSendResult {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        let result = try mailStore.sendOwnerMail(
            project: project,
            fromRole: fromRole,
            toRole: toRole,
            subject: subject,
            body: body,
            threadID: threadID,
            files: files
        )
        refreshAgentMailSnapshot()
        return result
    }

    func ackMail(messageID: String, status: MailMessageStatus) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        _ = try mailStore.ackMail(messageID: messageID, status: status)
        refreshAgentMailSnapshot()
    }

    func resolveMailThread(threadID: String, resolved: Bool) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        try mailStore.resolveThread(threadID: threadID, resolved: resolved)
        refreshAgentMailSnapshot()
    }

    func markMailThreadAllRead(threadID: String) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        try mailStore.markThreadAllRead(threadID: threadID)
        refreshAgentMailSnapshot()
    }

    @discardableResult
    func markAllRoleUnreadDone(projectID: String, role: String) throws -> Int {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        let cleared = try mailStore.markAllRoleUnreadDone(projectID: projectID, role: role)
        refreshAgentMailSnapshot()
        return cleared
    }

    @discardableResult
    func createMailProject(name: String, rootPath: String? = nil) throws -> MailProject {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        let project = try mailStore.createProject(name: name, rootPath: rootPath)
        refreshAgentMailSnapshot()
        return project
    }

    func deleteMailProject(projectID: String) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        try mailStore.deleteProject(projectID: projectID)
        refreshAgentMailSnapshot()
    }

    func mcpConfigSnippet(for preset: AgentMCPClientPreset) -> String {
        AgentMCPServer.configSnippet(for: preset, port: agentMCPPort)
    }

    /// 生成供用户一键复制的 Owner 固定提示词（与 MCP `prompts/get: owner_orchestrator` 共用同一份动态模板）。
    func ownerOrchestratorPrompt(project: String? = nil, rootPath: String? = nil) -> String {
        AgentMCPServer.renderOwnerOrchestratorPrompt(
            mailStore: agentMailStore,
            project: project,
            rootPath: rootPath
        )
    }

    func mcpConfigSnippet(for kind: SupportedAgentKind) -> String {
        switch kind {
        case .zcode: return mcpConfigSnippet(for: AgentMCPClientPreset.zcode)
        case .antigravity: return mcpConfigSnippet(for: AgentMCPClientPreset.antigravity)
        case .minimaxCode: return mcpConfigSnippet(for: AgentMCPClientPreset.minimax)
        case .gemini: return mcpConfigSnippet(for: AgentMCPClientPreset.antigravity)
        }
    }

    // MARK: - Unified External MCP + Hook & ACP MCP Injection

    func refreshAgentMCPConfigStates() {
        var states: [SupportedAgentKind: AgentMCPConfigInstaller.SetupState] = [:]
        for kind in SupportedAgentKind.allCases {
            states[kind] = AgentMCPConfigInstaller.setupState(for: kind)
        }
        agentMCPConfigStates = states
    }

    func isACPMailInjectionEnabled(for agentID: String) -> Bool {
        !disabledACPMailAgentIDs.contains(agentID)
    }

    func setACPMailInjectionEnabled(_ enabled: Bool, for agentID: String) {
        if enabled {
            disabledACPMailAgentIDs.remove(agentID)
        } else {
            disabledACPMailAgentIDs.insert(agentID)
        }
        AppStorage.saveDisabledACPMailAgents(disabledACPMailAgentIDs)
    }

    func acpMCPServers(for agentID: String, supportsHTTP: Bool) -> [[String: Any]] {
        guard agentMCPEnabled, isACPMailInjectionEnabled(for: agentID) else { return [] }
        return [AgentMCPServer.acpSessionMCPServerConfig(port: agentMCPPort, supportsHTTP: supportsHTTP)]
    }

    /// 单独写入某款桌面应用的本地邮局 MCP 配置。
    func enableAgentMCP(for kind: SupportedAgentKind) async {
        guard !isAgentHookBusy else { return }
        isAgentHookBusy = true
        defer { isAgentHookBusy = false }

        let port = agentMCPPort
        let home = FileManager.default.homeDirectoryForCurrentUser
        let stageBar = AgentMCPConfigInstaller.defaultStageBarDirectory()
        let result = await Task.detached(priority: .userInitiated) {
            Result {
                try AgentMCPConfigInstaller.install(for: kind, port: port, homeDirectory: home, stageBarDirectory: stageBar)
            }
        }.value

        switch result {
        case .success(let summary):
            refreshAgentMCPConfigStates()
            var notice = "已接入协作台 MCP：写入 \(Self.abbreviated(summary.configFile.path))"
            if let backup = summary.backupFile {
                notice += "（原配置备份在 \(Self.abbreviated(backup.path))）"
            }
            if kind == .minimaxCode, isAgentAppRunning(kind) {
                notice += "；请刷新 MiniMax MCP 列表或重启生效"
            }
            agentSignalNotices[kind] = notice
        case .failure(let error):
            refreshAgentMCPConfigStates()
            agentSignalError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 单独移除某款指挥端桌面应用的本地邮局 MCP 配置。
    func disableAgentMCP(for kind: SupportedAgentKind) async {
        guard !isAgentHookBusy else { return }
        isAgentHookBusy = true
        defer { isAgentHookBusy = false }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let stageBar = AgentMCPConfigInstaller.defaultStageBarDirectory()
        let result = await Task.detached(priority: .userInitiated) {
            Result {
                try AgentMCPConfigInstaller.uninstall(for: kind, homeDirectory: home, stageBarDirectory: stageBar)
            }
        }.value

        switch result {
        case .success(let summary):
            refreshAgentMCPConfigStates()
            agentSignalNotices[kind] = summary.removedConfigFile
                ? "已移除协作台 MCP，空配置文件已收回。"
                : "已移除协作台 MCP，原有配置保持不变。"
        case .failure(let error):
            refreshAgentMCPConfigStates()
            agentSignalError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
