import Foundation

/// 任务看板一屏要的全部数据。在后台线程上一次读完，顺手把派生的东西（任务索引、执行图的布局）算好再回主线程。
/// 以前是在主线程上同步读库、再在 `body` 里现算索引和布局（入口是 `StageStore.loadTaskBoard`）。
struct TaskBoardSnapshot: Equatable {
    /// 右栏选中的那个任务：详情和它的执行图布局是一起算好的，所以放在一处、永远成对。
    struct Selection: Equatable {
        var detail: TaskBoardDetail
        var layout: TaskGraphLayout
        /// 该任务最近一条无头派发记录（运行中或最近一次结果）。
        var latestDispatch: TaskDispatchRecord? = nil
        /// 运行中无头子进程的实时资源占用（RAM / CPU）。
        var dispatchResource: HeadlessResourceUsage? = nil
    }

    var tasks: [TaskRecord] = []
    var agents: [AgentRecord] = []
    /// 当前项目里所有运行中的无头派发（`task_id → TaskDispatchRecord`）。
    var activeDispatches: [String: TaskDispatchRecord] = [:]
    /// 右栏选中的那个任务；没选、或者任务已经不在了就是 nil。
    var selection: Selection?
    /// `tasks` 的索引：父子、依赖、顶层的先后。
    var index = TaskIndex([])

    /// 只在后台线程上调。读不到的当空的（和原来同步读一样，不往上抛）。
    static func load(
        _ store: AgentMailStore,
        projectID: String,
        taskID: String?,
        resourceLookup: (pid_t?) -> HeadlessResourceUsage? = { _ in nil }
    ) -> TaskBoardSnapshot {
        let tasks = CollabPerf.time(.dbBoardTasks) { (try? store.listTasks(project: projectID)) ?? [] }
        let agents = CollabPerf.time(.dbBoardAgents) { (try? store.listAgents()) ?? [] }
        let activeDispatches = (try? store.activeDispatches(projectID: projectID)) ?? [:]
        let index = TaskIndex(tasks.map(TaskGraphTask.init))
        var snapshot = TaskBoardSnapshot(tasks: tasks, agents: agents, activeDispatches: activeDispatches, index: index)
        // 一个任务的右栏：详情、它那张图涉及的事件、协作单里的邮件，连带执行图的布局要的图。
        func readDetail(_ id: String) -> TaskBoardDetail? {
            guard let fetched = CollabPerf.time(.dbBoardDetail, { try? store.taskDetail(project: projectID, taskID: id) }) else { return nil }
            let taskIDs = Set(fetched.graph.nodes.map(\.taskID))
            let events = (try? store.eventsForTasks(taskIDs: Array(taskIDs))) ?? [:]
            let messages = fetched.task.threadID.map { threadID in
                CollabPerf.time(.dbMailMessages) { (try? store.fetchMessages(threadID: threadID)) ?? [] }
            } ?? []
            return TaskBoardDetail(task: fetched.task, graph: fetched.graph, eventsByTask: events, messages: messages)
        }
        // 右栏看哪个任务：指定的那个；没指定（还没选过）、或者它在的这个项目里没有（刚换了项目，选中的还是上一个项目的），
        // 就看最早建的顶层任务。详情在这一份里一起读出来，读回来选中它的时候不用再读一遍——不然读回来、选中、再读，
        // 一次切换要好几拍（离屏实测）。刚换了项目时上面那一次查询会落空（旧选中的任务不在新项目里），是一条很便宜的空查询。
        let requested = taskID ?? index.roots.first?.taskID
        var detail = requested.flatMap(readDetail)
        if detail == nil, taskID != nil, let fallback = index.roots.first?.taskID {
            detail = readDetail(fallback)
        }
        guard let detail else { return snapshot }
        let selectedID = detail.task.taskID
        let latestDispatch = activeDispatches[selectedID] ?? (try? store.latestDispatch(taskID: selectedID))
        let usage = (latestDispatch?.status == .running) ? resourceLookup(latestDispatch?.childPID) : nil
        snapshot.selection = Selection(
            detail: detail,
            layout: TaskGraphLayout.compute(detail.graph, metrics: .board),
            latestDispatch: latestDispatch,
            dispatchResource: usage
        )
        return snapshot
    }
}
