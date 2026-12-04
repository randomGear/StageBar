import AppKit
import SwiftUI

final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class FloatingTooltipController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<FloatingTooltipBubbleView>?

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
    private var acpWorkspaceWindow: NSWindow?
    private var addAppWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var keyMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var hasCustomPinnedOrigin: Bool = false

    private let popoverSize = NSSize(width: 420, height: 530)
    private let edgeMargin: CGFloat = 6
    private let stageGap: CGFloat = 6
    private let expandedHorizontalHeight: CGFloat = 58
    private let compactHorizontalHeight: CGFloat = 48
    private let expandedVerticalWidth: CGFloat = 232
    private let compactVerticalWidth: CGFloat = 58

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        store = StageStore()
        store.workspaceRectProvider = { [weak self] in
            self?.remainingWorkspaceRect() ?? (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        }
        store.onDockLayoutChanged = { [weak self] in
            self?.applyDockLayout(animated: true)
        }
        store.onMenuBarTitleUpdated = { [weak self] text in
            self?.updateMenuBarTitle(text)
        }
        store.onDidSwitchApp = { [weak self] in
            guard let self else { return }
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

        setupHUDPanel()
        setupStatusBarItem()
        setupHotKeys()
        setupLocalKeyMonitor()

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.store.dockPosition.isEdgeDocked else { return }
                self.applyDockLayout(animated: false)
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
        store?.persistUsageNow()
        store?.shutdownAllACPSessions()
        HotKeyManager.shared.unregisterAll()
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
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
        panel.setFrame(targetFrame, display: true, animate: animated)

        if isEdge {
            panel.orderFrontRegardless()
        } else {
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
        }

        if let acpWin = acpWorkspaceWindow, acpWin.isVisible {
            acpWin.setFrame(remainingWorkspaceRect(), display: true, animate: animated)
        }
    }

    private func showPanel(anchorToStatusBar: Bool) {
        guard let panel = hudPanel else { return }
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
    }

    private func hidePanel() {
        tooltipController.update(with: nil)
        hudPanel?.orderOut(nil)
    }

    private func togglePanel(anchorToStatusBar: Bool) {
        if let panel = hudPanel, panel.isVisible {
            hidePanel()
        } else {
            showPanel(anchorToStatusBar: anchorToStatusBar)
        }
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

    // MARK: - Native ACP Workspace Window

    private func openACPWorkspaceWindow() {
        tooltipController.update(with: nil)
        let targetRect = remainingWorkspaceRect()

        if let existing = acpWorkspaceWindow {
            existing.setFrame(targetRect, display: true)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            store.isACPWorkspaceVisible = true
            return
        }

        let hosting = NSHostingController(rootView: ACPWorkspaceView(store: store))
        let window = NSWindow(contentViewController: hosting)
        window.delegate = self
        window.title = "StageBar · ACP AI 工作台"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.minSize = NSSize(width: 680, height: 480)
        window.setFrame(targetRect, display: true)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()

        self.acpWorkspaceWindow = window
        store.isACPWorkspaceVisible = true
    }

    private func hideACPWorkspaceWindow() {
        acpWorkspaceWindow?.orderOut(nil)
        store.isACPWorkspaceVisible = false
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

    private func setupStatusBarItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = loadMenuBarIcon()
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            button.toolTip = "StageBar · 左键显示/隐藏 (⌥`)，右键菜单"
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        let menu = NSMenu()
        menu.addItem(withTitle: "显示 / 隐藏 StageBar (⌥`)", action: #selector(menuTogglePanel), keyEquivalent: "")
        menu.addItem(withTitle: "打开 ACP AI 工作台", action: #selector(menuOpenACP), keyEquivalent: "")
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
        menu.addItem(withTitle: "退出 StageBar", action: #selector(menuQuit), keyEquivalent: "q")

        for item in menu.items where item.action != nil {
            item.target = self
        }
        self.statusMenu = menu

        updateMenuBarTitle(store.compactMenuBarText)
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
    @objc private func menuToggleCompact() { store.toggleCompactEdge() }
    @objc private func menuRealignAll() { store.realignAllVisibleApps() }
    @objc private func menuDockLeft() { store.setDockPosition(.left) }
    @objc private func menuDockRight() { store.setDockPosition(.right) }
    @objc private func menuDockTop() { store.setDockPosition(.top) }
    @objc private func menuDockBottom() { store.setDockPosition(.bottom) }
    @objc private func menuDockPopover() { store.setDockPosition(.popover) }
    @objc private func menuOpenAddApp() { openAddAppWindow() }
    @objc private func menuQuit() { NSApp.terminate(nil) }

    // MARK: - Add App Window

    private func openAddAppWindow() {
        tooltipController.update(with: nil)
        if let existing = addAppWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let hosting = NSHostingController(rootView: AddAppSheet(store: store))
        let window = NSWindow(contentViewController: hosting)
        window.title = "添加常用应用"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.addAppWindow = window
    }

    // MARK: - Hotkeys & Local Keyboard Navigation

    private func setupHotKeys() {
        HotKeyManager.shared.register(
            onSelectSlot: { [weak self] slotIndex in
                Task { @MainActor [weak self] in
                    self?.store.selectSlot(slotIndex)
                }
            },
            onToggleSidebar: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.togglePanel(anchorToStatusBar: false)
                }
            }
        )
    }

    private func setupLocalKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  let panel = self.hudPanel,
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
