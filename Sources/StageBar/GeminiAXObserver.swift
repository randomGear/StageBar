import AppKit
import ApplicationServices

/// Gemini 的兜底信号来源：用只读的辅助功能探测它的主窗口。
///
/// 信号按可靠程度依次是：
/// 1. 顶部工具栏里的状态胶囊（2026-12-07 真机在第 2 层，是个 `AXButton`，文案在描述里）——「正在启动 /
///    正在思考 / 正在生成 …」= 工作中，「等待确认 …」= 等待确认。它是 Gemini 自己对运行状态的描述，
///    命中就直接下结论，不再往下找；
/// 2. 输入区和最新几条消息里的「停止生成」（标签，或标识符 `stop_button` / `cancel_button`）= 工作中；
/// 3. 「允许 / 批准」= 等待确认；都没有 = 空闲。
///
/// 只读：不激活应用、不切窗口、不改焦点、不执行任何 AX 动作。遍历在后台队列进行，有深度、节点数与
/// 耗时上限，Gemini 卡死也不会拖住 StageBar。只在「开关开启 + 已获辅助功能权限 + Gemini 正在运行 +
/// 最近 30 秒没有收到它的 Hook 信号」时才探测（Hook 优先）。
///
/// 隐私：只读按钮类控件的标题 / 描述 / 标识符，而且只拿很短的标签去做匹配，不在长文本里找关键字。
/// 左侧历史列表（`AXOutline`，列表项的描述就是用户自己输入的提示词）整棵子树不进入；静态文本、文本框、
/// 图片、表格、列表、菜单这些不会有按钮的角色也整棵跳过——只读一次角色，不读内容、不取子节点。
@MainActor
final class GeminiAXObserver {
    /// 一次探测的结论；`nil` 表示这次得不出结论（没有窗口、超时、节点预算不够）。
    struct Scan: Equatable, Sendable {
        let state: AgentWorkState
        let detail: String?
        /// 这次遍历访问的节点数，以及是否在预算内遍历完（诊断用）。
        var visitedNodes: Int = 0
        var completed: Bool = true
    }

    nonisolated static let bundleID = SupportedAgentKind.gemini.primaryBundleID
    /// 探测间隔。
    nonisolated static let interval: TimeInterval = 2
    /// Hook 信号静默这么久之后才接管。
    nonisolated static let hookSilenceThreshold: TimeInterval = 30
    /// 遍历上限：深度 / 节点数 / 单次耗时（秒）。
    /// 2026-12-07 真机（Gemini 1.150）：状态胶囊在工具栏里第 2 层，输入区按钮在第 4 层，控件最深在第 10 层。
    /// 整窗不剪枝约 650 个节点；剪掉历史列表、文字类节点并只看最后 4 条消息之后，一次空闲探测约 50 个节点、
    /// 150 次辅助功能调用、25 ~ 60 ms，与对话长短无关（此前长对话每轮都走不完、顶满 0.6 秒）。
    /// 遍历顺序（先浅层、再最新几条消息）保证想看的信号先被看到，见 `traverse(root:role:reader:budget:)`。
    nonisolated static let maxDepth = 14
    nonisolated static let maxNodes = 240
    nonisolated static let maxDuration: TimeInterval = 0.6
    /// 第一阶段逐层扫到这个深度为止：覆盖顶部工具栏（第 2 层）和底部输入区（第 4 层）。
    nonisolated static let shallowDepth = 5
    /// 状态胶囊只认这个深度以内的按钮。
    nonisolated static let capsuleDepth = 3
    /// 滚动区域的内容容器直接子节点超过这个数时只深入末尾这几个有内容的子节点——正文里就是最后 4 条消息
    /// （滚动条、列头不占位置）。审批按钮与生成中的控件只会出现在最新一轮对话里，历史消息的「复制 / 点赞」
    /// 按钮不必再看；长对话的空闲探测因此能在预算内走完（走不完不算空闲，灯要等连续失败才灭）。
    nonisolated static let tailChildren = 4
    /// 单次 AX 调用的超时（秒）。
    nonisolated private static let messageTimeout: Float = 0.25
    /// 连续这么多次得不出结论就清掉状态。
    nonisolated private static let maxConsecutiveFailures = 5

    /// 最近一次 Hook 信号距今的秒数；从没有过 Hook 信号时为 nil。
    let hookSilence: @MainActor () -> TimeInterval?
    /// 状态变化时回调；`nil` 表示不再有窗口探测结论。
    let onSnapshot: @MainActor (AgentSignalSnapshot?) -> Void

    private(set) var isEnabled = false
    private(set) var isObserving = false
    private var isPaused = false
    private var timer: Timer?
    private let probeQueue = DispatchQueue(label: "dev.stagebar.agent-signal.ax-probe", qos: .utility)
    private var isProbeInFlight = false
    private var observed: AgentWorkState = .idle
    private var observedDetail: String?
    /// 连续探测到空闲的次数：从「工作中」回到「空闲」要连续两次才算数。
    private var idleObservations = 0
    private var consecutiveFailures = 0

    init(
        hookSilence: @escaping @MainActor () -> TimeInterval?,
        onSnapshot: @escaping @MainActor (AgentSignalSnapshot?) -> Void
    ) {
        self.hookSilence = hookSilence
        self.onSnapshot = onSnapshot
    }

    deinit {
        timer?.invalidate()
    }

    /// 定时器只在开关打开时存在：关着的时候不该每 2 秒空转一次唤醒。
    private func updateTimer() {
        if isEnabled {
            guard timer == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tick()
                }
            }
            timer.tolerance = Self.interval * 0.2
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        resetObservation(notify: true)
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        updateTimer()
        tick()
    }

    /// 熄屏 / 锁屏期间轮询暂停，探测也跟着停。
    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        tick()
    }

    /// 条件可能变了（权限、Gemini 启动 / 退出）：立刻评估一次，不等下一个节拍。
    func refresh() {
        tick()
    }

    // MARK: - 节拍

    private var geminiProcessID: pid_t? {
        NSWorkspace.shared.runningApplications
            .first { $0.bundleIdentifier == Self.bundleID }?
            .processIdentifier
    }

    private var canProbe: Bool {
        guard isEnabled, !isPaused else { return false }
        guard AXIsProcessTrusted(), geminiProcessID != nil else { return false }
        // Hook 在说话就以 Hook 为准
        if let silence = hookSilence(), silence < Self.hookSilenceThreshold { return false }
        return true
    }

    private func tick() {
        let eligible = canProbe
        if eligible != isObserving {
            isObserving = eligible
            if !eligible {
                resetObservation(notify: true)
                return
            }
        }
        guard eligible, !isProbeInFlight, let processID = geminiProcessID else { return }
        isProbeInFlight = true
        probeQueue.async { [weak self] in
            let scan = GeminiAXObserver.scan(processIdentifier: processID)
            Task { @MainActor [weak self] in
                self?.ingestScan(scan)
            }
        }
    }

    /// 吃进一次探测结论（离线测试也从这里注入）。
    func ingestScan(_ scan: Scan?) {
        isProbeInFlight = false
        guard let scan else {
            consecutiveFailures += 1
            if consecutiveFailures >= Self.maxConsecutiveFailures { resetObservation(notify: true) }
            return
        }
        consecutiveFailures = 0

        switch scan.state {
        case .idle:
            guard observed != .idle else { return }
            idleObservations += 1
            if idleObservations >= 2 { resetObservation(notify: true) }
        case .working, .waiting:
            idleObservations = 0
            guard observed != scan.state || observedDetail != scan.detail else { return }
            observed = scan.state
            observedDetail = scan.detail
            onSnapshot(AgentSignalSnapshot(bundleID: Self.bundleID, state: scan.state, detail: scan.detail,
                                           updatedAt: Date(), source: .ax))
        case .justFinished:
            break
        }
    }

    private func resetObservation(notify: Bool) {
        let hadObservation = observed != .idle
        observed = .idle
        observedDetail = nil
        idleObservations = 0
        consecutiveFailures = 0
        if notify, hadObservation { onSnapshot(nil) }
    }

    // MARK: - 只读遍历（后台队列）

    /// 遍历需要的最小只读接口。正式实现是辅助功能属性（见 `scan(processIdentifier:)`）；
    /// 离线测试用一棵假树提供同一组闭包，跑的是同一份遍历、预算与分类逻辑。
    struct NodeReader<Node> {
        var role: (Node) -> String
        /// 控件的标签：标题优先，其次描述（见 `label(title:description:)`）。
        var label: (Node) -> String?
        var identifier: (Node) -> String
        var isEnabled: (Node) -> Bool
        var children: (Node) -> [Node]
    }

    /// 遍历预算。离线测试可以调小，验证预算耗尽之前先看到的是哪些信号。
    struct Budget {
        var maxNodes = GeminiAXObserver.maxNodes
        var maxDepth = GeminiAXObserver.maxDepth
        var shallowDepth = GeminiAXObserver.shallowDepth
        var capsuleDepth = GeminiAXObserver.capsuleDepth
        var tailChildren = GeminiAXObserver.tailChildren
        var maxDuration: TimeInterval = GeminiAXObserver.maxDuration
    }

    /// 一次遍历的结论；`state == nil` 表示得不出结论（预算或耗时用完时什么都没找到）。
    struct Outcome {
        let state: AgentWorkState?
        let detail: String?
        let visitedNodes: Int
        let completed: Bool
    }

    /// 探测某个进程的主窗口。
    nonisolated static func scan(processIdentifier: pid_t) -> Scan? {
        let app = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(app, messageTimeout)

        var window: AXUIElement?
        for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let candidate = elementAttribute(app, name) {
                window = candidate
                break
            }
        }
        if window == nil {
            window = (timed(app) { copyAttribute($0, kAXWindowsAttribute) } as? [AXUIElement])?.first
        }
        guard let window else { return nil }

        let outcome = traverse(root: window, role: kAXWindowRole, reader: makeAXReader(), budget: Budget())
        guard let state = outcome.state else { return nil }
        return Scan(state: state, detail: outcome.detail, visitedNodes: outcome.visitedNodes, completed: outcome.completed)
    }

    /// 遍历分两段，预算优先花在最可靠的信号上：
    ///
    /// 1. 逐层扫到 `shallowDepth` 为止。顶部工具栏的状态胶囊（第 2 层）最先被看到，命中「进行中 / 等待确认」
    ///    立刻返回；底部输入区（第 4 层）的停止按钮也在这一段里，不会被正文挤出局；
    /// 2. 剩下的子树倒序深搜——排在后面的子树、靠后的消息先访问，所以最新一轮对话最先被看到。
    ///    滚动区域只深入末尾 `tailChildren` 个有内容的子节点（最后几条消息）：审批按钮与生成中的控件
    ///    只会出现在最新一轮对话里，几十条历史消息的「复制 / 点赞」按钮不必挨个看，空闲时整棵窗口才走得完。
    ///
    /// 什么都没找到且没遍历完（预算 / 超时）时不算「空闲」，交给调用方按连续失败处理。
    nonisolated static func traverse<Node>(
        root: Node,
        role rootRole: String,
        reader: NodeReader<Node>,
        budget: Budget
    ) -> Outcome {
        let deadline = DispatchTime.now() + .milliseconds(Int(budget.maxDuration * 1000))
        var visited = 0
        var exhausted = false
        var stopEvidence: String?
        var approvalEvidence: String?

        /// 记一个节点；预算或耗时用完时记为「没遍历完」并返回 false
        func admit() -> Bool {
            if visited >= budget.maxNodes || DispatchTime.now() > deadline {
                exhausted = true
                return false
            }
            visited += 1
            return true
        }

        /// 逐个读子节点的角色时也看一眼时间：一个大容器有一百多个子节点，只读角色就要花掉一两百毫秒，
        /// 只在记节点时看时间会让一轮探测明显超出上限
        func overTime() -> Bool {
            if DispatchTime.now() > deadline {
                exhausted = true
                return true
            }
            return false
        }

        func outcome(_ decided: (state: AgentWorkState, detail: String)? = nil) -> Outcome {
            if let decided {
                return Outcome(state: decided.state, detail: decided.detail, visitedNodes: visited, completed: !exhausted)
            }
            // 审批优先于停止：等待中的运行也会显示停止按钮，但用户此刻要做的是确认
            if let approvalEvidence {
                return Outcome(state: .waiting, detail: approvalEvidence, visitedNodes: visited, completed: !exhausted)
            }
            if let stopEvidence {
                return Outcome(state: .working, detail: stopEvidence, visitedNodes: visited, completed: !exhausted)
            }
            return Outcome(state: exhausted ? nil : .idle, detail: nil, visitedNodes: visited, completed: !exhausted)
        }

        /// 看一个控件。返回非 nil 表示已经可以下结论（状态胶囊 / 审批按钮）；
        /// 停止按钮只记下证据，继续找优先级更高的审批按钮。
        func examine(_ node: Node, role: String, depth: Int) -> (state: AgentWorkState, detail: String)? {
            let label = reader.label(node)
            if depth <= budget.capsuleDepth, role == kAXButtonRole,
               let label, let state = statusCapsuleState(label) {
                return (state, label)
            }
            if approvalEvidence == nil, let label, isApprovalLabel(label), reader.isEnabled(node) {
                approvalEvidence = label
                return (.waiting, label)
            }
            if stopEvidence == nil {
                if let label, isStopLabel(label), reader.isEnabled(node) {
                    stopEvidence = label
                } else if isButtonKind(role) {
                    let identifier = reader.identifier(node)
                    if isStopIdentifier(identifier), reader.isEnabled(node) {
                        stopEvidence = label ?? identifier
                    }
                }
            }
            return nil
        }

        // 第一段：逐层扫到 shallowDepth
        var level: [(node: Node, role: String, isScrollContent: Bool)] = [(root, rootRole, false)]
        var frontier: [(node: Node, depth: Int, role: String, isScrollContent: Bool)] = []
        var depth = 0
        phaseOne: while !level.isEmpty {
            var nextLevel: [(node: Node, role: String, isScrollContent: Bool)] = []
            for (node, role, isScrollContent) in level {
                if isControl(role) {
                    guard admit() else { break phaseOne }
                    if let verdict = examine(node, role: role, depth: depth) { return outcome(verdict) }
                    continue
                }
                guard admit() else { break phaseOne }
                guard depth < budget.maxDepth else { continue }
                guard let pairs = childRoles(of: reader.children(node), reader: reader,
                                             tailOnly: role == kAXScrollAreaRole || isScrollContent,
                                             budget: budget, overTime: overTime)
                else { break phaseOne }
                for (child, childRole) in pairs {
                    if isControl(childRole) {
                        guard admit() else { break phaseOne }
                        if let verdict = examine(child, role: childRole, depth: depth + 1) { return outcome(verdict) }
                    } else if depth + 1 < budget.shallowDepth {
                        // 滚动区域的直接子节点继续保留 isScrollContent 标记，避免浅层滚动内容退化成全量扫描
                        nextLevel.append((child, childRole, role == kAXScrollAreaRole))
                    } else {
                        // 更深的容器留给第二段；滚动区域的直接子节点记下来，第二段只看它的末尾几条
                        frontier.append((child, depth + 1, childRole, role == kAXScrollAreaRole))
                    }
                }
            }
            // 工具栏排在这一层的最前面：状态胶囊是首要信号。其余保持文档顺序，
            // 第二段据此倒序深搜时才会先落到排在最后的主区域和最新的消息上
            level = nextLevel.filter { $0.role == kAXToolbarRole } + nextLevel.filter { $0.role != kAXToolbarRole }
            depth += 1
        }

        // 第二段：后出现的子树先访问（自然顺序入栈 = 倒序弹出）
        var pending = frontier
        phaseTwo: while let (node, nodeDepth, nodeRole, isScrollContent) = pending.popLast() {
            guard admit() else { break phaseTwo }
            guard nodeDepth < budget.maxDepth else { continue }
            // 滚动区域的内容容器就是消息列表：子节点太多时只看末尾几条，其余的连角色都不读
            guard let pairs = childRoles(of: reader.children(node), reader: reader,
                                         tailOnly: isScrollContent || nodeRole == kAXScrollAreaRole, budget: budget, overTime: overTime)
            else { break phaseTwo }
            var deeper: [(node: Node, depth: Int, role: String, isScrollContent: Bool)] = []
            for (child, childRole) in pairs {
                if isControl(childRole) {
                    guard admit() else { break phaseTwo }
                    if let verdict = examine(child, role: childRole, depth: nodeDepth + 1) { return outcome(verdict) }
                } else {
                    deeper.append((child, nodeDepth + 1, childRole, nodeRole == kAXScrollAreaRole))
                }
            }
            // 容器里的子容器多于 tailChildren 个时只深入末尾这几个；直接挂在它下面的控件上面已经挨个看过了
            let kept = deeper.count > budget.tailChildren ? Array(deeper.suffix(budget.tailChildren)) : deeper
            for entry in kept { pending.append(entry) }
        }
        return outcome()
    }

    /// 一个容器的直接子节点和它们的角色，被剪枝的角色已经滤掉。
    /// `tailOnly` 为真时只取末尾 `tailChildren` 个有内容的子节点——滚动区域直接装着很多子节点时
    /// （列表没有外层容器、每一行都是它的直接子节点）也是同一条规则；滚动条、列头不算数，免得占掉位置。
    /// 读角色的过程中超时就返回 nil。
    nonisolated private static func childRoles<Node>(
        of children: [Node],
        reader: NodeReader<Node>,
        tailOnly: Bool,
        budget: Budget,
        overTime: () -> Bool
    ) -> [(node: Node, role: String)]? {
        var kept: [(node: Node, role: String)] = []
        for child in tailOnly ? Array(children.reversed()) : children {
            if overTime() { return nil }
            let role = reader.role(child)
            if isPruned(role) || (tailOnly && role == kAXColumnRole) { continue }
            kept.append((child, role))
            if tailOnly, kept.count >= budget.tailChildren { break }
        }
        return tailOnly ? kept.reversed() : kept
    }

    /// 走辅助功能的读取实现：每次调用前都设好超时，Gemini 卡死时单次调用也不会等到系统默认的 6 秒。
    nonisolated private static func makeAXReader() -> NodeReader<AXUIElement> {
        NodeReader(
            role: { timed($0) { stringAttribute($0, kAXRoleAttribute) } },
            label: { element in
                let title = timed(element) { stringAttribute($0, kAXTitleAttribute) }
                // 标题不为空就不必再读描述：每次探测能省下几十次调用
                if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return Self.label(title: title, description: "") }
                return Self.label(title: "", description: timed(element) { stringAttribute($0, kAXDescriptionAttribute) })
            },
            identifier: { timed($0) { stringAttribute($0, kAXIdentifierAttribute) } },
            isEnabled: { timed($0) { copyAttribute($0, kAXEnabledAttribute) as? Bool ?? true } },
            children: { timed($0) { copyAttribute($0, kAXChildrenAttribute) as? [AXUIElement] ?? [] } }
        )
    }

    nonisolated private static let controlRoles: Set<String> = [
        kAXButtonRole, kAXMenuButtonRole, kAXPopUpButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXMenuItemRole,
    ]

    /// 状态胶囊 / 停止按钮只会是按钮：标识符只对它们多读一次。
    nonisolated private static let buttonRoles: Set<String> = [kAXButtonRole, kAXMenuButtonRole, "AXToggleButton"]

    /// 整棵跳过的子树：左侧历史列表（`AXOutline`，列表项的描述就是用户自己输入的提示词，既大又不该读）、
    /// 滚动条，以及只会有文字 / 图片、不会有按钮的角色（静态文本、标题、文本框、图片、表格、列表、菜单）。
    /// 只读一次角色就跳过，不取子节点。工具栏不在这里面——状态胶囊就在它的第 2 层；对话的行（`AXRow`）
    /// 和它的单元格也要进去，最新几条消息里的停止 / 审批按钮挂在它们下面。
    nonisolated private static let prunedRoles: Set<String> = [
        kAXOutlineRole, kAXTableRole, kAXBrowserRole, kAXListRole, kAXScrollBarRole, kAXMenuRole,
        kAXImageRole, kAXStaticTextRole, kAXTextAreaRole, "AXHeading",
    ]

    nonisolated private static func copyAttribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    /// 设好单次调用超时后再读。
    nonisolated private static func timed<T>(_ element: AXUIElement, _ read: (AXUIElement) -> T) -> T {
        AXUIElementSetMessagingTimeout(element, messageTimeout)
        return read(element)
    }

    /// 取出子元素。`AnyObject` 到 `AXUIElement` 的条件转换对 CoreFoundation 类型是不做校验的，
    /// 所以先比对类型 ID，再按同宽的引用 reinterpret。
    nonisolated private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    nonisolated private static func stringAttribute(_ element: AXUIElement, _ name: String) -> String {
        copyAttribute(element, name) as? String ?? ""
    }

    nonisolated private static func isControl(_ role: String) -> Bool {
        controlRoles.contains(role)
    }

    nonisolated private static func isButtonKind(_ role: String) -> Bool {
        buttonRoles.contains(role)
    }

    nonisolated private static func isPruned(_ role: String) -> Bool {
        prunedRoles.contains(role)
    }

    /// 按钮类控件的标签：标题优先，其次描述。超过 40 个字符的不当标签用。
    nonisolated static func label(title: String, description: String) -> String? {
        for text in [title, description] {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed.count <= 40 ? trimmed : nil }
        }
        return nil
    }

    // MARK: - 语义分类（纯函数）

    /// 去掉首尾空白、折叠内部空白、去掉省略号、统一小写。
    nonisolated static func normalize(_ label: String) -> String {
        let folded = label.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        var text = folded.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("…") || text.hasSuffix("...") {
            text = String(text.dropLast(text.hasSuffix("…") ? 1 : 3)).trimmingCharacters(in: .whitespaces)
        }
        return text.lowercased()
    }

    /// 状态胶囊里表示「进行中」的文案（已 normalize）。完整标签或前缀匹配都算。
    nonisolated private static let inProgressCapsules: [String] = [
        "正在启动", "正在思考", "正在生成", "正在运行", "运行中", "进行中", "处理中", "思考中",
        "starting", "thinking", "generating", "running", "working", "in progress",
    ]

    /// 状态胶囊里表示「等待用户确认」的文案（已 normalize）。
    nonisolated private static let waitingCapsules: [String] = [
        "等待确认", "需要确认", "需要批准", "需要操作", "待确认", "waiting", "needs approval", "needs input",
    ]

    /// 顶部状态胶囊的文案 → 状态。不是进行中 / 等待确认的文案（例如空闲时的「已完成」）返回 nil。
    /// 只认很短的标签：胶囊就几个字，长文本不可能是它，免得把别处的句子当成状态。
    nonisolated static func statusCapsuleState(_ label: String) -> AgentWorkState? {
        let text = normalize(label)
        guard !text.isEmpty, text.count <= 24 else { return nil }
        if inProgressCapsules.contains(where: { matchesCapsule(text, prefix: $0) }) { return .working }
        if waitingCapsules.contains(where: { matchesCapsule(text, prefix: $0) }) { return .waiting }
        return nil
    }

    /// 英文前缀后面不能紧跟字母或数字（`working` 不命中 `workington`）；中文没有词边界，前缀对上即可。
    nonisolated private static func matchesCapsule(_ text: String, prefix: String) -> Bool {
        guard text.hasPrefix(prefix) else { return false }
        let rest = text.dropFirst(prefix.count)
        guard let next = rest.first else { return true }
        if prefix.unicodeScalars.last.map({ $0.value >= 0x2E80 }) == true { return true }
        return !next.isLetter && !next.isNumber
    }

    /// 停止 / 取消按钮的标识符，如 `stop_button`、`cancel_button`（统一小写，连字符写成下划线）。
    /// 只认完整标识符或 `_stop_button` 这样的后缀：`tab_stop_model_selector` 里虽然带 stop，但它是在选模型。
    nonisolated static func isStopIdentifier(_ identifier: String) -> Bool {
        let id = normalize(identifier).replacingOccurrences(of: "-", with: "_")
        return ["stop", "stop_button", "cancel_button"].contains(id)
            || id.hasSuffix("_stop_button") || id.hasSuffix("_cancel_button")
    }

    /// 停止生成 = 正在工作。只认很短的完整标签。
    nonisolated static func isStopLabel(_ label: String) -> Bool {
        let text = normalize(label)
        guard !text.isEmpty, text.count <= 32 else { return false }
        if ["stop", "停止", "stop generating", "停止生成", "stop streaming", "stop response"].contains(text) {
            return true
        }
        return text.hasPrefix("stop generating ")
    }

    /// 允许 / 批准 = 等待用户确认。否定式（不允许、拒绝……）一律不算。
    nonisolated static func isApprovalLabel(_ label: String) -> Bool {
        let text = normalize(label)
        guard !text.isEmpty, text.count <= 32 else { return false }
        let negatives = ["don't", "don’t", "do not", "never", "not ", "disallow", "reject", "deny", "block", "不", "拒绝", "禁止"]
        if negatives.contains(where: { text.hasPrefix($0) }) { return false }
        if ["allow", "approve", "允许", "批准", "always allow", "allow once", "approve once", "proceed"].contains(text) {
            return true
        }
        if text.hasPrefix("allow ") || text.hasPrefix("approve ") || text.hasPrefix("always allow") { return true }
        return text.count <= 12 && (text.contains("允许") || text.contains("批准"))
    }
}
