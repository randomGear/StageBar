import AppKit
import Combine
import Foundation

@MainActor
final class StageStore: ObservableObject {
    @Published var managedApps: [ManagedApp] = []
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
    @Published var showMenuBarStats: Bool
    @Published var dockPosition: DockPosition
    @Published var isCompactEdge: Bool
    @Published var isPinned: Bool = false
    @Published var frontmostBundleID: String?
    @Published var searchText: String = ""
    @Published var selectedIndex: Int = 0
    @Published var recentSpaceSwitchWarning: String? = nil

    var workspaceRectProvider: (() -> NSRect)?
    var onDockLayoutChanged: (() -> Void)?
    var onMenuBarTitleUpdated: ((String) -> Void)?
    var onDidSwitchApp: (() -> Void)?
    var onTooltipChanged: ((HoverTooltipInfo?) -> Void)?
    var onOpenACPWorkspace: (() -> Void)?
    var onHideACPWorkspace: (() -> Void)?

    private let processMonitor = ProcessMonitor()
    private let monitorQueue = DispatchQueue(label: "com.stagebar.monitor", qos: .utility)
    private var monitorTimer: Timer?
    private var isSampling = false

    private var knownOnCurrentSpaceBundleIDs = Set<String>()
    private var lastStageBarSwitch: (appName: String, timestamp: Date)? = nil
    private var warningClearWorkItem: DispatchWorkItem? = nil

    private var usageToday: [String: TimeInterval] = [:]
    private var usageDateKey: String = AppStorage.todayKey()
    private var lastSampleDate: Date = Date()
    private var ticksSinceSave: Int = 0
    private var workspaceObservers: [NSObjectProtocol] = []

    init() {
        self.managedApps = AppStorage.loadManagedApps()
        self.focusMode = AppStorage.loadFocusMode()
        self.sameSpaceMode = AppStorage.loadSameSpaceMode()
        self.sortMode = AppStorage.loadSortMode()
        self.showMenuBarStats = AppStorage.loadShowMenuBarStats()
        self.dockPosition = AppStorage.loadDockPosition()
        self.isCompactEdge = AppStorage.loadCompactEdge()
        self.isACPExpanded = AppStorage.loadACPExpanded()
        self.usageToday = AppStorage.loadTodayUsage()
        self.hasAccessibilityPermission = WindowController.isAccessibilityTrusted()
        self.frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier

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
        !acpSessions.isEmpty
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
        guard showMenuBarStats else { return "" }
        return " \(compactTotalMemory) · \(String(format: "%.0f%%", totalCPUPercent))"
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

    func selectApp(_ app: ManagedApp) {
        onTooltipChanged?(nil)
        lastStageBarSwitch = (app.name, Date())
        if focusMode && isACPWorkspaceVisible {
            onHideACPWorkspace?()
        }
        WindowController.switchTo(
            target: app,
            allManaged: managedApps,
            workspaceRect: currentWorkspaceRect(),
            focusMode: focusMode,
            sameSpaceMode: sameSpaceMode
        )
        frontmostBundleID = app.bundleIdentifier
        onDidSwitchApp?()
        triggerImmediateSample()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refreshSpaceStatuses()
        }
    }

    // MARK: - ACP Agent Management

    func rescanACPAgents() {
        let defaultCWD = FileManager.default.fileExists(atPath: NSHomeDirectory() + "/application/workspace")
            ? NSHomeDirectory() + "/application/workspace"
            : NSHomeDirectory()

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
              let bid = frontmostBundleID,
              managedApps.contains(where: { $0.bundleIdentifier == bid }) else { return }
        WindowController.fitRunningApp(bundleID: bid, to: currentWorkspaceRect())
    }

    func realignAllVisibleApps() {
        guard sameSpaceMode else { return }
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
        onTooltipChanged?(nil)
        WindowController.quitApp(bundleID: app.bundleIdentifier, force: force)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refreshSpaceStatuses()
            self?.triggerImmediateSample()
        }
    }

    func addApp(_ app: ManagedApp) {
        guard !managedApps.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) else { return }
        managedApps.append(app)
        AppStorage.saveManagedApps(managedApps)
        refreshSpaceStatuses()
        triggerImmediateSample()
    }

    func removeApp(_ app: ManagedApp) {
        managedApps.removeAll { $0.bundleIdentifier == app.bundleIdentifier }
        AppStorage.saveManagedApps(managedApps)
        refreshSpaceStatuses()
        notifyMenuBar()
    }

    func moveUp(_ app: ManagedApp) {
        guard let idx = managedApps.firstIndex(of: app), idx > 0 else { return }
        managedApps.swapAt(idx, idx - 1)
        AppStorage.saveManagedApps(managedApps)
    }

    func moveDown(_ app: ManagedApp) {
        guard let idx = managedApps.firstIndex(of: app), idx < managedApps.count - 1 else { return }
        managedApps.swapAt(idx, idx + 1)
        AppStorage.saveManagedApps(managedApps)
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

    func toggleShowMenuBarStats() {
        showMenuBarStats.toggle()
        AppStorage.saveShowMenuBarStats(showMenuBarStats)
        notifyMenuBar()
    }

    func togglePin() {
        isPinned.toggle()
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
                self.refreshSpaceStatuses()
                if let bid,
                   self.sameSpaceMode,
                   self.dockPosition.isEdgeDocked,
                   self.managedApps.contains(where: { $0.bundleIdentifier == bid }) {
                    WindowController.fitRunningApp(bundleID: bid, to: self.currentWorkspaceRect())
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

    private func startMonitoring() {
        lastSampleDate = Date()
        triggerImmediateSample()

        monitorTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickMonitor()
            }
        }
    }

    private func tickMonitor() {
        let now = Date()
        let delta = min(10.0, max(0.0, now.timeIntervalSince(lastSampleDate)))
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
    }

    func triggerImmediateSample() {
        guard !isSampling else { return }
        isSampling = true

        let appsSnapshot = managedApps
        let runningSnapshot: [(bundleID: String, pid: pid_t, bundlePath: String, isFrontmost: Bool)] =
            NSWorkspace.shared.runningApplications.compactMap { app in
                guard let bid = app.bundleIdentifier else { return nil }
                return (bid, app.processIdentifier, app.bundleURL?.path ?? "", app.isActive)
            }

        let acpRootPIDs: [pid_t] = acpSessions.compactMap(\.childPID)
        let monitor = self.processMonitor
        monitorQueue.async { [weak self] in
            let sampled = monitor.sample(managedApps: appsSnapshot, runningAppsSnapshot: runningSnapshot)
            let acpSampled = monitor.sampleSubprocessTrees(rootPIDs: acpRootPIDs)
            DispatchQueue.main.async {
                guard let self else { return }
                self.metricsByBundleID = sampled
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
