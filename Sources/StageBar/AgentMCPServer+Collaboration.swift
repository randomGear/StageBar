import Foundation

// MARK: - 多 Agent 协作框架（Phase 1）：4 个增量 MCP 工具
//
// 原 6 个邮局工具在 `AgentMCPServer.swift` 里，入参出参不动。这 4 个工具自己把业务错误转成结构化的工具结果
// （`isError: true` + `{"error": {"code", "message", …}}`），调用方按 `code` 处理，不用解析中文报错。

extension AgentMCPServer {

    /// 对外一共 12 个工具：原 6 个邮局工具 + Phase 1 的 4 个协作工具 + Phase 2 的 2 个无头调度工具。
    static let toolDefinitions: [[String: Any]] = mailToolDefinitions + collaborationToolDefinitions

    /// `/mcp` 上需要异步执行的工具（`dispatch_task` / `cancel_dispatch`）：
    /// 拉起 ACP 子进程并完成 `initialize` → `session/new` 时，子进程可能反过来连本机 `/mcp`，
    /// 因此不能占用 `serverQueue`，必须走 `ConnectionHandler` 的异步通道。
    func deferredCollaborationMCPWork(for request: HTTPRequest) -> DeferredHTTPWork? {
        guard request.method == "POST", request.pathWithoutQuery == "/mcp" else { return nil }
        guard Self.rejection(for: request) == nil else { return nil }
        guard case .single(let obj) = Self.parseJSONRPCBody(request.body, keepAlive: request.shouldKeepAlive),
              obj.keys.contains("id"),
              (obj["method"] as? String) == "tools/call",
              let params = obj["params"] as? [String: Any],
              let toolName = params["name"] as? String,
              (toolName == "dispatch_task" || toolName == "cancel_dispatch") else {
            return nil
        }

        let rpcID = ACPJSONRPCID(raw: obj["id"] ?? NSNull())
        let keepAlive = request.shouldKeepAlive
        let args = params["arguments"] as? [String: Any] ?? [:]

        if toolName == "dispatch_task" {
            let parsed: Result<TaskDispatchRequest, Error> = Result { try parseDispatchTaskRequest(args) }
            return { [weak self] completion in
                guard let self else {
                    completion(.empty(503, reason: "Service Unavailable", keepAlive: false))
                    return
                }
                self.executeDispatchTaskAsync(parsed: parsed) { toolResult in
                    let resp = Self.jsonRPCResult(id: rpcID.jsonValue, result: toolResult)
                    completion(.json(200, reason: "OK", data: Self.serializeCompactJSON(resp), keepAlive: keepAlive))
                }
            }
        } else {
            let parsed: Result<TaskCancelDispatchRequest, Error> = Result { try parseCancelDispatchRequest(args) }
            return { [weak self] completion in
                guard let self else {
                    completion(.empty(503, reason: "Service Unavailable", keepAlive: false))
                    return
                }
                self.executeCancelDispatchAsync(parsed: parsed) { toolResult in
                    let resp = Self.jsonRPCResult(id: rpcID.jsonValue, result: toolResult)
                    completion(.json(200, reason: "OK", data: Self.serializeCompactJSON(resp), keepAlive: keepAlive))
                }
            }
        }
    }

    /// 协作框架的工具：校验和入库都在存储层，这里只做入参解析和出参拼装。
    func handleCollaborationTool(name: String, arguments: [String: Any]) -> [String: Any] {
        do {
            let payload: [String: Any]
            switch name {
            case "list_agents":
                payload = try handleListAgents(arguments)
            case "configure_project":
                payload = try handleConfigureProject(arguments)
            case "update_task":
                payload = try handleUpdateTask(arguments)
            case "query_tasks":
                payload = try handleQueryTasks(arguments)
            case "dispatch_task":
                return handleDispatchTaskSync(arguments)
            case "cancel_dispatch":
                return handleCancelDispatchSync(arguments)
            default:
                throw AgentCollaborationError.invalid("未知工具：\(name)")
            }
            return Self.collaborationToolResult(payload, isError: false)
        } catch {
            return Self.collaborationToolResult(["error": Self.collaborationErrorObject(error)], isError: true)
        }
    }

    // MARK: - dispatch_task / cancel_dispatch（Phase 2）

    private func parseDispatchTaskRequest(_ args: [String: Any]) throws -> TaskDispatchRequest {
        let project = try requiredString("project", in: args)
        let taskID = try requiredString("task_id", in: args)
        let role = optionalString("role", in: args)
        let instruction = presentString("instruction", in: args) ?? ""
        var policy: HeadlessPermissionPolicy = .autoSafe
        if let rawPolicy = optionalString("permission_policy", in: args) {
            guard let parsed = HeadlessPermissionPolicy(rawValue: rawPolicy.lowercased()) else {
                throw AgentCollaborationError.invalid(
                    "permission_policy 只能是 auto_safe / auto_all / ask_human，收到「\(rawPolicy)」"
                )
            }
            policy = parsed
        }
        let reuseSession = optionalBool("reuse_session", in: args) ?? true
        let timeoutSeconds = optionalInt("timeout_seconds", in: args) ?? TaskDispatchLimits.defaultTimeoutSeconds
        let newSession = optionalBool("new_session", in: args) ?? true
        let autoOpenProject = optionalBool("auto_open_project", in: args) ?? true
        return TaskDispatchRequest(
            project: project,
            taskID: taskID,
            role: role,
            instruction: instruction,
            permissionPolicy: policy,
            reuseSession: reuseSession,
            timeoutSeconds: timeoutSeconds,
            newSession: newSession,
            autoOpenProject: autoOpenProject
        )
    }

    private func parseCancelDispatchRequest(_ args: [String: Any]) throws -> TaskCancelDispatchRequest {
        let project = try requiredString("project", in: args)
        let taskID = optionalString("task_id", in: args)
        let dispatchID = optionalString("dispatch_id", in: args)
        let reason = presentString("reason", in: args) ?? ""
        guard taskID != nil || dispatchID != nil else {
            throw AgentCollaborationError.invalid("cancel_dispatch 必须提供 task_id 或 dispatch_id")
        }
        return TaskCancelDispatchRequest(project: project, taskID: taskID, dispatchID: dispatchID, reason: reason)
    }

    private func executeDispatchTaskAsync(
        parsed: Result<TaskDispatchRequest, Error>,
        completion: @escaping @Sendable ([String: Any]) -> Void
    ) {
        let request: TaskDispatchRequest
        switch parsed {
        case .success(let req):
            request = req
        case .failure(let error):
            completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(error)], isError: true))
            return
        }
        guard let router = dispatchRouter else {
            let err = AgentCollaborationError(code: "agent_unavailable", message: "无头调度器未就绪")
            completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(err)], isError: true))
            return
        }
        router.dispatchTask(request) { result in
            switch result {
            case .success(let value):
                completion(Self.collaborationToolResult(value.jsonObject, isError: false))
            case .failure(let error):
                completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(error)], isError: true))
            }
        }
    }

    private func executeCancelDispatchAsync(
        parsed: Result<TaskCancelDispatchRequest, Error>,
        completion: @escaping @Sendable ([String: Any]) -> Void
    ) {
        let request: TaskCancelDispatchRequest
        switch parsed {
        case .success(let req):
            request = req
        case .failure(let error):
            completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(error)], isError: true))
            return
        }
        guard let router = dispatchRouter else {
            let err = AgentCollaborationError(code: "agent_unavailable", message: "无头调度器未就绪")
            completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(err)], isError: true))
            return
        }
        router.cancelDispatch(request) { result in
            switch result {
            case .success(let value):
                completion(Self.collaborationToolResult(value.jsonObject, isError: false))
            case .failure(let error):
                completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(error)], isError: true))
            }
        }
    }

    /// 供 JSON-RPC Batch 或直接同步调用（离线测试）使用。
    private func handleDispatchTaskSync(_ args: [String: Any]) -> [String: Any] {
        let parsed: Result<TaskDispatchRequest, Error> = Result { try parseDispatchTaskRequest(args) }
        final class Box: @unchecked Sendable { var value: [String: Any] = [:] }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        executeDispatchTaskAsync(parsed: parsed) { result in
            box.value = result
            sem.signal()
        }
        let waited = sem.wait(timeout: .now() + deferredRequestTimeout)
        if waited == .timedOut {
            let err = AgentCollaborationError(code: "agent_unavailable", message: "dispatch_task 等待无头会话启动超时")
            return Self.collaborationToolResult(["error": Self.collaborationErrorObject(err)], isError: true)
        }
        return box.value
    }

    private func handleCancelDispatchSync(_ args: [String: Any]) -> [String: Any] {
        let parsed: Result<TaskCancelDispatchRequest, Error> = Result { try parseCancelDispatchRequest(args) }
        final class Box: @unchecked Sendable { var value: [String: Any] = [:] }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        executeCancelDispatchAsync(parsed: parsed) { result in
            box.value = result
            sem.signal()
        }
        let waited = sem.wait(timeout: .now() + deferredRequestTimeout)
        if waited == .timedOut {
            let err = AgentCollaborationError(code: "agent_unavailable", message: "cancel_dispatch 等待超时")
            return Self.collaborationToolResult(["error": Self.collaborationErrorObject(err)], isError: true)
        }
        return box.value
    }

    private static func collaborationToolResult(_ payload: [String: Any], isError: Bool) -> [String: Any] {
        [
            "content": [
                ["type": "text", "text": serializePrettyJSONString(payload)]
            ],
            "isError": isError
        ]
    }

    /// 错误 → 工具结果里的 `error` 对象。协作框架自己的错误带结构化的 `code`；邮局存储层的错误按类型归类。
    static func collaborationErrorObject(_ error: Error) -> [String: Any] {
        if let error = error as? AgentCollaborationError {
            return error.jsonObject
        }
        if let error = error as? AgentMailError {
            switch error {
            case .invalidArgument(let message):
                return ["code": "invalid_argument", "message": message]
            case .projectNotFound(let project):
                return ["code": "project_not_found", "message": error.localizedDescription, "project": project]
            case .threadNotFound(let threadID):
                return ["code": "thread_not_found", "message": error.localizedDescription, "thread_id": threadID]
            case .messageNotFound(let messageID):
                return ["code": "message_not_found", "message": error.localizedDescription, "message_id": messageID]
            case .forbidden(let message):
                return ["code": "forbidden", "message": message]
            case .databaseError(let message):
                return ["code": "database_error", "message": message]
            }
        }
        return ["code": "internal_error", "message": error.localizedDescription]
    }

    // MARK: - list_agents

    private func handleListAgents(_ args: [String: Any]) throws -> [String: Any] {
        var channel: AgentChannelType?
        if let raw = optionalString("channel_type", in: args) {
            guard let parsed = AgentChannelType(rawValue: raw.lowercased()) else {
                throw AgentCollaborationError.invalid("channel_type 只能是 acp / cli / gui，收到「\(raw)」")
            }
            channel = parsed
        }
        let agents = try mailStore.listAgents(
            channelType: channel,
            capability: optionalString("capability", in: args),
            includeArchived: optionalBool("include_archived", in: args) ?? false
        )
        return ["count": agents.count, "agents": agents.map(\.jsonObject)]
    }

    // MARK: - configure_project

    private func handleConfigureProject(_ args: [String: Any]) throws -> [String: Any] {
        let result = try mailStore.configureProject(
            project: try requiredString("project", in: args),
            rootPath: optionalString("root_path", in: args),
            agents: try parseAgentsMetadata(args["agents_metadata"]),
            roles: try parseRoles(args["roles"])
        )
        let agentsByID = Dictionary(
            try mailStore.listAgents(includeArchived: true).map { ($0.agentID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var payload: [String: Any] = [
            "project_id": result.project.id,
            "display_name": result.project.displayName,
            "roles": result.roles.map { Self.encodeProjectRole($0, agents: agentsByID) },
            "agents": result.agents.map(\.jsonObject),
            "synced_role_bindings": result.syncedRoleBindings
        ]
        if let root = result.project.rootPath {
            payload["root_path"] = root
        }
        return payload
    }

    private func parseAgentsMetadata(_ raw: Any?) throws -> [AgentMetadataInput] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let items = raw as? [[String: Any]] else {
            throw AgentCollaborationError.invalid("agents_metadata 必须是对象数组")
        }
        return try items.map { item in
            var input = AgentMetadataInput(agentID: try requiredString("agent_id", in: item))
            input.displayName = presentString("display_name", in: item)
            if let raw = optionalString("channel_type", in: item) {
                guard let parsed = AgentChannelType(rawValue: raw.lowercased()) else {
                    throw AgentCollaborationError.invalid("channel_type 只能是 acp / cli / gui，收到「\(raw)」")
                }
                input.channelType = parsed
            }
            // 空串是「清掉」，所以这三个要看键出现没出现，不能把空串当成没传
            input.modelID = presentString("model_id", in: item)
            input.capabilities = try optionalStringArray("capabilities", in: item)
            if let raw = optionalString("concurrency_mode", in: item) {
                guard let parsed = AgentConcurrencyMode(rawValue: raw.lowercased()) else {
                    throw AgentCollaborationError.invalid(
                        "concurrency_mode 只能是 multi_session / serial_queue / exclusive，收到「\(raw)」"
                    )
                }
                input.concurrencyMode = parsed
            }
            input.bundleID = presentString("bundle_id", in: item)
            input.commandPath = presentString("command_path", in: item)
            return input
        }
    }

    private func parseRoles(_ raw: Any?) throws -> [ProjectRoleInput] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let items = raw as? [[String: Any]] else {
            throw AgentCollaborationError.invalid("roles 必须是对象数组")
        }
        return try items.map { item in
            var input = ProjectRoleInput(role: try requiredString("role", in: item))
            input.responsibility = presentString("responsibility", in: item)
            if let raw = optionalString("permission_mode", in: item) {
                guard let parsed = RolePermissionMode(rawValue: raw.lowercased()) else {
                    throw AgentCollaborationError.invalid(
                        "permission_mode 只能是 write_exclusive / read_write / read_only，收到「\(raw)」"
                    )
                }
                input.permissionMode = parsed
            }
            // agent_id：没出现 = 不改；null / 空串 = 解除绑定
            if let raw = item["agent_id"], !(raw is NSNull) {
                guard let text = raw as? String else {
                    throw AgentCollaborationError.invalid("roles 里的 agent_id 必须是字符串或 null")
                }
                input.agentID = text
            }
            input.agentIDProvided = item.keys.contains("agent_id")
            input.exclusiveWith = try optionalStringArray("exclusive_with", in: item)
            input.windowTitleHint = presentString("window_title_hint", in: item)
            return input
        }
    }

    private static func encodeProjectRole(_ role: ProjectRoleRecord, agents: [String: AgentRecord]) -> [String: Any] {
        var dict: [String: Any] = [
            "role": role.role,
            "permission_mode": role.permissionMode.rawValue,
            "exclusive_with": role.exclusiveWith,
            "window_title_hint": role.windowTitleHint,
            "responsibility": role.responsibility,
            "updated_at": role.updatedAt
        ]
        if let agentID = role.agentID {
            dict["agent_id"] = agentID
            if let agent = agents[agentID] {
                dict["agent_display_name"] = agent.displayName
                dict["agent_model_id"] = agent.modelID
            }
        }
        return dict
    }

    // MARK: - update_task

    /// 不传 `task_id` 是建任务；传了是流转。传了 `action` 却没传 `task_id` 多半是漏了，直接报错，免得建出一条不该建的任务。
    private func handleUpdateTask(_ args: [String: Any]) throws -> [String: Any] {
        let project = try requiredString("project", in: args)
        let fromRole = try requiredString("from_role", in: args)
        let notifyMail = optionalBool("notify_mail", in: args) ?? true
        let taskID = optionalString("task_id", in: args)

        guard let taskID else {
            guard args["action"] == nil || args["action"] is NSNull else {
                throw AgentCollaborationError.invalid("传了 action 却没有 task_id：建任务不带 action，流转任务必须带 task_id")
            }
            var input = TaskCreateInput(
                project: project,
                title: try requiredString("title", in: args),
                fromRole: fromRole,
                toRole: try requiredString("to_role", in: args)
            )
            input.stage = optionalString("stage", in: args) ?? TaskStage.design
            input.description = presentString("description", in: args) ?? ""
            input.threadID = optionalString("thread_id", in: args)
            input.maxRejections = optionalInt("max_rejections", in: args) ?? 3
            input.maxTransitions = optionalInt("max_transitions", in: args) ?? 10
            input.notifyMail = notifyMail
            input.parentTaskID = optionalString("parent_task_id", in: args)
            input.dependsOn = try optionalStringArray("depends_on", in: args) ?? []
            return Self.encodeTaskWrite(try mailStore.createTask(input))
        }

        // action 传了就必须是那五个之一；没传只有一种用法——只改前置依赖（depends_on 传没传由存储层把关）
        let dependsOn = try optionalStringArray("depends_on", in: args)
        var action: TaskAction?
        if let rawAction = optionalString("action", in: args) {
            guard let parsed = TaskAction(rawValue: rawAction.lowercased()) else {
                throw AgentCollaborationError.invalid("action 必须是 advance / reject / reassign / test_report / close")
            }
            action = parsed
        }
        var input = TaskTransitionInput(project: project, taskID: taskID, action: action, fromRole: fromRole)
        input.dependsOn = dependsOn
        input.toRole = optionalString("to_role", in: args)
        input.toStage = optionalString("to_stage", in: args)
        input.expectedVersion = optionalInt("expected_version", in: args)
        input.expectedStage = optionalString("expected_stage", in: args)
        input.deviationNote = presentString("deviation_note", in: args) ?? ""
        input.testCommand = presentString("test_command", in: args) ?? ""
        input.testSummary = presentString("test_summary", in: args) ?? ""
        input.testPassed = optionalBool("test_passed", in: args)
        input.maxRejections = optionalInt("max_rejections", in: args)
        input.maxTransitions = optionalInt("max_transitions", in: args)
        input.notifyMail = notifyMail
        return Self.encodeTaskWrite(try mailStore.transitionTask(input))
    }

    private static func encodeTaskWrite(_ result: TaskWriteResult) -> [String: Any] {
        var payload: [String: Any] = [
            "task": result.task.jsonObject(),
            "events": result.events.map(\.jsonObject),
            "circuit_broken": result.circuitBroken,
            "notified": result.mailMessageID != nil,
            // 这次只改了前置依赖（没传 action）：没有事件、没有邮件
            "dependencies_updated": result.dependenciesUpdated
        ]
        if let threadID = result.threadID {
            payload["thread_id"] = threadID
        }
        if let mailMessageID = result.mailMessageID {
            payload["mail_message_id"] = mailMessageID
        }
        return payload
    }

    // MARK: - query_tasks

    private func handleQueryTasks(_ args: [String: Any]) throws -> [String: Any] {
        let project = try requiredString("project", in: args)
        let result = try mailStore.queryTasks(
            project: project,
            taskID: optionalString("task_id", in: args),
            stage: optionalString("stage", in: args),
            ownerRole: optionalString("owner_role", in: args),
            testStatus: optionalString("test_status", in: args),
            limit: optionalInt("limit", in: args) ?? 50,
            parentFilter: try parseParentFilter(args),
            includeGraph: optionalBool("include_graph", in: args) ?? false
        )
        if let task = result.task {
            var payload: [String: Any] = [
                "task": Self.encodeTask(
                    task, relations: result.relations[task.taskID], graph: nil, includeDescription: true
                ),
                "events": result.events.map(\.jsonObject),
                "event_count": result.events.count,
                "summary": Self.encodeTaskSummary(result.summary)
            ]
            // 按单个任务查时执行图放在顶层
            if let graph = result.graphs[task.taskID] { payload["graph"] = graph.jsonObject }
            return payload
        }
        return [
            "project_id": AgentMailNormalizer.normalizeProject(project)?.id ?? project,
            "tasks": result.tasks.map {
                Self.encodeTask(
                    $0, relations: result.relations[$0.taskID], graph: result.graphs[$0.taskID], includeDescription: false
                )
            },
            "matched_count": result.matchedCount,
            "returned_count": result.tasks.count,
            "truncated": result.matchedCount > result.tasks.count,
            "summary": Self.encodeTaskSummary(result.summary)
        ]
    }

    /// `parent_task_id` 筛选：`"root"` 只看顶层任务，其余当成某个任务的 ID（看它的直接子任务）。
    private func parseParentFilter(_ args: [String: Any]) throws -> TaskParentFilter? {
        guard let raw = optionalString("parent_task_id", in: args) else { return nil }
        if raw == "root" { return .root }
        guard let taskID = AgentID.normalizeExisting(raw) else {
            throw AgentCollaborationError.invalid("parent_task_id 不合法：「\(raw)」（只看顶层任务请传 \"root\"）")
        }
        return .children(of: taskID)
    }

    /// `query_tasks` 的任务对象：任务自己的字段，加上随带的几个数；带了 `include_graph`（或是列表里的一项）时再加上执行图。
    private static func encodeTask(
        _ task: TaskRecord, relations: TaskRelationCounts?, graph: TaskExecutionGraph?, includeDescription: Bool
    ) -> [String: Any] {
        var dict = task.jsonObject(includeDescription: includeDescription)
        if let relations {
            dict["child_count"] = relations.childCount
            dict["completed_child_count"] = relations.completedChildCount
            dict["waiting_on_count"] = relations.waitingOn
            dict["waiting_done"] = relations.waitingDone
            dict["waiting_total"] = relations.waitingTotal
        }
        if let graph { dict["graph"] = graph.jsonObject }
        return dict
    }

    private static func encodeTaskSummary(_ summary: TaskSummary) -> [String: Any] {
        [
            "total": summary.total,
            "by_stage": summary.byStage,
            "total_rejections": summary.totalRejections,
            "test_counts": [
                "untested": summary.testCounts["untested"] ?? 0,
                "passed": summary.testCounts["passed"] ?? 0,
                "failed": summary.testCounts["failed"] ?? 0
            ],
            "circuit_broken_count": summary.circuitBrokenCount
        ]
    }

    // MARK: - 入参读取

    /// 键出现了就返回它的字符串（空串也算，表示「清掉」）；没出现或是 null 才是 nil。
    private func presentString(_ key: String, in args: [String: Any]) -> String? {
        guard let value = args[key], !(value is NSNull) else { return nil }
        return value as? String
    }

    // MARK: - 工具定义

    static let collaborationToolDefinitions: [[String: Any]] = [
        [
            "name": "list_agents",
            "description": "列出 StageBar 认识的物理 Agent（一个 CLI、一个桌面 App 各算一个；自动发现的和 manual: 手动注册的都在）。角色绑定 Agent 之前先在这里查 agent_id。",
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "channel_type": [
                        "type": "string",
                        "enum": ["acp", "cli", "gui"],
                        "description": "可选，只看某条通道"
                    ],
                    "capability": ["type": "string", "description": "可选，只看带这项能力的 Agent"],
                    "include_archived": ["type": "boolean", "description": "可选，要不要带上已归档的，默认 false"]
                ],
                "required": []
            ]
        ],
        [
            "name": "configure_project",
            "description": "配置一个项目的虚拟角色和它们绑定的物理 Agent（幂等，重复调用只改传了的字段）。建项、加角色、给角色换 Agent（热切换）都用它；热切换只传 {role, agent_id}，角色原有的职责 / 权限 / 互斥和项目的任务、事件、邮件都不变。绑定桌面 App 的角色会同步到协作台的「关联 App」。任何一条规矩不满足整次调用回滚，返回 isError 和 error.code（write_exclusive_conflict / exclusive_agent_conflict / exclusive_model_conflict / agent_not_found / …）。",
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "项目名称或标识（自动规范化，如 \"StageBar\"）"],
                    "root_path": ["type": "string", "description": "可选，项目根目录"],
                    "agents_metadata": [
                        "type": "array",
                        "description": "可选，顺手登记 Agent（ID 必须以 manual: 开头）或给已有 Agent 补 model_id / capabilities / concurrency_mode",
                        "items": [
                            "type": "object",
                            "properties": [
                                "agent_id": ["type": "string", "description": "如 manual:my-cli；已有的 Agent 传它的 agent_id"],
                                "display_name": ["type": "string", "description": "新 Agent 必填"],
                                "channel_type": ["type": "string", "enum": ["acp", "cli", "gui"], "description": "可选，新 Agent 默认 cli"],
                                "model_id": ["type": "string", "description": "底层模型标识，用来防「同一个模型自己审自己」；传空串清掉"],
                                "capabilities": ["type": "array", "items": ["type": "string"], "description": "能力标签数组"],
                                "concurrency_mode": ["type": "string", "enum": ["multi_session", "serial_queue", "exclusive"], "description": "并发方式"],
                                "bundle_id": ["type": "string", "description": "channel_type 为 gui 时的 macOS App Bundle ID"],
                                "command_path": ["type": "string", "description": "acp / cli 通道的可执行文件路径"]
                            ],
                            "required": ["agent_id"]
                        ]
                    ],
                    "roles": [
                        "type": "array",
                        "description": "可选，角色配置数组；没出现的角色不动",
                        "items": [
                            "type": "object",
                            "properties": [
                                "role": ["type": "string", "description": "角色名（规范化为小写），如 planner / developer / reviewer"],
                                "responsibility": ["type": "string", "description": "职责说明"],
                                "permission_mode": ["type": "string", "enum": ["write_exclusive", "read_write", "read_only"], "description": "默认 read_write；write_exclusive 一个项目最多一个"],
                                "agent_id": ["type": "string", "description": "绑定的 agent_id（见 list_agents）；传 null 或空串解除绑定"],
                                "exclusive_with": ["type": "array", "items": ["type": "string"], "description": "和哪些角色互斥（双向生效）：不能绑同一个 Agent，模型标识都非空时还不能是同一个模型"],
                                "window_title_hint": ["type": "string", "description": "「去处理」在关联 App 里按它挑窗口的关键字"]
                            ],
                            "required": ["role"]
                        ]
                    ]
                ],
                "required": ["project"]
            ]
        ],
        [
            "name": "update_task",
            "description": "建任务或流转任务，每次改动都记一条事件（带当时的角色 → Agent / 模型快照）并默认往关联的协作单里发一封结构化邮件。不传 task_id 是建任务（必填 project / title / from_role / to_role）；传了是流转：action 为 advance（要 to_stage）/ reject / reassign（要 to_role）/ test_report（要 test_passed）/ close。带 expected_version / expected_stage 做乐观锁，对不上返回 version_conflict / stage_conflict 并带上现在的值。打回或流转的次数到了 max_rejections / max_transitions 自动熔断：阶段置为 needs_human、追加 circuit_break 事件、返回 circuit_broken: true。项目配置过角色之后，from_role / to_role 必须是已配置的角色。并发与汇合：建任务可选 parent_task_id（并发拆出的子任务挂在哪个父任务下）和 depends_on（显式依赖的同项目上游任务，等它们到 done）；流转时可以补 / 改 depends_on（传空数组清掉）。引用必须是同项目里已存在的任务、不能是自己、不能成环，否则返回 task_not_found / task_cross_project / task_self_reference / parent_cycle / dependency_cycle。同一个任务内的 reject 是任务内返工，不受 DAG 校验限制。带了 task_id 和 depends_on、不传 action = 只改前置依赖（version 加一，不记流转事件、不发信、不吃流转次数）。",
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "项目名称或标识"],
                    "task_id": ["type": "string", "description": "不传 = 建任务；传了 = 流转这个任务"],
                    "action": [
                        "type": "string",
                        "enum": ["advance", "reject", "reassign", "test_report", "close"],
                        "description": "流转动作；只改前置依赖（传了 depends_on）时可以不传"
                    ],
                    "from_role": ["type": "string", "description": "发起这次操作的角色"],
                    "title": ["type": "string", "description": "建任务必填：标题"],
                    "to_role": ["type": "string", "description": "建任务必填：负责人。流转时可选，缺省沿用当前负责人"],
                    "stage": ["type": "string", "description": "建任务可选：初始阶段，默认 design"],
                    "parent_task_id": [
                        "type": "string",
                        "description": "建任务可选：父任务的 task_id（并发拆出的子任务）。必须是同项目里已存在的任务"
                    ],
                    "depends_on": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "前置依赖的同项目上游 task_id（等它们到 done）。建任务可选；流转时可补 / 改，传空数组清掉；不传 action 时就是只改依赖"
                    ],
                    "description": ["type": "string", "description": "建任务可选：任务说明"],
                    "thread_id": ["type": "string", "description": "建任务可选：挂到哪个已有的协作单；不传时第一次发信自动新建"],
                    "to_stage": ["type": "string", "description": "流转到的阶段（advance 必填；close 只能是 done 或 cancelled）"],
                    "expected_version": ["type": "integer", "description": "乐观锁：必须等于当前 version"],
                    "expected_stage": ["type": "string", "description": "乐观锁：必须等于当前 stage"],
                    "deviation_note": ["type": "string", "description": "偏差说明（打回原因等），进事件也进邮件"],
                    "test_command": ["type": "string", "description": "测试命令"],
                    "test_summary": ["type": "string", "description": "测试结论"],
                    "test_passed": ["type": "boolean", "description": "测试结果；传了就更新 test_status"],
                    "max_rejections": ["type": "integer", "description": "建任务可选（默认 3）；熔断后人工确认要继续时带上调高后的值（0 = 不限）"],
                    "max_transitions": ["type": "integer", "description": "建任务可选（默认 10）；熔断后人工确认要继续时带上调高后的值（0 = 不限）"],
                    "notify_mail": ["type": "boolean", "description": "是否往关联的协作单发邮件，默认 true"]
                ],
                "required": ["project", "from_role"]
            ]
        ],
        [
            "name": "query_tasks",
            "description": "看板（不传 task_id）：按阶段 / 负责人 / 测试状态筛任务，返回 tasks 列表（不含 description）和整个项目的 summary（total、by_stage、total_rejections、test_counts、circuit_broken_count）。查单个任务（传 task_id）：返回任务完整信息和按 seq 升序的完整事件时间线 events。parent_task_id 传 \"root\" 只看顶层任务，传某个 task_id 只看它的直接子任务。每个任务对象带 parent_task_id（顶层是 null）、depends_on、child_count、completed_child_count、waiting_on_count（还在等几个上游到 done）。执行图 graph 只画实际发生过的事：有子任务的任务是任务图（节点 = 任务，线 = spawn / depends_on），没有子任务的是阶段图（节点 = 实际到过的阶段，线 = transition，打回是 returned 的返回线，retry_count 是落在这个阶段上的打回次数）。查单个任务时 graph 总是带；列表查询传 include_graph: true 时每个任务各带一张。",
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "项目名称或标识"],
                    "task_id": ["type": "string", "description": "可选，查单个任务的时间线"],
                    "stage": ["type": "string", "description": "可选，按阶段筛"],
                    "owner_role": ["type": "string", "description": "可选，按负责人筛"],
                    "test_status": ["type": "string", "enum": ["untested", "passed", "failed"], "description": "可选，按测试状态筛"],
                    "parent_task_id": [
                        "type": "string",
                        "description": "可选：\"root\" 只看顶层任务；传某个 task_id 只看它的直接子任务"
                    ],
                    "include_graph": [
                        "type": "boolean",
                        "description": "可选，列表查询时给每个任务附上执行图，默认 false；查单个任务时总是带"
                    ],
                    "limit": ["type": "integer", "description": "列表最多返回几条，默认 50（范围 1~200）"]
                ],
                "required": ["project"]
            ]
        ],
        [
            "name": "dispatch_task",
            "description": "派发任务给目标角色绑定的物理 Agent：acp 通道后台无头拉起/复用 (project_id, role, agent_id) 会话并注入 stagebar-mail MCP 与首轮 Prompt（遇越界权限/漏更新/崩溃/超时自动转 needs_human）；gui 通道进入独占租约串行队列，自动打开项目目录（auto_open_project）、触发新建对话（new_session）、校验输入框并投递单行指令，完成后立即释放租约。前置校验不通过返回 isError: true 与结构化 error.code（task_not_found / task_closed / circuit_broken / missing_root_path / role_unassigned / agent_unavailable / unsupported_channel / dispatch_already_running）。",
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "项目名称或标识"],
                    "task_id": ["type": "string", "description": "要派发的任务 ID"],
                    "role": ["type": "string", "description": "可选，目标角色；缺省取任务当前 owner_role"],
                    "instruction": ["type": "string", "description": "可选，附带给目标 Agent 的首轮补充指令"],
                    "permission_policy": [
                        "type": "string",
                        "enum": ["auto_safe", "auto_all", "ask_human"],
                        "description": "可选（acp 通道），无头权限审批策略，默认 auto_safe（工作区内只读/常规编辑与构建测试自动放行，越界或高危命令拦截并转 needs_human）"
                    ],
                    "reuse_session": ["type": "boolean", "description": "可选（acp 通道），是否复用同 (project_id, role, agent_id) 且 cwd 一致的空闲会话，默认 true"],
                    "new_session": ["type": "boolean", "description": "可选（gui 通道），投递前是否尝试按客户端适配触发新建对话，默认 true"],
                    "auto_open_project": ["type": "boolean", "description": "可选（gui 通道），找不到匹配 root_path 的窗口时是否自动打开项目目录并等待就绪，默认 true"],
                    "timeout_seconds": ["type": "integer", "description": "可选，执行或等待窗口就绪超时秒数，默认 600（范围 30~3600）"]
                ],
                "required": ["project", "task_id"]
            ]
        ],
        [
            "name": "cancel_dispatch",
            "description": "取消指定任务或派发 ID 正在运行中或排队中（queued）的派发：acp 通道先发送 session/cancel 并在宽限期后强杀子进程；gui 通道立即移出独占租约队列或中止窗口等待，并将派发记录更新为 cancelled。",
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "项目名称或标识"],
                    "task_id": ["type": "string", "description": "任务 ID（与 dispatch_id 二选一）"],
                    "dispatch_id": ["type": "string", "description": "派发 ID（与 task_id 二选一）"],
                    "reason": ["type": "string", "description": "可选，取消原因"]
                ],
                "required": ["project"]
            ]
        ]
    ]
}
