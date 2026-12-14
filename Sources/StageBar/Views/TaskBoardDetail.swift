import AppKit
import SwiftUI

// MARK: - 看板右栏：选中任务的详情
//
// 标题 + Intervene（交给人的任务才能恢复）/ Live Execution Graph / 活动流 / 底部的 Communication & MCP Log 栏。

struct TaskBoardDetailPane: View, Equatable {
    /// 选中的任务：详情和它的执行图布局（后台读库时一起算好，见 `TaskBoardSnapshot.load`），这里不算。
    let selection: TaskBoardSnapshot.Selection?
    @Binding var selectedNodeID: String?
    @Binding var isLogExpanded: Bool
    let notice: TaskBoardNotice?
    let resumeStages: [String]
    let onOpenRawLogs: (String?) -> Void
    let onResume: (_ toStage: String?, _ maxRejections: Int?, _ maxTransitions: Int?) -> Void
    var onCancelDispatch: () -> Void = {}
    var onOpenACPSession: (TaskDispatchRecord) -> Void = { _ in }
    let onDispatch: (MailMessage, MailDispatchMode) -> Void

    /// 比数据、不比回调。父视图重算（换了项目、看板显示着时 Raw Logs 的状态在后台同步）而选中的任务、节点、提示条都没变，
    /// 就不重新铺右栏——右栏里有执行图和活动流，铺一遍不便宜（离屏实测：不做这个比较，换一次项目这里要重算 3.5 次，做了是 1 次）。
    static func == (lhs: TaskBoardDetailPane, rhs: TaskBoardDetailPane) -> Bool {
        lhs.selection == rhs.selection && lhs.selectedNodeID == rhs.selectedNodeID && lhs.isLogExpanded == rhs.isLogExpanded
            && lhs.notice == rhs.notice && lhs.resumeStages == rhs.resumeStages
    }

    var body: some View {
        let _ = CollabPerf.note(.boardDetailBody)
        if let selection {
            let detail = selection.detail
            VStack(alignment: .leading, spacing: 0) {
                TaskBoardDetailHeader(
                    task: detail.task, resumeStages: resumeStages,
                    onOpenRawLogs: { onOpenRawLogs(detail.task.threadID) }, onResume: onResume
                )
                if let dispatch = selection.latestDispatch {
                    TaskBoardDispatchBanner(
                        dispatch: dispatch,
                        resource: selection.dispatchResource,
                        onStop: onCancelDispatch,
                        onOpenSession: { onOpenACPSession(dispatch) }
                    )
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                }
                if let notice {
                    TaskBoardNoticeBanner(notice: notice)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                }
                TaskBoardGraphCard(graph: detail.graph, layout: selection.layout, selectedNodeID: $selectedNodeID)
                    .padding(.horizontal, 12)
                    .padding(.top, (notice == nil && selection.latestDispatch == nil) ? 10 : 0)
                TaskBoardActivityList(detail: detail, selectedNodeID: selectedNodeID) { selectedNodeID = nil }
                TaskBoardLogBar(
                    messages: detail.messages, isExpanded: isLogExpanded,
                    onToggle: { isLogExpanded.toggle() },
                    onOpenRawLogs: { onOpenRawLogs(detail.task.threadID) },
                    onDispatch: onDispatch
                )
            }
        } else {
            TaskBoardDetailPlaceholder()
        }
    }
}

// MARK: - 标题与 Intervene

private struct TaskBoardDetailHeader: View {
    let task: TaskRecord
    let resumeStages: [String]
    let onOpenRawLogs: () -> Void
    let onResume: (String?, Int?, Int?) -> Void

    private var isInterrupted: Bool { task.stage == TaskStage.needsHuman }

    /// 调高后的上限（见 `TaskIntervention.raisedLimits`）。
    private var raisedLimits: TaskIntervention.Choice { TaskIntervention.raisedLimits(task: task) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(task.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                trailingAction
            }
            HStack(spacing: 5) {
                Text("Driven by leader MCP")
                Text("·")
                Text(task.ownerRole)
                Text("·")
                Text(task.stage)
                Text("·")
                Text("v\(task.version)")
            }
            .font(.system(size: 9.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Driven by leader MCP，负责人 \(task.ownerRole)，阶段 \(task.stage)")
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    /// 交给人的任务：Intervene 菜单（调高上限恢复 / 不限次数 / 回到指定阶段 / 去处理）。其余任务只有一个入口去协作单。
    @ViewBuilder
    private var trailingAction: some View {
        if isInterrupted {
            let raised = raisedLimits
            Menu {
                // 两项上限里原来就是「不限」的那一项照旧写「不限」，不写成「打回 0」
                Button("恢复并继续 · " + TaskBoardText.raisedLimitsTitle(raised)) {
                    onResume(raised.toStage, raised.maxRejections, raised.maxTransitions)
                }
                Button("恢复并继续 · 不限次数") {
                    onResume(TaskIntervention.unlimited.toStage, TaskIntervention.unlimited.maxRejections, TaskIntervention.unlimited.maxTransitions)
                }
                ForEach(resumeStages, id: \.self) { stage in
                    Button("恢复到「\(stage)」· 上限调高") {
                        onResume(stage, raised.maxRejections, raised.maxTransitions)
                    }
                }
                Divider()
                Button("去处理：打开这个任务的协作单") {
                    onOpenRawLogs()
                }
            } label: {
                TaskBoardPillLabel(title: "Intervene", systemImage: "hand.raised.fill", prominent: true)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("任务交给了人：可以调高上限后恢复，或者去协作单里处理")
            .accessibilityLabel("Intervene")
        } else {
            Button(action: onOpenRawLogs) {
                TaskBoardPillLabel(title: "协作单", systemImage: "envelope", prominent: false)
            }
            .buttonStyle(.plain)
            .help("打开这个任务的协作单（Raw Logs）")
            .accessibilityLabel("打开这个任务的协作单")
        }
    }
}

/// 顶栏右侧的胶囊标签：强调色实心，或者底色薄雾。
struct TaskBoardPillLabel: View {
    let title: String
    let systemImage: String
    let prominent: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(prominent ? Color.onAccent : Color.primary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(prominent ? Color.accentFill(0.9) : Color.primary.opacity(0.08), in: Capsule())
        .contentShape(Capsule())
    }
}

private struct TaskBoardDispatchBanner: View {
    let dispatch: TaskDispatchRecord
    let resource: HeadlessResourceUsage?
    let onStop: () -> Void
    let onOpenSession: () -> Void

    @State private var isTraceExpanded: Bool = false
    @State private var didCopyTrace: Bool = false

    private var isRunning: Bool { dispatch.status == .running }

    private var hasTraceContent: Bool {
        !dispatch.executionLog.isEmpty || !dispatch.stderrTail.isEmpty || !dispatch.errorMessage.isEmpty
    }

    private var tintColor: Color {
        switch dispatch.status {
        case .running, .queued:
            return dispatch.lastToolCall.contains("待审批") ? Color.statusOrange : Color.statusGreen
        case .completed:
            return Color.statusGreen
        case .needsHuman:
            return Color.statusOrange
        case .failed:
            return Color.statusRed
        case .cancelled:
            return .secondary
        }
    }

    private var statusTitle: String {
        switch dispatch.status {
        case .queued: return "排队中"
        case .running:
            return dispatch.lastToolCall.contains("待审批") ? "🟠 等待权限审批" : "无头 ACP 运行中"
        case .completed: return "最近派发已完成"
        case .needsHuman: return "派发中断 · 待人工"
        case .failed: return "最近派发失败"
        case .cancelled: return "派发已取消"
        }
    }

    private var elapsedLabel: String? {
        let endMs = dispatch.finishedAt ?? dispatch.updatedAt
        guard endMs >= dispatch.startedAt else { return nil }
        let secs = max(0, Int((endMs - dispatch.startedAt) / 1000))
        if secs < 60 { return "\(secs)s" }
        return "\(secs / 60)m\(secs % 60)s"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(tintColor)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(statusTitle)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(tintColor)
                        Text("·")
                            .foregroundStyle(.secondary)
                        Text("\(dispatch.role) (\(dispatch.agentID))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if dispatch.reusedSession {
                            Text("热复用")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(Color.statusGreen)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.statusGreen.opacity(0.12), in: Capsule())
                        }
                        if dispatch.permissionPolicy == .autoAll {
                            Text("免审批")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(Color.statusOrange)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.statusOrange.opacity(0.12), in: Capsule())
                        }
                        if let elapsedLabel {
                            Text(elapsedLabel)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if isRunning, let resourceText = formattedResource {
                            Text(resourceText)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !dispatch.errorMessage.isEmpty {
                        Text(dispatch.errorMessage)
                            .font(.system(size: 9.8))
                            .foregroundStyle(tintColor)
                            .lineLimit(2)
                    } else if !dispatch.lastToolCall.isEmpty {
                        Text("最近动作：\(dispatch.lastToolCall)")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 4)

                Button(action: onOpenSession) {
                    HStack(spacing: 3) {
                        Image(systemName: "terminal")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text("ACP 会话")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3.5)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("在 ACP 工作台中打开此角色会话（支持查看实时消息流或审批权限）")

                if hasTraceContent {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isTraceExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: isTraceExpanded ? "chevron.up" : "list.bullet.rectangle")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text(isTraceExpanded ? "收起轨迹" : "执行轨迹")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 7.5)
                        .padding(.vertical, 3.5)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("展开查看本次无头 ACP 派发的工具调用时间线与 stderr 输出")
                }

                if isRunning {
                    Button(action: onStop) {
                        HStack(spacing: 3) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("停止")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(Color.statusRed)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Color.statusRed.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("向无头 ACP 子进程发送 session/cancel 并停止执行")
                    .accessibilityLabel("停止无头 ACP 执行")
                }
            }

            if isTraceExpanded && hasTraceContent {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("ACP 执行轨迹与标准错误（dispatch \(String(dispatch.dispatchID.prefix(8)))）")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(combinedTraceText, forType: .string)
                            didCopyTrace = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                                didCopyTrace = false
                            }
                        } label: {
                            Text(didCopyTrace ? "已复制 ✓" : "复制日志")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(didCopyTrace ? Color.statusGreen : .secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    ScrollView {
                        Text(combinedTraceText)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 150)
                    .padding(7)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tintColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tintColor.opacity(0.24), lineWidth: 1)
        )
        .onAppear {
            if (dispatch.status == .needsHuman || dispatch.status == .failed) && hasTraceContent {
                isTraceExpanded = true
            }
        }
        .onChange(of: dispatch.dispatchID) { _, _ in
            isTraceExpanded = (dispatch.status == .needsHuman || dispatch.status == .failed) && hasTraceContent
        }
    }

    private var combinedTraceText: String {
        var blocks: [String] = []
        if !dispatch.errorMessage.isEmpty {
            blocks.append("【异常/中断原因】\n\(dispatch.errorMessage)")
        }
        if !dispatch.executionLog.isEmpty {
            blocks.append("【工具调用与事件轨迹】\n\(dispatch.executionLog)")
        }
        if !dispatch.stderrTail.isEmpty {
            blocks.append("【stderr 输出尾部】\n\(dispatch.stderrTail)")
        }
        if blocks.isEmpty && !dispatch.lastToolCall.isEmpty {
            blocks.append("最近动作：\(dispatch.lastToolCall)")
        }
        return blocks.joined(separator: "\n\n")
    }

    private var formattedResource: String? {
        guard let resource, resource.memoryBytes > 0 else { return nil }
        let mb = Double(resource.memoryBytes) / (1024.0 * 1024.0)
        let memStr = mb >= 1024 ? String(format: "%.1f GB", mb / 1024.0) : String(format: "%.0f MB", max(1, mb))
        return String(format: "%@ · %.0f%%", memStr, resource.cpuPercent)
    }
}

private struct TaskBoardNoticeBanner: View {
    let notice: TaskBoardNotice

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 10, weight: .semibold))
            Text(notice.text)
                .font(.system(size: 10.5))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(notice.isError ? Color.statusRed : Color.statusGreen)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill((notice.isError ? Color.statusRed : Color.statusGreen).opacity(0.12))
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(notice.text)
    }
}

private struct TaskBoardDetailPlaceholder: View {
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary)
            Text("选一个任务")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            Text("它的执行图、活动流和协作单会显示在这里")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Live Execution Graph

struct TaskBoardGraphCard: View {
    let graph: TaskExecutionGraph
    /// 布局随数据一起算好（`TaskBoardSnapshot.load`）：以前这张卡片算一遍、画布自己又算一遍。
    let layout: TaskGraphLayout
    @Binding var selectedNodeID: String?

    var body: some View {
        let _ = CollabPerf.note(.graphCardBody)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Live Execution Graph (Runtime)")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Text(Self.caption(graph))
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            TaskExecutionGraphView(graph: graph, selectedNodeID: selectedNodeID, layout: layout) { nodeID in
                selectedNodeID = nodeID
            }
            .frame(height: TaskGraphViewport.viewportHeight(contentHeight: layout.contentSize.height, scale: 1))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            )
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
    }

    /// 图的说明：任务图还是阶段图、几个节点；截断了的说明只画了前多少个。
    static func caption(_ graph: TaskExecutionGraph) -> String {
        let kind = graph.kind == .tasks ? "任务图 · \(graph.nodes.count) 个任务" : "阶段图 · 实际走过的 \(graph.nodes.count) 个阶段"
        return graph.truncated ? kind + " · 只画前 \(TaskExecutionGraph.nodeLimit) 个" : kind
    }
}

// MARK: - 活动流

private struct TaskBoardActivityList: View {
    let detail: TaskBoardDetail
    let selectedNodeID: String?
    let onClearSelection: () -> Void

    /// 算活动流要用的输入：任务详情和选中的节点，哪一个变了都要重算。以前是每次 `body` 都现算一遍。
    private struct Input: Equatable {
        var detail: TaskBoardDetail
        var selectedNodeID: String?
    }

    /// 已经铺出来的那一段。先空着把滚动视图铺出来，`onAppear` 再放进去：这时滚动视图已经在那儿了，
    /// 「滚到最后一条」才落得准（和信箱里主题视图同一个路数：数据总是晚于滚动视图到位）。
    @State private var shown = TaskBoardText.ActivityRows()
    /// 任务图里不选节点时，活动流的每条事件要标出它属于哪个任务。
    @State private var taskTitles: [String: String] = [:]

    /// 输入变了才算（不在 `body` 里算）。
    private static func derive(_ input: Input) -> (rows: TaskBoardText.ActivityRows, titles: [String: String]) {
        let rows = CollabPerf.time(.activityRows) {
            TaskBoardText.activityRows(of: CollabPerf.time(.activityCollect) { input.detail.activity(selectedNodeID: input.selectedNodeID) })
        }
        let titles = Dictionary(input.detail.graph.nodes.map { ($0.taskID, $0.title) }, uniquingKeysWith: { first, _ in first })
        return (rows, titles)
    }

    private func show(_ derived: (rows: TaskBoardText.ActivityRows, titles: [String: String])) {
        shown = derived.rows
        taskTitles = derived.titles
    }

    var body: some View {
        let _ = CollabPerf.note(.activityBody)
        let selected = selectedNodeID.flatMap { detail.graph.node(id: $0) }
        let events = shown.events
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Activity")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.secondary)
                Text("·")
                    .foregroundStyle(.tertiary)
                Text(selected?.title ?? "全部")
                    .font(.system(size: 10.5, weight: selected == nil ? .regular : .semibold))
                    .foregroundStyle(selected == nil ? Color.secondary : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if selected != nil {
                    Button("全部") {
                        onClearSelection()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10))
                    .accessibilityLabel("活动流回到全部")
                }
                Text(shown.truncated ? "最近 \(events.count) 条" : "\(events.count) 条")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 4)
            Divider().opacity(0.22)
            if events.isEmpty {
                Text("还没有动态")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        // 不用 LazyVStack：懒加载的行按「估出来的高度」决定铺不铺，贴底打开时上面几条会是空白
                        // （离屏实测：第 1 条、第 6 条整条没画）。条数有上限（`TaskBoardText.activityLimit`），全铺开不慢。
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(shown.events.enumerated()), id: \.element.eventID) { offset, event in
                                // 这件事之前的负责人：同一条流里的上一件事结束时的负责人；它是第一件时还不知道
                                TaskBoardActivityRow(
                                    event: event,
                                    ownerBefore: offset < shown.ownerBefore.count ? shown.ownerBefore[offset] : nil,
                                    taskTitle: detail.graph.kind == .tasks && selected == nil ? taskTitles[event.taskID] ?? "" : nil
                                )
                                .id(event.eventID)
                                Divider().opacity(0.14)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                    }
                    .onChange(of: shown.lastEventID) { _, lastID in
                        // 打开、换任务、来了新事件都停在最新的一条。放得下的时候滚到底就是顶。
                        // 不用 `.defaultScrollAnchor(.bottom)`：离屏实测它只在内容尺寸变化时才生效，
                        // 不懒加载的 VStack 第一遍布局尺寸就定了，锚点一次都没用上（停在第一条）。
                        guard let lastID else { return }
                        withAnimation(.easeOut(duration: 0.16)) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                        // 行刚放进去时可能还没排好位：等布局稳定再不带动画校正一次（信箱里主题视图同一个做法）
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .onAppear { show(Self.derive(Input(detail: detail, selectedNodeID: selectedNodeID))) }
        .onChange(of: Input(detail: detail, selectedNodeID: selectedNodeID)) { _, input in
            show(Self.derive(input))
        }
    }
}

private struct TaskBoardActivityRow: View {
    let event: TaskEventRecord
    /// 这件事之前任务的负责人（第一件事是 nil）。
    let ownerBefore: String?
    /// 任务图里不选节点时，标出这条事件属于哪个任务。
    let taskTitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(AgentMailNormalizer.formatClockTime(ms: event.createdAt))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text("\(event.fromRole) → \(event.toRole)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let taskTitle {
                    Text(taskTitle)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if event.action == .reject {
                    TaskBoardTag(text: "Returned", color: Color.statusOrange)
                }
                if event.action == .circuitBreak {
                    TaskBoardTag(text: "Circuit Break", color: Color.statusRed)
                }
            }
            Text(TaskBoardText.activityTitle(event, ownerBefore: ownerBefore))
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if !event.deviationNote.isEmpty {
                Text(event.deviationNote)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !event.actorModelID.isEmpty {
                Text(event.actorModelID)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
}

private struct TaskBoardTag: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
            .fixedSize()
    }
}

// MARK: - Communication & MCP Log

/// 信箱降级成的一行：收起时只有标题和数量，展开才看这个任务协作单里的邮件。「去处理」原样保留。
private struct TaskBoardLogBar: View {
    let messages: [MailMessage]
    let isExpanded: Bool
    let onToggle: () -> Void
    let onOpenRawLogs: () -> Void
    let onDispatch: (MailMessage, MailDispatchMode) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.22)
            HStack(spacing: 0) {
                Button(action: onToggle) {
                    HStack(spacing: 6) {
                        Image(systemName: "envelope")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("Communication & MCP Log (\(messages.count))")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "收起 Communication & MCP Log" : "展开 Communication & MCP Log")
                if !messages.isEmpty {
                    Button(action: onOpenRawLogs) {
                        Text("Raw Logs")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("在信箱里打开这个任务的协作单")
                    .padding(.trailing, 8)
                }
            }
            if isExpanded {
                expandedContent
            }
        }
    }

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if messages.isEmpty {
                Text("这个任务所在的协作单里还没有邮件")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(messages.reversed()) { message in
                            TaskBoardLogRow(message: message, onDispatch: onDispatch)
                            Divider().opacity(0.10)
                        }
                    }
                }
                .frame(height: min(CGFloat(messages.count) * 30 + 4, 150))
            }
            HStack(spacing: 6) {
                Button("在 Raw Logs 里查看全部") {
                    onOpenRawLogs()
                }
                .buttonStyle(.link)
                .font(.system(size: 10))
                Spacer(minLength: 4)
                Text("「去处理」会切到收件角色关联的 App")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .background(Color.primary.opacity(0.035))
    }
}

private struct TaskBoardLogRow: View {
    let message: MailMessage
    let onDispatch: (MailMessage, MailDispatchMode) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(message.status == .unread ? Color.accentColor : Color.primary.opacity(0.18))
                .frame(width: 5.5, height: 5.5)
            Text("\(message.fromRole) → \(message.toRole)")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(message.subject)
                .font(.system(size: 10.5))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(AgentMailNormalizer.formatClockTime(ms: message.createdAt))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.tertiary)
            MailDispatchButton(targetName: message.toRole, showsTitle: true) { mode in
                onDispatch(message, mode)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
}
