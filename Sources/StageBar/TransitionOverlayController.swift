import AppKit
import OSLog
import QuartzCore
import ScreenCaptureKit

/// 一次应用切换的过场请求。
struct SwitchTransitionRequest {
    let app: ManagedApp
    let spaceStatus: AppSpaceStatus
    let isFrontmost: Bool
    let style: SwitchTransitionStyle
    /// 播放速度倍率（`0.5` 最慢 ~ `2.0` 最快，默认 `1.0`）。
    let speed: Double
    /// 停靠栏所在屏幕边：停靠在右侧时自动镜像小人从右往左拖入，其余方向从左往右拖入。
    let dockPosition: DockPosition

    init(
        app: ManagedApp,
        spaceStatus: AppSpaceStatus,
        isFrontmost: Bool,
        style: SwitchTransitionStyle,
        speed: Double = 1.0,
        dockPosition: DockPosition = .left
    ) {
        self.app = app
        self.spaceStatus = spaceStatus
        self.isFrontmost = isFrontmost
        self.style = style
        self.speed = min(2.0, max(0.5, speed))
        self.dockPosition = dockPosition
    }

    /// 两种情况不做过场：目标已是前台应用且不在原生全屏（画面本来就不会变化），
    /// 或目标在其它桌面（系统会播放滑屏动画，遮罩只会碍事）。
    var shouldSkip: Bool {
        style == .none
            || spaceStatus == .onOtherSpace
            || (isFrontmost && spaceStatus != .inNativeFullScreen)
    }
}

/// 切换应用时盖在工作区上的过场遮罩。结构与 `FloatingTooltipController` 一致：一块常驻复用的无边框面板。
///
/// - `focusGlow`（窗口聚焦微光）：免权限、零切换延迟。目标应用就位后，沿其前台窗口真实外框短暂亮起一圈强调色微光并柔和散去，不遮挡内容。
/// - `mascotPull`（小人拖入）：需要屏幕录制权限；未授权、目标尚未启动、或工作区上盖着 StageBar 自身窗口时自动退回 `focusGlow`，不弹授权框。
///   流程：先截取当前画面 A 盖住工作区 → **等遮罩真正上屏** → 戴着星标蓝帽的 StageBar 小人从左边缘探头抓边 →
///   幕后切换并贴合目标应用 B → 排除 StageBar 自身穿透截出已就位的画面 B → 小人切到冒汗发力姿态（`MascotDrag.png`），
///   双手锁在幕布右侧拉杆上把 B 从左往右拖满工作区 → 落位后小人在右侧弹回、抬手擦汗（`MascotWipe1.png`）再甩汗开心退场（`MascotWipe2.png`），
///   遮罩柔和抹平撤出，底层真 B 原位无缝接管。
///
/// 任何一次过场都会在看门狗上限内强制收尾；所有挂起的任务与回调均校验 `self.run === run`，新的切换会立即中断上一次。
@MainActor
final class TransitionOverlayController {
    private static let logger = Logger(subsystem: "com.stagebar.app", category: "Transition")

    // 窗口聚焦微光时序与几何
    private static let focusGlowPadding: CGFloat = 12
    private static let focusGlowCornerRadius: CGFloat = 11
    private static let focusGlowFallbackDelay: TimeInterval = 0.09
    private static let focusGlowInDuration: TimeInterval = 0.06
    private static let focusGlowOutDuration: TimeInterval = 0.24
    private static let focusGlowReducedInDuration: TimeInterval = 0.05
    private static let focusGlowReducedOutDuration: TimeInterval = 0.16
    private static let focusGlowMaxDuration: TimeInterval = 0.65

    // 小人拖入时序与几何（四向自适应）
    /// 截取画面 A 的超时预算：留足冷刷新 `SCShareableContent` 与 Retina 截屏的余量，避免休眠唤醒后误判超时跳过。
    private static let captureABudget: TimeInterval = 0.55
    /// 刚 `orderFront` 的窗口要过几帧才真正上屏（真机实测约 45ms）。
    private static let overlayOnScreenPollInterval: TimeInterval = 1.0 / 120.0
    private static let overlayOnScreenMaxWait: TimeInterval = 0.2
    /// 小人从左边缘探头到抓稳的时长
    private static let mascotPeekDuration: TimeInterval = 0.14
    /// 探头后至少等到这一刻再开拖，让视线先锁定左侧小人（与幕后切 B / 截 B 并行）
    private static let mascotMinPeekHold: TimeInterval = 0.16
    /// `onActivated` 后留给 WindowServer 完成绘制的缓冲
    private static let postActivationPaintDelay: TimeInterval = 0.06
    /// 发出切换后等待并截出图 B 的最长时间：兼容浏览器 / Electron 唤醒与 AX 贴合，快应用不受上限拖慢
    private static let captureBBudget: TimeInterval = 0.85
    /// 新画面 B 从左往右被拖满工作区的时长
    private static let curtainDragDuration: TimeInterval = 0.42
    private static let curtainDimAlpha: CGFloat = 0.24
    /// 落位后小人弹回右侧站定 + 抬手擦汗 + 甩汗开心 + 退场
    private static let mascotWipePopDuration: TimeInterval = 0.11
    private static let mascotWipeHoldDuration: TimeInterval = 0.24
    private static let mascotFlickHoldDuration: TimeInterval = 0.22
    private static let mascotExitDuration: TimeInterval = 0.14
    private static let mascotFallbackFadeDuration: TimeInterval = 0.14
    private static let mascotMaxDuration: TimeInterval = 2.4
    private static let mascotDragFinishWatchdogMargin: TimeInterval = 0.45

    /// 拖入 / 推入方向：完全顺着停靠栏所在的屏幕边缘运动。
    fileprivate enum DragDirection {
        case leftToRight  // 左侧停靠 / 弹出
        case rightToLeft  // 右侧停靠（水平镜像）
        case topToBottom  // 顶部停靠（从上往下拉）
        case bottomToTop  // 底部停靠（从下往上推）

        init(dockPosition: DockPosition) {
            switch dockPosition {
            case .left, .popover: self = .leftToRight
            case .right: self = .rightToLeft
            case .top: self = .topToBottom
            case .bottom: self = .bottomToTop
            }
        }

        var isMirrored: Bool { self == .rightToLeft }
        var isVertical: Bool { self == .topToBottom || self == .bottomToTop }
    }

    private static let mascotSize = NSSize(width: 148, height: 148)
    private static let mascotEdgeInset: CGFloat = 18
    /// `MascotPeek` / `MascotRun` 伸向水平拖入方向的手掌距视图对应边缘的距离
    private static let mascotHandOffsetX: CGFloat = 20
    /// 顶部下拉 / 底部上推时探头露出工作区的高度
    private static let mascotVerticalPeekVisible: CGFloat = 108
    private static let shareableContentMaxAge: TimeInterval = 5

    /// 单次过场的进行时状态。
    @MainActor
    private final class TransitionRun {
        let generation: UInt64
        let targetBundleID: String
        /// 时长缩放因子：`1.0 / speed`（`speed = 2.0` 时时长减半，`speed = 0.5` 时时长翻倍）。
        let durationScale: Double
        /// 顺应停靠方向的拖入 / 推入方向。
        let direction: DragDirection
        var peekStartedAt: Date?
        private(set) var isSwitchStarted = false
        private(set) var hasTriggeredPhase2 = false
        private let switching: (_ onActivated: (() -> Void)?) -> Void

        init(
            generation: UInt64,
            targetBundleID: String,
            speed: Double,
            direction: DragDirection,
            switching: @escaping (_ onActivated: (() -> Void)?) -> Void
        ) {
            self.generation = generation
            self.targetBundleID = targetBundleID
            self.durationScale = 1.0 / min(2.0, max(0.5, speed))
            self.direction = direction
            self.switching = switching
        }

        /// 应用切换必须真的发生：不论卡在哪一步，保底超时也会把它发出去，且只发一次。
        func startSwitch(_ onActivated: (() -> Void)?) {
            guard !isSwitchStarted else { return }
            isSwitchStarted = true
            switching(onActivated)
        }

        func markPhase2Triggered() -> Bool {
            guard !hasTriggeredPhase2 else { return false }
            hasTriggeredPhase2 = true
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
    /// 读取目标应用当前前台窗口的精确 AppKit 坐标（供「窗口聚焦微光」贴合真实窗口外框）。
    var targetWindowFrameProvider: ((String) -> NSRect?)?
    /// 工作区上是否露着本应用自己的普通层级窗口（ACP 工作台、偏好设置等），由 `AppDelegate` 判断。
    /// 截屏会排除 StageBar 的全部窗口，这类窗口背后的桌面就会被截进快照——此时改用窗口聚焦微光。
    var isWorkspaceCoveredByOwnWindow: (() -> Bool)?

    private var panel: NSPanel?

    /// 诊断 / 离线测试用：替换过场读取的系统状态与截图来源。
    struct SystemEnvironment {
        var isScreenCaptureGranted: @MainActor () -> Bool = { ScreenCapturePermission.isGranted }
        var reducesMotion: @MainActor () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    }
    var systemEnvironment = SystemEnvironment()
    var captureOverride: (@MainActor (NSRect) async -> CGImage?)?

    private let containerView = NSView(frame: .zero)
    private let focusGlowView = FocusGlowView(frame: .zero)
    private let snapshotAView = NSImageView()
    private let dimView = NSView(frame: .zero)
    private let curtainContainerView = NSView(frame: .zero)
    private let snapshotBView = NSImageView()
    private let curtainEdgeView = CurtainRightEdgeView(frame: .zero)
    private let mascotView = StageMascotView(frame: .zero)
    private let particleOverlayView = MascotParticleOverlayView(frame: .zero)

    private var run: TransitionRun?
    private var generation: UInt64 = 0
    private var pendingWorks: [DispatchWorkItem] = []
    private var watchdogWork: DispatchWorkItem?
    private var captureBBudgetWork: DispatchWorkItem?
    private var shareableContent: SCShareableContent?
    private var shareableContentDate = Date.distantPast

    // MARK: - Public

    /// 开始一次过场。`switching` 负责真正切换，保证恰好调用一次。
    func perform(_ request: SwitchTransitionRequest, switching: @escaping (_ onActivated: (() -> Void)?) -> Void) {
        cancelCurrent()
        generation &+= 1
        guard !request.shouldSkip else {
            switching(nil)
            return
        }

        let run = TransitionRun(
            generation: generation,
            targetBundleID: request.app.bundleIdentifier,
            speed: request.speed,
            direction: DragDirection(dockPosition: request.dockPosition),
            switching: switching
        )
        self.run = run

        let isGranted = systemEnvironment.isScreenCaptureGranted()
        let isCovered = isWorkspaceCoveredByOwnWindow?() == true
        if Self.canUseMascotPull(
            style: request.style,
            spaceStatus: request.spaceStatus,
            isGranted: isGranted,
            isWorkspaceCoveredByOwnWindow: isCovered
        ) {
            let initialWatchdog = Self.captureABudget + Self.overlayOnScreenMaxWait + Self.captureBBudget
                + (Self.curtainDragDuration + Self.mascotWipePopDuration + Self.mascotWipeHoldDuration + Self.mascotFlickHoldDuration + Self.mascotExitDuration) * run.durationScale
                + Self.mascotDragFinishWatchdogMargin
            scheduleWatchdog(for: run, after: max(Self.mascotMaxDuration, initialWatchdog))
            beginMascotPull(run: run)
        } else {
            if request.style == .mascotPull {
                Self.logger.notice("mascotPull fallback to focusGlow: granted=\(isGranted) covered=\(isCovered) spaceStatus=\(String(describing: request.spaceStatus), privacy: .public)")
            }
            scheduleWatchdog(for: run, after: Self.focusGlowMaxDuration)
            beginFocusGlow(run: run)
        }
    }

    /// 这次能否走「小人拖入」：需要选了该模式、屏幕录制已授权、工作区没被 StageBar 自身窗口遮挡，
    /// 且目标应用已经在运行（冷启动要等应用创建首个窗口，不适合拖入）。
    static func canUseMascotPull(
        style: SwitchTransitionStyle,
        spaceStatus: AppSpaceStatus,
        isGranted: Bool,
        isWorkspaceCoveredByOwnWindow: Bool
    ) -> Bool {
        style == .mascotPull
            && spaceStatus != .notRunning
            && isGranted
            && !isWorkspaceCoveredByOwnWindow
    }

    /// 在后台预热 `SCShareableContent`：它比截图本身慢得多，首次获取常超出截屏预算。
    /// 只在已授权时取，不会触发授权弹窗；未授权时什么都不做。
    func prewarmIfNeeded() {
        guard ScreenCapturePermission.isGranted else { return }
        Task { [weak self] in
            _ = await self?.refreshShareableContent()
        }
    }

    /// 休眠唤醒或显示器拓扑变化后清掉可能过期的 `SCShareableContent` 缓存并后台预热。
    func invalidateShareableContentCacheAndPrewarm() {
        shareableContent = nil
        shareableContentDate = .distantPast
        prewarmIfNeeded()
    }

    func abortForDiagnostics() {
        cancelCurrent()
    }

    // MARK: - Mode 1: Focus Glow（窗口聚焦微光：0ms 切换延迟，免权限）

    private func beginFocusGlow(run: TransitionRun) {
        run.startSwitch { [weak self] in
            self?.presentFocusGlow(for: run)
        }
        scheduleWork(after: Self.focusGlowFallbackDelay) { [weak self] in
            self?.presentFocusGlow(for: run)
        }
    }

    private func presentFocusGlow(for run: TransitionRun) {
        guard self.run === run, run.markPhase2Triggered() else { return }
        guard let targetRect = resolvedFocusFrame(for: run.targetBundleID) else {
            teardown(run)
            return
        }

        let padding = Self.focusGlowPadding
        let panelRect = targetRect.insetBy(dx: -padding, dy: -padding)

        let panel = overlayPanel()
        hideAllStageViews()
        containerView.wantsLayer = true
        containerView.layer?.masksToBounds = false

        focusGlowView.isHidden = false
        focusGlowView.padding = padding
        focusGlowView.cornerRadius = Self.focusGlowCornerRadius
        panel.alphaValue = 1
        showOverlay(in: panelRect)
        focusGlowView.frame = containerView.bounds
        focusGlowView.updatePath()

        let reduceMotion = reducesMotion
        if reduceMotion {
            resetLayer(of: focusGlowView, alpha: 0)
            animateLayer(
                of: focusGlowView,
                toTransform: CATransform3DIdentity,
                toAlpha: 0.85,
                duration: Self.focusGlowReducedInDuration,
                timing: CAMediaTimingFunction(name: .easeOut)
            ) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.run === run else { return }
                    self.animateLayer(
                        of: self.focusGlowView,
                        toTransform: CATransform3DIdentity,
                        toAlpha: 0,
                        duration: Self.focusGlowReducedOutDuration,
                        timing: CAMediaTimingFunction(name: .easeOut)
                    ) { [weak self] in
                        MainActor.assumeIsolated {
                            self?.teardown(run)
                        }
                    }
                }
            }
        } else {
            let startTransform = Self.centeredTransform(view: focusGlowView, scale: 1.006, translation: .zero)
            resetLayer(of: focusGlowView, alpha: 0, transform: startTransform)
            animateLayer(
                of: focusGlowView,
                toTransform: CATransform3DIdentity,
                toAlpha: 1,
                duration: Self.focusGlowInDuration,
                timing: CAMediaTimingFunction(name: .easeOut)
            ) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.run === run else { return }
                    self.animateLayer(
                        of: self.focusGlowView,
                        toTransform: CATransform3DIdentity,
                        toAlpha: 0,
                        duration: Self.focusGlowOutDuration,
                        timing: CAMediaTimingFunction(name: .easeOut)
                    ) { [weak self] in
                        MainActor.assumeIsolated {
                            self?.teardown(run)
                        }
                    }
                }
            }
        }
    }

    private func resolvedFocusFrame(for bundleID: String) -> NSRect? {
        if let frame = targetWindowFrameProvider?(bundleID), frame.width > 40, frame.height > 40 {
            return frame
        }
        return workspaceRect()
    }

    // MARK: - Mode 2: Mascot Drag（小人冒汗左向右拖入 → 抬手擦汗 → 甩汗退场）

    private func beginMascotPull(run: TransitionRun) {
        guard let rect = workspaceRect() else {
            run.startSwitch(nil)
            teardown(run)
            return
        }

        let budgetWork = scheduleWork(after: Self.captureABudget) { [weak self] in
            guard let self, self.run === run, !run.isSwitchStarted else { return }
            Self.logger.notice("captureA timed out after \(Self.captureABudget)s; falling back to focusGlow")
            self.scheduleWatchdog(for: run, after: Self.focusGlowMaxDuration)
            self.beginFocusGlow(run: run)
        }

        Task { [weak self] in
            guard let self else { return }
            let imageA = await self.captureWorkspace(in: rect)
            guard self.run === run, !run.isSwitchStarted else { return }
            budgetWork.cancel()
            guard let imageA else {
                Self.logger.notice("captureA returned nil; falling back to focusGlow")
                self.scheduleWatchdog(for: run, after: Self.focusGlowMaxDuration)
                self.beginFocusGlow(run: run)
                return
            }
            self.lockImageAAndSwitchBehind(imageA, in: rect, run: run)
        }
    }

    private func lockImageAAndSwitchBehind(_ imageA: CGImage, in rect: NSRect, run: TransitionRun) {
        let panel = overlayPanel()
        hideAllStageViews()

        containerView.wantsLayer = true
        containerView.layer?.masksToBounds = true

        snapshotAView.isHidden = false
        snapshotAView.image = NSImage(cgImage: imageA, size: rect.size)
        resetLayer(of: snapshotAView, alpha: 1)

        dimView.isHidden = false
        resetLayer(of: dimView, alpha: 0)

        curtainContainerView.isHidden = true
        snapshotBView.image = nil
        resetLayer(of: curtainContainerView, alpha: 1)
        resetLayer(of: curtainEdgeView, alpha: 1)

        panel.alphaValue = 1
        showOverlay(in: rect)
        layoutStageViews(for: rect.size, direction: run.direction)

        waitForOverlayOnScreen { [weak self] in
            self?.peekAndSwitchBehind(in: rect, run: run)
        }
    }

    /// 等遮罩真正出现在屏幕上（或已等到上限）再执行 `then`。
    /// 注意：`CGWindowListCopyWindowInfo([.optionOnScreenOnly], windowID)` 会忽略 `windowID` 返回全桌面窗口，
    /// 必须按 `kCGWindowNumber` 精确匹配自身 `panel.windowNumber`。
    private func waitForOverlayOnScreen(waited: TimeInterval = 0, then: @escaping @MainActor () -> Void) {
        let listed: Bool
        if let windowNumber = panel?.windowNumber, windowNumber > 0,
           let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] {
            listed = list.contains { ($0[kCGWindowNumber as String] as? Int) == windowNumber }
        } else {
            listed = false
        }
        if listed || waited >= Self.overlayOnScreenMaxWait {
            then()
            return
        }
        scheduleWork(after: Self.overlayOnScreenPollInterval) { [weak self] in
            self?.waitForOverlayOnScreen(waited: waited + Self.overlayOnScreenPollInterval, then: then)
        }
    }

    /// 落位擦汗时小人所处的基准坐标（左→右停在右侧，右→左停在左侧，顶→下停在底边，底→上停在顶边）。
    private func mascotRestingOrigin(for size: NSSize, direction: DragDirection) -> NSPoint {
        let midX = ((size.width - Self.mascotSize.width) / 2).rounded()
        let midY = ((size.height - Self.mascotSize.height) / 2).rounded()
        switch direction {
        case .leftToRight:
            return NSPoint(x: (size.width - Self.mascotSize.width - Self.mascotEdgeInset).rounded(), y: midY)
        case .rightToLeft:
            return NSPoint(x: Self.mascotEdgeInset, y: midY)
        case .topToBottom:
            return NSPoint(x: midX, y: Self.mascotEdgeInset)
        case .bottomToTop:
            return NSPoint(x: midX, y: (size.height - Self.mascotSize.height - Self.mascotEdgeInset).rounded())
        }
    }

    private func peekAndSwitchBehind(in rect: NSRect, run: TransitionRun) {
        // 阶段 1：小人从停靠栏所在的工作区边缘探出身子
        if !reducesMotion {
            run.peekStartedAt = Date()
            let resting = mascotRestingOrigin(for: rect.size, direction: run.direction)
            let hiddenTransform: CATransform3D
            let peekTransform: CATransform3D
            switch run.direction {
            case .leftToRight:
                hiddenTransform = CATransform3DMakeTranslation(-Self.mascotSize.width - resting.x, 0, 0)
                peekTransform = CATransform3DMakeTranslation(-Self.mascotHandOffsetX - resting.x, 0, 0)
            case .rightToLeft:
                hiddenTransform = CATransform3DMakeTranslation(rect.width - resting.x, 0, 0)
                peekTransform = CATransform3DMakeTranslation((rect.width - (Self.mascotSize.width - Self.mascotHandOffsetX)) - resting.x, 0, 0)
            case .topToBottom:
                hiddenTransform = CATransform3DMakeTranslation(0, rect.height - resting.y, 0)
                peekTransform = CATransform3DMakeTranslation(0, (rect.height - Self.mascotVerticalPeekVisible) - resting.y, 0)
            case .bottomToTop:
                hiddenTransform = CATransform3DMakeTranslation(0, -Self.mascotSize.height - resting.y, 0)
                peekTransform = CATransform3DMakeTranslation(0, (Self.mascotVerticalPeekVisible - Self.mascotSize.height) - resting.y, 0)
            }

            mascotView.isMirrored = run.direction.isMirrored
            mascotView.durationScale = run.durationScale
            mascotView.pose = .peeking
            mascotView.isHidden = false
            resetLayer(of: mascotView, alpha: 1, transform: hiddenTransform)
            animateLayer(
                of: mascotView,
                toTransform: peekTransform,
                toAlpha: 1,
                duration: Self.mascotPeekDuration * run.durationScale,
                timing: CAMediaTimingFunction(name: .easeOut)
            )
        }

        // 先把探头这一帧提交出去，随后在幕后无感切换到目标应用 B（旧画面已盖住工作区）
        scheduleWork(after: Self.overlayOnScreenPollInterval) { [weak self] in
            guard let self, self.run === run else { return }
            run.startSwitch { [weak self] in
                self?.onTargetActivatedForMascot(in: rect, run: run)
            }
        }

        // 截 B 超时保底：柔和淡出遮罩，底层 B 已照常切换
        captureBBudgetWork?.cancel()
        captureBBudgetWork = scheduleWork(after: Self.overlayOnScreenPollInterval + Self.captureBBudget) { [weak self] in
            guard let self, self.run === run, run.markPhase2Triggered() else { return }
            self.fadeOutStageFallback(run)
        }
    }

    private func onTargetActivatedForMascot(in rect: NSRect, run: TransitionRun) {
        guard self.run === run else { return }

        // 「减弱动态效果」：不做拖入，直接极速淡出图 A 露出底下的 B
        if reducesMotion {
            guard run.markPhase2Triggered() else { return }
            captureBBudgetWork?.cancel()
            captureBBudgetWork = nil
            fadeOutStageFallback(run)
            return
        }

        // 给 WindowServer 完成新窗口前置与贴合重绘的缓冲，再穿透 StageBar 截出图 B
        scheduleWork(after: Self.postActivationPaintDelay) { [weak self] in
            guard let self, self.run === run, !run.hasTriggeredPhase2 else { return }
            Task { [weak self] in
                guard let self else { return }
                let imageB = await self.captureWorkspace(in: rect)
                guard self.run === run, run.markPhase2Triggered() else { return }
                self.captureBBudgetWork?.cancel()
                self.captureBBudgetWork = nil
                guard let imageB else {
                    self.fadeOutStageFallback(run)
                    return
                }
                let remainingPeek: TimeInterval
                if let peekStart = run.peekStartedAt {
                    let minHold = Self.mascotMinPeekHold * run.durationScale
                    remainingPeek = max(0, minHold - Date().timeIntervalSince(peekStart))
                } else {
                    remainingPeek = 0
                }
                if remainingPeek > 0.004 {
                    self.scheduleWork(after: remainingPeek) { [weak self] in
                        guard let self, self.run === run else { return }
                        self.dragCurtainBLeftToRight(imageB, in: rect, run: run)
                    }
                } else {
                    self.dragCurtainBLeftToRight(imageB, in: rect, run: run)
                }
            }
        }
    }

    private func dragCurtainBLeftToRight(_ imageB: CGImage, in rect: NSRect, run: TransitionRun) {
        let scale = run.durationScale
        let dragDuration = Self.curtainDragDuration * scale
        let wipePopDuration = Self.mascotWipePopDuration * scale
        let wipeHoldDuration = Self.mascotWipeHoldDuration * scale
        let flickHoldDuration = Self.mascotFlickHoldDuration * scale
        let exitDuration = Self.mascotExitDuration * scale
        let fadeDuration = min(0.20, max(0.08, Self.mascotFallbackFadeDuration * scale))

        // 已拿到图 B 正式开拖：按当前速度倍率重新校准看门狗，保证拖入 / 擦汗 / 甩汗退场完整播完
        let sequenceDuration = dragDuration
            + wipePopDuration
            + wipeHoldDuration
            + flickHoldDuration
            + max(exitDuration, fadeDuration)
            + Self.mascotDragFinishWatchdogMargin
        scheduleWatchdog(for: run, after: sequenceDuration)

        let width = rect.width
        let height = rect.height
        let dir = run.direction
        let resting = mascotRestingOrigin(for: rect.size, direction: dir)

        // 幕布推进距离为 ±width 或 ±height，小人同步走完全相同的向量行程，始终锁在幕布前进边缘拉杆上
        let curtainStart: CATransform3D
        let mascotDragEnd: CATransform3D
        let mascotExit: CATransform3D
        switch dir {
        case .leftToRight:
            curtainStart = CATransform3DMakeTranslation(-width, 0, 0)
            mascotDragEnd = CATransform3DMakeTranslation((width - Self.mascotHandOffsetX) - resting.x, 0, 0)
            mascotExit = CATransform3DMakeTranslation(24, 0, 0)
        case .rightToLeft:
            curtainStart = CATransform3DMakeTranslation(width, 0, 0)
            mascotDragEnd = CATransform3DMakeTranslation(-(Self.mascotSize.width - Self.mascotHandOffsetX) - resting.x, 0, 0)
            mascotExit = CATransform3DMakeTranslation(-24, 0, 0)
        case .topToBottom:
            curtainStart = CATransform3DMakeTranslation(0, height, 0)
            mascotDragEnd = CATransform3DMakeTranslation(0, -Self.mascotVerticalPeekVisible - resting.y, 0)
            mascotExit = CATransform3DMakeTranslation(0, -24, 0)
        case .bottomToTop:
            curtainStart = CATransform3DMakeTranslation(0, -height, 0)
            mascotDragEnd = CATransform3DMakeTranslation(0, (height + Self.mascotVerticalPeekVisible - Self.mascotSize.height) - resting.y, 0)
            mascotExit = CATransform3DMakeTranslation(0, 24, 0)
        }

        snapshotBView.image = NSImage(cgImage: imageB, size: rect.size)
        curtainContainerView.isHidden = false
        curtainEdgeView.isHidden = false
        resetLayer(of: curtainEdgeView, alpha: 1)
        resetLayer(of: curtainContainerView, alpha: 1, transform: curtainStart)

        // 阶段 2：小人切换小短腿狂蹬 + 飙汗姿态（MascotRun0~5 循环），顺着停靠方向把新窗口 B 拖/推满工作区
        mascotView.isMirrored = dir.isMirrored
        mascotView.durationScale = scale
        mascotView.pose = .dragging
        mascotView.isHidden = false
        particleOverlayView.isHidden = false
        particleOverlayView.clear()

        let dragCurve = CAMediaTimingFunction(controlPoints: 0.45, 0.04, 0.25, 1.0)
        animateLayer(
            of: curtainContainerView,
            toTransform: CATransform3DIdentity,
            toAlpha: 1,
            duration: dragDuration,
            timing: dragCurve
        )
        animateLayer(
            of: dimView,
            toTransform: CATransform3DIdentity,
            toAlpha: Self.curtainDimAlpha,
            duration: dragDuration,
            timing: dragCurve
        )
        animateLayer(
            of: mascotView,
            toTransform: mascotDragEnd,
            toAlpha: 1,
            duration: dragDuration,
            timing: dragCurve
        )

        // 边跑边飙出抛物线蓝汗珠 + 脚底小白烟尘（实时追踪小人的 X / Y 位置）
        scheduleRunningParticles(for: run, dragDuration: dragDuration, scale: scale)

        // 阶段 3：图 B 1:1 落位，撤掉拉杆边缘线，小人弹回对侧站稳并抬手擦汗（MascotWipe1.png）
        scheduleWork(after: dragDuration) { [weak self] in
            guard let self, self.run === run else { return }
            self.animateLayer(
                of: self.curtainEdgeView,
                toTransform: CATransform3DIdentity,
                toAlpha: 0,
                duration: min(0.10, max(0.05, 0.08 * scale)),
                timing: CAMediaTimingFunction(name: .easeOut)
            )
            self.mascotView.pose = .wiping
            self.animateLayer(
                of: self.mascotView,
                toTransform: CATransform3DIdentity,
                toAlpha: 1,
                duration: wipePopDuration,
                timing: CAMediaTimingFunction(name: .easeOut)
            ) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.run === run else { return }
                    // 抬手擦汗停留片刻，再切换到甩汗开心姿态（MascotWipe2.png）
                    self.scheduleWork(after: wipeHoldDuration) { [weak self] in
                        guard let self, self.run === run else { return }
                        self.mascotView.pose = .flicking
                        // 阶段 4：甩汗后开心退场，遮罩同步淡出抹平「截图 B → 真 B」的细微差别
                        self.scheduleWork(after: flickHoldDuration) { [weak self] in
                            guard let self, self.run === run else { return }
                            self.animateLayer(
                                of: self.mascotView,
                                toTransform: mascotExit,
                                toAlpha: 0,
                                duration: exitDuration,
                                timing: CAMediaTimingFunction(name: .easeIn)
                            )
                            self.fadeOutStageFallback(run, duration: fadeDuration)
                        }
                    }
                }
            }
        }
    }

    /// 在拖动 / 推入全程按固定节拍，从小人当前实时的屏幕位置发射抛物线蓝汗珠与脚底小烟尘。
    private func scheduleRunningParticles(
        for run: TransitionRun,
        dragDuration: TimeInterval,
        scale: Double
    ) {
        let burstCount = 7
        let dir = run.direction
        for index in 0..<burstCount {
            let progress = (Double(index) + 0.35) / Double(burstCount)
            let delay = dragDuration * progress
            scheduleWork(after: delay) { [weak self] in
                guard let self, self.run === run else { return }
                let transform = self.mascotView.layer?.presentation()?.transform ?? self.mascotView.layer?.transform ?? CATransform3DIdentity
                let liveLeft = self.mascotView.frame.origin.x + transform.m41
                let liveBottom = self.mascotView.frame.origin.y + transform.m42
                let liveMidY = liveBottom + Self.mascotSize.height / 2.0

                let sweatRatio: CGFloat = dir.isMirrored ? 0.28 : 0.72
                let dustRatio: CGFloat = dir.isVertical ? 0.50 : (dir.isMirrored ? 0.64 : 0.36)
                let sweatOrigin = CGPoint(
                    x: liveLeft + Self.mascotSize.width * sweatRatio,
                    y: liveMidY + 32 + CGFloat.random(in: -10...12)
                )
                let dustOrigin = CGPoint(
                    x: liveLeft + Self.mascotSize.width * dustRatio,
                    y: liveMidY - 52 + CGFloat.random(in: -5...6)
                )
                self.particleOverlayView.spawnSweatDrop(
                    at: sweatOrigin,
                    durationScale: scale,
                    burstIndex: index,
                    mirrored: dir.isMirrored
                )
                self.particleOverlayView.spawnDustPuff(
                    at: dustOrigin,
                    durationScale: scale,
                    direction: dir
                )
            }
        }
    }

    /// 兜底退场（截 B 失败 / 超时 / 减弱动态效果），以及正常落位后的撤罩：柔和淡出当前遮罩。
    private func fadeOutStageFallback(_ run: TransitionRun, duration: TimeInterval? = nil) {
        guard self.run === run, let panel else {
            teardown(run)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration ?? Self.mascotFallbackFadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                self?.teardown(run)
            }
        })
    }

    // MARK: - ScreenCaptureKit Capture

    /// 截取 `rect` 区域的当前画面，排除 StageBar 自己的全部窗口。
    /// 因此即便遮罩面板正盖在工作区上，也能穿透遮罩直接截出底层已就位的目标应用 B。
    /// 若缓存的 `SCShareableContent` 已过期导致截图抛错，立即刷新缓存并重试一次，避免偶发失败。
    private func captureWorkspace(in rect: NSRect) async -> CGImage? {
        if let captureOverride {
            return await captureOverride(rect)
        }
        guard let screen = Self.screen(containing: rect), let displayID = screen.displayID else { return nil }

        let usedCachedContent = (shareableContent != nil)
        if let image = await attemptCaptureWorkspace(in: rect, screen: screen, displayID: displayID) {
            return image
        }
        guard usedCachedContent else { return nil }
        shareableContent = nil
        return await attemptCaptureWorkspace(in: rect, screen: screen, displayID: displayID)
    }

    private func attemptCaptureWorkspace(in rect: NSRect, screen: NSScreen, displayID: CGDirectDisplayID) async -> CGImage? {
        guard let content = await currentShareableContent(),
              let display = content.displays.first(where: { $0.displayID == displayID }) else {
            shareableContent = nil
            return nil
        }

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
            Self.logger.error("SCScreenshotManager.captureImage failed: \(error.localizedDescription, privacy: .public)")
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
        guard ScreenCapturePermission.isGranted else { return nil }
        do {
            let content = try await SCShareableContent.current
            shareableContent = content
            shareableContentDate = Date()
            return content
        } catch {
            Self.logger.error("SCShareableContent.current failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func refreshShareableContentInBackgroundIfStale() {
        guard shareableContent != nil,
              Date().timeIntervalSince(shareableContentDate) >= Self.shareableContentMaxAge else { return }
        Task { [weak self] in
            _ = await self?.refreshShareableContent()
        }
    }

    // MARK: - Layer 动画（显式 CABasicAnimation）
    //
    // AppKit 把 layer-backed 视图的 layer 委托设为视图本身，`actionForLayer:forKey:` 返回 NSNull，
    // 所以一律显式构造 `CABasicAnimation`。
    // 起点取模型值；只有该属性上还有进行中的动画时才取 `presentation()`，避免 `resetLayer` 后的起点被上一幕污染。

    private func animateLayer(
        of view: NSView,
        toTransform transform: CATransform3D,
        toAlpha alpha: CGFloat,
        duration: TimeInterval,
        timing: CAMediaTimingFunction,
        completion: (() -> Void)? = nil
    ) {
        view.wantsLayer = true
        guard let layer = view.layer else {
            completion?()
            return
        }

        let fromOpacity = layer.animation(forKey: "opacity") != nil ? (layer.presentation()?.opacity ?? layer.opacity) : layer.opacity
        let fromTransform = layer.animation(forKey: "transform") != nil ? (layer.presentation()?.transform ?? layer.transform) : layer.transform

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = fromOpacity
        opacity.toValue = Float(alpha)
        opacity.duration = duration
        opacity.timingFunction = timing

        let move: CABasicAnimation?
        if CATransform3DEqualToTransform(fromTransform, transform) {
            move = nil
        } else {
            let animation = CABasicAnimation(keyPath: "transform")
            animation.fromValue = NSValue(caTransform3D: fromTransform)
            animation.toValue = NSValue(caTransform3D: transform)
            animation.duration = duration
            animation.timingFunction = timing
            move = animation
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)
        CATransaction.setDisableActions(true)
        layer.opacity = Float(alpha)
        layer.transform = transform
        layer.add(opacity, forKey: "opacity")
        if let move {
            layer.add(move, forKey: "transform")
        }
        CATransaction.commit()
    }

    /// 绕视图中心缩放（支持独立水平镜像 `scaleX: -1`）+ 旋转 + 位移的 transform，不动 AppKit 默认的左下角 `anchorPoint`。
    static func centeredTransform(
        view: NSView,
        scale: CGFloat = 1,
        scaleX: CGFloat? = nil,
        rotation: CGFloat = 0,
        translation: NSPoint = .zero
    ) -> CATransform3D {
        let half = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        let toCentre = CATransform3DMakeTranslation(-half.x, -half.y, 0)
        // 先旋转再按 scaleX 镜像：镜像后前倾、擦汗摇摆等角度会自动严格左右对称
        let rotated = rotation == 0 ? CATransform3DIdentity : CATransform3DMakeRotation(rotation, 0, 0, 1)
        let sx = scaleX ?? scale
        let scaled = CATransform3DConcat(rotated, CATransform3DMakeScale(sx, scale, 1))
        let back = CATransform3DMakeTranslation(half.x + translation.x, half.y + translation.y, 0)
        return CATransform3DConcat(CATransform3DConcat(toCentre, scaled), back)
    }

    private func resetLayer(
        of view: NSView,
        alpha: CGFloat,
        transform: CATransform3D = CATransform3DIdentity
    ) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.transform = transform
        layer.opacity = Float(alpha)
        CATransaction.commit()
    }

    // MARK: - Lifecycle & Teardown

    @discardableResult
    private func scheduleWork(after delay: TimeInterval, block: @escaping @MainActor () -> Void) -> DispatchWorkItem {
        let item = DispatchWorkItem {
            MainActor.assumeIsolated {
                block()
            }
        }
        pendingWorks.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }

    private func scheduleWatchdog(for run: TransitionRun, after delay: TimeInterval) {
        watchdogWork?.cancel()
        watchdogWork = scheduleWork(after: delay) { [weak self] in
            self?.forceFinish(run)
        }
    }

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

    private func cancelCurrent() {
        guard run != nil else { return }
        cancelPendingWorks()
        run = nil
        dismissOverlay()
    }

    private func cancelPendingWorks() {
        watchdogWork?.cancel()
        watchdogWork = nil
        captureBBudgetWork?.cancel()
        captureBBudgetWork = nil
        for item in pendingWorks {
            item.cancel()
        }
        pendingWorks.removeAll()
    }

    private func dismissOverlay() {
        panel?.orderOut(nil)
        panel?.alphaValue = 1
        hideAllStageViews()
        mascotView.stopMicroAnimations()
        particleOverlayView.clear()
        resetLayer(of: focusGlowView, alpha: 0)
        resetLayer(of: snapshotAView, alpha: 1)
        resetLayer(of: dimView, alpha: 0)
        resetLayer(of: curtainContainerView, alpha: 1)
        resetLayer(of: curtainEdgeView, alpha: 1)
        resetLayer(of: mascotView, alpha: 1)
        snapshotAView.image = nil
        snapshotBView.image = nil
    }

    private func hideAllStageViews() {
        focusGlowView.isHidden = true
        snapshotAView.isHidden = true
        dimView.isHidden = true
        curtainContainerView.isHidden = true
        curtainEdgeView.isHidden = true
        mascotView.isHidden = true
        particleOverlayView.isHidden = true
    }

    // MARK: - Panel & Layout

    private var reducesMotion: Bool {
        systemEnvironment.reducesMotion()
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

    private func overlayPanel() -> NSPanel {
        if let panel {
            return panel
        }
        let panel = makePanel()
        self.panel = panel
        return panel
    }

    private func showOverlay(in rect: NSRect) {
        let panel = overlayPanel()
        panel.setFrame(rect, display: false)
        containerView.frame = NSRect(origin: .zero, size: rect.size)

        if let anchorWindow, anchorWindow.isVisible {
            panel.order(.below, relativeTo: anchorWindow.windowNumber)
        } else {
            panel.orderFrontRegardless()
        }
    }

    private func layoutStageViews(for size: NSSize, direction: DragDirection) {
        let fullBounds = NSRect(origin: .zero, size: size)
        snapshotAView.frame = fullBounds
        dimView.frame = fullBounds

        curtainContainerView.frame = fullBounds
        curtainContainerView.layer?.shadowPath = CGPath(rect: fullBounds, transform: nil)
        snapshotBView.frame = fullBounds

        switch direction {
        case .leftToRight:
            curtainContainerView.layer?.shadowOffset = CGSize(width: 8, height: 0)
            curtainEdgeView.edge = .right
            curtainEdgeView.frame = NSRect(x: size.width - 16, y: 0, width: 16, height: size.height)
        case .rightToLeft:
            curtainContainerView.layer?.shadowOffset = CGSize(width: -8, height: 0)
            curtainEdgeView.edge = .left
            curtainEdgeView.frame = NSRect(x: 0, y: 0, width: 16, height: size.height)
        case .topToBottom:
            curtainContainerView.layer?.shadowOffset = CGSize(width: 0, height: -8)
            curtainEdgeView.edge = .bottom
            curtainEdgeView.frame = NSRect(x: 0, y: 0, width: size.width, height: 16)
        case .bottomToTop:
            curtainContainerView.layer?.shadowOffset = CGSize(width: 0, height: 8)
            curtainEdgeView.edge = .top
            curtainEdgeView.frame = NSRect(x: 0, y: size.height - 16, width: size.width, height: 16)
        }
        curtainEdgeView.needsDisplay = true

        let resting = mascotRestingOrigin(for: size, direction: direction)
        mascotView.frame = NSRect(origin: resting, size: Self.mascotSize)
        particleOverlayView.frame = fullBounds
    }

    private func makePanel() -> NSPanel {
        containerView.wantsLayer = true

        snapshotAView.imageScaling = .scaleAxesIndependently
        snapshotBView.imageScaling = .scaleAxesIndependently

        dimView.wantsLayer = true
        dimView.layer?.backgroundColor = NSColor.black.cgColor

        curtainContainerView.wantsLayer = true
        curtainContainerView.layer?.masksToBounds = false
        curtainContainerView.layer?.shadowColor = NSColor.black.cgColor
        curtainContainerView.layer?.shadowOpacity = 0.42
        curtainContainerView.layer?.shadowRadius = 24
        curtainContainerView.layer?.shadowOffset = CGSize(width: 8, height: 0)
        curtainContainerView.addSubview(snapshotBView)
        curtainContainerView.addSubview(curtainEdgeView)

        mascotView.wantsLayer = true
        particleOverlayView.wantsLayer = true
        focusGlowView.wantsLayer = true

        containerView.addSubview(snapshotAView)
        containerView.addSubview(dimView)
        containerView.addSubview(curtainContainerView)
        containerView.addSubview(mascotView)
        containerView.addSubview(particleOverlayView)
        containerView.addSubview(focusGlowView)
        hideAllStageViews()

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

// MARK: - 窗口聚焦微光视图

/// 沿目标窗口真实外框绘制的双层强调色微光描边（柔和外晕 + 锐利内缘），绝不遮挡窗口内容。
private final class FocusGlowView: NSView {
    var padding: CGFloat = 12
    var cornerRadius: CGFloat = 11

    private let haloLayer = CAShapeLayer()
    private let rimLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        haloLayer.fillColor = nil
        haloLayer.lineWidth = 3.5
        haloLayer.shadowOffset = .zero
        haloLayer.shadowRadius = 9
        haloLayer.shadowOpacity = 0.72

        rimLayer.fillColor = nil
        rimLayer.lineWidth = 1.75

        layer?.addSublayer(haloLayer)
        layer?.addSublayer(rimLayer)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func updatePath() {
        let rect = bounds.insetBy(dx: padding, dy: padding)
        guard rect.width > 2, rect.height > 2 else { return }
        let path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        haloLayer.frame = bounds
        rimLayer.frame = bounds
        haloLayer.path = path
        rimLayer.path = path
        CATransaction.commit()
        updateColors()
    }

    private func updateColors() {
        let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? NSColor.systemBlue
        let crisp = accent.blended(withFraction: 0.32, of: .white) ?? accent
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        haloLayer.strokeColor = accent.withAlphaComponent(0.55).cgColor
        haloLayer.shadowColor = accent.cgColor
        rimLayer.strokeColor = crisp.withAlphaComponent(0.92).cgColor
        CATransaction.commit()
    }
}

// MARK: - 舞台幕布四向拉杆（左 / 右 / 顶 / 底自适应）

/// 图 B 前进边缘的舞台拉杆与中央把柄：左→右在右缘、右→左在左缘、顶→下在底缘、底→上在顶缘。
final class CurtainRightEdgeView: NSView {
    enum Edge {
        case left
        case right
        case top
        case bottom
    }

    var edge: Edge = .right

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 4, bounds.height > 4 else { return }
        let brandBlue = NSColor(srgbRed: 0.075, green: 0.37, blue: 0.95, alpha: 1.0)

        switch edge {
        case .left, .right:
            let isLeft = (edge == .left)
            let whiteEdgeX: CGFloat = isLeft ? 0 : bounds.width - 5
            let blueEdgeX: CGFloat = isLeft ? 1 : bounds.width - 4
            let barWidth: CGFloat = 10
            let barX: CGFloat = isLeft ? 2 : bounds.width - barWidth - 2

            NSColor(white: 1.0, alpha: 0.88).setFill()
            NSBezierPath(rect: NSRect(x: whiteEdgeX, y: 0, width: 5, height: bounds.height)).fill()
            brandBlue.withAlphaComponent(0.80).setFill()
            NSBezierPath(rect: NSRect(x: blueEdgeX, y: 0, width: 3, height: bounds.height)).fill()

            let barHeight: CGFloat = min(108, bounds.height * 0.25)
            let barRect = NSRect(x: barX, y: (bounds.height - barHeight) / 2, width: barWidth, height: barHeight)
            let barPath = NSBezierPath(roundedRect: barRect, xRadius: 5, yRadius: 5)
            brandBlue.setFill()
            barPath.fill()
            NSColor(white: 1.0, alpha: 0.95).setStroke()
            barPath.lineWidth = 2.0
            barPath.stroke()

            let gripHeight: CGFloat = min(44, barHeight * 0.45)
            let gripRect = NSRect(x: barRect.midX - 1, y: (bounds.height - gripHeight) / 2, width: 2, height: gripHeight)
            NSColor(white: 1.0, alpha: 0.92).setFill()
            NSBezierPath(roundedRect: gripRect, xRadius: 1, yRadius: 1).fill()

        case .top, .bottom:
            let isBottom = (edge == .bottom)
            let whiteEdgeY: CGFloat = isBottom ? 0 : bounds.height - 5
            let blueEdgeY: CGFloat = isBottom ? 1 : bounds.height - 4
            let barHeight: CGFloat = 10
            let barY: CGFloat = isBottom ? 2 : bounds.height - barHeight - 2

            NSColor(white: 1.0, alpha: 0.88).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: whiteEdgeY, width: bounds.width, height: 5)).fill()
            brandBlue.withAlphaComponent(0.80).setFill()
            NSBezierPath(rect: NSRect(x: 0, y: blueEdgeY, width: bounds.width, height: 3)).fill()

            let barWidth: CGFloat = min(112, bounds.width * 0.22)
            let barRect = NSRect(x: (bounds.width - barWidth) / 2, y: barY, width: barWidth, height: barHeight)
            let barPath = NSBezierPath(roundedRect: barRect, xRadius: 5, yRadius: 5)
            brandBlue.setFill()
            barPath.fill()
            NSColor(white: 1.0, alpha: 0.95).setStroke()
            barPath.lineWidth = 2.0
            barPath.stroke()

            let gripWidth: CGFloat = min(46, barWidth * 0.45)
            let gripRect = NSRect(x: (bounds.width - gripWidth) / 2, y: barRect.midY - 1, width: gripWidth, height: 2)
            NSColor(white: 1.0, alpha: 0.92).setFill()
            NSBezierPath(roundedRect: gripRect, xRadius: 1, yRadius: 1).fill()
        }
    }
}

// MARK: - StageBar 星标蓝帽小人精灵视图（含 6 帧小短腿狂蹬循环与右停靠镜像）

/// 承载打包进应用资源的高清透明精灵图（`MascotPeek` / `MascotRun0~5` / `MascotWipe1` / `MascotWipe2`），
/// 拖动期间以 24fps 循环播放 6 帧小短腿狂蹬并叠加轻快跑步起伏，擦汗与甩汗阶段叠加摇摆与开心弹跳。
@MainActor
final class StageMascotView: NSView {
    enum Pose: String {
        case peeking = "MascotPeek"
        case dragging = "MascotDrag"
        case wiping = "MascotWipe1"
        case flicking = "MascotWipe2"
    }

    private static var staticCGImageCache: [Pose: CGImage] = [:]
    private static var runCycleCGImages: [CGImage]?

    private let spriteHostView = NSView(frame: .zero)
    /// 时长缩放因子（随过场速度倍率同步缩放抡腿帧率与微动效节奏）。
    var durationScale: Double = 1.0
    /// 右停靠时水平镜像小人（从右往左拖入）。
    var isMirrored: Bool = false

    var pose: Pose = .peeking {
        didSet {
            applyPoseVisuals(for: pose)
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        spriteHostView.wantsLayer = true
        spriteHostView.autoresizingMask = [.width, .height]
        spriteHostView.frame = bounds
        if let hostLayer = spriteHostView.layer {
            hostLayer.contentsGravity = .resizeAspect
            hostLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
            hostLayer.shadowColor = NSColor.black.cgColor
            hostLayer.shadowOpacity = 0.30
            hostLayer.shadowRadius = 7
            hostLayer.shadowOffset = CGSize(width: 0, height: -3)
            hostLayer.contents = Self.staticCGImage(for: .peeking)
        }
        addSubview(spriteHostView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        spriteHostView.frame = bounds
    }

    private func mirrorScaleX(for scale: CGFloat = 1) -> CGFloat {
        isMirrored ? -scale : scale
    }

    private func baseTransform() -> CATransform3D {
        guard isMirrored, spriteHostView.bounds.width > 1 else {
            return CATransform3DIdentity
        }
        return TransitionOverlayController.centeredTransform(view: spriteHostView, scale: 1, scaleX: -1)
    }

    func stopMicroAnimations() {
        guard let layer = spriteHostView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.transform = baseTransform()
        CATransaction.commit()
    }

    private func applyPoseVisuals(for pose: Pose) {
        stopMicroAnimations()
        guard let layer = spriteHostView.layer else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch pose {
        case .dragging:
            let frames = Self.loadRunCycleCGImages()
            layer.contents = frames.first ?? Self.staticCGImage(for: .dragging)
        default:
            layer.contents = Self.staticCGImage(for: pose)
        }
        layer.transform = baseTransform()
        CATransaction.commit()

        guard bounds.width > 1, bounds.height > 1 else { return }

        switch pose {
        case .peeking:
            break
        case .dragging:
            // 6 帧小短腿高速交替狂蹬（标准 1.0× 下约 24fps，随速度滑杆同步快慢）
            let frames = Self.loadRunCycleCGImages()
            if frames.count > 1 {
                let frameAnim = CAKeyframeAnimation(keyPath: "contents")
                frameAnim.values = frames
                frameAnim.calculationMode = .discrete
                frameAnim.duration = (Double(frames.count) / 24.0) * durationScale
                frameAnim.repeatCount = .infinity
                layer.add(frameAnim, forKey: "mascotRunFrames")
            }
            // 配合抡腿节奏的轻微前倾 + 跑步起伏弹跳（镜像时自动对称前倾）
            let lean: CGFloat = -0.065
            let tLow = TransitionOverlayController.centeredTransform(
                view: spriteHostView, scale: 1, scaleX: mirrorScaleX(), rotation: lean, translation: NSPoint(x: 0, y: 0)
            )
            let tHigh = TransitionOverlayController.centeredTransform(
                view: spriteHostView, scale: 1, scaleX: mirrorScaleX(), rotation: lean - 0.02, translation: NSPoint(x: 0, y: 4.5)
            )
            let hopAnim = CAKeyframeAnimation(keyPath: "transform")
            hopAnim.values = [tLow, tHigh, tLow, tHigh, tLow].map { NSValue(caTransform3D: $0) }
            hopAnim.duration = (Double(max(1, frames.count)) / 24.0) * durationScale
            hopAnim.repeatCount = .infinity
            hopAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(hopAnim, forKey: "mascotMicro")
        case .wiping:
            // 抬手擦汗时的轻柔左右擦拭摇摆
            let t0 = baseTransform()
            let tL = TransitionOverlayController.centeredTransform(view: spriteHostView, scale: 1, scaleX: mirrorScaleX(), rotation: 0.085)
            let tR = TransitionOverlayController.centeredTransform(view: spriteHostView, scale: 1, scaleX: mirrorScaleX(), rotation: -0.07)
            let anim = CAKeyframeAnimation(keyPath: "transform")
            anim.values = [t0, tL, tR, tL, t0].map { NSValue(caTransform3D: $0) }
            anim.duration = 0.28 * durationScale
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(anim, forKey: "mascotMicro")
        case .flicking:
            // 甩掉汗珠后的开心小弹跳
            let t0 = baseTransform()
            let tPop = TransitionOverlayController.centeredTransform(
                view: spriteHostView, scale: 1.09, scaleX: mirrorScaleX(for: 1.09), rotation: -0.04, translation: NSPoint(x: 0, y: 4)
            )
            let anim = CAKeyframeAnimation(keyPath: "transform")
            anim.values = [t0, tPop, t0].map { NSValue(caTransform3D: $0) }
            anim.duration = 0.22 * durationScale
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(anim, forKey: "mascotMicro")
        }
    }

    private static func loadCGImage(named name: String) -> CGImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png"),
              let image = NSImage(contentsOf: url) else {
            return nil
        }
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    private static func staticCGImage(for pose: Pose) -> CGImage? {
        if let cached = staticCGImageCache[pose] {
            return cached
        }
        if let cg = loadCGImage(named: pose.rawValue) {
            staticCGImageCache[pose] = cg
            return cg
        }
        return nil
    }

    private static func loadRunCycleCGImages() -> [CGImage] {
        if let cached = runCycleCGImages {
            return cached
        }
        let frames = (0..<6).compactMap { loadCGImage(named: "MascotRun\($0)") }
        runCycleCGImages = frames
        return frames
    }
}

// MARK: - 边跑边飙汗珠 & 脚底烟尘粒子层

/// 轻量 GPU 粒子层：拖动期间从小人额头抛物线飙出高光蓝汗珠、脚底向后冒出柔和烟尘，
/// 所有粒子动画完成后自动移除，取消过场时 `clear()` 立即清场。
@MainActor
private final class MascotParticleOverlayView: NSView {
    private static let sweatCGImage: CGImage? = makeSweatDropCGImage()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func clear() {
        guard let sublayers = layer?.sublayers else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for sub in sublayers {
            sub.removeAllAnimations()
            sub.removeFromSuperlayer()
        }
        CATransaction.commit()
    }

    /// 发射一颗沿抛物线飞出的卡通高光蓝汗珠（AppKit 坐标 `+y` 向上；`mirrored` 时朝反方向甩出）。
    func spawnSweatDrop(at origin: CGPoint, durationScale: Double, burstIndex: Int, mirrored: Bool = false) {
        guard let rootLayer = layer, let sweatImage = Self.sweatCGImage else { return }

        let size = CGFloat.random(in: 12...16)
        let dropLayer = CALayer()
        dropLayer.bounds = CGRect(x: 0, y: 0, width: size, height: size * 1.25)
        dropLayer.position = origin
        dropLayer.contents = sweatImage
        dropLayer.contentsGravity = .resizeAspect
        dropLayer.contentsScale = 2.0
        rootLayer.addSublayer(dropLayer)

        let baseDir: CGFloat = (burstIndex % 3 == 1) ? -1.0 : 1.0
        let dirX: CGFloat = mirrored ? -baseDir : baseDir
        let dx = dirX * CGFloat.random(in: 34...68)
        let peakUp = CGFloat.random(in: 36...62)
        let endDrop = CGFloat.random(in: 22...42)

        let path = CGMutablePath()
        path.move(to: origin)
        path.addQuadCurve(
            to: CGPoint(x: origin.x + dx, y: origin.y - endDrop),
            control: CGPoint(x: origin.x + dx * 0.48, y: origin.y + peakUp)
        )

        let duration = max(0.18, 0.36 * durationScale)

        let posAnim = CAKeyframeAnimation(keyPath: "position")
        posAnim.path = path
        posAnim.calculationMode = .paced
        posAnim.duration = duration
        posAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let rotAnim = CABasicAnimation(keyPath: "transform.rotation.z")
        rotAnim.fromValue = dirX * -0.45
        rotAnim.toValue = dirX * 0.55
        rotAnim.duration = duration

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.75
        scaleAnim.toValue = 1.05
        scaleAnim.duration = duration

        let opacityAnim = CAKeyframeAnimation(keyPath: "opacity")
        opacityAnim.values = [0.0, 1.0, 1.0, 0.0]
        opacityAnim.keyTimes = [0.0, 0.14, 0.72, 1.0]
        opacityAnim.duration = duration

        let group = CAAnimationGroup()
        group.animations = [posAnim, rotAnim, scaleAnim, opacityAnim]
        group.duration = duration
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak dropLayer] in
            dropLayer?.removeFromSuperlayer()
        }
        dropLayer.opacity = 0
        dropLayer.add(group, forKey: "sweatFlight")
        CATransaction.commit()
    }

    /// 在脚底后方冒出一团轻快散开的小白烟尘（随四向运动反方向飘散）。
    func spawnDustPuff(at origin: CGPoint, durationScale: Double, direction: TransitionOverlayController.DragDirection) {
        guard let rootLayer = layer else { return }

        let radius = CGFloat.random(in: 5.5...8.5)
        let puffLayer = CALayer()
        puffLayer.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
        puffLayer.cornerRadius = radius
        puffLayer.position = origin
        puffLayer.backgroundColor = NSColor(white: 0.98, alpha: 0.82).cgColor
        puffLayer.borderColor = NSColor(srgbRed: 0.76, green: 0.86, blue: 0.98, alpha: 0.65).cgColor
        puffLayer.borderWidth = 1.0
        rootLayer.addSublayer(puffLayer)

        let duration = max(0.15, 0.28 * durationScale)
        let endPoint: CGPoint
        switch direction {
        case .leftToRight:
            endPoint = CGPoint(x: origin.x - CGFloat.random(in: 34...58), y: origin.y + CGFloat.random(in: 4...16))
        case .rightToLeft:
            endPoint = CGPoint(x: origin.x + CGFloat.random(in: 34...58), y: origin.y + CGFloat.random(in: 4...16))
        case .topToBottom:
            endPoint = CGPoint(x: origin.x + CGFloat.random(in: -18...18), y: origin.y + CGFloat.random(in: 28...52))
        case .bottomToTop:
            endPoint = CGPoint(x: origin.x + CGFloat.random(in: -18...18), y: origin.y - CGFloat.random(in: 28...52))
        }

        let posAnim = CABasicAnimation(keyPath: "position")
        posAnim.fromValue = NSValue(point: origin)
        posAnim.toValue = NSValue(point: endPoint)
        posAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.75
        scaleAnim.toValue = 1.65
        scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.78
        opacityAnim.toValue = 0.0
        opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let group = CAAnimationGroup()
        group.animations = [posAnim, scaleAnim, opacityAnim]
        group.duration = duration
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak puffLayer] in
            puffLayer?.removeFromSuperlayer()
        }
        puffLayer.opacity = 0
        puffLayer.add(group, forKey: "dustPuff")
        CATransaction.commit()
    }

    /// 预渲染一张 2x Retina 的卡通水滴汗珠贴图（天蓝内核 + 深蓝描边 + 白色外框 + 高光点）。
    private static func makeSweatDropCGImage() -> CGImage? {
        let w = 32, h = 40
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        // 翻转到上尖下圆的水滴坐标
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)

        let drop = CGMutablePath()
        drop.move(to: CGPoint(x: 16, y: 4))
        drop.addCurve(to: CGPoint(x: 26, y: 24), control1: CGPoint(x: 22, y: 12), control2: CGPoint(x: 26, y: 18))
        drop.addCurve(to: CGPoint(x: 16, y: 35), control1: CGPoint(x: 26, y: 31), control2: CGPoint(x: 21.5, y: 35))
        drop.addCurve(to: CGPoint(x: 6, y: 24), control1: CGPoint(x: 10.5, y: 35), control2: CGPoint(x: 6, y: 31))
        drop.addCurve(to: CGPoint(x: 16, y: 4), control1: CGPoint(x: 6, y: 18), control2: CGPoint(x: 10, y: 12))
        drop.closeSubpath()

        // 白色贴纸外轮廓（深色背景上清晰不糊边）
        ctx.addPath(drop)
        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.setLineWidth(5.2)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        // 天蓝水滴填充 + 品牌深蓝描边
        ctx.addPath(drop)
        ctx.setFillColor(NSColor(srgbRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0).cgColor)
        ctx.fillPath()

        ctx.addPath(drop)
        ctx.setStrokeColor(NSColor(srgbRed: 0.10, green: 0.22, blue: 0.51, alpha: 1.0).cgColor)
        ctx.setLineWidth(2.4)
        ctx.setLineJoin(.round)
        ctx.strokePath()

        // 白色水滴高光
        ctx.setFillColor(NSColor(white: 1.0, alpha: 0.9).cgColor)
        ctx.fillEllipse(in: CGRect(x: 11, y: 21, width: 4.5, height: 6.5))

        return ctx.makeImage()
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
