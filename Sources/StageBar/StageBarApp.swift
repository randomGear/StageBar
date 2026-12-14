import AppKit
import Combine
import Darwin
import SwiftUI

final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 「全桌面运行中」抽屉：独立的无边框面板。可成为 key 窗口以接收 Esc，
/// 但保持 nonactivating —— 不激活应用、不改变菜单栏，也不会触发桌面切换。
final class RunningAppsDrawerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 「AI 协作」速览浮层：与抽屉同一种面板——可成为 key 窗口以接收 Esc，但保持 nonactivating，不激活应用。
final class AgentOverviewPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class FloatingTooltipController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<FloatingTooltipBubbleView>?

    /// 跟随应用外观设置（`nil` = 跟随系统）。
    var appearance: NSAppearance? {
        didSet {
            panel?.appearance = appearance
        }
    }

    func update(with info: HoverTooltipInfo?) {
        guard let info else {
            panel?.orderOut(nil)
            return
        }

        let view = FloatingTooltipBubbleView(info: info)
        let hosting: NSHostingView<FloatingTooltipBubbleView>
        if let existing = hostingView {
            existing.rootView = view
            hosting = existing
        } else {
            hosting = NSHostingView(rootView: view)
            hostingView = hosting
        }

        let fittingSize = hosting.fittingSize
        let size = NSSize(width: min(320, max(140, fittingSize.width)), height: max(42, fittingSize.height))
        hosting.frame = NSRect(origin: .zero, size: size)

        let p: NSPanel
        if let existingPanel = panel {
            p = existingPanel
        } else {
            p = NSPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .popUpMenu
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.appearance = appearance
            p.contentView = hosting
            panel = p
        }

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        let visible = screen.visibleFrame

        // Prefer placing tooltip slightly below cursor; flip above if near bottom edge
        var x = mouse.x - size.width * 0.5
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)

        var y = mouse.y - size.height - 18
        if y < visible.minY + 8 {
            y = mouse.y + 18
        }
        y = min(max(y, visible.minY + 8), visible.maxY - size.height - 8)

        p.setFrame(NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var store: StageStore!
    private var hudPanel: HUDPanel!
    private var tooltipController = FloatingTooltipController()
    private let transitionController = TransitionOverlayController()
    private var updateChecker = UpdateChecker()
    private var acpWorkspaceWindow: NSWindow?
    private var agentMailWindow: NSWindow?
    private var addAppWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var keyMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var wakeTransitionObserver: NSObjectProtocol?
    private var hasCustomPinnedOrigin: Bool = false
    private var transitionStyleObservation: AnyCancellable?
    private var screenCapturePermissionObservation: AnyCancellable?
    /// 每次淡入 / 淡出递增；过期的完成回调（例如淡出途中又重新打开）据此作废。
    private var acpWindowFadeGeneration: UInt64 = 0

    private var runningDrawerPanel: RunningAppsDrawerPanel?
    private var runningDrawerHosting: NSHostingView<RunningDrawerView>?
    private var runningDrawerDismissMonitors: [Any] = []
    private var runningDrawerObservation: Any?
    private var isRunningDrawerRelayoutPending = false

    private var agentOverviewPanel: AgentOverviewPanel?
    private var agentOverviewHosting: NSHostingView<AgentCollaborationOverviewView>?
    private var agentOverviewDismissMonitors: [Any] = []
    /// 浮层当前内容里的角色数（-1 = 还没建过内容）；面板高度跟着它走。
    private var agentOverviewRoleCount = -1
    /// 打开浮层那一下点击的位置（邮局按钮所在）。
    private var agentOverviewAnchor: NSPoint = .zero
    private var agentOverviewRelayoutPending = false
    /// 浮层刚被「点击外部」收起的时刻：同一次点击随后触发的按钮动作不再把它重新打开（邮局按钮 = 开关）。只用一次。
    private var agentOverviewDismissedAt: Date?
    /// 那一下收起点击落在屏幕上的位置：随后的按钮动作要鼠标还停在这里（10pt 内）才算「同一次点击」。
    private var agentOverviewDismissedAtPoint: NSPoint = .zero
    /// 这一下收起是不是由点在停靠栏自己身上触发的（「弹出」模式下这时不能把停靠栏也藏掉，否则这一下点击落空）。
    private var agentOverviewDismissedByDockClick = false

    private var memoryAlertPanel: NSPanel?
    private var memoryAlertHosting: NSHostingView<MemoryAlertCardView>?

    private let popoverSize = NSSize(width: 420, height: 530)
    private let edgeMargin: CGFloat = 6
    private let stageGap: CGFloat = 6
    private let expandedHorizontalHeight: CGFloat = 58
    private let compactHorizontalHeight: CGFloat = 48
    private let expandedVerticalWidth: CGFloat = 232
    private let compactVerticalWidth: CGFloat = 58

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 忽略 SIGPIPE：向刚退出的 ACP 子进程管道写 stdin 时应收到 EPIPE 错误而非终止整个应用
        signal(SIGPIPE, SIG_IGN)
        NSApp.setActivationPolicy(.accessory)

        store = StageStore()
        store.workspaceRectProvider = { [weak self] in
            self?.remainingWorkspaceRect() ?? (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        }
        store.isPanelVisibleProvider = { [weak self] in
            self?.hudPanel?.isVisible ?? true
        }
        updateChecker.onStateChanged = { [weak self] _ in
            guard let self else { return }
            self.statusMenu = self.makeStatusMenu()
        }
        store.onDockLayoutChanged = { [weak self] in
            self?.applyDockLayout(animated: true)
        }
        store.onMenuBarTitleUpdated = { [weak self] text in
            self?.updateMenuBarTitle(text)
        }
        store.onDidSwitchApp = { [weak self] in
            guard let self else { return }
            // 切到别的应用了：速览浮层不该留在新应用上面
            self.dismissAgentOverview(keepingDock: true)
            if !self.store.dockPosition.isEdgeDocked && !self.store.isPinned {
                self.hidePanel()
            }
        }
        store.onTooltipChanged = { [weak self] tip in
            self?.tooltipController.update(with: tip)
        }
        store.onOpenACPWorkspace = { [weak self] in
            self?.openACPWorkspaceWindow()
        }
        store.onHideACPWorkspace = { [weak self] in
            self?.hideACPWorkspaceWindow()
        }
        store.onOpenAgentMail = { [weak self] focus in
            self?.openAgentMailWindow(focus: focus)
        }
        store.onMailUnreadCountChanged = { [weak self] in
            guard let self else { return }
            self.statusMenu = self.makeStatusMenu()
        }
        store.onAppearanceChanged = { [weak self] in
            self?.applyAppearance()
        }
        store.onHotKeysChanged = { [weak self] in
            self?.handleHotKeysChanged()
        }
        // 方向键快速切换：「弹出」模式的停靠栏平时藏着，预览态期间临时显示，预览结束后恢复原状
        store.onQuickSwitchPreviewChanged = { [weak self] target in
            self?.handleQuickSwitchPreviewChanged(target != nil)
        }
        store.onRunningDrawerToggle = { [weak self] open in
            if open {
                self?.showRunningDrawer()
            } else {
                self?.collapseRunningDrawer()
            }
        }
        // 抽屉的内容（数量 / 筛选 / 异屏状态）一变就重新贴合停靠栏
        runningDrawerObservation = store.objectWillChange.sink { [weak self] _ in
            self?.scheduleRunningDrawerRelayout()
            self?.scheduleAgentOverviewRelayout()
        }
        store.onSwitchTransition = { [weak self] request, switching in
            guard let self else {
                switching(nil)
                return
            }
            self.transitionController.perform(request, switching: switching)
        }
        store.onMemoryAlertChanged = { [weak self] alert in
            self?.updateMemoryAlertPanel(with: alert)
        }
        // store 在回调前已经把要选中的 Tab 写好，这里只需要把偏好设置窗口打开 / 提到前面
        store.onOpenAgentSignalSettings = { [weak self] in
            self?.openSettingsWindow()
        }
        // 用户切到「小人拉幕」后在后台预热截屏所需的 ShareableContent（未授权时什么都不做，不弹授权框）；
        // 启动时的那次切换由下面的延迟预热负责，这里跳过订阅时的首个值
        transitionStyleObservation = store.$switchTransitionStyle.dropFirst().sink { [weak self] style in
            if style == .mascotPull {
                self?.transitionController.prewarmIfNeeded()
            }
        }

        setupHUDPanel()
        transitionController.anchorWindow = hudPanel
        transitionController.workspaceRectProvider = { [weak self] in
            self?.remainingWorkspaceRect() ?? (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        }
        transitionController.targetWindowFrameProvider = { bundleID in
            WindowController.frontmostWindowFrame(for: bundleID)
        }
        // 工作区上露着本应用自己的普通层级窗口（ACP 工作台、偏好设置）时不能用截屏过场：
        // 它们会被从截图里排除，快照里只剩背后的桌面。停靠栏 / 抽屉 / 气泡都在 .floating 及以上，不受影响。
        // 只看「确实露在最前面」的情况：StageBar 处于激活状态时它的窗口才压在其它应用之上；
        // 切到原生应用后 StageBar 失活、ACP 窗口被目标应用盖住，之后的切换照常可以截屏。
        transitionController.isWorkspaceCoveredByOwnWindow = {
            guard NSApp.isActive else { return false }
            return NSApp.windows.contains { window in
                window.isVisible && window.level.rawValue < NSWindow.Level.floating.rawValue
            }
        }
        // 刚在「系统设置」里授权屏幕录制、且当前用的是「小人拉幕」：立即预热，
        // 免得第一次切换因 SCShareableContent 冷加载超出 80ms 预算而跳过过场（启动时已授权的情况由下面的延迟预热负责）
        screenCapturePermissionObservation = store.$hasScreenCapturePermission
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] granted in
                guard granted, let self, self.store.switchTransitionStyle == .mascotPull else { return }
                self.transitionController.prewarmIfNeeded()
            }
        applyAppearance()
        setupMainMenu()
        setupStatusBarItem()
        setupHotKeys()
        setupLocalKeyMonitor()

        // 启动 5 秒后静默检查更新，此后常驻每 1 小时（及休眠唤醒满 1 小时）自动静默检查一次，失败不打扰用户
        updateChecker.scheduleAutomaticCheckIfDue()
        if store.switchTransitionStyle == .mascotPull {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.transitionController.prewarmIfNeeded()
            }
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.store.switchTransitionStyle == .mascotPull {
                    self.transitionController.invalidateShareableContentCacheAndPrewarm()
                }
                guard self.store.dockPosition.isEdgeDocked else { return }
                self.applyDockLayout(animated: false)
            }
        }
        wakeTransitionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.store.refreshScreenCapturePermission()
                if self.store.switchTransitionStyle == .mascotPull {
                    self.transitionController.invalidateShareableContentCacheAndPrewarm()
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.applyDockLayout(animated: false)
            self.showPanel(anchorToStatusBar: true)
            if self.store.sameSpaceMode && self.store.hasAccessibilityPermission {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.store.realignAllVisibleApps()
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        updateChecker.stopAutomaticChecks()
        store?.persistUsageNow()
        store?.shutdownAllACPSessions()
        store?.shutdownAgentSignals()
        store?.shutdownAgentMCPServer()
        store?.stopArrowQuickSwitch()
        HotKeyManager.shared.unregisterAll()
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = wakeTransitionObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        removeRunningDrawerDismissMonitors()
        removeAgentOverviewDismissMonitors()
    }

    // MARK: - Appearance (跟随系统 / 浅色 / 深色)

    /// 外观模式 → `NSAppearance`：`.system` 为 `nil`（跟随系统），其余为对应的 Aqua / DarkAqua。
    private func applyAppearance() {
        guard let store else { return }
        let appearance = store.appearanceMode.nsAppearance

        // 应用级：右键菜单、NSOpenPanel 等系统面板以及之后新建的窗口统一跟随
        NSApp.appearance = appearance
        // 窗口级：同步到 HUDPanel、全桌面运行中抽屉、切换过场遮罩、ACP 工作台、添加应用窗口、偏好设置窗口与悬浮气泡面板
        hudPanel?.appearance = appearance
        runningDrawerPanel?.appearance = appearance
        agentOverviewPanel?.appearance = appearance
        memoryAlertPanel?.appearance = appearance
        transitionController.appearance = appearance
        acpWorkspaceWindow?.appearance = appearance
        agentMailWindow?.appearance = appearance
        addAppWindow?.appearance = appearance
        settingsWindow?.appearance = appearance
        tooltipController.appearance = appearance
    }

    // MARK: - Geometry (Dock Strip + Remaining Workspace)

    private func activeScreen() -> NSScreen {
        if let winScreen = hudPanel?.screen, hudPanel.isVisible {
            return winScreen
        }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.screens.first(where: { $0.frame.origin == .zero })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    private func verticalEdgeWidth() -> CGFloat {
        store.isCompactEdge ? compactVerticalWidth : expandedVerticalWidth
    }

    private func horizontalEdgeHeight() -> CGFloat {
        store.isCompactEdge ? compactHorizontalHeight : expandedHorizontalHeight
    }

    private func frameForCurrentDockPosition(on screen: NSScreen, anchorToStatusBar: Bool) -> NSRect {
        let visible = screen.visibleFrame
        switch store.dockPosition {
        case .left:
            let w = verticalEdgeWidth()
            return NSRect(
                x: visible.minX + edgeMargin,
                y: visible.minY + edgeMargin,
                width: w,
                height: max(300, visible.height - edgeMargin * 2)
            )
        case .right:
            let w = verticalEdgeWidth()
            return NSRect(
                x: visible.maxX - edgeMargin - w,
                y: visible.minY + edgeMargin,
                width: w,
                height: max(300, visible.height - edgeMargin * 2)
            )
        case .top:
            let h = horizontalEdgeHeight()
            return NSRect(
                x: visible.minX + edgeMargin,
                y: visible.maxY - edgeMargin - h,
                width: max(480, visible.width - edgeMargin * 2),
                height: h
            )
        case .bottom:
            let h = horizontalEdgeHeight()
            return NSRect(
                x: visible.minX + edgeMargin,
                y: visible.minY + edgeMargin,
                width: max(480, visible.width - edgeMargin * 2),
                height: h
            )
        case .popover:
            let origin = computePopoverOrigin(anchorToStatusBar: anchorToStatusBar)
            return NSRect(origin: origin, size: popoverSize)
        }
    }

    /// Exact AppKit screen rectangle remaining after reserving StageBar's docked edge strip.
    private func remainingWorkspaceRect() -> NSRect {
        let screen = activeScreen()
        let visible = screen.visibleFrame
        let isDockedAndVisible = store.dockPosition.isEdgeDocked && (hudPanel?.isVisible ?? true)
        guard isDockedAndVisible else {
            return visible
        }

        switch store.dockPosition {
        case .left:
            let w = verticalEdgeWidth()
            let insetLeft = edgeMargin + w + stageGap
            return NSRect(
                x: visible.minX + insetLeft,
                y: visible.minY + edgeMargin,
                width: max(420, visible.width - insetLeft - edgeMargin),
                height: max(300, visible.height - edgeMargin * 2)
            )
        case .right:
            let w = verticalEdgeWidth()
            let insetRight = edgeMargin + w + stageGap
            return NSRect(
                x: visible.minX + edgeMargin,
                y: visible.minY + edgeMargin,
                width: max(420, visible.width - insetRight - edgeMargin),
                height: max(300, visible.height - edgeMargin * 2)
            )
        case .top:
            let h = horizontalEdgeHeight()
            let insetTop = edgeMargin + h + stageGap
            return NSRect(
                x: visible.minX + edgeMargin,
                y: visible.minY + edgeMargin,
                width: max(420, visible.width - edgeMargin * 2),
                height: max(300, visible.height - insetTop - edgeMargin)
            )
        case .bottom:
            let h = horizontalEdgeHeight()
            let insetBottom = edgeMargin + h + stageGap
            return NSRect(
                x: visible.minX + edgeMargin,
                y: visible.minY + insetBottom,
                width: max(420, visible.width - edgeMargin * 2),
                height: max(300, visible.height - insetBottom - edgeMargin)
            )
        case .popover:
            return visible
        }
    }

    // MARK: - HUD Panel

    private func setupHUDPanel() {
        let panel = HUDPanel(
            contentRect: NSRect(origin: .zero, size: popoverSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.delegate = self
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let rootView = MonitorPanelView(
            store: store,
            onOpenAddApp: { [weak self] in self?.openAddAppWindow() },
            onHidePanel: { [weak self] in self?.hidePanel() },
            onOpenAgentOverview: { [weak self] in self?.toggleAgentOverview() },
            onOpenSettings: { [weak self] in self?.openSettingsWindow() },
            onQuitStageBar: { NSApp.terminate(nil) }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: popoverSize)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView

        self.hudPanel = panel
    }

    private func applyDockLayout(animated: Bool) {
        guard let panel = hudPanel else { return }
        tooltipController.update(with: nil)

        let isEdge = store.dockPosition.isEdgeDocked
        panel.isMovableByWindowBackground = !isEdge
        panel.becomesKeyOnlyIfNeeded = isEdge

        let screen = activeScreen()
        let targetFrame = frameForCurrentDockPosition(on: screen, anchorToStatusBar: true)
        let workspaceRect = remainingWorkspaceRect()
        let shouldAnimate = animated
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && panel.isVisible

        if shouldAnimate {
            // 使用非阻塞的 NSAnimationContext 并发驱动停靠栏与协作台窗口缩放，
            // 避免 AppKit `setFrame(..., animate: true)` 阻塞主 RunLoop 拖慢外部前台窗口的 AX 同步伸缩。
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(targetFrame, display: true)
                if let acpWin = acpWorkspaceWindow, acpWin.isVisible {
                    acpWin.animator().setFrame(workspaceRect, display: true)
                }
                if let collabWin = agentMailWindow, collabWin.isVisible {
                    collabWin.animator().setFrame(workspaceRect, display: true)
                }
            }
        } else {
            panel.setFrame(targetFrame, display: true)
            if let acpWin = acpWorkspaceWindow, acpWin.isVisible {
                acpWin.setFrame(workspaceRect, display: true)
            }
            if let collabWin = agentMailWindow, collabWin.isVisible {
                collabWin.setFrame(workspaceRect, display: true)
            }
        }

        if isEdge {
            panel.orderFrontRegardless()
        } else {
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
        }

        if let setWin = settingsWindow, setWin.isVisible {
            clampWindowInsideWorkspace(setWin, workspace: workspaceRect, animated: shouldAnimate)
        }
        if let addWin = addAppWindow, addWin.isVisible {
            clampWindowInsideWorkspace(addWin, workspace: workspaceRect, animated: shouldAnimate)
        }

        if store.isRunningDrawerOpen {
            if isEdge {
                // 等停靠栏自身的尺寸动画结束，再让抽屉贴到新位置
                if animated {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                        self?.layoutRunningDrawer()
                    }
                } else {
                    layoutRunningDrawer()
                }
            } else {
                // 折叠入口只存在于边缘停靠栏上
                collapseRunningDrawer()
            }
        }

        if isAgentOverviewOpen {
            relayoutAgentOverview(afterDockAnimation: animated)
        }

        if let alert = store.activeMemoryAlert {
            if animated {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    self?.layoutMemoryAlertPanel(for: alert)
                }
            } else {
                layoutMemoryAlertPanel(for: alert)
            }
        }
    }

    private func showPanel(anchorToStatusBar: Bool) {
        guard let panel = hudPanel else { return }
        // 用户主动呼出：之后不再因为「预览结束」而收回去
        wasPanelRevealedForQuickSwitch = false
        store.resetSelection()
        store.refreshSpaceStatuses()
        store.triggerImmediateSample()

        let screen = activeScreen()
        if store.dockPosition.isEdgeDocked {
            let frame = frameForCurrentDockPosition(on: screen, anchorToStatusBar: false)
            panel.setFrame(frame, display: true)
            panel.orderFrontRegardless()
        } else {
            if !(store.isPinned && hasCustomPinnedOrigin) {
                let frame = frameForCurrentDockPosition(on: screen, anchorToStatusBar: anchorToStatusBar)
                panel.setFrame(frame, display: true)
            }
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
        }
        store.monitoringContextDidChange()
    }

    private func hidePanel() {
        tooltipController.update(with: nil)
        // 停靠栏隐藏时速览浮层与抽屉随之收起（入口都在停靠栏上）
        dismissAgentOverview(keepingDock: true)
        collapseRunningDrawer()
        hudPanel?.orderOut(nil)
        store.monitoringContextDidChange()
    }

    private func togglePanel(anchorToStatusBar: Bool) {
        if let panel = hudPanel, panel.isVisible {
            hidePanel()
        } else {
            showPanel(anchorToStatusBar: anchorToStatusBar)
        }
    }

    // MARK: - 方向键快速切换（松开即切）

    /// 预览态期间停靠栏是不是被临时显示出来的；预览结束后据此收回去。
    private var wasPanelRevealedForQuickSwitch = false

    private func handleQuickSwitchPreviewChanged(_ isPreviewing: Bool) {
        if isPreviewing {
            dismissAgentOverview()
            revealPanelForQuickSwitch()
        } else {
            restorePanelAfterQuickSwitch()
        }
    }

    /// 停靠栏藏着（「弹出」模式被收起）而用户按了修饰键 + 方向键：把它显示出来，好让用户看见高亮。
    /// 与 `showPanel` 的区别是不激活 StageBar——焦点留在当前应用上，松开修饰键后照常切过去。
    private func revealPanelForQuickSwitch() {
        guard let panel = hudPanel, !panel.isVisible else { return }
        wasPanelRevealedForQuickSwitch = true
        tooltipController.update(with: nil)
        store.refreshSpaceStatuses(triggerAXProbe: false)
        store.triggerImmediateSample()

        if !(store.isPinned && hasCustomPinnedOrigin) {
            let frame = frameForCurrentDockPosition(on: activeScreen(), anchorToStatusBar: true)
            panel.setFrame(frame, display: false)
        }
        panel.orderFrontRegardless()
        store.monitoringContextDidChange()
    }

    /// 预览结束（松开修饰键、按 Esc、换方案、换了舞台）：只在「确实是预览期间临时显示的」情况下收回去。
    /// 预览期间用户把停靠方式改成了贴边的话，贴边栏本来就常驻，不动它。
    private func restorePanelAfterQuickSwitch() {
        guard wasPanelRevealedForQuickSwitch else { return }
        wasPanelRevealedForQuickSwitch = false
        guard let panel = hudPanel, !store.dockPosition.isEdgeDocked else { return }
        panel.orderOut(nil)
        store.monitoringContextDidChange()
    }

    private func computePopoverOrigin(anchorToStatusBar: Bool) -> NSPoint {
        if anchorToStatusBar,
           let button = statusItem?.button,
           let buttonWindow = button.window {
            let buttonRect = buttonWindow.frame
            let screen = buttonWindow.screen ?? NSScreen.main ?? NSScreen.screens[0]
            let visible = screen.visibleFrame

            var x = buttonRect.midX - popoverSize.width / 2.0
            x = min(max(x, visible.minX + 10), visible.maxX - popoverSize.width - 10)

            let y = min(buttonRect.minY - popoverSize.height - 6, visible.maxY - popoverSize.height - 6)
            return NSPoint(x: x.rounded(), y: max(visible.minY + 10, y.rounded()))
        }

        let screen = activeScreen()
        let visible = screen.visibleFrame
        let x = visible.midX - popoverSize.width / 2.0
        let y = visible.midY - popoverSize.height / 2.0 + 40
        return NSPoint(x: x.rounded(), y: max(visible.minY + 20, y.rounded()))
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === hudPanel else { return }
        tooltipController.update(with: nil)
        // 速览浮层接着成为 key 窗口：那不是「点到别处」，停靠栏先留着（浮层收起时再按原规则处理）
        if isAgentOverviewOpen { return }
        if store.dockPosition.isEdgeDocked || store.isPinned { return }
        if let addWin = addAppWindow, addWin.isVisible { return }
        hidePanel()
    }

    func windowDidMove(_ notification: Notification) {
        guard (notification.object as? NSWindow) === hudPanel else { return }
        if !store.dockPosition.isEdgeDocked && store.isPinned {
            hasCustomPinnedOrigin = true
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === acpWorkspaceWindow {
            hideACPWorkspaceWindow()
            return false
        }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === agentMailWindow {
            store.setCollabWindowOpen(false)
        }
    }

    func windowDidMiniaturize(_ notification: Notification) {
        if (notification.object as? NSWindow) === agentMailWindow {
            store.setCollabWindowOpen(false)
        }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        if (notification.object as? NSWindow) === agentMailWindow {
            store.setCollabWindowOpen(true)
        }
    }

    // MARK: - Native ACP Workspace Window

    private func openACPWorkspaceWindow() {
        // ACP 已整合进统一「AI 协作台」单窗口的「ACP 会话」页签：不再另弹第二窗口，避免来回切换与遗漏权限审批
        if let pendingApproval = store.acpSessions.first(where: { $0.runState == .needsApproval }) {
            store.activeACPSessionID = pendingApproval.id
        }
        store.pendingMailWindowMode = .acp
        openAgentMailWindow(focus: nil)
    }

    private func hideACPWorkspaceWindow() {
        if let collabWin = agentMailWindow, collabWin.isVisible, store.isACPWorkspaceVisible {
            collabWin.orderOut(nil)
            store.setCollabWindowOpen(false)
        }
        guard let window = acpWorkspaceWindow, window.isVisible else {
            store.isACPWorkspaceVisible = false
            return
        }
        let generation = nextACPWindowFadeGeneration()
        store.isACPWorkspaceVisible = false

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = acpWindowFadeDuration
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak window] in
            MainActor.assumeIsolated {
                // 淡出途中又重新打开：这里早已过期，不再把窗口隐藏
                guard let self, self.acpWindowFadeGeneration == generation else { return }
                window?.orderOut(nil)
                window?.alphaValue = 1
            }
        })
    }

    private func animateACPWorkspaceWindow(_ window: NSWindow, toAlpha alpha: CGFloat, generation: UInt64) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = acpWindowFadeDuration
            window.animator().alphaValue = alpha
        }, completionHandler: { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, self.acpWindowFadeGeneration == generation else { return }
                window?.alphaValue = alpha
            }
        })
    }

    /// 系统开启「减弱动态效果」时不做淡入淡出。
    private var acpWindowFadeDuration: TimeInterval {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.14
    }

    private func nextACPWindowFadeGeneration() -> UInt64 {
        acpWindowFadeGeneration &+= 1
        return acpWindowFadeGeneration
    }

    // MARK: - Menu Bar Status Item

    private func loadMenuBarIcon() -> NSImage? {
        if let url = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            img.size = NSSize(width: 18, height: 18)
            img.isTemplate = true
            return img
        }
        return NSImage(systemSymbolName: "square.stack.3d.up.fill", accessibilityDescription: "StageBar")
    }

    private var statusItemToolTip: String {
        if store.toggleHotKeyEnabled, let badge = store.hotKeyScheme.toggleBadge {
            return "StageBar · 左键显示/隐藏 (\(badge))，右键菜单"
        }
        return "StageBar · 左键显示/隐藏，右键菜单"
    }

    private var togglePanelTitle: String {
        if store.toggleHotKeyEnabled, let badge = store.hotKeyScheme.toggleBadge {
            return "显示 / 隐藏 StageBar (\(badge))"
        }
        return "显示 / 隐藏 StageBar"
    }

    private func setupStatusBarItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = loadMenuBarIcon()
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            button.toolTip = statusItemToolTip
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        statusMenu = makeStatusMenu()
        updateMenuBarTitle(store.compactMenuBarText)
    }

    /// 快捷键徽标随设置变化，因此右键菜单在每次方案变更后重建；更新「阶段」变化（不含下载进度）时也重建。
    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: togglePanelTitle, action: #selector(menuTogglePanel), keyEquivalent: "")
        menu.addItem(withTitle: "打开 ACP AI 工作台", action: #selector(menuOpenACP), keyEquivalent: "")
        let mailTitle = store.totalUnreadMailCount > 0
            ? "打开协作台（\(store.totalUnreadMailCount)）"
            : "打开协作台"
        menu.addItem(withTitle: mailTitle, action: #selector(menuOpenAgentMail), keyEquivalent: "")
        menu.addItem(withTitle: "切换 精简图标 / 展开详情", action: #selector(menuToggleCompact), keyEquivalent: "")
        menu.addItem(withTitle: "立刻整理窗口避让 StageBar", action: #selector(menuRealignAll), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "停靠到：屏幕左侧", action: #selector(menuDockLeft), keyEquivalent: "")
        menu.addItem(withTitle: "停靠到：屏幕右侧", action: #selector(menuDockRight), keyEquivalent: "")
        menu.addItem(withTitle: "停靠到：屏幕顶部", action: #selector(menuDockTop), keyEquivalent: "")
        menu.addItem(withTitle: "停靠到：屏幕底部", action: #selector(menuDockBottom), keyEquivalent: "")
        menu.addItem(withTitle: "切换为：菜单栏弹出模式", action: #selector(menuDockPopover), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "添加常用应用...", action: #selector(menuOpenAddApp), keyEquivalent: "")
        menu.addItem(withTitle: "偏好设置…", action: #selector(menuOpenSettings), keyEquivalent: ",")
        let updateItems = UpdateChecker.updateMenuItems(
            for: updateChecker.state,
            failedUpdate: updateChecker.failedUpdate,
            actions: UpdateMenuActions(
                startUpdate: #selector(menuStartAutoUpdate),
                showProgress: #selector(menuShowUpdateProgress),
                openReleasePage: #selector(menuOpenReleasePage),
                copyUpgradeCommand: #selector(menuCopyUpgradeCommand)
            )
        )
        if !updateItems.isEmpty {
            menu.addItem(.separator())
            for item in updateItems {
                menu.addItem(item)
            }
        }
        menu.addItem(withTitle: "退出 StageBar", action: #selector(menuQuit), keyEquivalent: "q")

        for item in menu.items where item.action != nil {
            item.target = self
        }
        return menu
    }

    private func updateMenuBarTitle(_ text: String) {
        statusItem?.button?.title = text
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            togglePanel(anchorToStatusBar: true)
        }
    }

    @objc private func menuTogglePanel() { togglePanel(anchorToStatusBar: true) }
    @objc private func menuOpenACP() { store.openDefaultACPWorkspace() }
    @objc private func menuOpenAgentMail() { openAgentMailWindow() }
    @objc private func menuToggleCompact() { store.toggleCompactEdge() }
    @objc private func menuRealignAll() { store.realignAllVisibleApps(force: true) }
    @objc private func menuDockLeft() { store.setDockPosition(.left) }
    @objc private func menuDockRight() { store.setDockPosition(.right) }
    @objc private func menuDockTop() { store.setDockPosition(.top) }
    @objc private func menuDockBottom() { store.setDockPosition(.bottom) }
    @objc private func menuDockPopover() { store.setDockPosition(.popover) }
    @objc private func menuOpenAddApp() { openAddAppWindow() }
    @objc private func menuOpenSettings() { openSettingsWindow() }
    @objc private func menuOpenReleasePage() { updateChecker.openReleasePage() }
    @objc private func menuCopyUpgradeCommand() { updateChecker.copyUpgradeCommand() }
    /// 菜单里的「立即更新」：先唤出偏好设置窗口（能看到下载进度），再开始下载。
    @objc private func menuStartAutoUpdate() {
        openSettingsWindow()
        updateChecker.startAutoUpdate()
    }
    /// 更新进行中 / 更新出错时的菜单条目：点开偏好设置窗口查看进度或原因。
    @objc private func menuShowUpdateProgress() { openSettingsWindow() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    // MARK: - Main Menu (⌘, / ⌘Q / 编辑菜单)

    /// LSUIElement 应用没有默认主菜单：这里补一份最小菜单，既提供「偏好设置… ⌘,」与「退出 ⌘Q」，
    /// 也让文本输入框获得标准的 ⌘C / ⌘V / ⌘X / ⌘A / 撤销重做（AppKit 的编辑快捷键经由主菜单派发）。
    private func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "关于 StageBar",
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        let preferencesItem = appMenu.addItem(
            withTitle: "偏好设置…", action: #selector(menuOpenSettings), keyEquivalent: ","
        )
        preferencesItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 StageBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        // 撤销 / 重做由响应链上的 UndoManager 响应，没有可直接引用的 Swift 方法
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        let closeItem = windowMenu.addItem(
            withTitle: "关闭窗口", action: #selector(menuCloseKeyWindow), keyEquivalent: "w"
        )
        closeItem.target = self
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    /// ⌘W：关闭当前 Key 窗口。各窗口均为 `isReleasedWhenClosed = false`，关闭不会退出应用；
    /// HUD 面板只隐藏，其余窗口走 `performClose` 以复用红绿灯按钮的关闭语义（如更新 ACP 可见状态）。
    @objc private func menuCloseKeyWindow() {
        guard let window = NSApp.keyWindow else { return }
        if window === hudPanel {
            hidePanel()
        } else {
            window.performClose(nil)
        }
    }

    // MARK: - Agent Mail Window

    /// `focus` 非空时窗口选中它的项目并落到那个角色上（收件箱 / 发信）。
    private func openAgentMailWindow(focus: MailFocusRequest? = nil) {
        tooltipController.update(with: nil)
        // 浮层开着会成为 key 窗口，压住邮局窗口的焦点：先收
        dismissAgentOverview()
        store.refreshAgentMailSnapshot()

        if let existing = agentMailWindow {
            existing.appearance = store.appearanceMode.nsAppearance
            existing.setFrame(remainingWorkspaceRect(), display: true)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            store.setCollabWindowOpen(true)
            publishMailFocus(focus)
            return
        }

        let hosting = NSHostingController(rootView: AgentMailWindowView(store: store))
        let window = NSWindow(contentViewController: hosting)
        window.delegate = self
        window.title = "StageBar · 协作台"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.collectionBehavior = [.moveToActiveSpace]
        window.appearance = store.appearanceMode.nsAppearance
        window.minSize = NSSize(width: 820, height: 540)
        window.setFrame(remainingWorkspaceRect(), display: true)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.agentMailWindow = window
        store.setCollabWindowOpen(true)
        publishMailFocus(focus)
    }

    /// 定位请求在窗口已经到前台之后再发布：窗口已存在时视图不会再次 `onAppear`，只靠 `pendingMailFocus` 的变化来响应。
    private func publishMailFocus(_ focus: MailFocusRequest?) {
        guard focus != nil else { return }
        store.requestMailFocus(focus)
    }

    // MARK: - Preferences Window (⌘,)

    private func openSettingsWindow() {
        tooltipController.update(with: nil)
        store.refreshLaunchAtLoginStatus()
        store.refreshAccessibilityPermission()

        if let existing = settingsWindow {
            existing.appearance = store.appearanceMode.nsAppearance
            clampWindowInsideWorkspace(existing, workspace: remainingWorkspaceRect(), animated: false)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let hosting = NSHostingController(rootView: SettingsView(store: store, updateChecker: updateChecker))
        let window = NSWindow(contentViewController: hosting)
        window.title = "StageBar 偏好设置"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.collectionBehavior = [.moveToActiveSpace]
        window.appearance = store.appearanceMode.nsAppearance
        window.minSize = NSSize(width: 660, height: 540)
        window.setContentSize(NSSize(width: 700, height: 620))
        centerWindowInsideWorkspace(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        settingsWindow = window
    }

    // MARK: - Add App Window

    private func openAddAppWindow() {
        tooltipController.update(with: nil)
        if let existing = addAppWindow, existing.isVisible {
            clampWindowInsideWorkspace(existing, workspace: remainingWorkspaceRect(), animated: false)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let hosting = NSHostingController(rootView: AddAppSheet(store: store))
        let window = NSWindow(contentViewController: hosting)
        window.title = "添加常用应用"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        // 在别的桌面再次打开时把窗口带到当前桌面，而不是滑回它原来所在的桌面
        window.collectionBehavior = [.moveToActiveSpace]
        window.level = .floating
        centerWindowInsideWorkspace(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.addAppWindow = window
    }

    /// 将浮窗/设置窗口居中在 StageBar 以外的剩余工作区（绝不落到停靠栏底下被自己遮住）。
    private func centerWindowInsideWorkspace(_ window: NSWindow) {
        let ws = remainingWorkspaceRect()
        let size = window.frame.size
        let w = min(size.width, ws.width)
        let h = min(size.height, ws.height)
        let x = (ws.midX - w * 0.5).rounded()
        let y = (ws.midY - h * 0.5 + 12).rounded()
        let clampedX = min(max(x, ws.minX), ws.maxX - w)
        let clampedY = min(max(y, ws.minY), ws.maxY - h)
        window.setFrame(NSRect(x: clampedX, y: clampedY, width: w, height: h), display: false)
    }

    /// 当停靠栏展开（58px → 232px）或换边时，把打开的设置/添加窗口推入剩余工作区，防止被 HUDPanel 遮盖。
    private func clampWindowInsideWorkspace(_ window: NSWindow, workspace ws: NSRect, animated: Bool) {
        var frame = window.frame
        if frame.width > ws.width { frame.size.width = ws.width }
        if frame.height > ws.height { frame.size.height = ws.height }
        if frame.minX < ws.minX { frame.origin.x = ws.minX + 8 }
        if frame.maxX > ws.maxX { frame.origin.x = max(ws.minX, ws.maxX - frame.width - 8) }
        if frame.minY < ws.minY { frame.origin.y = ws.minY + 8 }
        if frame.maxY > ws.maxY { frame.origin.y = max(ws.minY, ws.maxY - frame.height - 8) }
        if frame != window.frame {
            window.setFrame(frame, display: true, animate: animated)
        }
    }

    // MARK: - Running Apps Drawer（全桌面运行中 · 未接管应用）

    private func showRunningDrawer() {
        guard store.dockPosition.isEdgeDocked, let hud = hudPanel, hud.isVisible else {
            // 折叠入口只存在于边缘停靠栏上：让状态与实际保持一致
            if store.isRunningDrawerOpen {
                store.isRunningDrawerOpen = false
            }
            return
        }

        tooltipController.update(with: nil)
        // 两个面板互斥：点开抽屉时速览浮层收起（反过来的那一半在 showAgentOverview 里）
        dismissAgentOverview()

        let panel: RunningAppsDrawerPanel
        if let existing = runningDrawerPanel {
            panel = existing
        } else {
            panel = makeRunningDrawerPanel()
            runningDrawerPanel = panel
        }

        layoutRunningDrawer()
        animateRunningDrawerIn(panel)
        installRunningDrawerDismissMonitors()

        // 刷新列表 / 采样与 Space 细节（AX 探测只在展开期间进行）；内容变化后会自动重新贴合
        store.refreshSpaceStatuses()
        store.triggerImmediateSample()
    }

    private func makeRunningDrawerPanel() -> RunningAppsDrawerPanel {
        let panel = RunningAppsDrawerPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: RunningDrawerMetrics.width, height: 200)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // 层级与 Space 行为和 HUDPanel 一致：所有桌面可见、可浮在全屏应用之上
        panel.level = hudPanel.level
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.appearance = store.appearanceMode.nsAppearance

        let hosting = NSHostingView(rootView: drawerRootView(width: RunningDrawerMetrics.width, maxGridHeight: RunningDrawerMetrics.emptyHeight))
        panel.contentView = hosting
        runningDrawerHosting = hosting
        return panel
    }

    private func drawerRootView(width: CGFloat, maxGridHeight: CGFloat) -> RunningDrawerView {
        RunningDrawerView(
            store: store,
            width: width,
            maxGridHeight: maxGridHeight,
            onClose: { [weak self] in self?.collapseRunningDrawer() }
        )
    }

    /// 让抽屉贴合停靠栏（定位规则见 `RunningDrawerMetrics.placement`）。
    /// 抽屉尺寸由同一组常量与 store 的可见条目数直接算出，与 SwiftUI 内容严格一致。
    private func layoutRunningDrawer() {
        guard let panel = runningDrawerPanel, let hud = hudPanel,
              store.isRunningDrawerOpen, store.dockPosition.isEdgeDocked else { return }

        let placement = RunningDrawerMetrics.placement(
            dock: store.dockPosition,
            hudFrame: hud.frame,
            visible: (hud.screen ?? activeScreen()).visibleFrame,
            visibleCount: store.visibleRunningDrawerApps.count
        )

        // 仅当可用宽度 / 高度变化时才重建根视图（例如切换精简 / 展开、换了屏幕）
        if let hosting = runningDrawerHosting,
           hosting.rootView.width != placement.width || hosting.rootView.maxGridHeight != placement.maxGridHeight {
            hosting.rootView = drawerRootView(width: placement.width, maxGridHeight: placement.maxGridHeight)
        }

        if panel.frame != placement.frame {
            panel.setFrame(placement.frame, display: true)
        }
    }

    /// 从停靠栏一侧滑出并淡入。滑动过程尺寸不变，内容不会在动画里重新排版。
    private func animateRunningDrawerIn(_ panel: RunningAppsDrawerPanel) {
        let finalFrame = panel.frame
        var start = finalFrame
        switch store.dockPosition {
        case .left: start.origin.x -= 14
        case .right: start.origin.x += 14
        case .top: start.origin.y += 14
        case .bottom: start.origin.y -= 14
        case .popover: break
        }

        panel.alphaValue = 0
        panel.setFrame(start, display: false)
        // 成为 key 窗口以接收 Esc；nonactivating 面板不会激活应用，菜单栏与前台应用保持不变
        panel.makeKeyAndOrderFront(nil)

        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            panel.animator().alphaValue = 1
            panel.animator().setFrame(finalFrame, display: true)
        }
    }

    private func collapseRunningDrawer() {
        guard store.isRunningDrawerOpen || runningDrawerPanel?.isVisible == true else { return }

        removeRunningDrawerDismissMonitors()
        runningDrawerPanel?.orderOut(nil)
        if store.isRunningDrawerOpen {
            // 触发 onRunningDrawerToggle，它会再次进来并在这里的 guard 处直接返回
            store.isRunningDrawerOpen = false
        }
    }

    /// 抽屉展开期间，内容一变（应用启动 / 退出 / 接管、筛选、异屏状态）就重新贴合。
    private func scheduleRunningDrawerRelayout() {
        guard store.isRunningDrawerOpen, !isRunningDrawerRelayoutPending else { return }
        isRunningDrawerRelayoutPending = true
        // objectWillChange 早于实际变更：推到下一个 runloop 再按新状态计算
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isRunningDrawerRelayoutPending = false
            self.layoutRunningDrawer()
        }
    }

    /// 点击抽屉外部即收起：
    /// - 其它应用里的点击经全局监听器（一定是抽屉之外）；
    /// - 本应用窗口里的点击经本地监听器；停靠栏上的折叠入口自身除外，由入口切换开合。
    private func installRunningDrawerDismissMonitors() {
        guard runningDrawerDismissMonitors.isEmpty else { return }

        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

        let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            DispatchQueue.main.async { self?.collapseRunningDrawer() }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, self.store.isRunningDrawerOpen else { return event }
            // 右键菜单（含子菜单）开在菜单层级的窗口里：点选菜单项是「在抽屉上操作」，不能当成点击抽屉外部
            if let window = event.window, window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                return event
            }
            if event.window === self.runningDrawerPanel { return event }
            if event.window === self.hudPanel, RunningDrawerEntryRegion.RegionView.contains(event) { return event }
            self.collapseRunningDrawer()
            return event
        }
        runningDrawerDismissMonitors = [global, local].compactMap { $0 }
    }

    private func removeRunningDrawerDismissMonitors() {
        for monitor in runningDrawerDismissMonitors {
            NSEvent.removeMonitor(monitor)
        }
        runningDrawerDismissMonitors = []
    }

    // MARK: - AI 协作速览浮层（停靠栏邮局按钮左键）

    private var isAgentOverviewOpen: Bool {
        agentOverviewPanel?.isVisible == true
    }

    /// 邮局按钮左键：浮层开着就收起，否则打开。
    private func toggleAgentOverview() {
        if isAgentOverviewOpen {
            dismissAgentOverview()
            return
        }
        // 这一下点击在鼠标按下时已被「点击外部」监听收起过（按钮动作要到松开才触发）：不再重新打开。
        // 判定在 AgentOverviewToggle.isSameClick（时间 + 鼠标位置）；记录只用一次，取出来就清掉。
        let dismissedAt = agentOverviewDismissedAt
        let dismissedAtPoint = agentOverviewDismissedAtPoint
        agentOverviewDismissedAt = nil
        if AgentOverviewToggle.isSameClick(dismissedAt: dismissedAt, dismissedAtPoint: dismissedAtPoint,
                                           now: Date(), mouse: NSEvent.mouseLocation) {
            return
        }
        showAgentOverview()
    }

    private func showAgentOverview() {
        guard let hud = hudPanel, hud.isVisible else { return }
        tooltipController.update(with: nil)
        // 两个面板互斥（反过来的那一半在 showRunningDrawer 里）
        collapseRunningDrawer()
        store.refreshAgentMailSnapshot()

        let panel: AgentOverviewPanel
        if let existing = agentOverviewPanel {
            panel = existing
        } else {
            panel = makeAgentOverviewPanel()
            agentOverviewPanel = panel
        }
        panel.appearance = store.appearanceMode.nsAppearance
        agentOverviewAnchor = NSEvent.mouseLocation
        agentOverviewRoleCount = -1
        refreshAgentOverviewContent()

        let finalFrame = layoutAgentOverview()
        animateAgentOverviewIn(panel, to: finalFrame)
        installAgentOverviewDismissMonitors()
    }

    private func makeAgentOverviewPanel() -> AgentOverviewPanel {
        let panel = AgentOverviewPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: AgentOverviewMetrics.width, height: 200)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // 层级与 Space 行为和 HUDPanel 一致：所有桌面可见、可浮在全屏应用之上
        panel.level = hudPanel.level
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let hosting = NSHostingView(rootView: agentOverviewRootView())
        panel.contentView = hosting
        agentOverviewHosting = hosting
        return panel
    }

    private func agentOverviewRootView() -> AgentCollaborationOverviewView {
        AgentCollaborationOverviewView(
            store: store,
            onClose: { [weak self] in self?.dismissAgentOverview() },
            onOpenMailWindow: { [weak self] focus in
                // openAgentMailWindow 自己会先收浮层
                self?.openAgentMailWindow(focus: focus)
            }
        )
    }

    /// 角色数变了才重建根视图（面板高度跟着角色数走）；未读数、活跃状态由视图观察 store 自己更新。
    private func refreshAgentOverviewContent() {
        guard let hosting = agentOverviewHosting else { return }
        let roleCount = store.agentOverviewProject?.roles.count ?? 0
        if roleCount != agentOverviewRoleCount {
            agentOverviewRoleCount = roleCount
            hosting.rootView = agentOverviewRootView()
        }
    }

    /// 让浮层贴着停靠栏、挨着邮局按钮，返回最终位置。
    @discardableResult
    private func layoutAgentOverview() -> NSRect {
        guard let panel = agentOverviewPanel else { return .zero }
        let size = NSSize(
            width: AgentOverviewMetrics.width,
            height: AgentOverviewMetrics.height(roleCount: max(0, agentOverviewRoleCount))
        )
        agentOverviewHosting?.frame = NSRect(origin: .zero, size: size)
        let frame = AgentOverviewMetrics.frame(
            dock: store.dockPosition,
            hudFrame: hudPanel?.frame ?? .zero,
            anchor: agentOverviewAnchor,
            visible: (hudPanel?.screen ?? activeScreen()).visibleFrame,
            size: size
        )
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
        return frame
    }

    /// 从停靠栏一侧滑出并淡入。尺寸在动画前就定好，内容不会在动画里重新排版。
    private func animateAgentOverviewIn(_ panel: AgentOverviewPanel, to finalFrame: NSRect) {
        var start = finalFrame
        switch store.dockPosition {
        case .left: start.origin.x -= 12
        case .right: start.origin.x += 12
        case .top, .popover: start.origin.y += 12
        case .bottom: start.origin.y -= 12
        }

        panel.alphaValue = 0
        panel.setFrame(start, display: false)
        // 先 orderFront 再交出 key：停靠栏失去 key 时 windowDidResignKey 要靠 isVisible 认出「浮层开着」
        panel.orderFront(nil)
        // 成为 key 窗口以接收 Esc；nonactivating 面板不会激活应用，前台应用与菜单栏保持不变
        panel.makeKeyAndOrderFront(nil)

        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            panel.animator().alphaValue = 1
            panel.animator().setFrame(finalFrame, display: true)
        }
        // 窗口透明度的 animator() 动画在系统高负载时可能整段不推进：到点兜底复位，别留下一个看不见的 key 窗口
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak panel] in
            if let panel, panel.isVisible, panel.alphaValue < 1 {
                panel.alphaValue = 1
            }
        }
    }

    /// - Parameter keepingDock: 调用方自己就要把停靠栏收起（`hidePanel`、切应用）时传 true，这里不绕回去。
    private func dismissAgentOverview(keepingDock: Bool = false) {
        guard isAgentOverviewOpen else { return }
        removeAgentOverviewDismissMonitors()
        agentOverviewPanel?.orderOut(nil)
        let fromDockClick = agentOverviewDismissedByDockClick
        agentOverviewDismissedByDockClick = false
        guard !keepingDock else { return }
        guard !store.dockPosition.isEdgeDocked, !store.isPinned,
              hudPanel?.isVisible == true, addAppWindow?.isVisible != true else { return }
        if fromDockClick {
            // 这一下点在停靠栏自己身上（再点一次邮局按钮、或点了某个应用）：停靠栏留着接住这次点击，
            // 并重新成为 key 窗口，之后点到别处照常由 windowDidResignKey 收起
            hudPanel?.makeKey()
        } else if hudPanel?.isKeyWindow != true {
            // 「弹出」模式下停靠栏本来会在失去 key 时收起，刚才因为浮层开着才留着；现在补上那一步
            hidePanel()
        }
    }

    /// 浮层开着时 store 一变（新角色注册、切了项目）就按新的角色数重新贴合。
    private func scheduleAgentOverviewRelayout() {
        guard isAgentOverviewOpen, !agentOverviewRelayoutPending else { return }
        agentOverviewRelayoutPending = true
        // objectWillChange 早于实际变更：推到下一个 runloop 再按新状态计算
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.agentOverviewRelayoutPending = false
            guard self.isAgentOverviewOpen else { return }
            self.refreshAgentOverviewContent()
            self.layoutAgentOverview()
        }
    }

    private func relayoutAgentOverview(afterDockAnimation animated: Bool) {
        if animated {
            // 等停靠栏自身的尺寸动画结束，再让浮层贴到新位置
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self, self.isAgentOverviewOpen else { return }
                self.layoutAgentOverview()
            }
        } else {
            layoutAgentOverview()
        }
    }

    /// 点击浮层外部即收起（与抽屉同一套做法）：
    /// - 其它应用里的点击经全局监听器（一定是浮层之外）；
    /// - 本应用窗口里的点击经本地监听器，事件原样放行；浮层自身与菜单层级的窗口除外。
    private func installAgentOverviewDismissMonitors() {
        guard agentOverviewDismissMonitors.isEmpty else { return }

        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

        let global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            DispatchQueue.main.async { self?.dismissAgentOverview() }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, self.isAgentOverviewOpen else { return event }
            // 下拉菜单 / 右键菜单开在菜单层级的窗口里：点选菜单项是「在浮层上操作」，不能当成点击外部
            if let window = event.window, window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue {
                return event
            }
            if event.window === self.agentOverviewPanel { return event }
            // 记下时刻和位置：如果点的是邮局按钮自己，松开时触发的按钮动作就知道这是「收起」而不是「打开」
            self.agentOverviewDismissedAt = Date()
            self.agentOverviewDismissedAtPoint = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            self.agentOverviewDismissedByDockClick = (event.window === self.hudPanel)
            self.dismissAgentOverview()
            return event
        }
        agentOverviewDismissMonitors = [global, local].compactMap { $0 }
    }

    private func removeAgentOverviewDismissMonitors() {
        for monitor in agentOverviewDismissMonitors {
            NSEvent.removeMonitor(monitor)
        }
        agentOverviewDismissMonitors = []
    }

    // MARK: - High-Memory Mascot Alert Panel（高内存小人贴边提醒浮窗）

    private func updateMemoryAlertPanel(with alert: MemoryAlertInfo?) {
        guard let alert else {
            hideMemoryAlertPanel()
            return
        }

        let card = MemoryAlertCardView(
            alert: alert,
            onRestart: { [weak self] in
                self?.store.politeRestartForMemoryRelief(alert)
            },
            onSnooze: { [weak self] in
                self?.store.snoozeMemoryAlert(minutes: 30)
            },
            onDismiss: { [weak self] in
                self?.store.dismissMemoryAlert()
            }
        )

        let wasVisible = memoryAlertPanel?.isVisible == true
        let panel: NSPanel
        if let existing = memoryAlertPanel {
            panel = existing
            memoryAlertHosting?.rootView = card
        } else {
            panel = NSPanel(
                contentRect: NSRect(origin: .zero, size: MemoryAlertMetrics.size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = hudPanel?.level ?? .floating
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.becomesKeyOnlyIfNeeded = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.appearance = store.appearanceMode.nsAppearance

            let hosting = NSHostingView(rootView: card)
            hosting.frame = NSRect(origin: .zero, size: MemoryAlertMetrics.size)
            panel.contentView = hosting
            self.memoryAlertHosting = hosting
            self.memoryAlertPanel = panel
        }

        layoutMemoryAlertPanel(for: alert)

        if !wasVisible {
            let finalFrame = panel.frame
            var start = finalFrame
            switch store.dockPosition {
            case .left: start.origin.x -= 16
            case .right: start.origin.x += 16
            case .top: start.origin.y += 16
            case .bottom, .popover: start.origin.y -= 16
            }
            panel.alphaValue = 0
            panel.setFrame(start, display: false)
            panel.orderFrontRegardless()
            let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.22
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(finalFrame, display: true)
            }
        } else {
            panel.orderFrontRegardless()
        }
    }

    private func layoutMemoryAlertPanel(for _: MemoryAlertInfo) {
        guard let panel = memoryAlertPanel else { return }
        let screen = hudPanel?.screen ?? activeScreen()
        let hudVisibleFrame = (hudPanel?.isVisible == true && store.dockPosition.isEdgeDocked) ? hudPanel?.frame : nil
        let targetFrame = MemoryAlertMetrics.panelFrame(
            dock: store.dockPosition,
            hudFrame: hudVisibleFrame,
            visible: screen.visibleFrame
        )
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private func hideMemoryAlertPanel() {
        guard let panel = memoryAlertPanel, panel.isVisible else { return }
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self, weak panel] in
            MainActor.assumeIsolated {
                guard let self, self.store.activeMemoryAlert == nil else { return }
                panel?.orderOut(nil)
                panel?.alphaValue = 1
            }
        })
    }

    // MARK: - Hotkeys & Local Keyboard Navigation

    private func setupHotKeys() {
        HotKeyManager.shared.configure(
            scheme: store.hotKeyScheme,
            toggleEnabled: store.toggleHotKeyEnabled,
            arrowQuickSwitch: store.arrowQuickSwitchScheme,
            onSelectSlot: { [weak self] slotIndex in
                Task { @MainActor [weak self] in
                    self?.store.selectSlot(slotIndex)
                }
            },
            onToggleSidebar: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.togglePanel(anchorToStatusBar: false)
                }
            },
            onArrowQuickSwitch: { [weak self] key in
                Task { @MainActor [weak self] in
                    self?.store.handleArrowQuickSwitch(key)
                }
            },
            onArrowQuickSwitchCancel: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.store.cancelArrowQuickSwitch()
                }
            }
        )
        reflectHotKeysInUI()
    }

    /// 快捷键方案变更：立即注销旧 HotKey 并按新方案重新注册，旧快捷键即刻失效。
    private func handleHotKeysChanged() {
        HotKeyManager.shared.apply(
            scheme: store.hotKeyScheme,
            toggleEnabled: store.toggleHotKeyEnabled,
            arrowQuickSwitch: store.arrowQuickSwitchScheme
        )
        reflectHotKeysInUI()
    }

    private func reflectHotKeysInUI() {
        let failed = HotKeyManager.shared.failedHotKeys
        store.hotKeyConflictMessage = failed.isEmpty
            ? nil
            : "以下快捷键未能注册（可能已被其它应用占用）：\(failed.joined(separator: "、"))"

        statusMenu = makeStatusMenu()
        statusItem?.button?.toolTip = statusItemToolTip
    }

    private func setupLocalKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }

            // 抽屉展开时它是 key 窗口（nonactivating 面板：不激活应用）：Esc 收起，其余按键原样放行
            if let drawer = self.runningDrawerPanel, drawer.isVisible,
               event.window === drawer || drawer.isKeyWindow {
                if event.keyCode == 53 { // Escape
                    self.collapseRunningDrawer()
                    return nil
                }
                return event
            }

            // 速览浮层同理
            if let overview = self.agentOverviewPanel, overview.isVisible,
               event.window === overview || overview.isKeyWindow {
                if event.keyCode == 53 { // Escape
                    self.dismissAgentOverview()
                    return nil
                }
                return event
            }

            guard let panel = self.hudPanel,
                  panel.isVisible,
                  panel.isKeyWindow else {
                return event
            }

            let isTypingInTextField = panel.firstResponder is NSTextView

            switch event.keyCode {
            case 53: // Escape
                if !self.store.dockPosition.isEdgeDocked {
                    self.hidePanel()
                    return nil
                }
                return event
            case 125: // Down Arrow
                self.store.moveSelection(by: 1)
                return nil
            case 126: // Up Arrow
                self.store.moveSelection(by: -1)
                return nil
            case 36, 76: // Return / Enter
                self.store.selectHighlighted()
                return nil
            default:
                if !isTypingInTextField,
                   event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                   let chars = event.charactersIgnoringModifiers,
                   let digit = Int(chars),
                   digit >= 1 && digit <= 9 {
                    self.store.selectDisplayed(at: digit - 1)
                    return nil
                }
                return event
            }
        }
    }
}

@main
struct StageBarMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
