import Foundation

// MARK: - 执行驱动的任务看板（Phase 1.5）：执行图、分层布局、任务树的纯规则
//
// 不碰数据库、不碰 SwiftUI。存储层把任务和事件读出来交给这里，MCP 的 `query_tasks` 和协作台界面共用同一份结果；
// 界面只负责把 `TaskGraphLayout` 算出来的位置画出来。
//
// 图上只有实际发生过的事：到过的阶段、拆出来的子任务、声明过的依赖。没有硬编码的阶段，也不画「以后会走到」的占位节点。

/// 执行图聚合要用的任务字段（不带 `description`）。
struct TaskGraphTask: Equatable, Sendable, Identifiable {
    var id: String { taskID }
    var taskID: String
    var title: String
    var stage: String
    var ownerRole: String
    var rejectionCount: Int
    var parentTaskID: String?
    var dependsOn: [String]
    var createdAt: Int64
    var updatedAt: Int64
}

extension TaskGraphTask {
    init(_ record: TaskRecord) {
        taskID = record.taskID
        title = record.title
        stage = record.stage
        ownerRole = record.ownerRole
        rejectionCount = record.rejectionCount
        parentTaskID = record.parentTaskID
        dependsOn = record.dependsOn
        createdAt = record.createdAt
        updatedAt = record.updatedAt
    }
}

/// `query_tasks` 里每个任务随带的几个数。
struct TaskRelationCounts: Equatable, Sendable {
    var childCount = 0
    var completedChildCount = 0
    /// 显式依赖的上游一共几个，其中已经到 `done` 的几个。
    var waitingTotal = 0
    var waitingDone = 0
    /// 还在等几个上游（没到 `done` 的都算，取消了的也算）。
    var waitingOn: Int { waitingTotal - waitingDone }
}

/// 项目里的任务按父子关系排好，方便反复问「它的子任务是谁」「它在等谁」。
struct TaskIndex: Equatable, Sendable {
    var byID: [String: TaskGraphTask] = [:]
    /// 直接子任务，按创建先后（同一毫秒建的按 task_id）。
    var children: [String: [TaskGraphTask]] = [:]
    /// 顶层任务，按创建先后。
    var roots: [TaskGraphTask] = []

    init(_ tasks: [TaskGraphTask]) {
        for task in tasks {
            // 同一个 ID 出现两次（不该发生）：留先到的那个
            if byID[task.taskID] == nil { byID[task.taskID] = task }
        }
        for task in Self.ordered(byID.values) {
            if let parent = task.parentTaskID, byID[parent] != nil {
                children[parent, default: []].append(task)
            } else {
                // 父任务找不到的按顶层任务画，不然它在列表里根本看不见
                roots.append(task)
            }
        }
    }

    /// 创建先后：先建的在前，同一毫秒建的按 task_id。
    static func ordered(_ tasks: some Sequence<TaskGraphTask>) -> [TaskGraphTask] {
        tasks.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.taskID < rhs.taskID
        }
    }

    /// 全部后代，按创建先后一层一层往外（广度优先）。父子关系经校验不会成环；这里的 `seen` 是给残缺数据兜底的。
    func descendants(of taskID: String) -> [TaskGraphTask] {
        var result: [TaskGraphTask] = []
        var seen: Set<String> = [taskID]
        var queue = [taskID]
        var cursor = 0
        while cursor < queue.count {
            for child in children[queue[cursor]] ?? [] where seen.insert(child.taskID).inserted {
                result.append(child)
                queue.append(child.taskID)
            }
            cursor += 1
        }
        return result
    }

    func relationCounts(of taskID: String) -> TaskRelationCounts {
        guard let task = byID[taskID] else { return TaskRelationCounts() }
        var counts = TaskRelationCounts()
        let own = children[taskID] ?? []
        counts.childCount = own.count
        counts.completedChildCount = own.filter { $0.stage == TaskStage.done }.count
        counts.waitingTotal = task.dependsOn.count
        counts.waitingDone = task.dependsOn.filter { byID[$0]?.stage == TaskStage.done }.count
        return counts
    }
}

// MARK: - 执行图

/// 节点状态。
enum TaskGraphNodeStatus: String, Equatable, Sendable, CaseIterable {
    case running
    case completed
    case waiting
    case needsHuman = "needs_human"
    case cancelled

    var label: String {
        switch self {
        case .running: return "Running"
        case .completed: return "Completed"
        case .waiting: return "Waiting"
        case .needsHuman: return "Needs Human"
        case .cancelled: return "Cancelled"
        }
    }
}

/// 线的种类：`spawn` 父 → 子（并发分叉），`depends_on` 上游 → 下游（汇合），`transition` 阶段 → 阶段（串行推进）。
enum TaskGraphEdgeKind: String, Equatable, Sendable {
    case spawn
    case dependsOn = "depends_on"
    case transition
}

/// 图画的是哪一种：有子任务的任务画任务图（节点 = 任务），没有子任务的画阶段图（节点 = 实际到过的阶段）。
enum TaskGraphKind: String, Equatable, Sendable {
    case tasks
    case stages
}

struct TaskGraphNode: Equatable, Sendable, Identifiable {
    /// 任务图里是 task_id；阶段图里是阶段名（同一个任务里阶段名不重复）。
    var id: String
    var taskID: String
    /// 任务图里是任务标题；阶段图里是阶段名。
    var title: String
    var stage: String
    var ownerRole: String
    var status: TaskGraphNodeStatus
    /// 这个节点的打回次数：任务图里是任务的 `rejection_count`，阶段图里是落在这个阶段上的 `reject` 事件数。
    var retryCount: Int
    var waitingDone: Int
    var waitingTotal: Int
    var updatedAt: Int64

    var jsonObject: [String: Any] {
        [
            "id": id,
            "task_id": taskID,
            "title": title,
            "stage": stage,
            "owner_role": ownerRole,
            "status": status.rawValue,
            "retry_count": retryCount,
            "waiting_done": waitingDone,
            "waiting_total": waitingTotal,
            "updated_at": updatedAt
        ]
    }
}

struct TaskGraphEdge: Equatable, Sendable, Identifiable {
    var id: String { "\(kind.rawValue):\(from)->\(to)" }
    var kind: TaskGraphEdgeKind
    var from: String
    var to: String
    /// 打回造成的返回线：画成琥珀色。任务图里没有这种线。
    var returned: Bool
    /// 同一对节点之间走过几次。
    var count: Int

    var jsonObject: [String: Any] {
        [
            "kind": kind.rawValue,
            "from": from,
            "to": to,
            "returned": returned,
            "count": count
        ]
    }
}

/// 一个任务的执行图。`query_tasks` 的 `graph` 字段和协作台右栏的 `Live Execution Graph` 是同一份数据。
struct TaskExecutionGraph: Equatable, Sendable {
    /// 一张图最多画这么多节点：超了只画离根最近的这些（按广度优先的顺序），`truncated` 置真。
    static let nodeLimit = 200

    var kind: TaskGraphKind
    var rootTaskID: String
    var nodes: [TaskGraphNode]
    var edges: [TaskGraphEdge]
    var truncated: Bool

    func node(id: String) -> TaskGraphNode? {
        nodes.first { $0.id == id }
    }

    /// 活动流按节点过滤：任务图的一个节点对应该任务的全部事件；阶段图的一个节点对应「把任务带进这个阶段」的事件
    /// （建任务、推进、打回到这个阶段都算，所以同一个任务的事件恰好分给各个节点，不重不漏）。
    func events(for nodeID: String, in events: [TaskEventRecord]) -> [TaskEventRecord] {
        switch kind {
        case .tasks: return events.filter { $0.taskID == nodeID }
        case .stages: return events.filter { $0.toStage == nodeID }
        }
    }

    var jsonObject: [String: Any] {
        [
            "kind": kind.rawValue,
            "root_task_id": rootTaskID,
            "truncated": truncated,
            "nodes": nodes.map(\.jsonObject),
            "edges": edges.map(\.jsonObject)
        ]
    }

    /// 节点状态：结单的看阶段（done / cancelled），交给人的是 needs_human，其余的在等上游就是 waiting、不然是 running。
    static func status(of task: TaskGraphTask, index: TaskIndex) -> TaskGraphNodeStatus {
        switch task.stage {
        case TaskStage.done: return .completed
        case TaskStage.cancelled: return .cancelled
        case TaskStage.needsHuman: return .needsHuman
        default: return index.relationCounts(of: task.taskID).waitingOn > 0 ? .waiting : .running
        }
    }

    /// `tasks` 是这个项目里的全部任务；`events` 是根任务自己的事件（只有画阶段图时用得上）。
    static func build(root: TaskGraphTask, tasks: [TaskGraphTask], events: [TaskEventRecord]) -> TaskExecutionGraph {
        let index = TaskIndex(tasks)
        if (index.children[root.taskID] ?? []).isEmpty {
            return stageGraph(root: root, index: index, events: events)
        }
        return taskGraph(root: root, index: index)
    }

    // MARK: 任务图

    /// 一个有子任务的任务加上：它的整棵子树；等着这批任务里任何一个的下游任务及其子树（汇合点）；
    /// 这批任务依赖的、还没进来的上游任务（只加它自己）。
    private static func taskGraph(root: TaskGraphTask, index: TaskIndex) -> TaskExecutionGraph {
        var included: Set<String> = []
        var order: [String] = []

        func admit(_ id: String) {
            guard index.byID[id] != nil, !included.contains(id) else { return }
            included.insert(id)
            order.append(id)
        }
        /// 一个任务连同它的整棵子树，按创建先后一层一层往外。
        func addTree(_ start: String) {
            var seen: Set<String> = []
            var queue = [start]
            var cursor = 0
            while cursor < queue.count {
                let id = queue[cursor]
                cursor += 1
                guard seen.insert(id).inserted else { continue }
                admit(id)
                queue.append(contentsOf: (index.children[id] ?? []).map(\.taskID))
            }
        }

        addTree(root.taskID)
        // 下游：等着这批任务里任何一个的任务，连同它的子树。新加进来的任务又会让更下游的等它，所以反复扫到不再有新的。
        let candidates = TaskIndex.ordered(index.byID.values)
        var added = true
        while added {
            added = false
            for task in candidates where !included.contains(task.taskID) {
                if task.dependsOn.contains(where: { included.contains($0) }) {
                    addTree(task.taskID)
                    added = true
                }
            }
        }
        // 上游：这批任务依赖的、还没进来的任务，只加它自己
        for id in order {
            guard let task = index.byID[id] else { continue }
            for upstream in task.dependsOn { admit(upstream) }
        }

        var kept = order
        let truncated = kept.count > nodeLimit
        if truncated { kept = Array(kept.prefix(nodeLimit)) }
        let keptSet = Set(kept)

        var edges: [TaskGraphEdge] = []
        for id in kept {
            guard let task = index.byID[id] else { continue }
            if let parent = task.parentTaskID, keptSet.contains(parent) {
                edges.append(TaskGraphEdge(kind: .spawn, from: parent, to: id, returned: false, count: 1))
            }
            for upstream in task.dependsOn where keptSet.contains(upstream) && upstream != id {
                edges.append(TaskGraphEdge(kind: .dependsOn, from: upstream, to: id, returned: false, count: 1))
            }
        }
        let nodes = kept.compactMap { id -> TaskGraphNode? in
            guard let task = index.byID[id] else { return nil }
            let counts = index.relationCounts(of: task.taskID)
            return TaskGraphNode(
                id: id,
                taskID: task.taskID,
                title: task.title,
                stage: task.stage,
                ownerRole: task.ownerRole,
                status: status(of: task, index: index),
                retryCount: task.rejectionCount,
                waitingDone: counts.waitingDone,
                waitingTotal: counts.waitingTotal,
                updatedAt: task.updatedAt
            )
        }
        return TaskExecutionGraph(kind: .tasks, rootTaskID: root.taskID, nodes: nodes, edges: edges, truncated: truncated)
    }

    // MARK: 阶段图

    /// 没有子任务的任务：按它的事件实际走过的阶段画。节点是到过的阶段（第一次到的先后就是原图顺序），
    /// 每一次换阶段记一条 `transition` 线；打回落到的阶段上多一个 `retry` 计数（琥珀色回环），
    /// 打回造成的那条线是返回线。没到过的阶段不画。
    private static func stageGraph(root: TaskGraphTask, index: TaskIndex, events: [TaskEventRecord]) -> TaskExecutionGraph {
        var order: [String] = []
        var nodes: [String: TaskGraphNode] = [:]
        var edgeCounts: [String: TaskGraphEdge] = [:]

        for event in events {
            let stage = event.toStage
            guard !stage.isEmpty else { continue }
            if var node = nodes[stage] {
                node.updatedAt = event.createdAt
                if event.action == .reject { node.retryCount += 1 }
                nodes[stage] = node
            } else {
                order.append(stage)
                nodes[stage] = TaskGraphNode(
                    id: stage, taskID: root.taskID, title: stage, stage: stage, ownerRole: event.toRole,
                    status: .running, retryCount: event.action == .reject ? 1 : 0, waitingDone: 0, waitingTotal: 0,
                    updatedAt: event.createdAt
                )
            }
            if !event.fromStage.isEmpty, event.fromStage != stage {
                let key = event.fromStage + "->" + stage
                if var edge = edgeCounts[key] {
                    edge.count += 1
                    edge.returned = edge.returned || event.action == .reject
                    edgeCounts[key] = edge
                } else {
                    edgeCounts[key] = TaskGraphEdge(
                        kind: .transition, from: event.fromStage, to: stage, returned: event.action == .reject, count: 1
                    )
                }
            }
        }
        // 一条事件都没有（不该发生：建任务就会记一条）：至少把它现在的阶段画出来
        if order.isEmpty, !root.stage.isEmpty {
            order.append(root.stage)
            nodes[root.stage] = TaskGraphNode(
                id: root.stage, taskID: root.taskID, title: root.stage, stage: root.stage, ownerRole: root.ownerRole,
                status: .running, retryCount: 0, waitingDone: 0, waitingTotal: 0, updatedAt: root.updatedAt
            )
        }

        let counts = index.relationCounts(of: root.taskID)
        var result: [TaskGraphNode] = []
        for stage in order {
            guard var node = nodes[stage] else { continue }
            if stage == root.stage {
                // 任务现在所在的阶段：状态跟着任务走，负责人和时间也以任务行为准
                node.ownerRole = root.ownerRole
                node.updatedAt = root.updatedAt
                node.status = status(of: root, index: index)
                node.waitingDone = counts.waitingDone
                node.waitingTotal = counts.waitingTotal
            } else {
                node.status = .completed
            }
            result.append(node)
        }
        let position = Dictionary(result.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let edges = edgeCounts.values
            .filter { position[$0.from] != nil && position[$0.to] != nil }
            .sorted { lhs, rhs in
                let lhsTo = position[lhs.to] ?? 0, rhsTo = position[rhs.to] ?? 0
                if lhsTo != rhsTo { return lhsTo < rhsTo }
                return (position[lhs.from] ?? 0) < (position[rhs.from] ?? 0)
            }
        return TaskExecutionGraph(kind: .stages, rootTaskID: root.taskID, nodes: result, edges: edges, truncated: false)
    }
}

// MARK: - 分层布局

/// 布局用的尺寸。节点卡片是固定大小，分几列几行由 `TaskGraphLayout.compute` 算。
struct TaskGraphMetrics: Equatable, Sendable {
    var nodeWidth: CGFloat = 156
    var nodeHeight: CGFloat = 58
    var columnSpacing: CGFloat = 56
    var rowSpacing: CGFloat = 20
    /// 四周留白。上边要留出节点顶上 `retry` 回环的地方。
    var insetLeading: CGFloat = 24
    var insetTrailing: CGFloat = 24
    var insetTop: CGFloat = 30
    var insetBottom: CGFloat = 24

    static let standard = TaskGraphMetrics()
}

struct TaskGraphLayout: Equatable, Sendable {
    struct NodePlacement: Equatable, Sendable {
        var id: String
        var frame: CGRect
        /// 第几列（从左到右，上游在左）。
        var layer: Int
        var row: Int
    }

    struct EdgePlacement: Equatable, Sendable {
        var edge: TaskGraphEdge
        /// 线的起点（在 `from` 节点上）和终点（在 `to` 节点上）。
        var start: CGPoint
        var end: CGPoint
        /// 往回走的线（终点不在起点的右边）：从节点底下绕，不压住别的节点。
        var isBack: Bool
    }

    var nodes: [NodePlacement]
    var edges: [EdgePlacement]
    var contentSize: CGSize
    var layerCount: Int

    func frame(of nodeID: String) -> CGRect? {
        nodes.first { $0.id == nodeID }?.frame
    }

    /// 自左向右分层：
    /// 1. 先定哪些线是「往回走」的：打回造成的返回线一开始就算；其余的线做一次拓扑排序（就绪的节点里挑原图顺序最靠前的），
    ///    排到一半剩下的节点互相等着（环），就把其中最靠前的节点的入线全改成往回走。排完之后，不是往回走的线一定从左指向右。
    /// 2. 列号 = 最长路径：节点的上游里最靠右的那一个再往右一列。上游在左、下游在右。
    /// 3. 每一列里的上下顺序用重心法理几遍（让连线的两端尽量对齐，少交叉），同一列的节点整体竖向居中。
    /// 同样的图算出来永远一样（原图顺序稳定）。
    static func compute(_ graph: TaskExecutionGraph, metrics: TaskGraphMetrics = .standard) -> TaskGraphLayout {
        let ids = graph.nodes.map(\.id)
        let indexOf = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let usable = graph.edges.filter { edge in
            indexOf[edge.from] != nil && indexOf[edge.to] != nil && edge.from != edge.to
        }

        // 1) 往回走的线
        var isBack: [String: Bool] = [:]
        var indegree: [String: Int] = Dictionary(ids.map { ($0, 0) }, uniquingKeysWith: { first, _ in first })
        var outgoing: [String: [TaskGraphEdge]] = [:]
        for edge in usable {
            isBack[edge.id] = edge.returned
            guard !edge.returned else { continue }
            indegree[edge.to, default: 0] += 1
            outgoing[edge.from, default: []].append(edge)
        }
        var topo: [String] = []
        var placed: Set<String> = []
        var remaining = ids
        var rounds = 0
        while topo.count < ids.count, rounds <= ids.count * 2 {
            rounds += 1
            let ready = remaining.filter { (indegree[$0] ?? 0) <= 0 }
            let pool = ready.isEmpty ? remaining : ready
            guard let next = pool.min(by: { (indexOf[$0] ?? 0) < (indexOf[$1] ?? 0) }) else { break }
            if ready.isEmpty {
                // 剩下的互相等着：把指向它的、还不是往回走的线全改成往回走
                for edge in usable where edge.to == next && !placed.contains(edge.from) && isBack[edge.id] != true {
                    isBack[edge.id] = true
                    indegree[next, default: 0] -= 1
                }
                // 数据自相矛盾时也别卡死：硬放行
                if (indegree[next] ?? 0) > 0 { indegree[next] = 0 }
            }
            topo.append(next)
            placed.insert(next)
            remaining.removeAll { $0 == next }
            for edge in outgoing[next] ?? [] { indegree[edge.to, default: 0] -= 1 }
        }
        // 万一还有排不进去的（残缺的图），按原图顺序补在后面，保证每个节点都有位置
        for id in ids where !placed.contains(id) { topo.append(id) }

        // 2) 列号 = 最长路径
        var layer: [String: Int] = [:]
        for id in topo {
            let furthest = usable
                .filter { $0.to == id && isBack[$0.id] != true }
                .map { layer[$0.from] ?? 0 }
                .max()
            layer[id] = (furthest ?? -1) + 1
        }
        let layerCount = max((layer.values.max() ?? -1) + 1, 1)

        // 3) 每一列的上下顺序
        var rows = Array(repeating: [String](), count: layerCount)
        for id in topo { rows[layer[id] ?? 0].append(id) }
        var predecessors: [String: [String]] = [:]
        var successors: [String: [String]] = [:]
        for edge in usable where isBack[edge.id] != true {
            predecessors[edge.to, default: []].append(edge.from)
            successors[edge.from, default: []].append(edge.to)
        }
        func positions(_ column: [String]) -> [String: Int] {
            Dictionary(column.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        }
        /// 按相邻一列里连线另一端的平均行号排；没有连过去的就留在原来的相对位置。
        func reorder(_ column: Int, neighbors: [String: [String]], beside: [String: Int]) {
            let scored = rows[column].enumerated().map { index, id -> (score: Double, index: Int, id: String) in
                let spots = (neighbors[id] ?? []).compactMap { beside[$0] }
                let score = spots.isEmpty ? Double(index) : Double(spots.reduce(0, +)) / Double(spots.count)
                return (score, index, id)
            }
            rows[column] = scored.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score < rhs.score }
                return lhs.index < rhs.index
            }.map(\.id)
        }
        for _ in 0..<3 {
            for column in rows.indices where column > 0 {
                reorder(column, neighbors: predecessors, beside: positions(rows[column - 1]))
            }
            for column in rows.indices.dropLast().reversed() {
                reorder(column, neighbors: successors, beside: positions(rows[column + 1]))
            }
        }

        let maxRows = rows.map(\.count).max() ?? 1
        let cellHeight = metrics.nodeHeight + metrics.rowSpacing
        var frames: [String: CGRect] = [:]
        var placements: [NodePlacement] = []
        for (column, members) in rows.enumerated() {
            let centered = Double(maxRows - members.count) * Double(cellHeight) / 2
            for (row, id) in members.enumerated() {
                let frame = CGRect(
                    x: metrics.insetLeading + CGFloat(column) * (metrics.nodeWidth + metrics.columnSpacing),
                    y: metrics.insetTop + CGFloat(centered) + CGFloat(row) * cellHeight,
                    width: metrics.nodeWidth,
                    height: metrics.nodeHeight
                )
                frames[id] = frame
                placements.append(NodePlacement(id: id, frame: frame, layer: column, row: row))
            }
        }

        var edgePlacements: [EdgePlacement] = []
        for edge in usable {
            guard let from = frames[edge.from], let to = frames[edge.to] else { continue }
            let back = isBack[edge.id] == true
            edgePlacements.append(EdgePlacement(
                edge: edge,
                start: back ? CGPoint(x: from.midX, y: from.maxY) : CGPoint(x: from.maxX, y: from.midY),
                end: back ? CGPoint(x: to.midX, y: to.maxY) : CGPoint(x: to.minX, y: to.midY),
                isBack: back
            ))
        }
        let contentSize = CGSize(
            width: metrics.insetLeading + CGFloat(layerCount) * metrics.nodeWidth
                + CGFloat(max(layerCount - 1, 0)) * metrics.columnSpacing + metrics.insetTrailing,
            height: metrics.insetTop + CGFloat(maxRows) * metrics.nodeHeight
                + CGFloat(max(maxRows - 1, 0)) * metrics.rowSpacing + metrics.insetBottom
        )
        return TaskGraphLayout(nodes: placements, edges: edgePlacements, contentSize: contentSize, layerCount: layerCount)
    }
}

// MARK: - 任务树的规则（看板中栏）

/// 中栏的筛选胶囊。`Blocked` 包含交给人的（needs_human）和还在等上游的。
enum TaskBoardFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case running = "Running"
    case blocked = "Blocked"
    case done = "Done"

    var id: String { rawValue }
}

/// 一个任务连它全部后代的汇总：中栏的顶层任务卡片用。
struct TaskTreeSummary: Equatable, Sendable {
    /// 还没结单的后代数（并发分支数）。
    var openCount = 0
    /// 它自己或某个后代交给了人。
    var needsHuman = false
    /// 它自己和全部后代都结单了。
    var allClosed = false
    /// 它自己或某个后代还在等的上游数（只统计在等的那几个任务）。
    var waitingOn = 0
    var waitingTotal = 0

    var label: String {
        if allClosed { return "Done" }
        if needsHuman { return "Needs Human" }
        var parts = ["Running"]
        if openCount > 0 { parts.append("\(openCount) parallel") }
        if waitingOn > 0 { parts.append("Waiting \(waitingTotal - waitingOn)/\(waitingTotal)") }
        return parts.joined(separator: " · ")
    }

    func matches(_ filter: TaskBoardFilter) -> Bool {
        switch filter {
        case .all: return true
        case .done: return allClosed
        case .blocked: return !allClosed && (needsHuman || waitingOn > 0)
        case .running: return !allClosed && !needsHuman && waitingOn == 0
        }
    }
}

enum TaskTreeRules {
    static func summary(of task: TaskGraphTask, index: TaskIndex) -> TaskTreeSummary {
        let family = [task] + index.descendants(of: task.taskID)
        var summary = TaskTreeSummary()
        summary.openCount = family.filter { $0.taskID != task.taskID && !TaskStage.closed.contains($0.stage) }.count
        summary.needsHuman = family.contains { $0.stage == TaskStage.needsHuman }
        summary.allClosed = family.allSatisfy { TaskStage.closed.contains($0.stage) }
        let blocked = family.map { index.relationCounts(of: $0.taskID) }.filter { $0.waitingOn > 0 }
        summary.waitingOn = blocked.reduce(0) { $0 + $1.waitingOn }
        summary.waitingTotal = blocked.reduce(0) { $0 + $1.waitingTotal }
        return summary
    }

    /// 搜索框：标题、阶段、负责人、任务 ID 里任一处对上就算（不分大小写）。
    static func matchesSearch(_ task: TaskGraphTask, query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        let haystack = [task.title, task.stage, task.ownerRole, task.taskID].joined(separator: "\n").lowercased()
        return haystack.contains(needle.lowercased())
    }
}

// MARK: - 看板右栏的画布几何与尺寸

extension TaskGraphMetrics {
    /// 看板右栏里的尺寸：比标准尺寸略小。右栏里的画布大约 560pt 宽：三列（分叉 → 汇合）原样放得下，
    /// 五列（design → implement → review → test → done）整体缩到 0.7 正好放下，再宽的靠横向滚动。
    static let board = TaskGraphMetrics(
        nodeWidth: 126, nodeHeight: 54, columnSpacing: 32, rowSpacing: 16,
        insetLeading: 20, insetTrailing: 20, insetTop: 28, insetBottom: 18
    )
}

/// 画布的几何：内容比视口小时整体居中；比视口宽时先整体缩小，缩到下限还放不下再靠横向滚动。
enum TaskGraphViewport {
    static let minScale: CGFloat = 0.7
    static let minHeight: CGFloat = 118
    static let maxHeight: CGFloat = 270

    /// 画布（点阵铺满的范围）不小于视口。
    static func canvasSize(content: CGSize, viewport: CGSize) -> CGSize {
        CGSize(width: max(content.width, viewport.width), height: max(content.height, viewport.height))
    }

    /// 内容比画布小时，左上角往里挪多少正好居中。
    static func offset(content: CGSize, canvas: CGSize) -> CGPoint {
        CGPoint(x: ((canvas.width - content.width) / 2).rounded(), y: ((canvas.height - content.height) / 2).rounded())
    }

    /// 卡片里给画布留的高度：内容有多高留多高，太矮 / 太高都夹在上下限里（太高的靠滚动）。
    static func viewportHeight(contentHeight: CGFloat, scale: CGFloat) -> CGFloat {
        min(max((contentHeight * scale).rounded(), minHeight), maxHeight)
    }

    static func fitScale(contentWidth: CGFloat, viewportWidth: CGFloat) -> CGFloat {
        guard contentWidth > viewportWidth, viewportWidth > 0 else { return 1 }
        return max(minScale, (viewportWidth / contentWidth * 100).rounded() / 100)
    }
}

// MARK: - 看板中栏的行

/// 中栏的一行：`depth` 为 0 是顶层任务的卡片，1 起是缩进的子任务行。
struct TaskBoardRow: Equatable, Identifiable {
    var id: String { task.taskID }
    var task: TaskGraphTask
    var summary: TaskTreeSummary
    var depth: Int
    var hasChildren: Bool
    var isCollapsed: Bool
}

extension TaskTreeRules {
    /// 中栏要画的行。顶层任务按筛选胶囊和搜索框筛；搜索时只有命中的子任务才列出来，并且不管折叠状态一律展开
    /// （搜到了却看不见更别扭）；不搜索时收起来的子树不往下画。
    static func boardRows(index: TaskIndex, filter: TaskBoardFilter, query: String, collapsed: Set<String>) -> [TaskBoardRow] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !needle.isEmpty
        var rows: [TaskBoardRow] = []
        /// 搜索时这一棵子树里有没有命中的（自己或者任意一层的后代）。有就把通到它的那几行都画出来——
        /// 自己没命中的父任务也要画，不然两层以下命中的子任务根本看不见。
        func hit(_ task: TaskGraphTask) -> Bool {
            matchesSearch(task, query: needle) || (index.children[task.taskID] ?? []).contains { hit($0) }
        }
        func walk(_ parent: TaskGraphTask, depth: Int) {
            for child in index.children[parent.taskID] ?? [] {
                guard !searching || hit(child) else { continue }
                let childCollapsed = !searching && collapsed.contains(child.taskID)
                rows.append(TaskBoardRow(
                    task: child, summary: summary(of: child, index: index), depth: depth,
                    hasChildren: !(index.children[child.taskID] ?? []).isEmpty, isCollapsed: childCollapsed
                ))
                if !childCollapsed { walk(child, depth: depth + 1) }
            }
        }
        for root in index.roots {
            guard !searching || hit(root), summary(of: root, index: index).matches(filter) else { continue }
            let isCollapsed = !searching && collapsed.contains(root.taskID)
            rows.append(TaskBoardRow(
                task: root, summary: summary(of: root, index: index), depth: 0,
                hasChildren: !(index.children[root.taskID] ?? []).isEmpty, isCollapsed: isCollapsed
            ))
            if !isCollapsed { walk(root, depth: 1) }
        }
        return rows
    }
}

// MARK: - 看板右栏的数据与文案

/// 看板右栏一次要的数据：选中的任务、它的执行图、图里各任务的事件，以及它所在协作单里的邮件。
struct TaskBoardDetail: Equatable {
    var task: TaskRecord
    var graph: TaskExecutionGraph
    /// 图里每个任务自己的事件，各自按 seq 排好。
    var eventsByTask: [String: [TaskEventRecord]]
    /// 这个任务所在协作单里的邮件；还没有协作单时是空的。
    var messages: [MailMessage]

    /// 全图的事件按时间排好（同一毫秒的按任务、再按 seq）。
    var allEvents: [TaskEventRecord] {
        eventsByTask.values.flatMap { $0 }.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            if lhs.taskID != rhs.taskID { return lhs.taskID < rhs.taskID }
            return lhs.seq < rhs.seq
        }
    }

    /// 活动流：选了节点就只看那个节点的，没选就看全图。
    func activity(selectedNodeID: String?) -> [TaskEventRecord] {
        let all = allEvents
        guard let selectedNodeID, graph.node(id: selectedNodeID) != nil else { return all }
        return graph.events(for: selectedNodeID, in: all)
    }
}

enum TaskBoardText {
    /// 节点卡片右下角：在等上游 / 交给人的写状态；任务图的其余节点写当前阶段。
    /// 阶段图的节点标题就是阶段名，不再重复写一遍（返回空串，卡片上就不画）。
    static func nodeCaption(_ node: TaskGraphNode, kind: TaskGraphKind) -> String {
        switch node.status {
        case .waiting:
            return node.waitingTotal > 0 ? "Waiting \(node.waitingDone)/\(node.waitingTotal)" : "Waiting"
        case .needsHuman: return "Needs Human"
        case .running, .completed, .cancelled: return kind == .tasks ? node.stage : ""
        }
    }

    /// 活动流一次最多铺开这么多条，留最新的。条数不限的任务（上限 0）会一直长下去，全铺开一次就慢了。
    static let activityLimit = 300

    /// 活动流要铺的那一段。事件和「每条之前的负责人」是一起算好的：视图里事件晚一拍才铺出来，
    /// 那一拍里不能拿旧的条数去索引新的那一串。
    struct ActivityRows {
        var events: [TaskEventRecord] = []
        var ownerBefore: [String?] = []
        var truncated = false

        var lastEventID: String? { events.last?.eventID }
    }

    /// 留最新的 `activityLimit` 条；`ownerBefore[i]` 是第 i 条之前那一条结束时任务的负责人（第一条是 nil），
    /// 被截掉时也按完整的那一串算。
    static func activityRows(of events: [TaskEventRecord]) -> ActivityRows {
        let cut = max(0, events.count - activityLimit)
        let kept = Array(events[cut...])
        var owners: [String?] = []
        for index in kept.indices {
            owners.append(cut + index > 0 ? events[cut + index - 1].toRole : nil)
        }
        return ActivityRows(events: kept, ownerBefore: owners, truncated: cut > 0)
    }

    /// 活动流一行的摘要。`ownerBefore` 是这件事之前任务的负责人：`fromRole` 是操作人（比如 planner 推进别人负责的任务），
    /// 「换没换负责人」只能拿它前后的负责人比。第一件事（建任务）传 nil。
    static func activityTitle(_ event: TaskEventRecord, ownerBefore: String? = nil) -> String {
        switch event.action {
        case .create:
            return "建立任务 · \(event.toStage)"
        case .advance:
            if ownerBefore == nil || ownerBefore == event.toRole { return "\(event.fromStage) → \(event.toStage)" }
            return "\(event.fromStage) → \(event.toStage) · 改由 \(event.toRole) 负责"
        case .reject:
            return "打回 · \(event.fromStage) → \(event.toStage)"
        case .reassign:
            return "改派给 \(event.toRole)"
        case .testReport:
            let verdict = event.testPassed == true ? "测试通过" : "测试未通过"
            return event.testSummary.isEmpty ? verdict : verdict + " · " + event.testSummary
        case .close:
            return event.toStage == TaskStage.cancelled ? "取消任务" : "结单"
        case .circuitBreak:
            let note = event.deviationNote
            if note.contains("超时") {
                return "无头执行超时，熔断 · 交给人工处理"
            }
            if note.contains("权限") || note.contains("拦截") {
                return "权限策略拦截，熔断 · 交给人工处理"
            }
            if note.contains("崩溃") || note.contains("退出") || note.contains("未调用") || note.contains("未更新") || note.contains("异常") {
                return "无头执行异常，熔断 · 交给人工处理"
            }
            if note.isEmpty || note.contains("上限") || note.contains("打回") || note.contains("流转") {
                return "打回 / 流转到了次数上限，熔断 · 交给人工处理"
            }
            return "执行熔断 · 交给人工处理"
        }
    }

    /// 上限在界面上的写法：0 是「不限」，别写成「打回 0」让人以为一次都不许。
    static func limitText(_ value: Int) -> String {
        value == 0 ? "不限" : "\(value)"
    }

    /// 人工恢复之后给界面的一句话。
    static func resumeNotice(task: TaskRecord) -> String {
        "已恢复到「\(task.stage)」 · 打回上限 \(limitText(task.maxRejections)) · 流转上限 \(limitText(task.maxTransitions))"
    }

    /// `Intervene` 菜单第一项的后半句：调高之后两项上限各是多少（原来就不限的那一项还是写「不限」）。
    static func raisedLimitsTitle(_ choice: TaskIntervention.Choice) -> String {
        let rejections = choice.maxRejections.map(Self.limitText) ?? "不变"
        let transitions = choice.maxTransitions.map(Self.limitText) ?? "不变"
        return "上限调高（打回 \(rejections) / 流转 \(transitions)）"
    }
}

// MARK: - 人工干预（Intervene）

/// 交给人的任务（needs_human）可以怎么恢复。看板右栏的 Intervene 菜单照它出选项；纯函数，离线可测。
enum TaskIntervention {
    struct Choice: Equatable, Sendable {
        /// nil = 回到熔断前的那个阶段。
        var toStage: String?
        var maxRejections: Int?
        var maxTransitions: Int?
    }

    /// 调高后的上限：在已经发生的次数上再放一些（打回 +3、流转 +10）。原来就是「不限」（0）的那一项不动。
    static func raisedLimits(task: TaskRecord) -> Choice {
        Choice(
            toStage: nil,
            maxRejections: task.maxRejections == 0 ? 0 : task.rejectionCount + 3,
            maxTransitions: task.maxTransitions == 0 ? 0 : task.transitionCount + 10
        )
    }

    static let unlimited = Choice(toStage: nil, maxRejections: 0, maxTransitions: 0)

    /// 可以恢复到哪些阶段：这个任务到过的、还没结单的阶段，最近的在前。
    static func stages(events: [TaskEventRecord]) -> [String] {
        var stages: [String] = []
        for event in events where !TaskStage.terminal.contains(event.toStage) {
            if let position = stages.firstIndex(of: event.toStage) { stages.remove(at: position) }
            stages.insert(event.toStage, at: 0)
        }
        return stages
    }
}
