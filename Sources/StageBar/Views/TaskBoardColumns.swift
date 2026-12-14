import SwiftUI

// MARK: - 看板左栏（PROJECTS / AGENT POOL）与中栏（任务树）
//
// 都在 `TaskBoardView` 的数据上画：左栏只读，中栏把筛选、折叠、选中写回给容器。行与行的几何用固定高度，
// 卡片和行里的字都是一行（多了截断），列表不会因为某一行特别长而跳动。

/// 竖分割线（和信箱的三栏一致）。
struct TaskBoardDivider: View {
    var body: some View {
        Divider().opacity(0.22)
    }
}

struct TaskBoardSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 9, weight: .bold))
            .kerning(0.6)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 左栏

struct TaskBoardSidebarColumn: View {
    let projects: [MailProjectSummary]
    /// 看板此刻在用的项目（`selectedProjectID` 为空时是第一个）。
    let activeProjectID: String?
    let onSelectProject: (String) -> Void
    let agents: [AgentRecord]
    var verifyingAgentIDs: Set<String> = []
    var verificationReports: [String: AgentConnectivityReport] = [:]
    var existingRolesProvider: ((String) -> [ProjectRoleRecord])? = nil
    var onSaveRole: ((String, ProjectRoleInput) throws -> Void)? = nil
    var onVerifyAgent: ((String) -> Void)? = nil
    var onVerifyAllAgents: (() -> Void)? = nil
    /// 打开全局 Agent Pool 管理弹窗；传入 `agentID` 时直接定位到该条目。
    var onManageAgentPool: ((String?) -> Void)? = nil

    @State private var showingRoleEditor = false

    private var activeProject: MailProjectSummary? {
        guard let activeProjectID else { return nil }
        return projects.first(where: { $0.id == activeProjectID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                TaskBoardSectionHeader(title: "PROJECTS")
                if let activeProject, onSaveRole != nil {
                    Button {
                        showingRoleEditor = true
                    } label: {
                        Label("角色", systemImage: "person.badge.plus")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 10)
                    .help("管理项目「\(activeProject.project.displayName)」的角色与 Agent Pool 分配")
                    .popover(isPresented: $showingRoleEditor, arrowEdge: .trailing) {
                        ProjectRoleEditorPopover(
                            projectID: activeProject.id,
                            projectName: activeProject.project.displayName,
                            agents: agents,
                            existingRoles: existingRolesProvider?(activeProject.id) ?? [],
                            onSave: { input in
                                try onSaveRole?(activeProject.id, input)
                            },
                            onClose: { showingRoleEditor = false }
                        )
                    }
                }
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 2) {
                    ForEach(projects) { project in
                        TaskBoardProjectRow(
                            project: project, isSelected: project.id == activeProjectID,
                            action: { onSelectProject(project.id) }
                        )
                    }
                    if projects.isEmpty {
                        Text("还没有项目")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                    }
                }
                .padding(.horizontal, 8)
            }
            .frame(maxHeight: .infinity)
            HStack(spacing: 4) {
                TaskBoardSectionHeader(title: "AGENT POOL")
                if let onManageAgentPool {
                    Button {
                        onManageAgentPool(nil)
                    } label: {
                        Label("管理", systemImage: "slider.horizontal.3")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("管理全局 Agent Pool（新增自定义 Agent、设置 model_id、归档与自检）")
                }
                if let onVerifyAllAgents, !agents.isEmpty {
                    Button {
                        onVerifyAllAgents()
                    } label: {
                        if !verifyingAgentIDs.isEmpty {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("自检", systemImage: "checkmark.shield")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 10)
                    .disabled(!verifyingAgentIDs.isEmpty)
                    .help("对全局 Agent Pool 执行只读连通性与能力自检（不抢前台焦点）")
                } else if onManageAgentPool != nil {
                    Spacer().frame(width: 8)
                }
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 2) {
                    ForEach(agents) { agent in
                        TaskBoardAgentRow(
                            agent: agent,
                            report: verificationReports[agent.agentID],
                            isVerifying: verifyingAgentIDs.contains(agent.agentID),
                            onVerify: onVerifyAgent.map { verify in { verify(agent.agentID) } },
                            onEdit: onManageAgentPool.map { manage in { manage(agent.agentID) } }
                        )
                    }
                    if agents.isEmpty {
                        Text("Agent 池是空的")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .frame(maxHeight: 236)
        }
        .padding(.top, 8)
        .background(Color.primary.opacity(0.035))
    }
}

/// 项目行：名字 + 进行中的任务数（熔断过的另有一个红色小三角）。行尾的角标要探出行底时用 `fixedSize`，不占文字的宽度。
struct TaskBoardProjectRow: View {
    let project: MailProjectSummary
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(project.project.displayName)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if project.circuitBrokenTasksCount > 0 {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.statusRed)
                }
                Text("\(project.openTasksCount)")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(isSelected ? Color.onAccent : .secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        isSelected ? Color.accentFill(0.9) : Color.primary.opacity(0.08),
                        in: Capsule()
                    )
                    .fixedSize()
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.accentColor.opacity(isSelected ? 0.16 : 0))
        )
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var text = "项目 \(project.project.displayName)，\(project.openTasksCount) 个进行中的任务"
        if project.circuitBrokenTasksCount > 0 { text += "，\(project.circuitBrokenTasksCount) 个熔断" }
        return text
    }
}

/// Agent 池的一行：状态灯 + 名字 + 已验证勾标 + 通道 + 状态；点击展开连通性自检详情弹窗。
struct TaskBoardAgentRow: View {
    let agent: AgentRecord
    var report: AgentConnectivityReport? = nil
    var isVerifying: Bool = false
    var onVerify: (() -> Void)? = nil
    var onEdit: (() -> Void)? = nil

    @State private var showingPopover = false

    var body: some View {
        Button {
            showingPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(Self.lightColor(agent.status))
                    .frame(width: 7, height: 7)
                Text(agent.displayName)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isVerifying {
                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                } else if agent.isConnectivityVerified {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 8.5))
                        .foregroundStyle(Color.statusGreen)
                }
                Spacer(minLength: 4)
                Text(agent.channelType.rawValue.uppercased())
                    .font(.system(size: 8, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(agent.status.rawValue)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Self.textColor(agent.status))
                    .frame(width: 40, alignment: .trailing)
            }
            .padding(.horizontal, 6)
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpSummary)
        .popover(isPresented: $showingPopover, arrowEdge: .trailing) {
            AgentVerificationPopover(
                agent: agent,
                report: report,
                isVerifying: isVerifying,
                onVerify: { onVerify?() },
                onEdit: onEdit.map { edit in
                    {
                        showingPopover = false
                        edit()
                    }
                }
            )
        }
        .contextMenu {
            if let onVerify {
                Button("立即验证连通性", action: onVerify)
            }
            if let onEdit {
                Button("编辑 / 管理 Agent…", action: onEdit)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(agent.displayName)，\(agent.channelType.rawValue)，\(agent.status.rawValue)")
    }

    private var helpSummary: String {
        if !agent.verificationSummary.isEmpty {
            return "\(agent.displayName)：\(agent.verificationSummary)（点击查看能力与自检详情）"
        }
        return "\(agent.displayName)（点击查看并执行连通性自检）"
    }

    static func lightColor(_ status: AgentPoolStatus) -> Color {
        switch status {
        case .online, .idle: return Color.statusGreen
        case .busy: return Color.statusOrange
        case .offline: return Color.secondary
        }
    }

    static func textColor(_ status: AgentPoolStatus) -> Color {
        switch status {
        case .online, .idle: return Color.statusGreen
        case .busy: return Color.statusOrange
        case .offline: return .secondary
        }
    }
}

// MARK: - 中栏

struct TaskBoardTaskListColumn: View {
    let index: TaskIndex
    var activeDispatches: [String: TaskDispatchRecord] = [:]
    @Binding var filter: TaskBoardFilter
    @Binding var collapsed: Set<String>
    @Binding var selectedTaskID: String?
    /// 自己观察搜索词：在顶栏敲字时只有这一栏重算。
    @ObservedObject var search: TaskBoardSearchModel

    private var rows: [TaskBoardRow] {
        TaskTreeRules.boardRows(index: index, filter: filter, query: search.text, collapsed: collapsed)
    }

    var body: some View {
        let _ = CollabPerf.note(.boardListBody)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                ForEach(TaskBoardFilter.allCases) { item in
                    TaskBoardFilterChip(filter: item, isOn: item == filter) { filter = item }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            if rows.isEmpty {
                TaskBoardListEmptyState(
                    hasTasks: !index.roots.isEmpty,
                    isFiltering: filter != .all || !search.text.trimmingCharacters(in: .whitespaces).isEmpty
                )
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 4) {
                        ForEach(rows) { row in
                            TaskBoardTreeRow(
                                row: row,
                                activeDispatch: activeDispatches[row.task.taskID],
                                isSelected: row.task.taskID == selectedTaskID,
                                action: { selectedTaskID = row.task.taskID },
                                onToggle: { toggle(row.task.taskID) }
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
            }
        }
    }

    private func toggle(_ taskID: String) {
        if collapsed.contains(taskID) {
            collapsed.remove(taskID)
        } else {
            collapsed.insert(taskID)
        }
    }
}

struct TaskBoardFilterChip: View {
    let filter: TaskBoardFilter
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(filter.rawValue)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isOn ? Color.onAccent : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(isOn ? Color.accentFill(0.9) : Color.primary.opacity(0.07), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("筛选 \(filter.rawValue)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// 顶层任务是一张卡片（标题、汇总、负责人、阶段）；子任务是缩进的一行。有子任务的任务行尾有一个折叠箭头。
struct TaskBoardTreeRow: View {
    let row: TaskBoardRow
    var activeDispatch: TaskDispatchRecord? = nil
    let isSelected: Bool
    let action: () -> Void
    let onToggle: () -> Void

    var body: some View {
        if row.depth == 0 {
            card
        } else {
            childRow
        }
    }

    // MARK: 顶层卡片

    private var card: some View {
        HStack(spacing: 0) {
            Button(action: action) {
                cardContent
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("任务 \(row.task.title)，\(row.summary.label)，负责人 \(row.task.ownerRole)，阶段 \(row.task.stage)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            if row.hasChildren {
                toggleButton(width: 24, height: 50)
                    .accessibilityLabel(row.isCollapsed ? "展开「\(row.task.title)」的子任务" : "收起「\(row.task.title)」的子任务")
            } else {
                Spacer().frame(width: 4)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.07),
                    lineWidth: 1
                )
        )
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle()
                    .fill(Self.tintColor(row.summary))
                    .frame(width: 6.5, height: 6.5)
                Text(row.task.title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if activeDispatch?.status == .running {
                    Text("ACP")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.statusGreen)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.statusGreen.opacity(0.14), in: Capsule())
                        .fixedSize()
                }
            }
            Text(row.summary.label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Self.tintColor(row.summary))
                .lineLimit(1)
            HStack(spacing: 5) {
                Text(row.task.ownerRole)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                TaskBoardStageTag(stage: row.task.stage)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    // MARK: 子任务行

    private var childRow: some View {
        HStack(spacing: 0) {
            Spacer().frame(width: CGFloat(min(row.depth, 6)) * 13)
            Button(action: action) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Self.tintColor(row.summary))
                        .frame(width: 5.5, height: 5.5)
                    Text(row.task.title)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if activeDispatch?.status == .running {
                        Circle()
                            .fill(Color.statusGreen)
                            .frame(width: 5, height: 5)
                            .help("无头 ACP 子 Agent 正在运行")
                    }
                    TaskBoardStageTag(stage: row.task.stage)
                    Text(row.task.ownerRole)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(width: 56, alignment: .trailing)
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.03))
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("子任务 \(row.task.title)，\(row.task.stage)，负责人 \(row.task.ownerRole)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            if row.hasChildren {
                toggleButton(width: 20, height: 22)
                    .accessibilityLabel(row.isCollapsed ? "展开「\(row.task.title)」的子任务" : "收起「\(row.task.title)」的子任务")
            } else {
                Spacer().frame(width: 5)
            }
        }
    }

    /// 行尾的折叠箭头：只管展开 / 收起，不会顺带选中这一行。
    private func toggleButton(width: CGFloat, height: CGFloat) -> some View {
        Button(action: onToggle) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(row.isCollapsed ? 0 : 90))
                .frame(width: width, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 汇总的颜色：结单绿、交给人红、在等上游橙、其余强调色。
    static func tintColor(_ summary: TaskTreeSummary) -> Color {
        if summary.allClosed { return Color.statusGreen }
        if summary.needsHuman { return Color.statusRed }
        if summary.waitingOn > 0 { return Color.statusOrange }
        return Color.accentColor
    }
}

struct TaskBoardStageTag: View {
    let stage: String

    var body: some View {
        Text(stage)
            .font(.system(size: 8.5, design: .monospaced))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }
}

struct TaskBoardListEmptyState: View {
    let hasTasks: Bool
    let isFiltering: Bool

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: isFiltering ? "line.3.horizontal.decrease.circle" : "square.stack.3d.up")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(.secondary)
            Text(isFiltering ? "没有符合条件的任务" : "还没有任务")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            if isFiltering {
                Text("换一个筛选，或者清空右上角的搜索")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else {
                Text("Agent 调用 update_task 建任务之后会出现在这里；带 parent_task_id 的子任务缩进排在它下面")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
