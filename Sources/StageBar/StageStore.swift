import AppKit
import Combine
import Foundation
import OSLog

/// Agent 池同步失败的日志。全局常量：后台队列的闭包要用，挂在 `@MainActor` 类型上会报隔离警告。
private let agentPoolLogger = Logger(subsystem: "com.stagebar.app", category: "AgentPool")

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
    @Published var isACPWorkspaceVisible: Bool = false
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
    /// 邮局里每有一次写入就加一。任务看板靠它知道该重新读任务、事件和 Agent 池了——
    /// 快照（`mailProjects`）只在内容真变了的时候才发布，带不动的变化（同一个数的增减、只调依赖）靠它补上。
    @Published private(set) var agentCollaborationTick: UInt64 = 0
    /// 「AI 协作」速览浮层里选中的项目；nil 或项目已不存在时取默认项目（见 `agentOverviewProject`）。
    @Published var agentOverviewProjectID: String?
    /// 「去处理」：切到收件角色关联的 App，把处理指令填进输入框。系统接口都在它身上，离线验证时换成假的。
    let mailDispatch: AgentMailDispatchService
    /// 「去处理」填入之后自动回车发送。
    @Published var agentMailAutoSubmit: Bool {
        didSet {
            AppStorage.saveAgentMailAutoSubmit(agentMailAutoSubmit)
            mailDispatch.autoSubmitEnabled = agentMailAutoSubmit
        }
    }
    /// 单窗口多对话的 App 里看不出当前对话属于哪个项目时，「去处理」照样直接填入（默认关）。
    @Published var agentMailSingleWindowDirectFill: Bool {
        didSet {
            AppStorage.saveAgentMailSingleWindowDirectFill(agentMailSingleWindowDirectFill)
            mailDispatch.singleWindowDirectFill = agentMailSingleWindowDirectFill
        }
    }
    /// 「去处理」按哪个键提交，按 App 覆盖（键是 Bundle ID）。没覆盖的用画像里的默认键。
    @Published var agentMailSubmitKeyOverrides: [String: AgentSubmitKey] = [:] {
        didSet {
            var raw: [String: String] = [:]
            for (bundleID, key) in agentMailSubmitKeyOverrides { raw[bundleID] = key.rawValue }
            AppStorage.saveAgentMailSubmitKeyOverrides(raw)
            mailDispatch.submitKeyOverrides = agentMailSubmitKeyOverrides
        }
    }
    /// 设置页「按 App 改提交键」里选中的 App；只是界面状态，不保存。
    @Published var mailDispatchSubmitKeyApp: String?
    @Published private(set) var agentMCPConfigStates: [SupportedAgentKind: AgentMCPConfigInstaller.SetupState] = [:]
    @Published var disabledACPMailAgentIDs: Set<String>
    @Published var isPinned: Bool = false
    @Published var frontmostBundleID: String? {
        didSet {
            // 用户已经切到这个应用：它的「刚刚完成」不用再亮到超时
            if frontmostBundleID != oldValue, let bundleID = frontmostBundleID {
                agentSignalMonitor.clearJustFinished(bundleID: bundleID)
            }
        }
    }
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
        self.showACPEntry = AppStorage.loadShowACPEntry()
        self.agentMCPEnabled = AppStorage.loadAgentMCPEnabled()
        self.agentMCPPort = AppStorage.loadAgentMCPPort()
        self.mailListViewMode = AppStorage.loadAgentMailViewMode()
        self.agentMailAutoSubmit = AppStorage.loadAgentMailAutoSubmit()
        self.agentMailSingleWindowDirectFill = AppStorage.loadAgentMailSingleWindowDirectFill()
        var loadedSubmitKeys: [String: AgentSubmitKey] = [:]
        for (bundleID, raw) in AppStorage.loadAgentMailSubmitKeyOverrides() {
            if let key = AgentSubmitKey(rawValue: raw) { loadedSubmitKeys[bundleID] = key }
        }
        self.agentMailSubmitKeyOverrides = loadedSubmitKeys
        self.mailDispatch = AgentMailDispatchService()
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

        // 「去处理」里「角色没关联 App 时让用户选一个」要用的两样东西
        var dispatchEnvironment = mailDispatch.environment
        dispatchEnvironment.bindingCandidates = { [weak self] in self?.mailBindingCandidates ?? [] }
        dispatchEnvironment.bindRole = { [weak self] projectID, role, bundleID in
            guard let self else { return }
            try self.setMailRoleBinding(projectID: projectID, role: role, bundleID: bundleID)
        }
        mailDispatch.environment = dispatchEnvironment
        mailDispatch.autoSubmitEnabled = agentMailAutoSubmit
        mailDispatch.submitKeyOverrides = agentMailSubmitKeyOverrides
        mailDispatch.singleWindowDirectFill = agentMailSingleWindowDirectFill

        setupWorkspaceObservers()
        refreshSpaceStatuses()
        guard startsBackgroundServices else { return }
        rescanACPAgents()
        startMonitoring()
        setupAgentSignals()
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

    var hasACPSlot: Bool {
        showACPEntry && !acpSessions.isEmpty
    }

    var activeACPSession: ACPSessionController? {
        if let id = activeACPSessionID, let match = acpSessions.first(where: { $0.id == id }) {
            return match
        }
        return acpSessions.first
    }

    var aggregateACPState: ACPAgentRunState {
        if acpSessions.contains(where: { $0.runState == .needsApproval }) { return .needsApproval }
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

    var acpApprovalCount: Int {
        acpSessions.filter { $0.runState == .needsApproval }.count
    }

    var acpTotalMemoryBytes: UInt64 {
        acpSessions.reduce(0) { $0 &+ $1.memoryBytes }
    }

    var acpCompactMemory: String {
        let bytes = acpTotalMemoryBytes
        guard bytes > 0 else { return "\(acpSessions.count)代理" }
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

    func selectApp(_ app: ManagedApp) {
        onTooltipChanged?(nil)
        activeSplitPair = nil
        lastStageBarSwitch = (app.name, Date())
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

    func rescanACPAgents() {
        let defaultCWD = resolvedACPWorkingDirectory

        let discovered = ACPDiscovery.scanLocalAgents()
        let existingByID = Dictionary(uniqueKeysWithValues: acpSessions.map { ($0.id, $0) })

        var updatedSessions: [ACPSessionController] = []
        for agent in discovered {
            let session: ACPSessionController
            if let existing = existingByID[agent.id] {
                session = existing
            } else {
                session = ACPSessionController(agent: agent, workingDirectory: defaultCWD)
            }
            session.mcpServersProvider = { [weak self, agentID = agent.id] supportsHTTP in
                guard let self else { return [] }
                return self.acpMCPServers(for: agentID, supportsHTTP: supportsHTTP)
            }
            // 用户开会话、真实握手把它升级成 verified 之后，Agent 池里的在线状态要跟着变
            session.onAgentVerified = { [weak self] in self?.syncAgentPool() }
            updatedSessions.append(session)
        }

        acpSessions = updatedSessions
        if activeACPSessionID == nil || !acpSessions.contains(where: { $0.id == activeACPSessionID }) {
            activeACPSessionID = acpSessions.first?.id
        }

        // Run real ACP initialize handshake in background for unverified agents
        for session in acpSessions {
            guard !session.agent.isVerified else { continue }
            let agentSnapshot = session.agent
            let cwd = session.workingDirectory
            DispatchQueue.global(qos: .utility).async { [weak session] in
                let status = ACPDiscovery.probeAgent(agentSnapshot, cwd: cwd)
                DispatchQueue.main.async { [weak self] in
                    guard let session else { return }
                    // 如果探测返回期间该会话已经通过真实连接升级为 verified，不要被旧结果覆盖
                    if session.agent.isVerified, case .detectedUnverified = status {
                        return
                    }
                    session.agent.probeStatus = status
                    // 在线 / 离线变了，Agent 池跟着变
                    self?.syncAgentPool()
                }
            }
        }
        syncAgentPool()
    }

    func selectACPSession(_ id: String) {
        onTooltipChanged?(nil)
        activeACPSessionID = id
        if let session = acpSessions.first(where: { $0.id == id }) {
            if session.runState == .disconnected {
                session.connect()
            }
        }
        if focusMode {
            WindowController.hideOtherManagedApps(except: "__stagebar_acp__", allManaged: managedApps)
        }
        onOpenACPWorkspace?()
    }

    func openDefaultACPWorkspace() {
        if let id = activeACPSessionID ?? acpSessions.first?.id {
            selectACPSession(id)
        } else {
            onOpenACPWorkspace?()
        }
    }

    func shutdownAllACPSessions() {
        for session in acpSessions {
            session.disconnect()
        }
        headlessACPRunner?.shutdownAll()
        guiDispatcher?.shutdownAll()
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
        onTooltipChanged?(nil)
        dockPosition = pos
        AppStorage.saveDockPosition(pos)
        onDockLayoutChanged?()
        if sameSpaceMode {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                self?.realignAllVisibleApps()
            }
        }
    }

    func toggleCompactEdge() {
        onTooltipChanged?(nil)
        isCompactEdge.toggle()
        AppStorage.saveCompactEdge(isCompactEdge)
        onDockLayoutChanged?()
        if sameSpaceMode {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                self?.realignAllVisibleApps()
            }
        }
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
        WindowController.fitRunningApp(bundleID: bid, to: currentWorkspaceRect())
    }

    func realignAllVisibleApps() {
        guard sameSpaceMode else { return }
        if let pair = activeSplitPair {
            let rects = WindowController.splitRects(in: currentWorkspaceRect(), leftFraction: pair.ratio.leftFraction)
            WindowController.fitRunningApp(bundleID: pair.leftBundleID, to: rects.left)
            WindowController.fitRunningApp(bundleID: pair.rightBundleID, to: rects.right)
            let others = managedApps.filter { !pair.contains($0.bundleIdentifier) }
            WindowController.fitAllVisibleManagedApps(others, to: currentWorkspaceRect())
            return
        }
        WindowController.fitAllVisibleManagedApps(managedApps, to: currentWorkspaceRect())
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
        // 用户刚在系统设置里授权回来：Gemini 的窗口探测可以马上开始 / 停下
        agentSignalMonitor.geminiAXObserver.refresh()
        // 权限变了，Gemini「在运行但没有信号」算空闲还是在线也跟着变，Agent 池同步一下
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

    /// 各受支持 Agent 当前的聚合状态，按 Bundle ID 索引；`idle` 不在其中。
    @Published private(set) var agentSignals: [String: AgentSignalSnapshot] = [:]
    /// 各应用的 Hook 安装状态，设置页展示用。
    @Published private(set) var agentHookStates: [SupportedAgentKind: AgentHookSetupState] = [:]
    /// 本机检测到的应用位置；没检测到的不在字典里。
    @Published private(set) var agentAppURLs: [SupportedAgentKind: URL] = [:]
    /// 启用 / 停用之后给用户看的一句话结果。
    @Published private(set) var agentSignalNotices: [SupportedAgentKind: String] = [:]
    @Published private(set) var isAgentHookBusy = false
    /// 需要弹窗告知的错误；设置页展示之后调用 `clearAgentSignalError()`。
    @Published private(set) var agentSignalError: String?
    /// Gemini 的只读窗口探测开关（持久化）。
    @Published private(set) var isGeminiAXObservingEnabled = false
    /// 偏好设置当前选中的 Tab；侧边栏右键菜单可以请求直接切到「Agent 信号」。
    @Published var selectedSettingsTab: SettingsTab = .general
    var onOpenAgentSignalSettings: (() -> Void)?

    private let agentSignalMonitor = AgentSignalMonitor()

    private func setupAgentSignals() {
        isGeminiAXObservingEnabled = AppStorage.loadGeminiAXObservingEnabled()
        agentSignalMonitor.onSignalsChanged = { [weak self] snapshots in
            self?.agentSignals = snapshots
            // 工作状态变了，Agent 池里的 idle / busy 跟着变（内部有节流）
            self?.syncAgentPool()
        }
        agentSignalMonitor.start()
        refreshAgentApps()
        refreshAgentHookStates()
        agentSignalMonitor.geminiAXObserver.setEnabled(isGeminiAXObservingEnabled)
        // 启动时维护托管脚本：已经启用过（脚本存在）才检查版本并静默更新；失败就等下次启动
        if (try? AgentHookInstaller.updateScriptIfNeeded(
            stageBarDirectory: AgentHookInstaller.defaultStageBarDirectory()
        )) == true {
            refreshAgentHookStates()
        }
    }

    func shutdownAgentSignals() {
        agentSignalMonitor.stop()
    }

    /// 重新检测三款应用装在哪里。先问 LaunchServices（装在任何位置都能找到），再退回两个常见目录。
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
        syncAgentPool()
    }

    /// 写进 Hook 配置的 Bundle ID：本机实际装的是哪个版本就用哪个（MiniMax 有国内 / 国际两个标识）。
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

    func refreshAgentHookStates() {
        var states: [SupportedAgentKind: AgentHookSetupState] = [:]
        for kind in SupportedAgentKind.allCases {
            states[kind] = AgentHookInstaller.setupState(for: kind)
        }
        agentHookStates = states
        // 装没装 Hook 决定「在运行但没有信号」算空闲还是在线
        syncAgentPool()
    }

    /// 设置页「信号状态」一栏：`未配置` / `已启用` / `已连接 · Xs 前`，有进行中的状态时直接显示它。
    func agentSignalStatusText(for kind: SupportedAgentKind, now: Date = Date()) -> String {
        let bundleIDs = kind.bundleIDs
        if let active = bundleIDs.lazy.compactMap({ self.agentSignals[$0] }).first {
            return active.tooltipLine
        }
        if let state = agentHookStates[kind] {
            if let readError = state.readError { return "配置文件无法读取：\(readError)" }
            if state.isExplicitlyDisabled { return state.statusLabel }
            if state.isInstalled {
                for date in bundleIDs.lazy.compactMap({ self.agentSignalMonitor.lastHookSignalDate(for: $0) }) {
                    let seconds = Int(now.timeIntervalSince(date))
                    if seconds < 60 { return "已连接 · \(max(0, seconds))s 前" }
                    if seconds < 3600 { return "已连接 · \(seconds / 60) 分钟前" }
                    break
                }
                return "已启用"
            }
        }
        if kind.supportsAXObserving, isGeminiAXObservingEnabled {
            return hasAccessibilityPermission ? "窗口探测中" : "等待辅助功能权限"
        }
        return "未配置"
    }

    /// 把 Hook 条目合并进该应用的配置文件（先备份、只追加）。文件操作在后台，结果回到主线程。
    func enableAgentSignals(for kind: SupportedAgentKind) async {
        guard !isAgentHookBusy else { return }
        isAgentHookBusy = true
        defer { isAgentHookBusy = false }

        let bundleID = preferredAgentBundleID(for: kind)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let stageBar = AgentHookInstaller.defaultStageBarDirectory()
        let result = await Task.detached(priority: .userInitiated) {
            Result { try AgentHookInstaller.install(for: kind, bundleID: bundleID, homeDirectory: home, stageBarDirectory: stageBar) }
        }.value

        switch result {
        case .success(let summary):
            agentSignalMonitor.ensureSignalDirectoryWatching()
            refreshAgentHookStates()
            var notice = "已启用：修改了 \(Self.abbreviated(summary.configFile.path))"
            if let backup = summary.backupFile {
                notice += "，原配置备份为 \(Self.abbreviated(backup.path))"
            } else {
                notice += "（文件原本不存在，由 StageBar 创建）"
            }
            if kind == .minimaxCode, isAgentAppRunning(kind) {
                notice += "。重启 MiniMax Code 后生效"
            }
            agentSignalNotices[kind] = notice
        case .failure(let error):
            refreshAgentHookStates()
            agentSignalError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 无痕卸载：只拿掉 StageBar 写进去的条目与它建的容器 / 文件，并清掉还在显示的旧信号。
    func disableAgentSignals(for kind: SupportedAgentKind) async {
        guard !isAgentHookBusy else { return }
        isAgentHookBusy = true
        defer { isAgentHookBusy = false }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let stageBar = AgentHookInstaller.defaultStageBarDirectory()
        let result = await Task.detached(priority: .userInitiated) {
            Result { try AgentHookInstaller.uninstall(for: kind, homeDirectory: home, stageBarDirectory: stageBar) }
        }.value

        switch result {
        case .success(let summary):
            refreshAgentHookStates()
            for bundleID in kind.bundleIDs {
                agentSignalMonitor.handleApplicationTermination(bundleID: bundleID)
            }
            var notice = summary.removedConfigFile
                ? "已停用并移除，配置文件已删除（它原本就是 StageBar 创建的）。"
                : "已停用并移除，配置恢复到启用前的样子。"
            if summary.keptBackup {
                let config = AgentHookInstaller.configURL(for: kind, homeDirectory: home)
                notice += "你在启用之后改过这份配置，所以备份保留在 \(Self.abbreviated(AgentHookInstaller.backupURL(forConfig: config).path))。"
            }
            agentSignalNotices[kind] = notice
        case .failure(let error):
            refreshAgentHookStates()
            agentSignalError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    func clearAgentSignalError() {
        agentSignalError = nil
    }

    /// 演示一遍：工作中 → 等待确认 → 刚刚完成。需要这款应用在停靠栏里才看得到。
    func runAgentSignalTest(for kind: SupportedAgentKind) {
        agentSignalMonitor.runTestSignalSequence(for: preferredAgentBundleID(for: kind))
    }

    func setGeminiAXObservingEnabled(_ enabled: Bool) {
        guard isGeminiAXObservingEnabled != enabled else { return }
        isGeminiAXObservingEnabled = enabled
        AppStorage.saveGeminiAXObservingEnabled(enabled)
        agentSignalMonitor.geminiAXObserver.setEnabled(enabled)
        syncAgentPool()
    }

    /// 侧边栏右键「开启工作状态灯…」：打开偏好设置并直接定位到「AI 协作」。
    func openAgentSignalSettings() {
        refreshAgentApps()
        refreshAgentHookStates()
        refreshAgentMCPConfigStates()
        selectedSettingsTab = .aiCollaboration
        onOpenAgentSignalSettings?()
    }

    /// 把 StageBar 要追加的 Hook 条目复制到剪贴板（不含用户配置里的任何内容）。
    @discardableResult
    func copyAgentHookConfig(for kind: SupportedAgentKind) -> Bool {
        let snippet = AgentHookInstaller.previewConfigSnippet(
            for: kind, bundleID: preferredAgentBundleID(for: kind)
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(snippet, forType: .string)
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
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshSpaceStatuses()
                self.triggerImmediateSample()
                // Gemini 启动后窗口探测的条件可能成立了，不必等它的下一个节拍
                self.agentSignalMonitor.geminiAXObserver.refresh()
                // 桌面 Agent App 刚启动：Agent 池里的「在不在运行」要跟着变
                self.syncAgentPoolAfterAppChange(bundleID: bundleID)
            }
        }

        let termObs = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let bundleID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshSpaceStatuses()
                self.triggerImmediateSample()
                // Agent 退出：它的工作状态立刻清空，不留一个永远「工作中」的灯；Agent 池里的在线状态也跟着变
                if let bundleID, SupportedAgentKind.matching(bundleID: bundleID) != nil {
                    self.agentSignalMonitor.handleApplicationTermination(bundleID: bundleID)
                    self.syncAgentPoolAfterAppChange(bundleID: bundleID)
                }
                self.agentSignalMonitor.geminiAXObserver.refresh()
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
        // 熄屏 / 锁屏期间 Gemini 的窗口探测也跟着停
        agentSignalMonitor.geminiAXObserver.setPaused(desired == .paused)

        if desired == .paused {
            // 暂停前把今日时长落盘
            persistUsageNow()
            return
        }

        // 从暂停恢复：重置计时起点，避免把离开期间的时间记到前台应用上
        if previous == .paused {
            lastSampleDate = Date()
            refreshSpaceStatuses()
            // 睡眠期间积压的「工作中」信号早已失联，立刻巡检一次而不是等看门狗的下一个节拍
            agentSignalMonitor.sweepNow()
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
    private(set) var guiDispatcher: GUIDispatcher?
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
            let gui = GUIDispatcher(mailStore: mailStore, dispatchService: self.mailDispatch)
            let router = TaskDispatchRouter(acpRunner: runner, guiDispatcher: gui)
            let server = AgentMCPServer(
                mailStore: mailStore,
                // 桌面感知（`/desktop-mcp`）：默认关闭，打开后还要带令牌才能访问。开关每次请求时现读。
                desktopMCP: DesktopMCPService(
                    backend: MacOSDesktopSurface(environment: .live),
                    isEnabled: { AppStorage.loadDesktopMCPEnabled() }
                ),
                dispatchRouter: router
            )
            portBox.server = server
            self.headlessACPRunner = runner
            self.guiDispatcher = gui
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

            refreshAgentMailSnapshot()
            // 邮局建好（老库也已升级）之后，把此刻的发现结果并进 Agent 池
            syncAgentPool()
            if agentMCPEnabled {
                server.start(port: agentMCPPort)
            } else {
                agentMCPStatus = .stopped
            }
        } catch {
            agentMCPStatus = .failed("初始化协作台数据库失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 物理 Agent 池（协作框架）

    /// Agent 池两次同步之间的最小间隔。信号每变一次都会触发，不节流的话一次繁忙的会话里每秒要写好几回库。
    private static let agentPoolSyncInterval: TimeInterval = 1
    private var agentPoolSyncLastRun: Date?
    private var agentPoolSyncPending: DispatchWorkItem?
    private let agentPoolSyncQueue = DispatchQueue(label: "com.stagebar.agentmail.pool", qos: .utility)

    /// 桌面 Agent App 启动 / 退出之后同步 Agent 池（只认支持的那几款 App）。通知到达的那一刻
    /// `runningApplications` 不一定已经更新，所以除了立刻同步，再在节流窗口之外补一次，保证读到的是稳定后的状态。
    private func syncAgentPoolAfterAppChange(bundleID: String?) {
        guard startsBackgroundServices, let bundleID, SupportedAgentKind.matching(bundleID: bundleID) != nil else { return }
        syncAgentPool()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.agentPoolSyncInterval + 0.5) { [weak self] in
            self?.syncAgentPool()
        }
    }

    /// 把此刻的发现结果并进协作框架的 Agent 池（`agents` 表）：ACP 扫描到的 CLI + 装了的桌面 Agent App。
    /// 节流到最多每秒一次，窗口内的最后一次触发一定会补跑；写库在后台队列，不占主线程。
    /// 邮局没建起来时什么都不做；离线自测（不启动后台服务）也不写池子。
    func syncAgentPool() {
        guard startsBackgroundServices, agentMailStore != nil else { return }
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
                try mailStore.syncDiscoveredAgents(updates)
            } catch {
                // 同步失败不打扰使用：下一次发现结果变化时会再试
                agentPoolLogger.error("agent pool sync failed: \(error.localizedDescription)")
            }
        }
    }

    /// 此刻的发现结果，只读当前状态、不写库。映射规则在 `AgentPoolMapping`（纯函数，离线可测）。
    func currentAgentPoolUpdates() -> [DiscoveredAgentUpdate] {
        var updates = acpSessions.map { session in
            AgentPoolMapping.acpUpdate(
                agentID: session.id,
                displayName: session.agent.displayName,
                commandPath: session.agent.commandPath,
                isVerified: session.agent.isVerified
            )
        }
        for kind in SupportedAgentKind.allCases {
            // 没装的不进列表：池里对应的行会被记成下线
            guard agentAppURLs[kind] != nil else { continue }
            let bundleIDs = kind.bundleIDs
            let running = isAgentAppRunning(kind)
            // 用实际在跑的那个版本的 Bundle ID（MiniMax 有国内 / 国际两个）
            let bundleID = running
                ? NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier).first { bundleIDs.contains($0) }
                    ?? preferredAgentBundleID(for: kind)
                : preferredAgentBundleID(for: kind)
            // 多个会话同时有信号时取最忙的那个（waiting > working > justFinished > idle）
            let workState = bundleIDs.compactMap { agentSignals[$0] }
                .map(\.state)
                .max { $0.aggregatePriority < $1.aggregatePriority }?
                .rawValue
            var hasLiveSignalSource = false
            if let hookState = agentHookStates[kind], hookState.isInstalled, !hookState.isExplicitlyDisabled {
                hasLiveSignalSource = true
            } else if kind.supportsAXObserving, isGeminiAXObservingEnabled, hasAccessibilityPermission {
                hasLiveSignalSource = true
            }
            updates.append(AgentPoolMapping.guiUpdate(GUIAgentObservation(
                bundleID: bundleID,
                displayName: kind.displayName,
                isRunning: running,
                workState: workState,
                hasLiveSignalSource: hasLiveSignalSource
            )))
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
                let stageBar = AgentHookInstaller.defaultStageBarDirectory()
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
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.mailSnapshotGeneration == generation else {
                    completion?()
                    return
                }
                // 按 agent_name 推断关联 App 要看本机的应用列表，放到主线程上做
                let snapshot = fetched.map { Self.applyingInferredBindings(to: $0, candidates: self.mailBindingCandidates) }
                if let snapshot {
                    let oldUnread = self.totalUnreadMailCount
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

    /// 重置协作台数据：先停掉所有活跃的无头 ACP 与 GUI 派发，再在后台清空项目/角色/任务/邮件（保留物理 Agent 池），
    /// 绝不删除磁盘上的项目代码目录；完成后同步刷新快照与物理 Agent 池。
    func resetCollaborationData(completion: @escaping @MainActor (Result<CollaborationResetResult, Error>) -> Void) {
        guard let mailStore = agentMailStore else {
            completion(.failure(AgentCollaborationError(code: "mail_store_unavailable", message: "协作台数据库还没有准备好")))
            return
        }
        headlessACPRunner?.shutdownAll()
        guiDispatcher?.shutdownAll()
        mailRefreshQueue.async { [weak self] in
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

    /// 除受管应用之外，本机可能装着的 AI 桌面应用。只用来发现「哪些可以关联」；没装的不会出现在候选里。
    /// ZCode / MiniMax / Gemini 跟着 `SupportedAgentKind` 走，不在这里重复写。
    private static let extraAIDesktopBundleIDs = [
        "com.google.antigravity",
        "com.anthropic.claudefordesktop",
        "com.todesktop.230313mzl4w4u92",
    ]

    /// 按 `agent_name` 推断关联 App 时认的关键词，顺序即优先级。只认这几个明确的词：
    /// `claude` / `cursor` / `codex` 多半是命令行工具，只有同名应用已经在停靠栏里时才认。
    private static let inferenceRules: [(keyword: String, bundleIDs: [String])] = [
        ("antigravity", ["com.google.antigravity"]),
        ("zcode", SupportedAgentKind.zcode.bundleIDs),
        ("minimax", SupportedAgentKind.minimaxCode.bundleIDs),
        ("gemini", SupportedAgentKind.gemini.bundleIDs),
    ]
    private static let managedOnlyInferenceKeywords = ["cursor", "claude", "codex"]

    /// 可关联 App 候选的缓存：算一次要向 LaunchServices 问好几次，左栏每个角色行都会来取。
    private var mailBindingCandidateCache: (key: String, at: Date, candidates: [MailBindingCandidate])?
    private static let mailBindingCandidateCacheTTL: TimeInterval = 5
    /// Bundle ID → 应用名。只在主线程上读写。
    private static var installedAppNames: [String: String?] = [:]

    /// 可以把角色关联到的 App：停靠栏里的受管应用在前，其后是本机装了的 AI 桌面应用。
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

    /// `agent_name` 里带着明确的应用名、且这个应用本机正好装着（或已在停靠栏里）时，推断出它的 Bundle ID。
    /// 命中多个就不猜；没有手动绑定时才轮得到它。
    static func inferredBundleID(agentName: String?, candidates: [MailBindingCandidate]) -> String? {
        guard let agentName, !agentName.isEmpty else { return nil }
        let lowered = agentName.lowercased()
        var hits = Set<String>()
        for rule in inferenceRules where lowered.contains(rule.keyword) {
            for bundleID in rule.bundleIDs where candidates.contains(where: { $0.bundleID == bundleID }) {
                hits.insert(bundleID)
            }
        }
        for keyword in managedOnlyInferenceKeywords where lowered.contains(keyword) {
            for candidate in candidates
            where candidate.isManaged && candidate.name.lowercased().contains(keyword) {
                hits.insert(candidate.bundleID)
            }
        }
        return hits.count == 1 ? hits.first : nil
    }

    /// 把按 `agent_name` 推断出来的关联补进快照：角色的 `bundleID` / `bindingSource`，以及按应用汇总的未读数
    /// （存储层只知道手动绑定与会话上报，推断出来的角色在这里把未读数算到推断出的 App 头上）。
    /// 纯函数：存储层在后台队列上跑，推断要看本机的应用列表，所以放在主线程这一侧做。
    static func applyingInferredBindings(
        to snapshot: MailOverviewSnapshot,
        candidates: [MailBindingCandidate]
    ) -> MailOverviewSnapshot {
        var unreadByBundle = snapshot.unreadByBundleID
        let projects = snapshot.projects.map { project -> MailProjectSummary in
            var project = project
            project.roles = project.roles.map { role in
                var role = role
                // 手动绑定过（包括「明确不要关联」）或会话已上报的，都不再推断
                guard role.bindingSource == .none, role.manualBundleID == nil,
                      let bundleID = inferredBundleID(agentName: role.latestAgentName, candidates: candidates) else {
                    return role
                }
                role.bundleID = bundleID
                role.bindingSource = .inferred
                if role.unreadCount > 0 {
                    unreadByBundle[bundleID, default: 0] += role.unreadCount
                }
                return role
            }
            return project
        }
        return MailOverviewSnapshot(projects: projects, totalUnreadCount: snapshot.totalUnreadCount, unreadByBundleID: unreadByBundle)
    }

    /// 手动把某个角色关联到 App（或改绑 / 取消）。`bundleID` 的含义见 `AgentMailStore.setRoleBinding`。
    func setMailRoleBinding(projectID: String, role: String, bundleID: String?) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        try mailStore.setRoleBinding(projectID: projectID, role: role, bundleID: bundleID)
        refreshAgentMailSnapshot()
    }

    // MARK: - 一键处理（「去处理」）

    func setAgentMailAutoSubmit(_ enabled: Bool) {
        agentMailAutoSubmit = enabled
    }

    func setAgentMailSingleWindowDirectFill(_ enabled: Bool) {
        agentMailSingleWindowDirectFill = enabled
    }

    /// 按 App 改提交键。和默认键一样时就把覆盖删掉。
    func setAgentMailSubmitKey(_ key: AgentSubmitKey, forBundleID bundleID: String) {
        var overrides = agentMailSubmitKeyOverrides
        if key == AgentAppAdapter.forBundleID(bundleID).profile.defaultSubmitKey {
            overrides[bundleID] = nil
        } else {
            overrides[bundleID] = key
        }
        agentMailSubmitKeyOverrides = overrides
    }

    func setMailRoleWindowHint(projectID: String, role: String, hint: String) throws {
        guard let mailStore = agentMailStore else {
            throw AgentMailError.databaseError("协作台存储尚未就绪")
        }
        try mailStore.setRoleWindowHint(projectID: projectID, role: role, hint: hint)
        refreshAgentMailSnapshot()
    }

    /// 「去处理」的请求：收件角色关联的 App、指定的窗口关键字都从这里取。
    func makeMailDispatchRequest(projectID: String, role: String, target: MailDispatchTarget) -> MailDispatchRequest? {
        guard let project = mailProjects.first(where: { $0.id == projectID }),
              let summary = project.roles.first(where: { $0.role == role }) else { return nil }
        return MailDispatchRequest(
            projectID: projectID,
            projectDisplayName: project.project.displayName,
            rootPath: project.project.rootPath,
            toRole: role,
            target: target,
            bundleID: summary.bundleID,
            windowTitleHint: summary.windowTitleHint
        )
    }

    func dispatchMail(_ request: MailDispatchRequest, mode: MailDispatchMode) {
        Task { @MainActor in
            _ = await mailDispatch.dispatch(request, mode: mode)
        }
    }

    /// 点角色行「切过去」：先按项目把它在关联 App 里的窗口拉到最前（和「去处理」同一套挑窗口的逻辑），
    /// 再走和点击图标一样的切换链路（过场、同桌面避让）。用户在选择窗口的菜单里取消了就不切。
    func switchToMailRole(_ role: MailRoleSummary, projectID: String) {
        Task { @MainActor in
            if let request = makeMailDispatchRequest(projectID: projectID, role: role.role, target: .roleUnread(unreadCount: role.unreadCount)),
               await mailDispatch.raiseProjectWindow(request) == .cancelled {
                return
            }
            activateApp(forMailRole: role)
        }
    }

    /// 「指定匹配窗口」：列出关联 App 现在开着的窗口让用户点一个，从它的标题里取一段稳定的文字存成关键字。
    /// 返回有没有存上；没存上的原因（没开窗口 / 取消 / 这个角色没关联 App）由调用方提示。
    func chooseMailRoleWindow(projectID: String, role: String) async -> MailDispatchResult<String> {
        guard let project = mailProjects.first(where: { $0.id == projectID }),
              let summary = project.roles.first(where: { $0.role == role }),
              let bundleID = summary.bundleID else { return .failure("这个角色还没有关联 App") }
        let titles = await AgentAXReader.shared.windowTitles(bundleID: bundleID).filter { !$0.isEmpty }
        guard !titles.isEmpty else { return .failure("关联的 App 现在没有开着的窗口") }
        guard let chosen = await MailDispatchMenuPrompt().chooseWindowTitle(from: titles) else { return .cancelled }
        let keywords = AgentWindowMatcher.keywords(
            projectDisplayName: project.project.displayName, projectID: project.id, rootPath: project.project.rootPath
        )
        let appName = mailAppName(forBundleID: bundleID) ?? bundleID
        let hint = AgentWindowMatcher.suggestedHint(fromWindowTitle: chosen, keywords: keywords, appName: appName)
        do {
            try setMailRoleWindowHint(projectID: projectID, role: role, hint: hint)
        } catch {
            return .failure(error.localizedDescription)
        }
        return .success(hint)
    }

    /// 「指定匹配窗口」+ 提示。
    func chooseMailRoleWindowAndReport(projectID: String, role: String) async {
        switch await chooseMailRoleWindow(projectID: projectID, role: role) {
        case .success(let hint):
            MailDispatchToastController.shared.show("以后按标题里的「\(hint)」识别 \(role) 的窗口", isError: false)
        case .failure(let message):
            MailDispatchToastController.shared.show(message, isError: true)
        case .cancelled:
            break
        }
    }

    /// 「探测窗口元素」+ 提示。
    func diagnoseMailRoleApp(projectID: String, role: String) async {
        guard let summary = mailProjects.first(where: { $0.id == projectID })?.roles.first(where: { $0.role == role }),
              let bundleID = summary.bundleID else {
            MailDispatchToastController.shared.show("这个角色还没有关联 App", isError: true)
            return
        }
        let copied = await copyMailAXDiagnostics(bundleID: bundleID)
        MailDispatchToastController.shared.show(copied ? "诊断报告已复制" : "正在诊断另一个 App，稍后再试", isError: !copied)
    }

    func clearMailRoleWindowHint(projectID: String, role: String) {
        try? setMailRoleWindowHint(projectID: projectID, role: role, hint: "")
    }

    /// 「探测窗口元素」：诊断报告复制到剪贴板。返回有没有复制成。
    func copyMailAXDiagnostics(bundleID: String) async -> Bool {
        guard let report = await mailDispatch.diagnostics(bundleID: bundleID) else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        return true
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

    func mcpConfigSnippet(for kind: SupportedAgentKind) -> String {
        switch kind {
        case .zcode: return mcpConfigSnippet(for: AgentMCPClientPreset.zcode)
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
        let stageBar = AgentHookInstaller.defaultStageBarDirectory()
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

    /// 单独移除某款桌面应用的本地邮局 MCP 配置。
    func disableAgentMCP(for kind: SupportedAgentKind) async {
        guard !isAgentHookBusy else { return }
        isAgentHookBusy = true
        defer { isAgentHookBusy = false }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let stageBar = AgentHookInstaller.defaultStageBarDirectory()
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

    /// 一键联合接入某款桌面应用：同时开启状态感知（Hook 或 Gemini AX）与已核实的本地邮局 MCP 配置。
    func enableUnifiedIntegration(for kind: SupportedAgentKind) async {
        guard !isAgentHookBusy else { return }
        isAgentHookBusy = true
        defer { isAgentHookBusy = false }

        let bundleID = preferredAgentBundleID(for: kind)
        let port = agentMCPPort
        let home = FileManager.default.homeDirectoryForCurrentUser
        let stageBar = AgentHookInstaller.defaultStageBarDirectory()

        var notes: [String] = []

        if kind.supportsAXObserving {
            setGeminiAXObservingEnabled(true)
            notes.append(hasAccessibilityPermission ? "已开启窗口状态探测" : "已开启窗口状态探测（待授予辅助功能权限）")
        } else {
            let hookResult = await Task.detached(priority: .userInitiated) {
                Result { try AgentHookInstaller.install(for: kind, bundleID: bundleID, homeDirectory: home, stageBarDirectory: stageBar) }
            }.value
            switch hookResult {
            case .success(let summary):
                agentSignalMonitor.ensureSignalDirectoryWatching()
                notes.append("已写入状态灯 Hook（\(Self.abbreviated(summary.configFile.path))）")
            case .failure(let error):
                refreshAgentHookStates()
                refreshAgentMCPConfigStates()
                agentSignalError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return
            }
        }

        if AgentMCPConfigInstaller.supportsAutoInstall(for: kind) {
            let mcpResult = await Task.detached(priority: .userInitiated) {
                Result { try AgentMCPConfigInstaller.install(for: kind, port: port, homeDirectory: home, stageBarDirectory: stageBar) }
            }.value
            switch mcpResult {
            case .success(let summary):
                notes.append("已写入协作台 MCP（\(Self.abbreviated(summary.configFile.path))）")
            case .failure(let error):
                refreshAgentHookStates()
                refreshAgentMCPConfigStates()
                agentSignalError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return
            }
        } else {
            notes.append("协作台 MCP 请点「复制 MCP 配置」在应用内添加")
        }

        if kind == .minimaxCode, isAgentAppRunning(kind) {
            notes.append("重启 MiniMax Code 后生效")
        }

        refreshAgentHookStates()
        refreshAgentMCPConfigStates()
        agentSignalNotices[kind] = notes.joined(separator: "；")
    }

    /// 一键无痕移除某款桌面应用的全部 StageBar 接入（状态感知 + MCP 配置）。
    func disableUnifiedIntegration(for kind: SupportedAgentKind) async {
        guard !isAgentHookBusy else { return }
        isAgentHookBusy = true
        defer { isAgentHookBusy = false }

        let home = FileManager.default.homeDirectoryForCurrentUser
        let stageBar = AgentHookInstaller.defaultStageBarDirectory()

        if kind.supportsAXObserving {
            setGeminiAXObservingEnabled(false)
        }

        let hookInstalled = AgentHookInstaller.setupState(for: kind, homeDirectory: home).isInstalled
        if hookInstalled {
            let hookResult = await Task.detached(priority: .userInitiated) {
                Result { try AgentHookInstaller.uninstall(for: kind, homeDirectory: home, stageBarDirectory: stageBar) }
            }.value
            if case .failure(let error) = hookResult {
                refreshAgentHookStates()
                refreshAgentMCPConfigStates()
                agentSignalError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return
            }
            for bundleID in kind.bundleIDs {
                agentSignalMonitor.handleApplicationTermination(bundleID: bundleID)
            }
        }

        if AgentMCPConfigInstaller.supportsAutoInstall(for: kind),
           AgentMCPConfigInstaller.setupState(for: kind, homeDirectory: home).isInstalled {
            let mcpResult = await Task.detached(priority: .userInitiated) {
                Result { try AgentMCPConfigInstaller.uninstall(for: kind, homeDirectory: home, stageBarDirectory: stageBar) }
            }.value
            if case .failure(let error) = mcpResult {
                refreshAgentHookStates()
                refreshAgentMCPConfigStates()
                agentSignalError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return
            }
        }

        refreshAgentHookStates()
        refreshAgentMCPConfigStates()
        agentSignalNotices[kind] = "已无痕移除 \(kind.displayName) 的 StageBar 状态灯与协作台接入，原有配置保持不变。"
    }
}
