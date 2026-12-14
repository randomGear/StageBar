import Foundation
import SQLite3

// MARK: - Phase 2：无头子 Agent 调度模型与存储层（task_dispatches）
//
// 职责：
// 1. 定义统一的通道调度抽象 `TaskDispatchRouting`（Phase 2 接 `HeadlessACPRunner`，Phase 3 接 `GUIDispatcher`）。
// 2. 维护 `task_dispatches` 表的 `user_version 2 → 3` 增量迁移与读写操作。
// 3. 提供防重复派发的原子预留（`prepareTaskDispatch`）以及回合结束 / 崩溃 / 超时 / 权限拦截时的 `needs_human` 兜底写回。

/// 无头执行时的 `session/request_permission` 策略。
enum HeadlessPermissionPolicy: String, Codable, Sendable, CaseIterable {
    /// 默认：`root_path` 内的只读 / 常规编辑与常规构建测试自动放行；越界路径或高危命令拦截并转 `needs_human`。
    case autoSafe = "auto_safe"
    /// 全部自动放行（仅建议在隔离目录或明确授权时使用）。
    case autoAll = "auto_all"
    /// 任何权限请求一律拦截并转 `needs_human`。
    case askHuman = "ask_human"
}

/// 一次任务派发的生命周期状态。
enum TaskDispatchStatus: String, Codable, Sendable, CaseIterable {
    case queued
    case running
    case completed
    case needsHuman = "needs_human"
    case cancelled
    case failed

    var isActive: Bool { self == .running || self == .queued }
}

/// `task_dispatches` 表的一行记录。
struct TaskDispatchRecord: Equatable, Sendable, Identifiable {
    var id: String { dispatchID }
    let dispatchID: String
    let projectID: String
    let taskID: String
    let role: String
    let agentID: String
    let channelType: AgentChannelType
    let cwd: String
    var acpSessionID: String
    let permissionPolicy: HeadlessPermissionPolicy
    var reusedSession: Bool
    var status: TaskDispatchStatus
    let baseTaskVersion: Int
    let timeoutSeconds: Int
    var childPID: pid_t?
    let startedAt: Int64
    var finishedAt: Int64?
    var updatedAt: Int64
    var lastToolCall: String
    var instruction: String
    var errorMessage: String
    var stderrTail: String = ""
    var executionLog: String = ""

    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "dispatch_id": dispatchID,
            "project_id": projectID,
            "task_id": taskID,
            "role": role,
            "agent_id": agentID,
            "channel_type": channelType.rawValue,
            "cwd": cwd,
            "acp_session_id": acpSessionID,
            "permission_policy": permissionPolicy.rawValue,
            "reused_session": reusedSession,
            "status": status.rawValue,
            "base_task_version": baseTaskVersion,
            "timeout_seconds": timeoutSeconds,
            "started_at": startedAt,
            "updated_at": updatedAt,
            "last_tool_call": lastToolCall
        ]
        if let childPID { dict["child_pid"] = Int(childPID) }
        if let finishedAt { dict["finished_at"] = finishedAt }
        if !errorMessage.isEmpty { dict["error_message"] = errorMessage }
        if !stderrTail.isEmpty { dict["stderr_tail"] = stderrTail }
        if !executionLog.isEmpty { dict["execution_log"] = executionLog }
        return dict
    }
}

/// `dispatch_task` MCP 工具的入参。
struct TaskDispatchRequest: Equatable, Sendable {
    var project: String
    var taskID: String
    /// 可选；不传则使用任务当前的 `owner_role`。
    var role: String?
    /// 可选；附加给子 Agent 的首轮指令。
    var instruction: String = ""
    var permissionPolicy: HeadlessPermissionPolicy = .autoSafe
    /// 调用方是否显式指定了 `permission_policy`；为 `false` 时在 `prepareTaskDispatch` 中优先使用目标 Agent 独立配置的 `permissionPolicyOverride`，其次回退全局默认策略。
    var hasExplicitPermissionPolicy: Bool = false
    var reuseSession: Bool = true
    /// 连续无流式输出/工具活动的静默僵死超时秒数（默认 600s；`0` 表示关闭静默超时检测）。
    var timeoutSeconds: Int = TaskDispatchLimits.defaultTimeoutSeconds
    /// 可选总运行时长硬上限秒数（默认 `0` 表示不限总时长，只要有流式输出即可持续运行数小时）。
    var maxDurationSeconds: Int = 0
    /// Phase 3（GUI 通道）：投递前是否尝试触发客户端新建对话，默认 true。
    var newSession: Bool = true
    /// Phase 3（GUI 通道）：找不到匹配项目窗口时是否自动用 root_path 打开项目，默认 false（需显式开启）。
    var autoOpenProject: Bool = false
}

/// `cancel_dispatch` MCP 工具的入参。
struct TaskCancelDispatchRequest: Equatable, Sendable {
    var project: String
    var taskID: String?
    var dispatchID: String?
    var reason: String = ""
}

/// 原子校验并预留成功后交给调度器的上下文。
struct PreparedTaskDispatch: Equatable, Sendable {
    let dispatch: TaskDispatchRecord
    let project: MailProject
    let task: TaskRecord
    let roleRecord: ProjectRoleRecord
    let agent: AgentRecord
    var maxDurationSeconds: Int = 0
}

/// `dispatch_task` 成功返回的数据。
struct TaskDispatchResult: Equatable, Sendable {
    let dispatchID: String
    let projectID: String
    let taskID: String
    let role: String
    let agentID: String
    let cwd: String
    let acpSessionID: String
    let status: TaskDispatchStatus
    let reusedSession: Bool
    /// Phase 3 GUI 通道附加字段（ACP 通道保持 nil，完全兼容 Phase 2 出参）。
    var channelType: AgentChannelType? = nil
    var bundleID: String? = nil
    var queuePosition: Int? = nil

    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "dispatch_id": dispatchID,
            "project_id": projectID,
            "task_id": taskID,
            "role": role,
            "agent_id": agentID,
            "cwd": cwd,
            "acp_session_id": acpSessionID,
            "status": status.rawValue,
            "reused_session": reusedSession
        ]
        if let channelType { dict["channel_type"] = channelType.rawValue }
        if let bundleID, !bundleID.isEmpty { dict["bundle_id"] = bundleID }
        if let queuePosition { dict["queue_position"] = queuePosition }
        return dict
    }
}

/// `cancel_dispatch` 成功返回的数据。
struct TaskCancelDispatchResult: Equatable, Sendable {
    let dispatchID: String
    let projectID: String
    let taskID: String
    let role: String
    let agentID: String
    let status: TaskDispatchStatus
    let reason: String

    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "dispatch_id": dispatchID,
            "project_id": projectID,
            "task_id": taskID,
            "role": role,
            "agent_id": agentID,
            "status": status.rawValue
        ]
        if !reason.isEmpty { dict["reason"] = reason }
        return dict
    }
}

enum TaskDispatchLimits {
    /// 默认 `600` 秒作为连续无流式输出或工具活动的静默僵死超时（`0` 表示关闭）；显式设置正数时须在 `minTimeoutSeconds ~ maxTimeoutSeconds` 之间。
    static let defaultTimeoutSeconds = 600
    static let minTimeoutSeconds = 30
    static let maxTimeoutSeconds = 86400
    static let instructionLength = 4000
    static let reasonLength = 1000
    static let lastToolCallLength = 240
    static let errorMessageLength = 2000
    static let stderrTailLength = 2000
    static let executionLogLength = 12000
}

// MARK: - 统一调度抽象（Phase 2 接 ACP，Phase 3 接 GUI）

/// 按目标角色绑定 Agent 的 `channel_type` 路由任务派发与取消。
/// Phase 2 实现 `TaskDispatchRouter`（`acp` → `HeadlessACPRunner`，`gui` → `unsupported_channel`），
/// Phase 3 只需挂载 `GUIDispatcher` 即可无缝接入。
protocol TaskDispatchRouting: AnyObject, Sendable {
    func dispatchTask(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    )
    func cancelDispatch(
        _ request: TaskCancelDispatchRequest,
        completion: @escaping @Sendable (Result<TaskCancelDispatchResult, Error>) -> Void
    )
}

// MARK: - AgentMailStore 扩展（v2 → v3 迁移与 task_dispatches CRUD）

extension AgentMailStore {

    private static let taskDispatchesColumnsSQL = """
        dispatch_id, project_id, task_id, role, agent_id, channel_type, cwd,
        acp_session_id, permission_policy, reused_session, status, base_task_version,
        timeout_seconds, child_pid, started_at, finished_at, updated_at,
        last_tool_call, instruction, error_message, stderr_tail, execution_log
        """

    /// `2 → 3`：新增 `task_dispatches` 表与索引。长文本列排在表尾。
    func migrateTaskDispatchesLocked() throws {
        try execLocked("""
            CREATE TABLE IF NOT EXISTS task_dispatches (
                dispatch_id       TEXT PRIMARY KEY,
                project_id        TEXT NOT NULL,
                task_id           TEXT NOT NULL,
                role              TEXT NOT NULL,
                agent_id          TEXT NOT NULL,
                channel_type      TEXT NOT NULL,
                cwd               TEXT NOT NULL,
                acp_session_id    TEXT NOT NULL DEFAULT '',
                permission_policy TEXT NOT NULL DEFAULT 'auto_safe',
                reused_session    INTEGER NOT NULL DEFAULT 0,
                status            TEXT NOT NULL DEFAULT 'running',
                base_task_version INTEGER NOT NULL DEFAULT 1,
                timeout_seconds   INTEGER NOT NULL DEFAULT 0,
                child_pid         INTEGER,
                started_at        INTEGER NOT NULL,
                finished_at       INTEGER,
                updated_at        INTEGER NOT NULL,
                last_tool_call    TEXT NOT NULL DEFAULT '',
                instruction       TEXT NOT NULL DEFAULT '',
                error_message     TEXT NOT NULL DEFAULT '',
                stderr_tail       TEXT NOT NULL DEFAULT '',
                execution_log     TEXT NOT NULL DEFAULT '',
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE,
                FOREIGN KEY (task_id) REFERENCES tasks(task_id) ON DELETE CASCADE
            );
            CREATE INDEX IF NOT EXISTS idx_task_dispatches_task_status
                ON task_dispatches(task_id, status, started_at);
            CREATE INDEX IF NOT EXISTS idx_task_dispatches_project_status
                ON task_dispatches(project_id, status, updated_at);
            """)
    }

    /// 查询目标角色绑定的物理 Agent ID，供 `TaskDispatchRouter` 通过 `AgentRegistry` 多态分流（不写库）。
    func resolveBoundAgentID(project rawProject: String, taskID rawTaskID: String, role rawRole: String?) -> String? {
        guard let norm = try? Self.normalizedProject(rawProject) else { return nil }
        let taskID = rawTaskID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !taskID.isEmpty else { return nil }
        let explicitRole = rawRole.flatMap { try? Self.normalizedRoleName($0, name: "role") }
        return try? queue.sync {
            guard let project = try fetchProjectLocked(id: norm.id),
                  let task = try taskLocked(projectID: project.id, taskID: taskID) else { return nil }
            let targetRole = explicitRole ?? task.ownerRole
            guard let roleRecord = try projectRoleLocked(projectID: project.id, role: targetRole),
                  let agentID = roleRecord.agentID, !agentID.isEmpty,
                  let agent = try agentLocked(id: agentID), !agent.archived else { return nil }
            return agent.agentID
        }
    }

    /// 查询目标角色绑定的物理 Agent 通道类型（兼容保留）。
    func resolveDispatchChannel(project rawProject: String, taskID rawTaskID: String, role rawRole: String?) -> AgentChannelType? {
        guard let norm = try? Self.normalizedProject(rawProject) else { return nil }
        let taskID = rawTaskID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !taskID.isEmpty else { return nil }
        let explicitRole = rawRole.flatMap { try? Self.normalizedRoleName($0, name: "role") }
        return try? queue.sync {
            guard let project = try fetchProjectLocked(id: norm.id),
                  let task = try taskLocked(projectID: project.id, taskID: taskID) else { return nil }
            let targetRole = explicitRole ?? task.ownerRole
            guard let roleRecord = try projectRoleLocked(projectID: project.id, role: targetRole),
                  let agentID = roleRecord.agentID, !agentID.isEmpty,
                  let agent = try agentLocked(id: agentID), !agent.archived else { return nil }
            return agent.channelType
        }
    }

    /// 原子校验前置条件并插入一条 `running` 或 `queued` 状态的派发记录，避免并发重复派发。
    /// 若调用方后续拉起子进程失败，需立即调 `finishTaskDispatch(..., status: .failed, errorMessage: ...)` 释放占位。
    func prepareTaskDispatch(
        _ request: TaskDispatchRequest,
        supportedChannels: Set<AgentChannelType> = [.acp],
        initialStatus: TaskDispatchStatus = .running,
        enforceAgentExclusivity: Bool = true,
        allowAutoAllPolicy: Bool = (AppStorage.loadDefaultACPPermissionPolicy() == .autoAll),
        directoryExists: (String) -> Bool = AgentMailStore.defaultDirectoryExists
    ) throws -> PreparedTaskDispatch {
        let norm = try Self.normalizedProject(request.project)
        let taskID = request.taskID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !taskID.isEmpty else {
            throw AgentCollaborationError.invalid("task_id 不能为空")
        }
        guard request.timeoutSeconds == 0
            || (TaskDispatchLimits.minTimeoutSeconds...TaskDispatchLimits.maxTimeoutSeconds).contains(request.timeoutSeconds) else {
            throw AgentCollaborationError.invalid(
                "timeout_seconds 必须为 0（关闭静默检测）或在 \(TaskDispatchLimits.minTimeoutSeconds) ~ \(TaskDispatchLimits.maxTimeoutSeconds) 秒之间"
            )
        }
        guard request.maxDurationSeconds == 0
            || (TaskDispatchLimits.minTimeoutSeconds...TaskDispatchLimits.maxTimeoutSeconds).contains(request.maxDurationSeconds) else {
            throw AgentCollaborationError.invalid(
                "max_duration_seconds 必须为 0（不限总时长，默认）或在 \(TaskDispatchLimits.minTimeoutSeconds) ~ \(TaskDispatchLimits.maxTimeoutSeconds) 秒之间"
            )
        }
        let instruction = try Self.normalizedText(
            request.instruction, limit: TaskDispatchLimits.instructionLength, name: "instruction", singleLine: false
        )
        let explicitRole = try request.role.map { try Self.normalizedRoleName($0, name: "role") }
        let now = AgentMailNormalizer.currentTimestampMs()

        let prepared: PreparedTaskDispatch = try queue.sync {
            try inTransactionLocked {
                guard let project = try fetchProjectLocked(id: norm.id) else {
                    throw AgentMailError.projectNotFound(norm.id)
                }
                guard let task = try taskLocked(projectID: project.id, taskID: taskID) else {
                    throw AgentCollaborationError(
                        code: "task_not_found", message: "任务不存在或不属于项目「\(project.id)」：\(taskID)"
                    )
                }
                if TaskStage.closed.contains(task.stage) {
                    throw AgentCollaborationError(
                        code: "task_closed", message: "任务已经结单（\(task.stage)），不能再派发：\(task.taskID)"
                    )
                }
                if task.stage == TaskStage.needsHuman {
                    throw AgentCollaborationError(
                        code: "circuit_broken",
                        message: "任务当前处于 needs_human，请先由人工恢复或调高上限后再派发：\(task.taskID)"
                    )
                }

                // 校验项目 root_path 且磁盘目录真实存在
                let rawRoot = project.rootPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !rawRoot.isEmpty else {
                    throw AgentCollaborationError(
                        code: "missing_root_path",
                        message: "项目「\(project.displayName)」未配置 root_path，请先通过 configure_project 设置项目根目录"
                    )
                }
                let expandedRoot = (rawRoot as NSString).expandingTildeInPath
                guard directoryExists(expandedRoot) else {
                    throw AgentCollaborationError(
                        code: "missing_root_path",
                        message: "项目「\(project.displayName)」的 root_path 不存在或不是目录：\(expandedRoot)"
                    )
                }

                let targetRole = explicitRole ?? task.ownerRole
                guard let roleRecord = try projectRoleLocked(projectID: project.id, role: targetRole),
                      let agentID = roleRecord.agentID, !agentID.isEmpty else {
                    throw AgentCollaborationError(
                        code: "role_unassigned",
                        message: "项目「\(project.displayName)」的角色「\(targetRole)」尚未绑定物理 Agent，请先调用 configure_project 绑定"
                    )
                }

                guard let agent = try agentLocked(id: agentID), !agent.archived else {
                    throw AgentCollaborationError(
                        code: "agent_unavailable",
                        message: "角色「\(targetRole)」绑定的 Agent 不可用或已归档：\(agentID)"
                    )
                }

                guard supportedChannels.contains(agent.channelType) else {
                    let allowed = supportedChannels.map(\.rawValue).sorted().joined(separator: " / ")
                    throw AgentCollaborationError(
                        code: "unsupported_channel",
                        message: "角色「\(targetRole)」绑定的是 \(agent.channelType.rawValue) 通道（\(agent.displayName)），当前调度路由仅支持 \(allowed) 通道"
                    )
                }

                let effectivePolicy: HeadlessPermissionPolicy
                if request.hasExplicitPermissionPolicy {
                    let agentAllowsAutoAll = (agent.permissionPolicyOverride == .autoAll) || allowAutoAllPolicy
                    if request.permissionPolicy == .autoAll && !agentAllowsAutoAll {
                        throw AgentCollaborationError(
                            code: "permission_policy_forbidden",
                            message: "需先在 StageBar 偏好设置 › AI 协作 中为「\(agent.displayName)」单独（或全局）开启「跳过所有权限」后，才允许使用 auto_all"
                        )
                    }
                    effectivePolicy = request.permissionPolicy
                } else {
                    effectivePolicy = agent.permissionPolicyOverride ?? AppStorage.loadDefaultACPPermissionPolicy()
                }

                // 防同一任务重复派发（queued / running 均视为活动派发）
                if let existing = try runningDispatchForTaskLocked(taskID: task.taskID) {
                    throw AgentCollaborationError(
                        code: "dispatch_already_running",
                        message: "任务 \(task.taskID) 已有进行中或排队中的派发（dispatch_id: \(existing.dispatchID)，status: \(existing.status.rawValue)，role: \(existing.role)）"
                    )
                }

                // 非 multi_session 的 Agent 同时只能跑一个派发（GUI 通道交由 GUIDispatcher 串行租约队列排队，不在这里拒绝不同任务）
                if enforceAgentExclusivity, agent.concurrencyMode != .multiSession,
                   let busy = try runningDispatchForAgentLocked(agentID: agent.agentID) {
                    throw AgentCollaborationError(
                        code: "dispatch_already_running",
                        message: "Agent「\(agent.displayName)」并发模式为 \(agent.concurrencyMode.rawValue)，当前正执行任务 \(busy.taskID)（dispatch_id: \(busy.dispatchID)）"
                    )
                }

                let record = TaskDispatchRecord(
                    dispatchID: Self.newID(),
                    projectID: project.id,
                    taskID: task.taskID,
                    role: targetRole,
                    agentID: agent.agentID,
                    channelType: agent.channelType,
                    cwd: expandedRoot,
                    acpSessionID: "",
                    permissionPolicy: effectivePolicy,
                    reusedSession: false,
                    status: initialStatus,
                    baseTaskVersion: task.version,
                    timeoutSeconds: request.timeoutSeconds,
                    childPID: nil,
                    startedAt: now,
                    finishedAt: nil,
                    updatedAt: now,
                    lastToolCall: "",
                    instruction: instruction,
                    errorMessage: ""
                )
                try insertTaskDispatchLocked(record)
                return PreparedTaskDispatch(
                    dispatch: record,
                    project: project,
                    task: task,
                    roleRecord: roleRecord,
                    agent: agent,
                    maxDurationSeconds: request.maxDurationSeconds
                )
            }
        }
        notifyChange()
        return prepared
    }

    /// 握手完成 / 复用会话成功后回填 `acp_session_id`、`reused_session` 与 `child_pid`。
    func updateTaskDispatchSession(
        dispatchID: String,
        acpSessionID: String,
        reusedSession: Bool,
        childPID: pid_t?
    ) throws {
        let now = AgentMailNormalizer.currentTimestampMs()
        try queue.sync {
            try inTransactionLocked {
                let stmt = try prepareLocked("""
                    UPDATE task_dispatches
                    SET acp_session_id = ?, reused_session = ?, child_pid = ?, updated_at = ?
                    WHERE dispatch_id = ?;
                    """)
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, acpSessionID)
                sqlite3_bind_int(stmt, 2, reusedSession ? 1 : 0)
                if let childPID { sqlite3_bind_int64(stmt, 3, Int64(childPID)) } else { sqlite3_bind_null(stmt, 3) }
                sqlite3_bind_int64(stmt, 4, now)
                bindText(stmt, 5, dispatchID)
                try stepDoneLocked(stmt)
            }
        }
        notifyChange()
    }

    /// 更新派发的最近工具调用动态、执行轨迹时间线与 stderr 摘要。
    func updateTaskDispatchActivity(
        dispatchID: String,
        lastToolCall: String? = nil,
        executionLog: String? = nil,
        stderrTail: String? = nil,
        requireRunning: Bool = true
    ) throws {
        let trimmedTool = lastToolCall.map {
            String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(TaskDispatchLimits.lastToolCallLength))
        }
        let trimmedLog = executionLog.map {
            String($0.trimmingCharacters(in: .newlines).suffix(TaskDispatchLimits.executionLogLength))
        }
        let trimmedErr = stderrTail.map {
            String($0.trimmingCharacters(in: .whitespacesAndNewlines).suffix(TaskDispatchLimits.stderrTailLength))
        }
        guard (trimmedTool?.isEmpty == false) || (trimmedLog != nil) || (trimmedErr != nil) else { return }
        let now = AgentMailNormalizer.currentTimestampMs()
        let changed: Bool = try queue.sync {
            try inTransactionLocked {
                guard var existing = try dispatchLocked(id: dispatchID) else { return false }
                if requireRunning && existing.status != .running { return false }
                var nextTool = existing.lastToolCall
                if let t = trimmedTool, !t.isEmpty { nextTool = t }
                let nextLog = trimmedLog ?? existing.executionLog
                let nextErr = trimmedErr ?? existing.stderrTail
                guard nextTool != existing.lastToolCall
                    || nextLog != existing.executionLog
                    || nextErr != existing.stderrTail else {
                    return false
                }
                existing.lastToolCall = nextTool
                existing.executionLog = nextLog
                existing.stderrTail = nextErr
                let stmt = try prepareLocked("""
                    UPDATE task_dispatches
                    SET last_tool_call = ?, stderr_tail = ?, execution_log = ?, updated_at = ?
                    WHERE dispatch_id = ?;
                    """)
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, nextTool)
                bindText(stmt, 2, nextErr)
                bindText(stmt, 3, nextLog)
                sqlite3_bind_int64(stmt, 4, now)
                bindText(stmt, 5, dispatchID)
                try stepDoneLocked(stmt)
                return sqlite3_changes(db) > 0
            }
        }
        if changed { notifyChange() }
    }

    /// 流式推理期间节流刷新 `task_dispatches.updated_at` 活跃心跳（若尚未产生具体工具调用摘要，可附带 `fallbackSummary` 如 `"🧠 模型流式推理中..."`）。
    func touchTaskDispatchHeartbeat(dispatchID: String, fallbackSummary: String? = nil) throws {
        let now = AgentMailNormalizer.currentTimestampMs()
        let cleanFallback = fallbackSummary?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(TaskDispatchLimits.lastToolCallLength)
        let changed: Bool = try queue.sync {
            try inTransactionLocked {
                guard let existing = try dispatchLocked(id: dispatchID), existing.status == .running else {
                    return false
                }
                let shouldFillSummary: Bool
                if let fb = cleanFallback, !fb.isEmpty {
                    shouldFillSummary = existing.lastToolCall.isEmpty || existing.lastToolCall.hasPrefix("启动回合")
                } else {
                    shouldFillSummary = false
                }
                let nextTool = shouldFillSummary ? String(cleanFallback!) : existing.lastToolCall
                let stmt = try prepareLocked("""
                    UPDATE task_dispatches
                    SET last_tool_call = ?, updated_at = ?
                    WHERE dispatch_id = ? AND status = 'running';
                    """)
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, nextTool)
                sqlite3_bind_int64(stmt, 2, now)
                bindText(stmt, 3, dispatchID)
                try stepDoneLocked(stmt)
                return sqlite3_changes(db) > 0
            }
        }
        if changed { notifyChange() }
    }

    /// 检查子 Agent 在本轮派发期间是否已经通过 `update_task` 推进/更新了任务（若是，即使收尾流式文字撞上硬超时也不应误杀或标失败）。
    func hasTaskProgressedSinceDispatch(
        projectID: String,
        taskID: String,
        baseVersion: Int,
        expectedRole: String
    ) -> Bool {
        queue.sync {
            guard let task = try? taskLocked(projectID: projectID, taskID: taskID) else { return false }
            return task.version != baseVersion || task.ownerRole != expectedRole || TaskStage.terminal.contains(task.stage)
        }
    }

    /// 将排队中的派发推进到 `running`（仅当仍为 `queued` 时生效，返回是否成功取得运行权）。
    @discardableResult
    func markTaskDispatchRunning(dispatchID: String) throws -> Bool {
        let now = AgentMailNormalizer.currentTimestampMs()
        let changed: Bool = try queue.sync {
            try inTransactionLocked {
                let stmt = try prepareLocked("""
                    UPDATE task_dispatches
                    SET status = 'running', updated_at = ?
                    WHERE dispatch_id = ? AND status = 'queued';
                    """)
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, now)
                bindText(stmt, 2, dispatchID)
                try stepDoneLocked(stmt)
                return sqlite3_changes(db) > 0
            }
        }
        if changed { notifyChange() }
        return changed
    }

    /// 将一条派发记录置为终态（仅当当前为 `queued` 或 `running` 时生效，避免重复覆盖）。
    @discardableResult
    func finishTaskDispatch(
        dispatchID: String,
        status: TaskDispatchStatus,
        errorMessage: String = ""
    ) throws -> Bool {
        let now = AgentMailNormalizer.currentTimestampMs()
        let cleanError = String(errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).prefix(TaskDispatchLimits.errorMessageLength))
        let changed: Bool = try queue.sync {
            try inTransactionLocked {
                let stmt = try prepareLocked("""
                    UPDATE task_dispatches
                    SET status = ?, finished_at = ?, updated_at = ?, error_message = ?
                    WHERE dispatch_id = ? AND status IN ('queued', 'running');
                    """)
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, status.rawValue)
                sqlite3_bind_int64(stmt, 2, now)
                sqlite3_bind_int64(stmt, 3, now)
                bindText(stmt, 4, cleanError)
                bindText(stmt, 5, dispatchID)
                try stepDoneLocked(stmt)
                return sqlite3_changes(db) > 0
            }
        }
        if changed { notifyChange() }
        return changed
    }

    /// 回合结束 / 崩溃 / 超时兜底：
    /// - 若任务仍停在派发前 `baseVersion` 且仍由 `expectedRole` 持有且未进入终态 → 自动置为 `needs_human`，
    ///   写入 `circuit_break` 事件与协作单说明邮件，并将派发标为 `needs_human`（返回 `true`）。
    /// - 若子 Agent 已经更新过任务（`version != baseVersion` 或已转交他人 / 已结单）→ 不覆盖任务，
    ///   仅将派发标为 `completedOnUpdate`（正常结束为 `.completed`，崩溃/超时为 `.failed`）（返回 `false`）。
    @discardableResult
    func finalizeTaskDispatchWithFallback(
        projectID: String,
        taskID: String,
        dispatchID: String,
        baseVersion: Int,
        expectedRole: String,
        reason: String,
        statusIfTaskUpdated: TaskDispatchStatus = .completed
    ) throws -> Bool {
        let now = AgentMailNormalizer.currentTimestampMs()
        let cleanReason = String(reason.trimmingCharacters(in: .whitespacesAndNewlines).prefix(AgentCollaborationLimits.deviationNote))

        let escalated: Bool = try queue.sync {
            try inTransactionLocked {
                guard let dispatch = try dispatchLocked(id: dispatchID), dispatch.status == .running else {
                    return false
                }
                guard var task = try taskLocked(projectID: projectID, taskID: taskID) else {
                    try updateDispatchStatusLocked(dispatchID: dispatchID, status: .failed, errorMessage: cleanReason, now: now)
                    return false
                }

                let untouched = (task.version == baseVersion)
                    && (task.ownerRole == expectedRole)
                    && !TaskStage.terminal.contains(task.stage)

                if untouched {
                    let fromStage = task.stage
                    task.stage = TaskStage.needsHuman
                    task.version += 1
                    task.updatedAt = now
                    try updateTaskLocked(task)

                    let actor = try actorSnapshotLocked(projectID: projectID, role: expectedRole)
                    let seq = try nextEventSeqLocked(taskID: task.taskID)
                    let event = TaskEventRecord(
                        eventID: Self.newID(),
                        taskID: task.taskID,
                        projectID: projectID,
                        seq: seq,
                        action: .circuitBreak,
                        fromStage: fromStage,
                        toStage: TaskStage.needsHuman,
                        fromRole: expectedRole,
                        toRole: expectedRole,
                        actorAgentID: actor.agentID,
                        actorModelID: actor.modelID,
                        testPassed: nil,
                        createdAt: now,
                        testCommand: "",
                        testSummary: "",
                        deviationNote: cleanReason
                    )
                    try insertTaskEventLocked(event)

                    let subject = "[任务] \(task.title)"
                    let body = """
                    ## 无头执行需要人工介入（needs_human）

                    - 任务 ID：`\(task.taskID)`
                    - 派发 ID：`\(dispatchID)`
                    - 负责角色：\(expectedRole)
                    - 原阶段：\(fromStage) → `needs_human`（version \(task.version)）
                    - 原因：\(cleanReason)

                    请在 StageBar 任务看板点击 `Intervene` 处理或恢复。
                    """
                    if let existingThreadID = task.threadID {
                        try markThreadUnreadMessagesDoneLocked(
                            threadID: existingThreadID,
                            projectID: projectID,
                            now: now
                        )
                    }
                    let mailFrom = (expectedRole == Self.humanOperatorRole) ? "system" : expectedRole
                    let mail = try writeTaskMailLocked(
                        projectID: projectID,
                        threadID: task.threadID,
                        fromRole: mailFrom,
                        toRole: Self.humanOperatorRole,
                        subject: subject,
                        body: body,
                        now: now
                    )
                    if task.threadID == nil {
                        task.threadID = mail.threadID
                        try updateTaskThreadLocked(task)
                    }

                    try updateDispatchStatusLocked(dispatchID: dispatchID, status: .needsHuman, errorMessage: cleanReason, now: now)
                    return true
                } else {
                    let errMsg = (statusIfTaskUpdated == .completed) ? "" : cleanReason
                    try updateDispatchStatusLocked(dispatchID: dispatchID, status: statusIfTaskUpdated, errorMessage: errMsg, now: now)
                    return false
                }
            }
        }
        notifyChange()
        return escalated
    }

    /// 权限策略拦截兜底（`auto_safe` 越界/高危命令或 `ask_human`）：
    /// 无论子 Agent 在本回合早些时候是否更新过 `version`，只要任务未进入终态，立即转为 `needs_human` 并写明原因。
    @discardableResult
    func escalateTaskForBlockedPermission(
        projectID: String,
        taskID: String,
        dispatchID: String,
        role: String,
        reason: String
    ) throws -> Bool {
        let now = AgentMailNormalizer.currentTimestampMs()
        let cleanReason = String(reason.trimmingCharacters(in: .whitespacesAndNewlines).prefix(AgentCollaborationLimits.deviationNote))

        let escalated: Bool = try queue.sync {
            try inTransactionLocked {
                guard let dispatch = try dispatchLocked(id: dispatchID), dispatch.status == .running else {
                    return false
                }
                guard var task = try taskLocked(projectID: projectID, taskID: taskID) else {
                    try updateDispatchStatusLocked(dispatchID: dispatchID, status: .needsHuman, errorMessage: cleanReason, now: now)
                    return false
                }

                try updateDispatchStatusLocked(dispatchID: dispatchID, status: .needsHuman, errorMessage: cleanReason, now: now)
                guard !TaskStage.terminal.contains(task.stage) else { return false }

                let fromStage = task.stage
                task.stage = TaskStage.needsHuman
                task.version += 1
                task.updatedAt = now
                try updateTaskLocked(task)

                let actor = try actorSnapshotLocked(projectID: projectID, role: role)
                let seq = try nextEventSeqLocked(taskID: task.taskID)
                let event = TaskEventRecord(
                    eventID: Self.newID(),
                    taskID: task.taskID,
                    projectID: projectID,
                    seq: seq,
                    action: .circuitBreak,
                    fromStage: fromStage,
                    toStage: TaskStage.needsHuman,
                    fromRole: role,
                    toRole: role,
                    actorAgentID: actor.agentID,
                    actorModelID: actor.modelID,
                    testPassed: nil,
                    createdAt: now,
                    testCommand: "",
                    testSummary: "",
                    deviationNote: cleanReason
                )
                try insertTaskEventLocked(event)

                let subject = "[任务] \(task.title)"
                let body = """
                ## 无头权限请求已拦截，等待人工处理（needs_human）

                - 任务 ID：`\(task.taskID)`
                - 派发 ID：`\(dispatchID)`
                - 负责角色：\(role)
                - 原阶段：\(fromStage) → `needs_human`（version \(task.version)）
                - 拦截说明：\(cleanReason)

                子 Agent 回合已中止，请人工确认后在任务看板点 `Intervene` 或调整权限策略重新派发。
                """
                if let existingThreadID = task.threadID {
                    try markThreadUnreadMessagesDoneLocked(
                        threadID: existingThreadID,
                        projectID: projectID,
                        now: now
                    )
                }
                let mailFrom = (role == Self.humanOperatorRole) ? "system" : role
                let mail = try writeTaskMailLocked(
                    projectID: projectID,
                    threadID: task.threadID,
                    fromRole: mailFrom,
                    toRole: Self.humanOperatorRole,
                    subject: subject,
                    body: body,
                    now: now
                )
                if task.threadID == nil {
                    task.threadID = mail.threadID
                    try updateTaskThreadLocked(task)
                }
                return true
            }
        }
        notifyChange()
        return escalated
    }

    /// 无头 ACP 子 Agent 正常结束一轮回合且未熔断时，检查任务是否已流转给项目内另一个绑定了活跃 ACP Agent 的执行角色
    /// （如 `developer → reviewer` 或 `reviewer → developer` 返工）；若是且前置依赖均已完成，返回下一跳角色名供后台自动接力。
    /// 若下一跳是 `owner`、未绑定 ACP、或已进入终态/熔断，则返回 nil（交由 Owner 收件闭环）。
    func nextAutoHandoffRole(
        projectID: String,
        taskID: String,
        previousRole: String,
        baseVersion: Int
    ) -> String? {
        queue.sync {
            guard let task = try? taskLocked(projectID: projectID, taskID: taskID) else { return nil }
            guard task.version > baseVersion else { return nil }
            guard !TaskStage.terminal.contains(task.stage) else { return nil }
            let nextRole = task.ownerRole
            guard !nextRole.isEmpty,
                  nextRole != previousRole,
                  nextRole != Self.humanOperatorRole else {
                return nil
            }
            for depID in task.dependsOn {
                guard let dep = try? taskLocked(projectID: projectID, taskID: depID),
                      dep.stage == TaskStage.done else {
                    return nil
                }
            }
            if (try? runningDispatchForTaskLocked(taskID: task.taskID)) != nil {
                return nil
            }
            guard let roleRecord = try? projectRoleLocked(projectID: projectID, role: nextRole),
                  let agentID = roleRecord.agentID, !agentID.isEmpty,
                  let agent = try? agentLocked(id: agentID),
                  !agent.archived,
                  agent.channelType == .acp else {
                return nil
            }
            return nextRole
        }
    }
    func findRunningDispatch(project rawProject: String, taskID: String?, dispatchID: String?) throws -> TaskDispatchRecord {
        let norm = try Self.normalizedProject(rawProject)
        let cleanTask = taskID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDispatch = dispatchID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (cleanTask?.isEmpty == false) || (cleanDispatch?.isEmpty == false) else {
            throw AgentCollaborationError.invalid("cancel_dispatch 必须提供 task_id 或 dispatch_id")
        }
        return try queue.sync {
            guard try fetchProjectLocked(id: norm.id) != nil else {
                throw AgentMailError.projectNotFound(norm.id)
            }
            if let did = cleanDispatch, !did.isEmpty {
                guard let record = try dispatchLocked(id: did), record.projectID == norm.id else {
                    throw AgentCollaborationError(code: "dispatch_not_found", message: "未找到派发记录：\(did)")
                }
                guard record.status.isActive else {
                    throw AgentCollaborationError(
                        code: "dispatch_not_running",
                        message: "派发 \(did) 当前状态为 \(record.status.rawValue)，不在运行或排队中"
                    )
                }
                return record
            }
            let tid = cleanTask ?? ""
            guard let record = try runningDispatchForTaskLocked(taskID: tid), record.projectID == norm.id else {
                throw AgentCollaborationError(
                    code: "dispatch_not_running",
                    message: "任务 \(tid) 当前没有运行中或排队中的派发"
                )
            }
            return record
        }
    }

    /// 项目下全部活动派发（`running` / `queued`）：`task_id → TaskDispatchRecord`。
    func activeDispatches(projectID rawProjectID: String) throws -> [String: TaskDispatchRecord] {
        let norm = try Self.normalizedProject(rawProjectID)
        return try queue.sync {
            let stmt = try prepareLocked("""
                SELECT \(Self.taskDispatchesColumnsSQL) FROM task_dispatches
                WHERE project_id = ? AND status IN ('running', 'queued')
                ORDER BY started_at DESC;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, norm.id)
            var result: [String: TaskDispatchRecord] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                let record = decodeDispatchRow(stmt)
                if result[record.taskID] == nil {
                    result[record.taskID] = record
                }
            }
            return result
        }
    }

    /// 某个任务最近一条派发记录（优先返回 running / queued，其次按 started_at 倒序）。
    func latestDispatch(taskID: String) throws -> TaskDispatchRecord? {
        try queue.sync {
            let stmt = try prepareLocked("""
                SELECT \(Self.taskDispatchesColumnsSQL) FROM task_dispatches
                WHERE task_id = ?
                ORDER BY CASE WHEN status = 'running' THEN 0 WHEN status = 'queued' THEN 1 ELSE 2 END, started_at DESC
                LIMIT 1;
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, taskID)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return decodeDispatchRow(stmt)
        }
    }

    /// 列出派发记录（供测试或诊断）。
    func listDispatches(projectID rawProjectID: String, taskID: String? = nil, limit: Int = 50) throws -> [TaskDispatchRecord] {
        let norm = try Self.normalizedProject(rawProjectID)
        let capped = max(1, min(limit, 200))
        return try queue.sync {
            let sql: String
            if taskID != nil {
                sql = """
                    SELECT \(Self.taskDispatchesColumnsSQL) FROM task_dispatches
                    WHERE project_id = ? AND task_id = ?
                    ORDER BY started_at DESC LIMIT ?;
                    """
            } else {
                sql = """
                    SELECT \(Self.taskDispatchesColumnsSQL) FROM task_dispatches
                    WHERE project_id = ?
                    ORDER BY started_at DESC LIMIT ?;
                    """
            }
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, norm.id)
            if let taskID {
                bindText(stmt, 2, taskID)
                sqlite3_bind_int(stmt, 3, Int32(capped))
            } else {
                sqlite3_bind_int(stmt, 2, Int32(capped))
            }
            var items: [TaskDispatchRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                items.append(decodeDispatchRow(stmt))
            }
            return items
        }
    }

    /// 启动恢复：把上次 StageBar 异常退出遗留在 `running` 的派发记录收尾为 `failed`，防止任务永久卡死在 `dispatch_already_running`。
    @discardableResult
    func recoverStaleRunningDispatches() throws -> Int {
        let now = AgentMailNormalizer.currentTimestampMs()
        let count: Int = try queue.sync {
            try inTransactionLocked {
                let stmt = try prepareLocked("""
                    UPDATE task_dispatches
                    SET status = 'failed', finished_at = ?, updated_at = ?,
                        error_message = 'StageBar 重启，上次派发已中断'
                    WHERE status IN ('queued', 'running');
                    """)
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, now)
                sqlite3_bind_int64(stmt, 2, now)
                try stepDoneLocked(stmt)
                return Int(sqlite3_changes(db))
            }
        }
        if count > 0 { notifyChange() }
        return count
    }

    // MARK: - 内部 SQL 助手

    private static func defaultDirectoryExists(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    private func insertTaskDispatchLocked(_ record: TaskDispatchRecord) throws {
        let stmt = try prepareLocked("""
            INSERT INTO task_dispatches (
                \(Self.taskDispatchesColumnsSQL)
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.dispatchID)
        bindText(stmt, 2, record.projectID)
        bindText(stmt, 3, record.taskID)
        bindText(stmt, 4, record.role)
        bindText(stmt, 5, record.agentID)
        bindText(stmt, 6, record.channelType.rawValue)
        bindText(stmt, 7, record.cwd)
        bindText(stmt, 8, record.acpSessionID)
        bindText(stmt, 9, record.permissionPolicy.rawValue)
        sqlite3_bind_int(stmt, 10, record.reusedSession ? 1 : 0)
        bindText(stmt, 11, record.status.rawValue)
        sqlite3_bind_int(stmt, 12, Int32(record.baseTaskVersion))
        sqlite3_bind_int(stmt, 13, Int32(record.timeoutSeconds))
        if let pid = record.childPID { sqlite3_bind_int64(stmt, 14, Int64(pid)) } else { sqlite3_bind_null(stmt, 14) }
        sqlite3_bind_int64(stmt, 15, record.startedAt)
        if let finished = record.finishedAt { sqlite3_bind_int64(stmt, 16, finished) } else { sqlite3_bind_null(stmt, 16) }
        sqlite3_bind_int64(stmt, 17, record.updatedAt)
        bindText(stmt, 18, record.lastToolCall)
        bindText(stmt, 19, record.instruction)
        bindText(stmt, 20, record.errorMessage)
        bindText(stmt, 21, record.stderrTail)
        bindText(stmt, 22, record.executionLog)
        try stepDoneLocked(stmt)
    }

    private func updateDispatchStatusLocked(
        dispatchID: String,
        status: TaskDispatchStatus,
        errorMessage: String,
        now: Int64
    ) throws {
        let stmt = try prepareLocked("""
            UPDATE task_dispatches
            SET status = ?, finished_at = ?, updated_at = ?, error_message = ?
            WHERE dispatch_id = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, status.rawValue)
        sqlite3_bind_int64(stmt, 2, now)
        sqlite3_bind_int64(stmt, 3, now)
        bindText(stmt, 4, errorMessage)
        bindText(stmt, 5, dispatchID)
        try stepDoneLocked(stmt)
    }

    private func dispatchLocked(id: String) throws -> TaskDispatchRecord? {
        let stmt = try prepareLocked("SELECT \(Self.taskDispatchesColumnsSQL) FROM task_dispatches WHERE dispatch_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeDispatchRow(stmt)
    }

    private func runningDispatchForTaskLocked(taskID: String) throws -> TaskDispatchRecord? {
        let stmt = try prepareLocked("""
            SELECT \(Self.taskDispatchesColumnsSQL) FROM task_dispatches
            WHERE task_id = ? AND status IN ('queued', 'running')
            ORDER BY started_at DESC LIMIT 1;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, taskID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeDispatchRow(stmt)
    }

    private func runningDispatchForAgentLocked(agentID: String) throws -> TaskDispatchRecord? {
        let stmt = try prepareLocked("""
            SELECT \(Self.taskDispatchesColumnsSQL) FROM task_dispatches
            WHERE agent_id = ? AND status IN ('queued', 'running')
            ORDER BY started_at DESC LIMIT 1;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, agentID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeDispatchRow(stmt)
    }

    private func decodeDispatchRow(_ stmt: OpaquePointer) -> TaskDispatchRecord {
        let channelRaw = columnText(stmt, 5)
        let policyRaw = columnText(stmt, 8)
        let statusRaw = columnText(stmt, 10)
        let childPID: pid_t? = sqlite3_column_type(stmt, 13) == SQLITE_NULL ? nil : pid_t(sqlite3_column_int64(stmt, 13))
        let finishedAt: Int64? = sqlite3_column_type(stmt, 15) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 15)
        return TaskDispatchRecord(
            dispatchID: columnText(stmt, 0),
            projectID: columnText(stmt, 1),
            taskID: columnText(stmt, 2),
            role: columnText(stmt, 3),
            agentID: columnText(stmt, 4),
            channelType: AgentChannelType(rawValue: channelRaw) ?? .acp,
            cwd: columnText(stmt, 6),
            acpSessionID: columnText(stmt, 7),
            permissionPolicy: HeadlessPermissionPolicy(rawValue: policyRaw) ?? .autoSafe,
            reusedSession: sqlite3_column_int(stmt, 9) != 0,
            status: TaskDispatchStatus(rawValue: statusRaw) ?? .failed,
            baseTaskVersion: Int(sqlite3_column_int(stmt, 11)),
            timeoutSeconds: Int(sqlite3_column_int(stmt, 12)),
            childPID: childPID,
            startedAt: sqlite3_column_int64(stmt, 14),
            finishedAt: finishedAt,
            updatedAt: sqlite3_column_int64(stmt, 16),
            lastToolCall: columnText(stmt, 17),
            instruction: columnText(stmt, 18),
            errorMessage: columnText(stmt, 19),
            stderrTail: columnText(stmt, 20),
            executionLog: columnText(stmt, 21)
        )
    }
}
