import AppKit
import ScreenCaptureKit

/// 一次应用切换的过场请求。
struct SwitchTransitionRequest {
    let app: ManagedApp
    let spaceStatus: AppSpaceStatus
    let isFrontmost: Bool
    let style: SwitchTransitionStyle
    let showsAppIcon: Bool

    /// 两种情况不做过场：目标已是前台应用且不在原生全屏（画面本来就不会变化），
    /// 或目标在其它桌面（系统会播放滑屏动画，遮罩只会碍事）。
    var shouldSkip: Bool {
        style == .none
            || spaceStatus == .onOtherSpace
            || (isFrontmost && spaceStatus != .inNativeFullScreen)
    }
}

/// 切换应用时盖在剩余工作区上的过场遮罩。结构与 `FloatingTooltipController` 一致：一块常驻复用的无边框面板。
///
/// - `frostedPulse`：闪过一层半透明材质（可选居中显示目标图标），不触发任何系统授权。
/// - `snapshotCrossfade`：先用 ScreenCaptureKit 截取剩余工作区的当前画面，盖住切换过程后再淡出；
///   未授权、截屏失败或超时（80ms）时直接放行切换，不弹授权框。
///
/// 任何一次过场最晚 0.45 秒结束：挂起的任务与回调都带 `generation`，新的切换会立即中断上一次。
@MainActor
final class TransitionOverlayController {
    // 时序（秒）
    private static let frostedAlpha: CGFloat = 0.55
    private static let frostedFadeInDuration: TimeInterval = 0.05
    /// 等待 `switchTo` 回调的最长时间，到点就退场
    private static let frostedHoldMaxDuration: TimeInterval = 0.09
    private static let frostedFadeOutDuration: TimeInterval = 0.14
    /// 截屏预算：超过就直接切换
    private static let captureBudget: TimeInterval = 0.08
    private static let snapshotFadeOutDuration: TimeInterval = 0.18
    private static let reducedMotionFadeOutDuration: TimeInterval = 0.08
    /// 保底：任何异常下遮罩都会在这段时间内撤掉
    private static let maxDuration: TimeInterval = 0.45
    private static let iconSide: CGFloat = 52
    private static let cornerRadius: CGFloat = 12
    private static let shareableContentMaxAge: TimeInterval = 5

    /// 单次过场的进行时状态。
    @MainActor
    private final class TransitionRun {
        let generation: UInt64
        let startedAt = Date()
        var isSnapshot = false
        private(set) var isSwitchStarted = false
        private(set) var isFadeOutStarted = false
        private let switching: (_ onActivated: (() -> Void)?) -> Void

        init(generation: UInt64, switching: @escaping (_ onActivated: (() -> Void)?) -> Void) {
            self.generation = generation
            self.switching = switching
        }

        /// 应用切换必须真的发生：不论卡在哪一步，保底超时也会把它发出去，且只发一次。
        func startSwitch(_ onActivated: (() -> Void)?) {
            guard !isSwitchStarted else { return }
            isSwitchStarted = true
            switching(onActivated)
        }

        func markFadeOutStarted() -> Bool {
            guard !isFadeOutStarted else { return false }
            isFadeOutStarted = true
            return true
        }
    }

    /// 跟随应用外观设置（`nil` = 跟随系统）。
    var appearance: NSAppearance? {
        didSet {
            panel?.appearance = appearance
        }
    }
    /// 停靠栏窗口：可见时遮罩排在它下面，保证绝不盖住 StageBar 停靠栏。
    weak var anchorWindow: NSWindow?
    var workspaceRectProvider: (() -> NSRect)?
    /// 停靠位置决定截屏淡出时的位移方向。
    var dockPosition: DockPosition = .left
    /// 工作区上是否露着本应用自己的普通层级窗口（ACP 工作台、偏好设置等），由 `AppDelegate` 判断。
    /// 截屏会排除 StageBar 的全部窗口，这类窗口背后的桌面就会被截进快照、切换瞬间画面跳变——此时改用毛玻璃。
    var isWorkspaceCoveredByOwnWindow: (() -> Bool)?

    private var panel: NSPanel?
    private let containerView = NSView(frame: .zero)
    private let effectView = TransitionEffectView()
    private let snapshotView = NSImageView()
    private let iconView = NSImageView()
    private var run: TransitionRun?
    private var generation: UInt64 = 0
    private var watchdogWork: DispatchWorkItem?
    private var switchFallbackWork: DispatchWorkItem?
    private var fadeOutFallbackWork: DispatchWorkItem?
    private var shareableContent: SCShareableContent?
    private var shareableContentDate = Date.distantPast

    // MARK: - Public

    /// 开始一次过场。`switching` 负责真正切换，保证恰好调用一次：跳过时立即调用；
    /// 否则在遮罩就位后调用，并通过 `onActivated` 在目标应用激活（及首次窗口贴合）后通知遮罩退场。
    func perform(_ request: SwitchTransitionRequest, switching: @escaping (_ onActivated: (() -> Void)?) -> Void) {
        cancelCurrent()
        generation &+= 1
        guard !request.shouldSkip else {
            switching(nil)
            return
        }

        let run = TransitionRun(generation: generation, switching: switching)
        self.run = run

        let watchdog = DispatchWorkItem { [weak self] in self?.forceFinish(run) }
        watchdogWork = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxDuration, execute: watchdog)

        // 未授权屏幕录制、或工作区上盖着本应用自己的窗口时，自动退回毛玻璃，不弹系统权限框
        if Self.canUseSnapshot(
            style: request.style,
            isGranted: ScreenCapturePermission.isGranted,
            isWorkspaceCoveredByOwnWindow: isWorkspaceCoveredByOwnWindow?() == true
        ) {
            refreshShareableContentInBackgroundIfStale()
            beginSnapshotCrossfade(run: run)
        } else {
            beginFrostedPulse(request, run: run)
        }
    }

    /// 这次能否走截屏：需要用户选了「截屏交叉淡出」、屏幕录制已授权，且工作区上没有盖着本应用自己的窗口
    /// （从 ACP 工作台切到原生应用时，ACP 窗口会被从截图里排除，快照里只剩它背后的桌面）。
    static func canUseSnapshot(style: SwitchTransitionStyle, isGranted: Bool, isWorkspaceCoveredByOwnWindow: Bool) -> Bool {
        style == .snapshotCrossfade && isGranted && !isWorkspaceCoveredByOwnWindow
    }

    /// 在后台预热 `SCShareableContent`：它比截图本身慢得多，首次获取常常超出 80ms 的截屏预算。
    /// 只在已授权时取，不会触发授权弹窗；未授权时什么都不做。
    func prewarmIfNeeded() {
        guard ScreenCapturePermission.isGranted else { return }
        Task { [weak self] in
            _ = await self?.refreshShareableContent()
        }
    }

    // MARK: - Frosted Pulse（轻量毛玻璃）

    private func beginFrostedPulse(_ request: SwitchTransitionRequest, run: TransitionRun) {
        guard let rect = workspaceRect() else {
            run.startSwitch(nil)
            teardown(run)
            return
        }

        let panel = overlayPanel()
        snapshotView.isHidden = true
        snapshotView.image = nil
        effectView.isHidden = false
        iconView.isHidden = !request.showsAppIcon
        iconView.image = request.showsAppIcon ? request.app.icon : nil

        panel.alphaValue = 0
        showOverlay(in: rect)
        animateAlpha(of: panel, to: Self.frostedAlpha, duration: Self.reducesMotion ? 0 : Self.frostedFadeInDuration)

        run.startSwitch { [weak self] in self?.beginFadeOut(run) }
        // `openApplication` 的回调迟迟不到（应用冷启动、被系统拦截）时，最多等这么久就退场
        scheduleFadeOutFallback(for: run, after: Self.frostedHoldMaxDuration)
    }

    // MARK: - Snapshot Crossfade（截屏交叉淡出）

    private func beginSnapshotCrossfade(run: TransitionRun) {
        guard let rect = workspaceRect() else {
            run.startSwitch(nil)
            teardown(run)
            return
        }

        // 截屏保底：超过预算还没拿到画面就直接切换，不让过场拖慢切换
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, self.run === run else { return }
            self.run?.startSwitch(nil)
            self.teardown(run)
        }
        switchFallbackWork = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureBudget, execute: fallback)

        Task { [weak self] in
            guard let self else { return }
            let image = await self.captureWorkspace(in: rect)
            // 预算已过（保底已放行切换）或已有更新的过场：丢弃这张截图
            guard self.run === run, !run.isSwitchStarted else { return }
            self.switchFallbackWork?.cancel()
            self.switchFallbackWork = nil
            guard let image else {
                run.startSwitch(nil)
                self.teardown(run)
                return
            }
            self.revealSnapshot(image, in: rect, run: run)
        }
    }

    private func revealSnapshot(_ image: CGImage, in rect: NSRect, run: TransitionRun) {
        run.isSnapshot = true

        let panel = overlayPanel()
        effectView.isHidden = true
        iconView.isHidden = true
        snapshotView.isHidden = false
        snapshotView.image = NSImage(cgImage: image, size: rect.size)

        panel.alphaValue = 1
        showOverlay(in: rect)

        run.startSwitch { [weak self] in self?.beginFadeOut(run) }
        // 冷启动时 `openApplication` 的回调可能很久才到：最晚在这一刻开始淡出，才能赶在保底超时前撤掉
        scheduleFadeOutFallback(for: run, after: Self.maxDuration - Self.snapshotFadeOutDuration - 0.03)
    }

    /// 截取 `rect` 区域的当前画面，排除 StageBar 自己的全部窗口。任何一步失败都返回 nil，由调用方直接放行切换。
    private func captureWorkspace(in rect: NSRect) async -> CGImage? {
        guard let screen = Self.screen(containing: rect), let displayID = screen.displayID else { return nil }
        guard let content = await currentShareableContent(),
              let display = content.displays.first(where: { $0.displayID == displayID }) else {
            shareableContent = nil
            return nil
        }

        // 优先按应用排除：之后新建的 StageBar 窗口也不会被截进来
        let filter: SCContentFilter
        if let ownApplication = content.applications.first(where: { $0.processID == getpid() }) {
            filter = SCContentFilter(display: display, excludingApplications: [ownApplication], exceptingWindows: [])
        } else {
            filter = SCContentFilter(
                display: display,
                excludingWindows: content.windows.filter { $0.owningApplication?.processID == getpid() }
            )
        }

        // `sourceRect` 是显示器左上角原点、单位为点；AppKit 的全局坐标是左下角原点
        let displayFrame = screen.frame
        let scale = screen.backingScaleFactor
        let sourceRect = CGRect(
            x: rect.minX - displayFrame.minX,
            y: displayFrame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        ).intersection(CGRect(origin: .zero, size: displayFrame.size))
        guard sourceRect.width > 1, sourceRect.height > 1 else { return nil }

        let configuration = SCStreamConfiguration()
        configuration.sourceRect = sourceRect
        configuration.width = max(1, Int((sourceRect.width * scale).rounded()))
        configuration.height = max(1, Int((sourceRect.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.captureResolution = .best

        do {
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        } catch {
            // 用旧的显示器 / 应用列表截图失败：作废缓存，下次重新获取
            shareableContent = nil
            return nil
        }
    }

    private func currentShareableContent() async -> SCShareableContent? {
        if let shareableContent {
            return shareableContent
        }
        return await refreshShareableContent()
    }

    private func refreshShareableContent() async -> SCShareableContent? {
        guard ScreenCapturePermission.isGranted, let content = try? await SCShareableContent.current else {
            return nil
        }
        shareableContent = content
        shareableContentDate = Date()
        return content
    }

    /// 缓存超过 5 秒就在后台换新（显示器 / 应用列表可能变化），不阻塞当前这一次。
    private func refreshShareableContentInBackgroundIfStale() {
        guard shareableContent != nil,
              Date().timeIntervalSince(shareableContentDate) >= Self.shareableContentMaxAge else { return }
        Task { [weak self] in
            _ = await self?.refreshShareableContent()
        }
    }

    // MARK: - Fade Out & Teardown

    private func beginFadeOut(_ run: TransitionRun) {
        guard self.run === run, run.markFadeOutStarted() else { return }
        fadeOutFallbackWork?.cancel()
        fadeOutFallbackWork = nil
        guard let panel else {
            teardown(run)
            return
        }

        // 系统开启「减弱动态效果」：取消位移，改用极速纯透明度淡出
        let reduceMotion = Self.reducesMotion
        let duration: TimeInterval
        if reduceMotion {
            duration = Self.reducedMotionFadeOutDuration
        } else {
            duration = run.isSnapshot ? Self.snapshotFadeOutDuration : Self.frostedFadeOutDuration
        }
        var targetFrame = panel.frame
        if run.isSnapshot, !reduceMotion {
            let shift = Self.snapshotShift(for: dockPosition)
            targetFrame.origin = NSPoint(x: targetFrame.minX + shift.x, y: targetFrame.minY + shift.y)
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
            if targetFrame != panel.frame {
                panel.animator().setFrame(targetFrame, display: false)
            }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                self?.teardown(run)
            }
        })
    }

    /// 保底：不论卡在哪一步，到点都把应用切换发出去、把遮罩撤掉并释放图像，绝不卡屏。
    private func forceFinish(_ run: TransitionRun) {
        guard self.run === run else { return }
        run.startSwitch(nil)
        teardown(run)
    }

    private func teardown(_ run: TransitionRun) {
        guard self.run === run else { return }
        cancelPendingWorks()
        self.run = nil
        dismissOverlay()
        refreshShareableContentInBackgroundIfStale()
    }

    /// 新的切换立即中断上一次：挂起的任务作废、遮罩撤掉。
    private func cancelCurrent() {
        guard run != nil else { return }
        cancelPendingWorks()
        run = nil
        dismissOverlay()
    }

    private func dismissOverlay() {
        panel?.orderOut(nil)
        panel?.alphaValue = 1
        snapshotView.image = nil
        iconView.image = nil
    }

    private func cancelPendingWorks() {
        watchdogWork?.cancel()
        watchdogWork = nil
        switchFallbackWork?.cancel()
        switchFallbackWork = nil
        fadeOutFallbackWork?.cancel()
        fadeOutFallbackWork = nil
    }

    private func scheduleFadeOutFallback(for run: TransitionRun, after delay: TimeInterval) {
        let latestStart = max(Date(), run.startedAt.addingTimeInterval(delay))
        let work = DispatchWorkItem { [weak self] in self?.beginFadeOut(run) }
        fadeOutFallbackWork?.cancel()
        fadeOutFallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + latestStart.timeIntervalSinceNow, execute: work)
    }

    // MARK: - Panel

    private static var reducesMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func workspaceRect() -> NSRect? {
        guard let rect = workspaceRectProvider?(), rect.width > 1, rect.height > 1 else { return nil }
        return rect
    }

    private static func screen(containing rect: NSRect) -> NSScreen? {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first { NSMouseInRect(center, $0.frame, false) }
            ?? NSScreen.screens.first { $0.frame.intersects(rect) }
    }

    /// 截屏淡出时遮罩朝远离停靠栏的方向轻移 10pt；弹出模式下向上。
    private static func snapshotShift(for dock: DockPosition) -> NSPoint {
        switch dock {
        case .left: return NSPoint(x: 10, y: 0)
        case .right: return NSPoint(x: -10, y: 0)
        case .top: return NSPoint(x: 0, y: -10)
        case .bottom, .popover: return NSPoint(x: 0, y: 10)
        }
    }

    private func overlayPanel() -> NSPanel {
        if let panel {
            return panel
        }
        let panel = makePanel()
        self.panel = panel
        return panel
    }

    /// 把遮罩贴到 `rect` 上并显示在停靠栏之下。
    private func showOverlay(in rect: NSRect) {
        let panel = overlayPanel()
        panel.setFrame(rect, display: false)
        containerView.frame = NSRect(origin: .zero, size: rect.size)
        effectView.frame = containerView.bounds
        snapshotView.frame = containerView.bounds
        iconView.frame = NSRect(
            x: (rect.width - Self.iconSide) / 2,
            y: (rect.height - Self.iconSide) / 2,
            width: Self.iconSide,
            height: Self.iconSide
        )

        if let anchorWindow, anchorWindow.isVisible {
            panel.order(.below, relativeTo: anchorWindow.windowNumber)
        } else {
            panel.orderFrontRegardless()
        }
    }

    private func animateAlpha(of panel: NSPanel, to alpha: CGFloat, duration: TimeInterval) {
        guard duration > 0 else {
            panel.alphaValue = alpha
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            panel.animator().alphaValue = alpha
        }
    }

    private func makePanel() -> NSPanel {
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerCurve = .continuous
        effectView.layer?.cornerRadius = Self.cornerRadius
        effectView.layer?.masksToBounds = true

        // 截到的画面与遮罩同尺寸，按轴独立缩放即可严丝合缝地铺满
        snapshotView.imageScaling = .scaleAxesIndependently

        iconView.imageScaling = .scaleProportionallyUpOrDown
        let iconShadow = NSShadow()
        iconShadow.shadowBlurRadius = 10
        iconShadow.shadowOffset = NSSize(width: 0, height: -3)
        iconShadow.shadowColor = NSColor.shadowColor.withAlphaComponent(0.5)
        iconView.shadow = iconShadow

        containerView.addSubview(effectView)
        containerView.addSubview(snapshotView)
        containerView.addSubview(iconView)

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.appearance = appearance
        panel.contentView = containerView
        return panel
    }
}

/// 遮罩的毛玻璃层：深色外观用 `.hudWindow`，浅色外观用更明亮的 `.menu`（与停靠栏的材质规则一致）。
private final class TransitionEffectView: NSVisualEffectView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMaterial()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateMaterial()
    }

    private func updateMaterial() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        material = isDark ? .hudWindow : .menu
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
