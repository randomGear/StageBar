import Foundation

// MARK: - 多 Agent 协作框架（Phase 1）：4 个增量 MCP 工具
//
// 原 6 个邮局工具在 `AgentMCPServer.swift` 里，入参出参不动。这 4 个工具自己把业务错误转成结构化的工具结果
// （`isError: true` + `{"error": {"code", "message", …}}`），调用方按 `code` 处理，不用解析中文报错。

extension AgentMCPServer {

    /// 对外一共 15 个工具：原 6 个邮局工具 + Phase 1 的 4 个协作工具 + Phase 2 的 2 个调度工具 + `verify_agent` + `start_project_roles` + `list_agent_models`。
    static let toolDefinitions: [[String: Any]] = mailToolDefinitions + collaborationToolDefinitions

    /// 识别一个 JSON-RPC 请求对象是不是需要异步执行的协作工具（`dispatch_task` / `cancel_dispatch` / `verify_agent` / `start_project_roles` / `list_agent_models`）。
    private struct AsyncCollaborationCall {
        let rpcID: ACPJSONRPCID
        let toolName: String
        let arguments: [String: Any]
    }

    private static func asyncCollaborationCall(from obj: [String: Any]) -> AsyncCollaborationCall? {
        guard obj.keys.contains("id"),
              (obj["method"] as? String) == "tools/call",
              let params = obj["params"] as? [String: Any],
              let toolName = params["name"] as? String,
              (toolName == "dispatch_task" || toolName == "cancel_dispatch" || toolName == "verify_agent" || toolName == "start_project_roles" || toolName == "list_agent_models") else {
            return nil
        }
        return AsyncCollaborationCall(
            rpcID: ACPJSONRPCID(raw: obj["id"] ?? NSNull()),
            toolName: toolName,
            arguments: params["arguments"] as? [String: Any] ?? [:]
        )
    }

    /// 供异步 JSON-RPC Batch 使用的按序执行器：全程脱离 `serverQueue` 且不使用 `DispatchSemaphore`，
    /// 避免 batch 内包含 `dispatch_task` 时阻塞 `serverQueue` 导致子进程回调 `/mcp` 死锁。
    private final class AsyncBatchRunner: @unchecked Sendable {
        private final class ResultBox: @unchecked Sendable {
            let value: [String: Any]
            init(_ value: [String: Any]) { self.value = value }
        }

        private weak var server: AgentMCPServer?
        private let items: [AgentMCPServer.JSONRPCBatchItem]
        private let keepAlive: Bool
        private let completion: @Sendable (HTTPResponse) -> Void
        private let workQueue = DispatchQueue(label: "com.stagebar.mcp.async-batch", qos: .userInitiated)
        private var results: [[String: Any]] = []

        init(
            server: AgentMCPServer,
            items: [AgentMCPServer.JSONRPCBatchItem],
            keepAlive: Bool,
            completion: @escaping @Sendable (HTTPResponse) -> Void
        ) {
            self.server = server
            self.items = items
            self.keepAlive = keepAlive
            self.completion = completion
        }

        func start() {
            workQueue.async {
                self.step(index: 0)
            }
        }

        private func step(index: Int) {
            guard let server else {
                completion(.empty(503, reason: "Service Unavailable", keepAlive: false))
                return
            }
            guard index < items.count else {
                if results.isEmpty {
                    completion(.empty(202, reason: "Accepted", keepAlive: keepAlive))
                } else {
                    completion(.json(200, reason: "OK", data: AgentMCPServer.serializeCompactJSON(results), keepAlive: keepAlive))
                }
                return
            }

            switch items[index] {
            case .invalid:
                results.append(AgentMCPServer.jsonRPCError(
                    id: NSNull(), code: -32600, message: "Invalid Request: batch element must be an object"
                ))
                step(index: index + 1)

            case .object(let obj):
                if let call = AgentMCPServer.asyncCollaborationCall(from: obj) {
                    let rpcID = call.rpcID
                    let next: @Sendable ([String: Any]) -> Void = { toolResult in
                        let boxed = ResultBox(toolResult)
                        self.workQueue.async {
                            self.results.append(AgentMCPServer.jsonRPCResult(id: rpcID.jsonValue, result: boxed.value))
                            self.step(index: index + 1)
                        }
                    }
                    if call.toolName == "dispatch_task" {
                        let parsed: Result<TaskDispatchRequest, Error> = Result { try server.parseDispatchTaskRequest(call.arguments) }
                        server.executeDispatchTaskAsync(parsed: parsed, completion: next)
                    } else if call.toolName == "cancel_dispatch" {
                        let parsed: Result<TaskCancelDispatchRequest, Error> = Result { try server.parseCancelDispatchRequest(call.arguments) }
                        server.executeCancelDispatchAsync(parsed: parsed, completion: next)
                    } else if call.toolName == "start_project_roles" {
                        let parsed: Result<StartProjectRolesRequest, Error> = Result { try server.parseStartProjectRolesRequest(call.arguments) }
                        server.executeStartProjectRolesAsync(parsed: parsed, completion: next)
                    } else if call.toolName == "list_agent_models" {
                        let parsed = server.parseListAgentModelsRequest(call.arguments)
                        server.executeListAgentModelsAsync(parsed: parsed, completion: next)
                    } else {
                        let parsed = server.parseVerifyAgentRequest(call.arguments)
                        server.executeVerifyAgentAsync(parsed: parsed, completion: next)
                    }
                } else {
                    if let resp = server.processJSONRPCObject(obj) {
                        results.append(resp)
                    }
                    step(index: index + 1)
                }
            }
        }
    }

    /// `/mcp` 上需要异步执行的工具（`dispatch_task` / `cancel_dispatch`，含单条与 JSON-RPC Batch 请求）：
    /// 拉起 ACP 子进程并完成 `initialize` → `session/new` 时，子进程可能反过来连本机 `/mcp`，
    /// 因此不能占用 `serverQueue`，必须走 `ConnectionHandler` 的异步通道。
    func deferredCollaborationMCPWork(for request: HTTPRequest) -> DeferredHTTPWork? {
        guard request.method == "POST", request.pathWithoutQuery == "/mcp" else { return nil }
        guard Self.rejection(for: request) == nil else { return nil }

        let keepAlive = request.shouldKeepAlive
        switch Self.parseJSONRPCBody(request.body, keepAlive: keepAlive) {
        case .rejected:
            return nil

        case .single(let obj):
            guard let call = Self.asyncCollaborationCall(from: obj) else { return nil }
            let rpcID = call.rpcID
            if call.toolName == "dispatch_task" {
                let parsed: Result<TaskDispatchRequest, Error> = Result { try parseDispatchTaskRequest(call.arguments) }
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
            } else if call.toolName == "cancel_dispatch" {
                let parsed: Result<TaskCancelDispatchRequest, Error> = Result { try parseCancelDispatchRequest(call.arguments) }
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
            } else if call.toolName == "start_project_roles" {
                let parsed: Result<StartProjectRolesRequest, Error> = Result { try parseStartProjectRolesRequest(call.arguments) }
                return { [weak self] completion in
                    guard let self else {
                        completion(.empty(503, reason: "Service Unavailable", keepAlive: false))
                        return
                    }
                    self.executeStartProjectRolesAsync(parsed: parsed) { toolResult in
                        let resp = Self.jsonRPCResult(id: rpcID.jsonValue, result: toolResult)
                        completion(.json(200, reason: "OK", data: Self.serializeCompactJSON(resp), keepAlive: keepAlive))
                    }
                }
            } else if call.toolName == "list_agent_models" {
                let parsed = parseListAgentModelsRequest(call.arguments)
                return { [weak self] completion in
                    guard let self else {
                        completion(.empty(503, reason: "Service Unavailable", keepAlive: false))
                        return
                    }
                    self.executeListAgentModelsAsync(parsed: parsed) { toolResult in
                        let resp = Self.jsonRPCResult(id: rpcID.jsonValue, result: toolResult)
                        completion(.json(200, reason: "OK", data: Self.serializeCompactJSON(resp), keepAlive: keepAlive))
                    }
                }
            } else {
                let parsed = parseVerifyAgentRequest(call.arguments)
                return { [weak self] completion in
                    guard let self else {
                        completion(.empty(503, reason: "Service Unavailable", keepAlive: false))
                        return
                    }
                    self.executeVerifyAgentAsync(parsed: parsed) { toolResult in
                        let resp = Self.jsonRPCResult(id: rpcID.jsonValue, result: toolResult)
                        completion(.json(200, reason: "OK", data: Self.serializeCompactJSON(resp), keepAlive: keepAlive))
                    }
                }
            }

        case .batch(let items):
            let hasAsyncCall = items.contains { item in
                if case .object(let obj) = item {
                    return Self.asyncCollaborationCall(from: obj) != nil
                }
                return false
            }
            guard hasAsyncCall else { return nil }
            return { [weak self] completion in
                guard let self else {
                    completion(.empty(503, reason: "Service Unavailable", keepAlive: false))
                    return
                }
                let runner = AsyncBatchRunner(server: self, items: items, keepAlive: keepAlive, completion: completion)
                runner.start()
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
            case "verify_agent":
                return handleVerifyAgentSync(arguments)
            case "start_project_roles":
                return handleStartProjectRolesSync(arguments)
            case "list_agent_models":
                return handleListAgentModelsSync(arguments)
            case "manage_role_templates":
                payload = try handleManageRoleTemplates(arguments)
            case "start_stagebar_mode":
                payload = try handleStartStageBarMode(arguments)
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
        let configuredDefaultPolicy = AppStorage.loadDefaultACPPermissionPolicy()
        var policy: HeadlessPermissionPolicy = configuredDefaultPolicy
        var hasExplicitPolicy = false
        if let rawPolicy = optionalString("permission_policy", in: args) {
            guard let parsed = HeadlessPermissionPolicy(rawValue: rawPolicy.lowercased()) else {
                throw AgentCollaborationError.invalid(
                    "permission_policy 只能是 auto_safe / ask_human / auto_all，收到「\(rawPolicy)」"
                )
            }
            policy = parsed
            hasExplicitPolicy = true
        }
        let reuseSession = optionalBool("reuse_session", in: args) ?? true
        let timeoutSeconds = optionalInt("timeout_seconds", in: args) ?? TaskDispatchLimits.defaultTimeoutSeconds
        let maxDurationSeconds = optionalInt("max_duration_seconds", in: args) ?? 0
        let newSession = optionalBool("new_session", in: args) ?? true
        let autoOpenProject = optionalBool("auto_open_project", in: args) ?? false
        return TaskDispatchRequest(
            project: project,
            taskID: taskID,
            role: role,
            instruction: instruction,
            permissionPolicy: policy,
            hasExplicitPermissionPolicy: hasExplicitPolicy,
            reuseSession: reuseSession,
            timeoutSeconds: timeoutSeconds,
            maxDurationSeconds: maxDurationSeconds,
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

    // MARK: - start_project_roles（第 14 个 MCP 工具）

    private func parseStartProjectRolesRequest(_ args: [String: Any]) throws -> StartProjectRolesRequest {
        let project = try requiredString("project", in: args)
        let roles = try optionalStringArray("roles", in: args)
        let forceNew = (args["force_new"] as? Bool) ?? false
        let openWorkspace = (args["open_workspace"] as? Bool) ?? true
        let prompt = optionalString("prompt", in: args)
        let modelID = optionalString("model_id", in: args)
        var roleModels: [String: String] = [:]
        if let rawMap = args["role_models"] as? [String: Any] {
            for (k, v) in rawMap {
                guard let normRole = AgentMailNormalizer.normalizeRole(k),
                      let rawVal = v as? String else { continue }
                let trimmed = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    roleModels[normRole] = trimmed
                }
            }
        }
        let template = optionalString("template", in: args)
        let rootPath = optionalString("root_path", in: args)
        return StartProjectRolesRequest(
            project: project,
            roles: roles,
            forceNew: forceNew,
            openWorkspace: openWorkspace,
            prompt: prompt,
            modelID: modelID,
            roleModels: roleModels,
            template: template,
            rootPath: rootPath
        )
    }

    private func executeStartProjectRolesAsync(
        parsed: Result<StartProjectRolesRequest, Error>,
        completion: @escaping @Sendable ([String: Any]) -> Void
    ) {
        let request: StartProjectRolesRequest
        switch parsed {
        case .success(let value):
            request = value
        case .failure(let error):
            completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(error)], isError: true))
            return
        }
        guard let starter = projectRoleStarter else {
            let err = AgentCollaborationError(
                code: "unsupported_channel",
                message: "当前 StageBar 实例未启用项目角色启动通道（请确认 StageBar 桌面端已运行）"
            )
            completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(err)], isError: true))
            return
        }
        starter(request) { result in
            switch result {
            case .success(let startResult):
                completion(Self.collaborationToolResult(startResult.jsonObject, isError: false))
            case .failure(let error):
                completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(error)], isError: true))
            }
        }
    }

    private func handleStartProjectRolesSync(_ args: [String: Any]) -> [String: Any] {
        let parsed: Result<StartProjectRolesRequest, Error> = Result { try parseStartProjectRolesRequest(args) }
        final class Box: @unchecked Sendable { var value: [String: Any]? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        executeStartProjectRolesAsync(parsed: parsed) { result in
            box.value = result
            sem.signal()
        }
        if sem.wait(timeout: .now() + 10) == .timedOut {
            let err = AgentCollaborationError(code: "timeout", message: "start_project_roles 执行超时")
            return Self.collaborationToolResult(["error": Self.collaborationErrorObject(err)], isError: true)
        }
        return box.value ?? Self.collaborationToolResult(
            ["error": Self.collaborationErrorObject(AgentCollaborationError(code: "internal", message: "未收到启动结果"))],
            isError: true
        )
    }

    // MARK: - list_agent_models（第 15 个 MCP 工具）

    private struct ListAgentModelsRequest: Sendable {
        let agentID: String?
        let project: String?
    }

    private func parseListAgentModelsRequest(_ args: [String: Any]) -> ListAgentModelsRequest {
        ListAgentModelsRequest(
            agentID: optionalString("agent_id", in: args),
            project: optionalString("project", in: args)
        )
    }

    private func executeListAgentModelsAsync(
        parsed: ListAgentModelsRequest,
        completion: @escaping @Sendable ([String: Any]) -> Void
    ) {
        var cwd = FileManager.default.temporaryDirectory.path
        if let rawProject = parsed.project,
           let overview = try? mailStore.fetchOverviewSnapshot(),
           let norm = AgentMailNormalizer.normalizeProject(rawProject),
           let matched = overview.projects.first(where: { $0.project.id == norm.id }),
           let root = matched.project.rootPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !root.isEmpty,
           FileManager.default.fileExists(atPath: root) {
            cwd = root
        }

        let targetAgents: [AgentRecord]
        do {
            if let agentID = parsed.agentID {
                guard let record = try mailStore.fetchAgent(id: agentID) else {
                    let err = AgentCollaborationError(code: "agent_not_found", message: "Agent 不存在：\(agentID)")
                    completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(err)], isError: true))
                    return
                }
                targetAgents = [record]
            } else {
                targetAgents = try mailStore.listAgents(channelType: .acp, includeArchived: false)
            }
        } catch {
            completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(error)], isError: true))
            return
        }

        let probeCWD = cwd
        Task.detached(priority: .userInitiated) {
            struct ProbeEntry: Sendable {
                let index: Int
                let agentID: String
                let displayName: String
                let channelType: String
                let defaultModelID: String
                let catalog: ACPSessionModelCatalog?
                let errorMessage: String?
            }

            let entries: [ProbeEntry] = await withTaskGroup(of: ProbeEntry.self) { group in
                for (index, agent) in targetAgents.enumerated() {
                    group.addTask {
                        guard agent.channelType == .acp else {
                            return ProbeEntry(
                                index: index,
                                agentID: agent.agentID,
                                displayName: agent.displayName,
                                channelType: agent.channelType.rawValue,
                                defaultModelID: agent.modelID,
                                catalog: nil,
                                errorMessage: "GUI / 普通 CLI 通道不支持 ACP 协议模型枚举，可在 Agent Pool 中手工填写 model_id"
                            )
                        }
                        guard let spec = HeadlessCommandResolver.resolve(agent: agent) else {
                            return ProbeEntry(
                                index: index,
                                agentID: agent.agentID,
                                displayName: agent.displayName,
                                channelType: agent.channelType.rawValue,
                                defaultModelID: agent.modelID,
                                catalog: nil,
                                errorMessage: "可执行文件不可用或未通过安全校验：\(agent.commandPath)"
                            )
                        }
                        switch ACPDiscovery.probeSessionModels(
                            executablePath: spec.executablePath,
                            arguments: spec.arguments,
                            cwd: probeCWD
                        ) {
                        case .success(let catalog):
                            return ProbeEntry(
                                index: index,
                                agentID: agent.agentID,
                                displayName: agent.displayName,
                                channelType: agent.channelType.rawValue,
                                defaultModelID: agent.modelID,
                                catalog: catalog,
                                errorMessage: nil
                            )
                        case .failure(let error):
                            return ProbeEntry(
                                index: index,
                                agentID: agent.agentID,
                                displayName: agent.displayName,
                                channelType: agent.channelType.rawValue,
                                defaultModelID: agent.modelID,
                                catalog: nil,
                                errorMessage: error.localizedDescription
                            )
                        }
                    }
                }
                var collected: [ProbeEntry] = []
                for await item in group {
                    collected.append(item)
                }
                return collected.sorted { $0.index < $1.index }
            }

            let agentPayloads: [[String: Any]] = entries.map { entry in
                var dict: [String: Any] = [
                    "agent_id": entry.agentID,
                    "display_name": entry.displayName,
                    "channel_type": entry.channelType,
                    "default_model_id": entry.defaultModelID
                ]
                if let catalog = entry.catalog {
                    dict["mechanism"] = catalog.mechanism.rawValue
                    if let current = catalog.currentModelID { dict["current_model_id"] = current }
                    dict["available_models"] = catalog.availableModels.map(\.jsonObject)
                    if !catalog.availableModes.isEmpty {
                        dict["available_modes"] = catalog.availableModes.map(\.jsonObject)
                    }
                    if let curMode = catalog.currentModeID { dict["current_mode_id"] = curMode }
                }
                if let err = entry.errorMessage {
                    dict["error"] = err
                }
                return dict
            }

            let payload: [String: Any] = [
                "count": agentPayloads.count,
                "agents": agentPayloads
            ]
            completion(Self.collaborationToolResult(payload, isError: false))
        }
    }

    private func handleListAgentModelsSync(_ args: [String: Any]) -> [String: Any] {
        let parsed = parseListAgentModelsRequest(args)
        final class Box: @unchecked Sendable { var value: [String: Any]? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        executeListAgentModelsAsync(parsed: parsed) { result in
            box.value = result
            sem.signal()
        }
        if sem.wait(timeout: .now() + 20) == .timedOut {
            let err = AgentCollaborationError(code: "timeout", message: "list_agent_models 执行超时")
            return Self.collaborationToolResult(["error": Self.collaborationErrorObject(err)], isError: true)
        }
        return box.value ?? Self.collaborationToolResult(
            ["error": Self.collaborationErrorObject(AgentCollaborationError(code: "internal", message: "未收到模型列表结果"))],
            isError: true
        )
    }

    // MARK: - verify_agent（第 13 个 MCP 工具）

    private struct VerifyAgentRequest: Sendable {
        let agentID: String?
        let project: String?
    }

    private func parseVerifyAgentRequest(_ args: [String: Any]) -> VerifyAgentRequest {
        VerifyAgentRequest(
            agentID: optionalString("agent_id", in: args),
            project: optionalString("project", in: args)
        )
    }

    private func executeVerifyAgentAsync(
        parsed: VerifyAgentRequest,
        completion: @escaping @Sendable ([String: Any]) -> Void
    ) {
        guard let registry = resolvedAgentRegistry else {
            let err = AgentCollaborationError(code: "agent_unavailable", message: "Agent 注册表未就绪")
            completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(err)], isError: true))
            return
        }
        var context = AgentVerificationContext()
        if let rawProject = parsed.project,
           let overview = try? mailStore.fetchOverviewSnapshot(),
           let norm = AgentMailNormalizer.normalizeProject(rawProject),
           let matched = overview.projects.first(where: { $0.project.id == norm.id }) {
            context.sampleProjectName = matched.project.displayName
            context.sampleRootPath = matched.project.rootPath
        }
        let finalContext = context
        Task.detached(priority: .userInitiated) {
            do {
                if let agentID = parsed.agentID {
                    let report = try await registry.verifyAgent(id: agentID, context: finalContext)
                    var payload = report.jsonObject
                    payload["count"] = 1
                    payload["reports"] = [report.jsonObject]
                    completion(Self.collaborationToolResult(payload, isError: false))
                } else {
                    let reports = await registry.verifyAll(context: finalContext)
                    let payload: [String: Any] = [
                        "count": reports.count,
                        "verified_count": reports.filter(\.reachable).count,
                        "reports": reports.map(\.jsonObject)
                    ]
                    completion(Self.collaborationToolResult(payload, isError: false))
                }
            } catch {
                completion(Self.collaborationToolResult(["error": Self.collaborationErrorObject(error)], isError: true))
            }
        }
    }

    private func handleVerifyAgentSync(_ args: [String: Any]) -> [String: Any] {
        let parsed = parseVerifyAgentRequest(args)
        final class Box: @unchecked Sendable { var value: [String: Any] = [:] }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        executeVerifyAgentAsync(parsed: parsed) { result in
            box.value = result
            sem.signal()
        }
        let waited = sem.wait(timeout: .now() + deferredRequestTimeout)
        if waited == .timedOut {
            let err = AgentCollaborationError(code: "agent_unavailable", message: "verify_agent 等待连通性探测超时")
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
        var combinedRoles: [ProjectRoleInput] = []
        var appliedTemplateID: String?
        if let templateName = optionalString("template", in: args) {
            let resolved = try mailStore.resolveRoleInputs(fromTemplate: templateName)
            combinedRoles = resolved.roles
            appliedTemplateID = resolved.template.templateID
        }
        let explicitRoles = try parseRoles(args["roles"])
        if !explicitRoles.isEmpty {
            // 显式传入的 role 覆盖模板里的同名角色；其余保留
            var byRole: [String: ProjectRoleInput] = Dictionary(uniqueKeysWithValues: combinedRoles.map { ($0.role, $0) })
            var order = combinedRoles.map(\.role)
            for item in explicitRoles {
                let key = AgentMailNormalizer.normalizeRole(item.role) ?? item.role.lowercased()
                if byRole[key] == nil { order.append(key) }
                byRole[key] = item
            }
            combinedRoles = order.compactMap { byRole[$0] }
        }
        let result = try mailStore.configureProject(
            project: try requiredString("project", in: args),
            rootPath: optionalString("root_path", in: args),
            agents: try parseAgentsMetadata(args["agents_metadata"]),
            roles: combinedRoles
        )
        var ownerBundleID = result.project.ownerBundleID
        if ownerBundleID.isEmpty,
           let callerOwnerBundle = resolveCurrentCallerOwnerBundleID() {
            try? mailStore.setProjectOwnerApp(project: result.project.id, bundleID: callerOwnerBundle)
            ownerBundleID = callerOwnerBundle
        }
        let agentsByID = Dictionary(
            try mailStore.listAgents(includeArchived: true).map { ($0.agentID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var payload: [String: Any] = [
            "project_id": result.project.id,
            "display_name": result.project.displayName,
            "owner_bundle_id": ownerBundleID,
            "roles": result.roles.map { Self.encodeProjectRole($0, agents: agentsByID) },
            "agents": result.agents.map(\.jsonObject),
            "synced_role_bindings": result.syncedRoleBindings
        ]
        if let root = result.project.rootPath {
            payload["root_path"] = root
        }
        if let appliedTemplateID {
            payload["applied_template_id"] = appliedTemplateID
        }
        return payload
    }

    // MARK: - start_stagebar_mode（第 17 个 MCP 工具：跨 Agent 一句话启动 Owner 模式）

    private func handleStartStageBarMode(_ args: [String: Any]) throws -> [String: Any] {
        let project = optionalString("project", in: args)
        let rootPath = optionalString("root_path", in: args)
        let detectedOwnerBundle = resolveCurrentCallerOwnerBundleID()
        if let project, !project.isEmpty, let detectedOwnerBundle, !detectedOwnerBundle.isEmpty {
            try? mailStore.setProjectOwnerApp(project: project, bundleID: detectedOwnerBundle)
        }

        let overview = try mailStore.fetchOverviewSnapshot()
        let templates = try mailStore.listRoleTemplates()
        let defaultTemplate = templates.first(where: \.isDefault) ?? templates.first
        let activeAgents = try mailStore.listAgents(includeArchived: false).filter { $0.channelType == .acp }

        let promptText = Self.renderOwnerOrchestratorPrompt(
            mailStore: mailStore,
            project: project,
            rootPath: rootPath
        )

        let projectSummaries: [[String: Any]] = overview.projects.map { item in
            var dict: [String: Any] = [
                "project_id": item.project.id,
                "display_name": item.project.displayName,
                "owner_bundle_id": item.project.ownerBundleID,
                "roles_count": item.rolesCount,
                "open_tasks_count": item.openTasksCount,
                "owner_unread_count": item.ownerUnreadCount,
                "unread_count": item.unreadCount
            ]
            if let root = item.project.rootPath { dict["root_path"] = root }
            return dict
        }

        let agentSummaries: [[String: Any]] = activeAgents.map { agent in
            [
                "agent_id": agent.agentID,
                "display_name": agent.displayName,
                "channel_type": agent.channelType.rawValue,
                "status": agent.status.rawValue,
                "model_id": agent.modelID
            ]
        }

        var payload: [String: Any] = [
            "mode": "stagebar_owner",
            "inbox_mode": "event_driven_no_timer",
            "detected_owner_bundle_id": detectedOwnerBundle ?? "",
            "owner_prompt": promptText,
            "next_step_for_assistant": "请严格遵循 owner_prompt 中的规范（严禁开启任何前台 Timer 定时轮询）：立即向用户简要展示当前已有项目、默认角色模板与可用 Agent，并主动询问用户确认：(1) 要接手哪个已有项目，或新建项目（项目名与本地根目录）；(2) 是否直接套用默认角色模板（或调整分工/模型）；(3) 本次具体需求。在用户明确确认前，不要直接修改角色配置或调用 dispatch_task。",
            "existing_projects": projectSummaries,
            "available_agents": agentSummaries,
            "templates_count": templates.count
        ]
        if let defaultTemplate {
            payload["default_template"] = defaultTemplate.jsonObject
        }
        return payload
    }

    // MARK: - manage_role_templates（第 16 个 MCP 工具）

    private func handleManageRoleTemplates(_ args: [String: Any]) throws -> [String: Any] {
        let action = (optionalString("action", in: args) ?? "list").lowercased()
        switch action {
        case "list":
            let templates = try mailStore.listRoleTemplates()
            return [
                "count": templates.count,
                "default_template_id": templates.first(where: \.isDefault)?.templateID ?? "",
                "templates": templates.map(\.jsonObject)
            ]

        case "save":
            let templateID = try requiredString("template_id", in: args)
            let displayName = optionalString("display_name", in: args) ?? templateID
            let description = presentString("description", in: args) ?? ""
            let setAsDefault = (args["set_as_default"] as? Bool) ?? false

            let roleSpecs: [RoleTemplateRoleSpec]
            if let fromProject = optionalString("from_project", in: args) {
                guard let norm = AgentMailNormalizer.normalizeProject(fromProject) else {
                    throw AgentCollaborationError.invalid("from_project 不合法：「\(fromProject)」")
                }
                let existingRoles = try mailStore.projectRoles(projectID: norm.id)
                guard !existingRoles.isEmpty else {
                    throw AgentCollaborationError(code: "roles_not_configured", message: "项目「\(fromProject)」尚未配置任何角色，无法存为模板")
                }
                roleSpecs = existingRoles.map { r in
                    RoleTemplateRoleSpec(
                        role: r.role,
                        agentID: r.agentID,
                        permissionMode: r.permissionMode,
                        exclusiveWith: r.exclusiveWith,
                        responsibility: r.responsibility,
                        windowTitleHint: r.windowTitleHint
                    )
                }
            } else {
                roleSpecs = try parseRoleTemplateSpecs(args["roles"])
            }
            let saved = try mailStore.saveRoleTemplate(
                templateID: templateID,
                displayName: displayName,
                description: description,
                roles: roleSpecs,
                setAsDefault: setAsDefault
            )
            return ["template": saved.jsonObject]

        case "set_default":
            let templateID = try requiredString("template_id", in: args)
            let updated = try mailStore.setDefaultRoleTemplate(templateID: templateID)
            return ["template": updated.jsonObject]

        case "delete":
            let templateID = try requiredString("template_id", in: args)
            try mailStore.deleteRoleTemplate(templateID: templateID)
            return ["deleted_template_id": templateID]

        default:
            throw AgentCollaborationError.invalid("manage_role_templates 的 action 只能是 list / save / set_default / delete，收到「\(action)」")
        }
    }

    private func parseRoleTemplateSpecs(_ raw: Any?) throws -> [RoleTemplateRoleSpec] {
        guard let items = raw as? [[String: Any]], !items.isEmpty else {
            throw AgentCollaborationError.invalid("save 模板时必须传非空的 roles 数组，或传 from_project 从已有项目提取")
        }
        return try items.map { item in
            let role = try requiredString("role", in: item)
            let agentID = optionalString("agent_id", in: item)
            var perm: RolePermissionMode = .readWrite
            if let rawPerm = optionalString("permission_mode", in: item) {
                guard let parsed = RolePermissionMode(rawValue: rawPerm.lowercased()) else {
                    throw AgentCollaborationError.invalid("permission_mode 只能是 write_exclusive / read_write / read_only")
                }
                perm = parsed
            }
            let exclusive = try optionalStringArray("exclusive_with", in: item) ?? []
            let responsibility = presentString("responsibility", in: item) ?? ""
            let hint = presentString("window_title_hint", in: item) ?? ""
            let modelID = optionalString("model_id", in: item)
            return RoleTemplateRoleSpec(
                role: role,
                agentID: agentID,
                permissionMode: perm,
                exclusiveWith: exclusive,
                responsibility: responsibility,
                windowTitleHint: hint,
                modelID: modelID
            )
        }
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
            // 按单个任务查时执行图与最近派发轨迹放在顶层，便于 Owner 排障
            if let graph = result.graphs[task.taskID] { payload["graph"] = graph.jsonObject }
            if let latest = try? mailStore.latestDispatch(taskID: task.taskID) {
                payload["latest_dispatch"] = latest.jsonObject
            }
            if let history = try? mailStore.listDispatches(projectID: project, taskID: task.taskID, limit: 5), !history.isEmpty {
                payload["dispatches"] = history.map(\.jsonObject)
            }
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
                    "template": ["type": "string", "description": "可选，一键套用全局角色模板（传 \"default\" 套用默认模板，或传 template_id；若同时传 roles 则会在模板基础上合并覆写）"],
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
            "description": "派发任务给目标角色绑定的纯 ACP 物理 Agent：后台无头拉起或热复用 (project_id, role, agent_id) 会话并注入 stagebar-mail MCP 与首轮 Prompt（遇漏更新/崩溃/超时自动转 needs_human 并通知 owner；若任务流转给下一跳 ACP 角色且依赖已齐则后台自动接力）。前置校验不通过返回 isError: true 与结构化 error.code（task_not_found / task_closed / circuit_broken / missing_root_path / role_unassigned / agent_unavailable / unsupported_channel / permission_policy_forbidden / dispatch_already_running）。",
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
                        "enum": ["auto_safe", "ask_human", "auto_all"],
                        "description": "可选，无头权限审批策略；缺省继承 StageBar「AI 协作」设置中的全局 ACP 权限策略（默认 auto_safe 工作区与 /tmp 安全放行；用户在 StageBar 开启「跳过所有权限」后缺省即为 auto_all 全自动放行）"
                    ],
                    "reuse_session": ["type": "boolean", "description": "可选，是否热复用同 (project_id, role, agent_id) 且 cwd 一致的空闲 ACP 会话，默认 true"],
                    "timeout_seconds": ["type": "integer", "description": "可选，连续无流式输出或工具活动的静默僵死超时秒数；默认 600（只要持续有思考/输出流或工具活动即自动续期，不限总时长；传 0 关闭静默检测，显式设置范围 30~86400）"],
                    "max_duration_seconds": ["type": "integer", "description": "可选，单轮任务绝对总运行时长硬上限秒数；默认 0（不限总时长，适配数小时级深度推理/测试任务；显式限制时传 30~86400）"]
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
        ],
        [
            "name": "verify_agent",
            "description": "对全局物理 Agent 池中的指定 Agent（或全部非归档 Agent）执行只读连通性与能力自检（ACP 执行真实 initialize 握手，GUI 执行安装状态 / 辅助功能 / 只读窗口与聊天输入框 / Hook & MCP 探测，默认绝不抢前台焦点），返回分项 checks 清单并将 verified:* / cap:* 能力标签、verified_at、verification_summary 持久化回 agents 表（保留用户自定义能力标签，一次验证、跨项目复用）。",
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "agent_id": [
                        "type": "string",
                        "description": "可选，要验证的物理 Agent ID（见 list_agents）；不传则依次验证全部非归档的 ACP / GUI Agent"
                    ],
                    "project": [
                        "type": "string",
                        "description": "可选，参考项目名或标识；传入时顺带用其 root_path 做只读窗口匹配与 ACP 握手工作目录"
                    ]
                ],
                "required": []
            ]
        ],
        [
            "name": "start_project_roles",
            "description": "一键启动指定项目下各角色的运行时实例（无需先建任务）：ACP 角色会在「ACP AI 工作台」该项目节点下自动拉起或复用独立 ACP 会话进程（cwd 锁定为项目 root_path，自动携带 stagebar-mail MCP，自动应用 Agent Pool 默认模型），GUI 角色会拉起对应桌面应用；可传 roles 仅启动指定角色、force_new: true 同项目多开同类副本、model_id / role_models 覆写本次会话模型、prompt 在会话就绪后自动发出首轮唤醒/收件指令。",
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "项目名称或标识（如 \"StageBar\"）"],
                    "roles": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "可选，要启动的角色名数组（如 [\"developer\", \"reviewer\"]）；省略或空数组表示启动该项目下全部已绑定 Agent 的角色"
                    ],
                    "force_new": [
                        "type": "boolean",
                        "description": "可选，是否即使该角色已有活跃 ACP 实例也强制新建并行副本（如 Claude Code #2），默认 false"
                    ],
                    "open_workspace": [
                        "type": "boolean",
                        "description": "可选，启动 ACP 实例后是否自动打开「ACP AI 工作台」窗口，默认 true"
                    ],
                    "model_id": [
                        "type": "string",
                        "description": "可选，统一覆写本次启动的所有 ACP 角色模型 ID（可用模型见 list_agent_models）；省略时自动使用 Agent Pool 配置的默认模型"
                    ],
                    "role_models": [
                        "type": "object",
                        "additionalProperties": ["type": "string"],
                        "description": "可选，按角色名分别覆写模型 ID，例如 {\"developer\": \"gemini-4-neon-xhigh\", \"reviewer\": \"opus\"}（优先级高于 model_id 与默认模型）"
                    ],
                    "prompt": [
                        "type": "string",
                        "description": "可选，ACP 会话就绪（并切完模型）后自动发送的首轮指令（如让角色先调用 register_session / check_inbox 待命）"
                    ],
                    "template": [
                        "type": "string",
                        "description": "可选，当项目尚未配置角色时按该模板（如 \"default\" 或 template_id）自动初始化角色并立即启动；省略且项目无角色时自动尝试默认模板"
                    ],
                    "root_path": [
                        "type": "string",
                        "description": "可选，当项目尚不存在或缺少根目录时一并设置的项目路径"
                    ]
                ],
                "required": ["project"]
            ]
        ],
        [
            "name": "list_agent_models",
            "description": "实时探测全局 Agent Pool 中指定 ACP Agent（或全部非归档 ACP Agent）实际支持的模型列表（available_models）、当前默认模型（default_model_id / current_model_id）、切模型协议方式与可用模式（available_modes），便于配置默认模型或在启动会话时指定不同模型。",
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "agent_id": [
                        "type": "string",
                        "description": "可选，指定单个 ACP Agent ID（如 \"acp:claude-code-acp\"）；不传则并发探测池内全部非归档 ACP Agent"
                    ],
                    "project": [
                        "type": "string",
                        "description": "可选，参考项目名或标识（传入时以其 root_path 作为探测工作目录）"
                    ]
                ],
                "required": []
            ]
        ],
        [
            "name": "manage_role_templates",
            "description": "管理全局角色协作模板（支持 list 查看全部模板、save 新建或更新模板、set_default 设为默认模板、delete 删除模板）。保存时可直接传 roles 数组，或传 from_project 从某个已配置好的项目一键提取为模板；新建项目或调用 start_project_roles 时可直接套用默认模板。",
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": [
                        "type": "string",
                        "enum": ["list", "save", "set_default", "delete"],
                        "description": "操作类型，默认 list"
                    ],
                    "template_id": ["type": "string", "description": "save / set_default / delete 必填，模板唯一标识（如 \"antigravity-dev-cc-review\"）"],
                    "display_name": ["type": "string", "description": "save 可选，模板显示名称"],
                    "description": ["type": "string", "description": "save 可选，模板说明"],
                    "set_as_default": ["type": "boolean", "description": "save 可选，是否同时设为全局默认模板"],
                    "from_project": ["type": "string", "description": "save 可选，从已有项目一键提取角色配置作为模板内容（传入后无需再手写 roles）"],
                    "roles": [
                        "type": "array",
                        "description": "save 时若不传 from_project 则必填：角色模板数组",
                        "items": [
                            "type": "object",
                            "properties": [
                                "role": ["type": "string"],
                                "agent_id": ["type": "string"],
                                "permission_mode": ["type": "string", "enum": ["write_exclusive", "read_write", "read_only"]],
                                "exclusive_with": ["type": "array", "items": ["type": "string"]],
                                "responsibility": ["type": "string"],
                                "window_title_hint": ["type": "string"],
                                "model_id": ["type": "string"]
                            ],
                            "required": ["role"]
                        ]
                    ]
                ],
                "required": []
            ]
        ],
        [
            "name": "start_stagebar_mode",
            "description": "当用户说「启动 StageBar 模式」「进入 StageBar 模式」「开启 StageBar 协作模式」时立即调用本工具（跨任意 MCP 客户端通用）！一次性返回完整的 Owner 协调者固定提示词（owner_prompt，事件驱动收件、无前台轮询）、当前全局默认角色模板、已有项目列表与可用 Agent 池，并要求你在用户确认项目初始化与角色分工前不要擅自派发任务。",
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "可选，若用户同时提到了具体项目名则传入"],
                    "root_path": ["type": "string", "description": "可选，若用户同时提到了本地目录路径则传入"]
                ],
                "required": []
            ]
        ]
    ]
}
