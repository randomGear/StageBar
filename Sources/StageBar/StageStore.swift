import AppKit
import Combine
import Foundation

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

    init() {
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
        self.acpDefaultDirectory = AppStorage.loadACPDefaultDirectory()
        self.showACPEntry = AppStorage.loadShowACPEntry()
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
        rescanACPAgents()
        startMonitoring()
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
            if let existing = existingByID[agent.id] {
                updatedSessions.append(existing)
            } else {
                updatedSessions.append(ACPSessionController(agent: agent, workingDirectory: defaultCWD))
            }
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
                DispatchQueue.main.async {
                    session?.agent.probeStatus = status
                }
            }
        }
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

    func refreshAccessibilityPermission() {
        hasAccessibilityPermission = WindowController.isAccessibilityTrusted()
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

    func refreshSpaceStatuses() {
        let detected = WindowController.detectSpaceStatuses(
            for: managedApps,
            knownOnCurrentSpace: knownOnCurrentSpaceBundleIDs
        )
        for (bid, status) in detected {
            if status == .onCurrentSpace {
                knownOnCurrentSpaceBundleIDs.insert(bid)
            } else if status == .onOtherSpace || status == .inNativeFullScreen || status == .notRunning {
                knownOnCurrentSpaceBundleIDs.remove(bid)
            }
        }
        spaceStatusByBundleID = detected

        refreshUnmanagedSpaceStatuses()
        // 需要 AX 的细节只在抽屉展开时于后台补充；收起时角标沿用窗口列表的分类与上次探测结果
        if isRunningDrawerOpen {
            probeUnmanagedSpaceDetails()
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
                // 换了桌面，「是否原生全屏」的旧探测结果不再可信，下次展开抽屉时重新探测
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
                self?.refreshSpaceStatuses()
                self?.triggerImmediateSample()
            }
        }

        let termObs = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshSpaceStatuses()
                self?.triggerImmediateSample()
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
            // 暂停前把今日时长落盘
            persistUsageNow()
            return
        }

        // 从暂停恢复：重置计时起点，避免把离开期间的时间记到前台应用上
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

        let acpRootPIDs: [pid_t] = acpSessions.compactMap(\.childPID)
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
                self.isSampling = false
                self.notifyMenuBar()
            }
        }
    }
}
