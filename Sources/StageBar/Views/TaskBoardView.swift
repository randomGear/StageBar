import SwiftUI

// MARK: - 执行驱动的任务看板（协作台的第一屏）
//
// 左栏：项目 + Agent 池；中栏：顶层任务卡片 + 可折叠的子任务行；右栏：选中任务的执行图、活动流、日志栏。
// 数据是「执行驱动」的：只画实际发生过的东西（任务、阶段、依赖、事件）。Agent 通过 MCP 每写一次邮局，
// 变更计数就加一，这里去后台重读一遍。没有硬编码的阶段，也不画占位节点。
//
// 这个视图不观察 `StageStore`（原因见 `AgentMailFeed` 文件头），只观察转发过来的 `feed`。读库一律走 `StageStore.loadTaskBoard`：在后台读完、把索引和布局都算好再回来，
// 回来的结果和现在一样就不动界面。

/// 协作台窗口现在显示哪一屏：任务看板、ACP 会话，还是 Raw Logs（协作信箱）。
enum MailWindowMode: String {
    case board
    case acp
    case rawLogs
}

enum TaskBoardMetrics {
    static let sidebarWidth: CGFloat = 196
    static let listWidth: CGFloat = 300
}

/// 右栏顶上的一条提示（恢复成功 / 失败）。
struct TaskBoardNotice: Equatable {
    var text: String
    var isError: Bool
}

struct TaskBoardView: View, Equatable {
    /// 只用来调动作和读库。
    let store: StageStore
    /// 只观察和协作有关的那几样：项目列表、邮局的变更计数。
    @ObservedObject var feed: AgentMailFeed
    @Binding var selectedProjectID: String?
    /// 顶栏搜索框里的字：只让中栏自己观察，敲字时这个视图和右栏都不重算。
    let search: TaskBoardSearchModel
    /// 选中的任务和筛选放在窗口那一层（`AgentMailWindowView`）：切去 Raw Logs 再回来，看板还停在刚才那个任务上。
    @Binding var selectedTaskID: String?
    @Binding var filter: TaskBoardFilter
    /// 切到 Raw Logs；带上主题就落到那个协作单上。
    let onOpenRawLogs: (_ threadID: String?) -> Void

    @State private var tasks: [TaskRecord] = []
    @State private var agents: [AgentRecord] = []
    @State private var activeDispatches: [String: TaskDispatchRecord] = [:]
    /// `tasks` 的索引。任务变了才换（后台读库时顺手算好），不在 `body` 里算。
    @State private var index = TaskIndex([])
    @State private var collapsed: Set<String> = []
    /// 右栏选中的任务：详情和它的执行图布局。
    @State private var selection: TaskBoardSnapshot.Selection?
    @State private var selectedNodeID: String?
    @State private var isLogExpanded = false
    @State private var notice: TaskBoardNotice?
    /// 读库的世代：结果回来时已经又重读了一次（或者切了项目 / 任务）就丢弃。
    @State private var loadGeneration = 0
    @State private var editingAgentMode: AgentEditorMode? = nil

    /// `selectedProjectID` 可能为空、或者指向已经删掉的项目：真正在用的项目以这个为准（和信箱左栏一个规矩，取第一个）。
    private var projectID: String? {
        if let selectedProjectID, feed.projects.contains(where: { $0.id == selectedProjectID }) {
            return selectedProjectID
        }
        return feed.projects.first?.id
    }

    /// 什么时候该重读：邮局里写过一次，或者项目列表变了（刷新、项目增删）。并成一个值，同一拍里两样都变也只读一次。
    private struct DataTrigger: Equatable {
        var collaborationTick: UInt64
        var projects: [MailProjectSummary]
    }

    private var dataTrigger: DataTrigger {
        DataTrigger(collaborationTick: feed.collaborationTick, projects: feed.projects)
    }

    /// 窗口因为别的原因重算时（看板显示着、Raw Logs 的状态还在后台同步），项目、选中的任务、筛选、转发和搜索的对象都没变，
    /// 就不重算看板。回调不参与比较；`feed` 自己发布了照旧驱动这里的更新，绑定的值变了也照旧，不靠这个比较。
    static func == (lhs: TaskBoardView, rhs: TaskBoardView) -> Bool {
        lhs.feed === rhs.feed && lhs.search === rhs.search
            && lhs.selectedProjectID == rhs.selectedProjectID && lhs.selectedTaskID == rhs.selectedTaskID && lhs.filter == rhs.filter
    }

    /// 人工恢复可以回到的阶段（见 `TaskIntervention.stages`）。
    private var resumeStages: [String] {
        guard let selection else { return [] }
        return TaskIntervention.stages(events: selection.detail.eventsByTask[selection.detail.task.taskID] ?? [])
    }

    var body: some View {
        let _ = CollabPerf.note(.boardBody)
        HStack(spacing: 0) {
            TaskBoardSidebarColumn(
                projects: feed.projects,
                activeProjectID: projectID,
                onSelectProject: { selectedProjectID = $0 },
                agents: agents.isEmpty ? feed.agents : agents,
                verifyingAgentIDs: feed.verifyingAgentIDs,
                verificationReports: feed.verificationReports,
                existingRolesProvider: { pid in store.fetchProjectRoles(projectID: pid) },
                onSaveRole: { pid, input in try store.saveProjectRole(projectID: pid, input: input) },
                onVerifyAgent: { agentID in store.verifyAgent(id: agentID, projectID: projectID) },
                onVerifyAllAgents: { store.verifyAllAgents(projectID: projectID) },
                onManageAgentPool: { targetID in
                    if let targetID {
                        editingAgentMode = .edit(agentID: targetID)
                    } else {
                        // 全局 Agent Pool 统一在 `⌘,` 偏好设置 → 「AI 协作」中管理
                        store.openAICollaborationSettings()
                    }
                }
            )
            .frame(width: TaskBoardMetrics.sidebarWidth)
            TaskBoardDivider()
            TaskBoardTaskListColumn(
                index: index, activeDispatches: activeDispatches,
                filter: $filter, collapsed: $collapsed, selectedTaskID: $selectedTaskID,
                search: search
            )
            .frame(width: TaskBoardMetrics.listWidth)
            TaskBoardDivider()
            TaskBoardDetailPane(
                selection: selection, selectedNodeID: $selectedNodeID,
                isLogExpanded: $isLogExpanded, notice: notice, resumeStages: resumeStages, onOpenRawLogs: onOpenRawLogs,
                onResume: { toStage, maxRejections, maxTransitions in
                    resume(toStage: toStage, maxRejections: maxRejections, maxTransitions: maxTransitions)
                },
                onCancelDispatch: cancelHeadlessDispatch,
                onOpenACPSession: { d in store.openACPSessionForDispatch(d) },
                onDispatch: dispatch
            )
        }
        .onAppear { reload() }
        .onChange(of: dataTrigger) { _, _ in reload() }
        .onChange(of: selectedProjectID) { _, _ in
            // 这里不清选中的任务：中栏和右栏先留着上一个项目的，读回来时在 `apply` 里一拍换成新项目默认选中的那个任务。
            // 先清掉的话右栏会先空一拍、再画一遍（原来就是这样）；改成异步之后先清更糟——离屏实测一次切换要重读两三回、
            // 右栏重算 3.5 次。现在去后台读一回、换一拍（性能 harness 带断言）。
            reload()
        }
        .onChange(of: selectedTaskID) { _, taskID in
            // 右栏已经是这个任务的了（读回来时默认选中的那一个，见 `apply`，节点和日志栏在那边一起清了）：不用再动
            if selection?.detail.task.taskID != taskID {
                selectedNodeID = nil
                isLogExpanded = false
                reload()
            }
        }
        .task(id: notice) {
            // 提示条停一会儿自己收起；换了一条就重新计时
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { notice = nil }
        }
        .sheet(item: $editingAgentMode) { mode in
            AgentEditorSheet(
                store: store,
                mode: mode,
                contextProjectID: projectID,
                onClose: { editingAgentMode = nil }
            )
        }
    }

    // MARK: - 读数据

    /// 去后台重读一遍看板。`forResume`：这次读跟在人工恢复之后，读回来要提示恢复到了哪一步。
    private func reload(forResume: Bool = false) {
        loadGeneration += 1
        let generation = loadGeneration
        if selectedProjectID != projectID {
            // 选中的项目没了：换成在用的那个，`onChange(of: selectedProjectID)` 会接着重读
            selectedProjectID = projectID
            return
        }
        guard let projectID else {
            if !tasks.isEmpty { tasks = []; index = TaskIndex([]) }
            if !agents.isEmpty { agents = [] }
            if !activeDispatches.isEmpty { activeDispatches = [:] }
            if selection != nil { selection = nil }
            return
        }
        let taskID = selectedTaskID
        CollabPerf.note(.boardReload)
        store.loadTaskBoard(projectID: projectID, taskID: taskID) { snapshot in
            // 读的这一小会儿里又重读了、或者切了项目：这份已经过期
            guard generation == loadGeneration, projectID == self.projectID else { return }
            CollabPerf.note(.boardReloadApplied)
            apply(snapshot)
            if forResume, notice == nil, let task = snapshot.selection?.detail.task, task.taskID == selectedTaskID {
                notice = TaskBoardNotice(text: TaskBoardText.resumeNotice(task: task), isError: false)
            }
        }
    }

    /// 读回来的结果只有和现在不一样才动界面。
    private func apply(_ snapshot: TaskBoardSnapshot) {
        if tasks != snapshot.tasks {
            tasks = snapshot.tasks
            index = snapshot.index
        }
        if agents != snapshot.agents { agents = snapshot.agents }
        if activeDispatches != snapshot.activeDispatches { activeDispatches = snapshot.activeDispatches }
        var current = selectedTaskID
        if let chosen = current, !snapshot.tasks.contains(where: { $0.taskID == chosen }) {
            selectedTaskID = nil
            current = nil
        }
        guard let current else {
            // 还没选过任务（或者选中的是上一个项目的、刚换了项目）：右栏默认看最早建的顶层任务。这一份读的就是它的右栏
            // （见 `TaskBoardSnapshot.load`）：右栏、选中的节点、展开的日志栏、选中的任务在同一个拍里一起换，
            // 选中引出的那次检查看到右栏已经是这个任务的了，就不会再读。一个任务都没有才清右栏
            if let first = snapshot.index.roots.first?.taskID {
                if let fresh = snapshot.selection, fresh.detail.task.taskID == first, selection != fresh {
                    selection = fresh
                }
                if selectedNodeID != nil { selectedNodeID = nil }
                if isLogExpanded { isLogExpanded = false }
                if selectedTaskID != first { selectedTaskID = first }
            } else {
                if selection != nil { selection = nil }
                if selectedNodeID != nil { selectedNodeID = nil }
            }
            return
        }
        // 这一份读的是另一个任务的（刚换了选中，新的那一次读还在路上）：右栏先不动
        guard let fresh = snapshot.selection, fresh.detail.task.taskID == current else { return }
        if selection != fresh { selection = fresh }
        // 选中的节点在新图里没有了（比如筛选变了）：回到全部
        if let selectedNodeID, fresh.detail.graph.node(id: selectedNodeID) == nil {
            self.selectedNodeID = nil
        }
    }

    // MARK: - 动作

    private func resume(toStage: String?, maxRejections: Int?, maxTransitions: Int?) {
        guard let projectID, let selectedTaskID else { return }
        do {
            try store.resumeTaskFromBoard(
                projectID: projectID, taskID: selectedTaskID, toStage: toStage,
                maxRejections: maxRejections, maxTransitions: maxTransitions
            )
            notice = nil
        } catch {
            let reason = (error as? AgentCollaborationError)?.message ?? error.localizedDescription
            notice = TaskBoardNotice(text: "恢复失败：\(reason)", isError: true)
        }
        reload(forResume: true)
    }

    private func cancelHeadlessDispatch() {
        guard let projectID, let selectedTaskID else { return }
        store.cancelHeadlessDispatchFromBoard(projectID: projectID, taskID: selectedTaskID) { result in
            switch result {
            case .success:
                notice = TaskBoardNotice(text: "已停止该任务的无头 ACP 执行", isError: false)
            case .failure(let error):
                let reason = (error as? AgentCollaborationError)?.message ?? error.localizedDescription
                notice = TaskBoardNotice(text: "停止失败：\(reason)", isError: true)
            }
            reload()
        }
    }

    /// 日志栏里的「去处理」：和信箱里同一个请求（按这封邮件），结果用屏幕顶部的提示条告知。
    private func dispatch(_ message: MailMessage, mode: MailDispatchMode) {
        guard let projectID else { return }
        guard let request = store.makeMailDispatchRequest(
            projectID: projectID, role: message.toRole,
            target: .message(subject: message.subject, threadID: message.threadID, messageID: message.messageID)
        ) else {
            // 和信箱里同一句话：这个角色已经不在项目里了，得让人知道为什么点了没反应
            notice = TaskBoardNotice(text: "项目里没有「\(message.toRole)」这个角色", isError: true)
            return
        }
        store.dispatchMail(request, mode: mode)
    }
}
