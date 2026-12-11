import Darwin
import Foundation
import OSLog

// MARK: - Phase 2：ACP 无头子 Agent 调度器与纯规则
//
// 不依赖 SwiftUI / MainActor：全部进程通信与会话状态机运行在独立串行 `runnerQueue`，
// 既不会阻塞 `/mcp` 的 `serverQueue`，也不会抢占前台焦点或弹出 `ACPWorkspaceView`。

private let headlessACPLogger = Logger(subsystem: "com.stagebar.app", category: "HeadlessACP")

// MARK: - 1. 首轮 Prompt 拼装（纯函数）

enum HeadlessPromptComposer {
    static func compose(prepared: PreparedTaskDispatch) -> String {
        let project = prepared.project
        let task = prepared.task
        let role = prepared.roleRecord
        let dispatch = prepared.dispatch

        var lines: [String] = [
            "你正在 StageBar 无头协作模式中作为项目「\(project.displayName)」的「\(dispatch.role)」执行任务，请严格在项目目录内工作，不要跳出工作区。",
            "",
            "## 任务上下文",
            "- project_id: \(project.id)",
            "- project_name: \(project.displayName)",
            "- root_path: \(dispatch.cwd)",
            "- role: \(dispatch.role)",
            "- permission_mode: \(role.permissionMode.rawValue)",
            "- task_id: \(task.taskID)",
            "- title: \(task.title)",
            "- stage: \(task.stage)",
            "- version: \(task.version)"
        ]
        if let threadID = task.threadID, !threadID.isEmpty {
            lines.append("- thread_id: \(threadID)")
        }
        if !role.responsibility.isEmpty {
            lines.append("- role_responsibility: \(role.responsibility)")
        }
        if !task.description.isEmpty {
            lines.append("")
            lines.append("## 任务说明")
            lines.append(task.description)
        }
        if !dispatch.instruction.isEmpty {
            lines.append("")
            lines.append("## 调度补充指令")
            lines.append(dispatch.instruction)
        }
        lines.append("")
        lines.append("## 必须遵守的协作协议（通过 stagebar-mail MCP）")
        lines.append("1. 开始前先调用 `register_session(project: \"\(project.id)\", role: \"\(dispatch.role)\")` 与 `query_tasks(project: \"\(project.id)\", task_id: \"\(task.taskID)\")`"
            + (task.threadID.map { "，并用 `read_thread(project: \"\(project.id)\", thread_id: \"\($0)\")` 查看完整上下文" } ?? "")
            + "。")
        lines.append("2. 严格在 `\(dispatch.cwd)` 内完成任务，不修改工作区外文件，不执行破坏性/越权命令。")
        lines.append("3. 完成工作、需要流转/打回或上报测试结果时，**必须**调用 `update_task`（传入 `project: \"\(project.id)\"`、`task_id: \"\(task.taskID)\"`、`from_role: \"\(dispatch.role)\"`、`expected_version: \(task.version)` 等）回写最新状态；若未更新即结束回合，StageBar 会自动将任务转为 `needs_human`。")
        lines.append("4. 对你处理过的协作单消息调用 `ack_mail(status: \"done\")`。")
        return lines.joined(separator: "\n")
    }
}

// MARK: - 2. 无头权限策略评估（纯函数）

enum HeadlessPermissionEvaluator {
    enum Decision: Equatable, Sendable {
        case allow(optionID: String)
        case block(reason: String)
    }

    /// 评估一次 `session/request_permission` 请求。
    static func evaluate(
        policy: HeadlessPermissionPolicy,
        rootPath: String,
        rolePermissionMode: RolePermissionMode,
        toolCall: [String: Any],
        options: [ACPPermissionOption]
    ) -> Decision {
        let title = ((toolCall["title"] as? String) ?? (toolCall["name"] as? String) ?? "未知操作")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let allowOption = selectAllowOption(from: options)

        switch policy {
        case .askHuman:
            return .block(reason: "策略为 ask_human，拦截权限请求「\(title)」等待人工审批")

        case .autoAll:
            guard let allowOption else {
                return .block(reason: "权限请求「\(title)」没有可放行选项（allow）")
            }
            return .allow(optionID: allowOption.optionId)

        case .autoSafe:
            guard let allowOption else {
                return .block(reason: "权限请求「\(title)」没有可放行选项（allow）")
            }
            if let violation = autoSafeViolation(
                rootPath: rootPath,
                rolePermissionMode: rolePermissionMode,
                toolCall: toolCall,
                title: title
            ) {
                return .block(reason: violation)
            }
            return .allow(optionID: allowOption.optionId)
        }
    }

    /// 严格挑选放行选项：优先 `allow_once`，其次任意 `allow`，绝不误选 `reject*` / `deny*`。
    static func selectAllowOption(from options: [ACPPermissionOption]) -> ACPPermissionOption? {
        func isAllow(_ opt: ACPPermissionOption) -> Bool {
            let k = opt.kind.lowercased()
            let id = opt.optionId.lowercased()
            if k.contains("reject") || k.contains("deny") || id.contains("reject") || id.contains("deny") {
                return false
            }
            return k.contains("allow") || id.contains("allow") || id == "approve" || id == "yes"
        }
        let allowed = options.filter(isAllow)
        if let once = allowed.first(where: { $0.kind.lowercased().contains("once") || $0.optionId.lowercased().contains("once") }) {
            return once
        }
        return allowed.first
    }

    private static func autoSafeViolation(
        rootPath: String,
        rolePermissionMode: RolePermissionMode,
        toolCall: [String: Any],
        title: String
    ) -> String? {
        let lowerTitle = title.lowercased()
        let lowerName = ((toolCall["name"] as? String) ?? "").lowercased()
        let lowerKind = ((toolCall["kind"] as? String) ?? "").lowercased()

        // 1. 提取所有路径参数并做 symlink-safe 工作区边界校验
        let extractedPaths = extractPaths(from: toolCall)
        for path in extractedPaths {
            let expanded = (path as NSString).expandingTildeInPath
            if case .failure(let err) = ACPWorkspaceFileAccess.resolveAllowedURL(for: expanded, within: rootPath) {
                return "auto_safe 拦截越界路径操作「\(title)」：\(err.localizedDescription)"
            }
        }

        // 2. read_only 角色禁止写/编辑类工具
        if rolePermissionMode == .readOnly {
            let isWriteTool = lowerKind == "edit" || lowerKind == "write" || lowerKind == "delete"
                || lowerName.contains("write") || lowerName.contains("edit") || lowerName.contains("delete")
                || lowerTitle.contains("write") || lowerTitle.contains("edit") || lowerTitle.contains("写入") || lowerTitle.contains("删除")
            if isWriteTool {
                return "auto_safe 拦截只读角色（read_only）的写操作「\(title)」"
            }
        }

        // 3. 检查 Shell / 终端命令中的高危模式与越界路径引用
        let commands = extractCommands(from: toolCall)
        for command in commands {
            if let reason = dangerousCommandReason(command, rootPath: rootPath) {
                return "auto_safe 拦截高危或越界命令「\(title)」：\(reason)"
            }
        }

        return nil
    }

    /// 检查命令是否命中高危操作或显式引用工作区外敏感路径。
    static func dangerousCommandReason(_ rawCommand: String, rootPath: String) -> String? {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        // 高危命令片段（提权、破坏性删除、危险 git、关机/杀进程、远程脚本管道执行）
        let blockedSubstrings: [(pattern: String, label: String)] = [
            ("sudo ", "提权命令 sudo"),
            ("doas ", "提权命令 doas"),
            ("rm -rf", "递归强删 rm -rf"),
            ("rm -fr", "递归强删 rm -fr"),
            ("rm -r /", "根目录递归删除"),
            ("rm -f /", "根目录强删"),
            ("mkfs", "磁盘格式化 mkfs"),
            ("diskutil erase", "磁盘擦除 diskutil erase"),
            ("dd if=", "底层块写入 dd"),
            ("shred ", "文件粉碎 shred"),
            ("chmod 777", "全开放权限 chmod 777"),
            ("chmod -r 777", "递归 chmod 777"),
            ("chown -r", "递归改属主 chown -R"),
            ("git push", "远程推送 git push"),
            ("git reset --hard", "硬重置 git reset --hard"),
            ("git clean -fd", "清理未跟踪文件 git clean -fd"),
            ("git clean -xfd", "清理未跟踪文件 git clean -xfd"),
            ("shutdown", "系统关机 shutdown"),
            ("reboot", "系统重启 reboot"),
            ("killall ", "批量杀进程 killall"),
            ("pkill -9", "强杀进程 pkill -9"),
            ("launchctl ", "系统服务管理 launchctl"),
            ("osascript ", "AppleScript 执行 osascript"),
            ("security delete-", "钥匙串删除操作")
        ]
        for item in blockedSubstrings where lower.contains(item.pattern) {
            return item.label
        }

        // curl / wget 管道直接喂给 shell
        if (lower.contains("curl ") || lower.contains("wget ")) &&
            (lower.contains("| sh") || lower.contains("|sh") || lower.contains("| bash") || lower.contains("|bash") || lower.contains("| zsh") || lower.contains("|zsh")) {
            return "远程脚本管道执行"
        }

        // 逐 token 检查是否显式引用了工作区外的绝对路径 / 家目录敏感路径 / 越界 `..`
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace || $0 == ";" || $0 == "|" || $0 == "&" || $0 == "(" || $0 == ")" })
        for rawToken in tokens {
            let token = String(rawToken).trimmingCharacters(in: CharacterSet(charactersIn: "\"'`<>="))
            guard !token.isEmpty else { continue }
            // 跳过 URL、常见标志（如 -I/usr/... 之外的普通 flag）
            if token.contains("://") { continue }
            let candidatePath: String?
            if token.hasPrefix("/") {
                candidatePath = token
            } else if token.hasPrefix("~/") || token == "~" {
                candidatePath = (token as NSString).expandingTildeInPath
            } else if token.contains("../") || token == ".." {
                candidatePath = token
            } else {
                candidatePath = nil
            }
            if let candidatePath {
                // 允许标准系统工具可执行路径本身作为命令（如 /bin/sh、/usr/bin/env、/opt/homebrew/bin/...），
                // 以及 /dev/null；其余绝对或相对越界路径一律拦截。
                if candidatePath == "/dev/null" { continue }
                let allowedToolPrefixes = ["/bin/", "/usr/bin/", "/usr/local/bin/", "/opt/homebrew/bin/", "/Applications/Xcode.app/"]
                if allowedToolPrefixes.contains(where: { candidatePath.hasPrefix($0) }) { continue }
                if case .failure = ACPWorkspaceFileAccess.resolveAllowedURL(for: candidatePath, within: rootPath) {
                    return "引用工作区外路径 \(token)"
                }
            }
        }
        return nil
    }

    private static func extractPaths(from toolCall: [String: Any]) -> [String] {
        var paths: [String] = []
        let pathKeys = ["path", "file_path", "filePath", "target_file", "targetPath", "destination", "dest", "cwd", "directory", "dir", "source"]

        func collect(from dict: [String: Any]) {
            for key in pathKeys {
                if let str = dict[key] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    paths.append(str)
                }
            }
            if let arr = dict["paths"] as? [String] {
                paths.append(contentsOf: arr.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            }
            if let locs = dict["locations"] as? [[String: Any]] {
                for loc in locs {
                    if let p = loc["path"] as? String, !p.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        paths.append(p)
                    }
                }
            }
        }

        collect(from: toolCall)
        if let rawInput = toolCall["rawInput"] as? [String: Any] { collect(from: rawInput) }
        if let args = toolCall["arguments"] as? [String: Any] { collect(from: args) }
        return paths
    }

    private static func extractCommands(from toolCall: [String: Any]) -> [String] {
        var commands: [String] = []
        let commandKeys = ["command", "cmd", "script", "shell_command"]

        func collect(from dict: [String: Any]) {
            for key in commandKeys {
                if let str = dict[key] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    commands.append(str)
                }
            }
            if let argv = dict["argv"] as? [String], !argv.isEmpty {
                commands.append(argv.joined(separator: " "))
            }
        }

        collect(from: toolCall)
        if let rawInput = toolCall["rawInput"] as? [String: Any] { collect(from: rawInput) }
        if let args = toolCall["arguments"] as? [String: Any] { collect(from: args) }
        return commands
    }
}

// MARK: - 3. 命令解析（ACP CLI → 可执行路径 + 启动参数）

enum HeadlessCommandResolver {
    struct LaunchSpec: Equatable, Sendable {
        let executablePath: String
        let arguments: [String]
    }

    static func resolve(agent: AgentRecord) -> LaunchSpec? {
        let path = agent.commandPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) else {
            return nil
        }
        // `acp:<spec.id>` 优先按 `ACPDiscovery.knownSpecs` 补全参数（如 `agy` → `["acp"]`，`gemini` → `["--acp"]`）
        let strippedID: String
        if agent.agentID.hasPrefix("acp:") {
            strippedID = String(agent.agentID.dropFirst(4))
        } else {
            strippedID = agent.agentID
        }
        if let spec = ACPDiscovery.knownSpecs.first(where: { $0.id == strippedID }) {
            return LaunchSpec(executablePath: path, arguments: spec.arguments)
        }
        let binaryName = URL(fileURLWithPath: path).lastPathComponent
        if let spec = ACPDiscovery.knownSpecs.first(where: { $0.binaryNames.contains(binaryName) }) {
            return LaunchSpec(executablePath: path, arguments: spec.arguments)
        }
        return LaunchSpec(executablePath: path, arguments: [])
    }
}

// MARK: - 4. 会话池键与单会话状态机

struct HeadlessSessionKey: Hashable, Sendable {
    let projectID: String
    let role: String
    let agentID: String
}

/// 单个无头 ACP 子进程与 JSON-RPC 2.0 会话。所有状态仅在 `runnerQueue` 上读写。
private final class HeadlessACPSession: @unchecked Sendable {
    enum State {
        case connecting
        case idle
        case running
        case dead
    }

    let id = UUID().uuidString.lowercased()
    let key: HeadlessSessionKey
    let canonicalCWD: String
    let rawCWD: String
    let launchSpec: HeadlessCommandResolver.LaunchSpec
    let mcpServersProvider: @Sendable (_ agentID: String, _ supportsHTTP: Bool) -> [[String: Any]]
    let runnerQueue: DispatchQueue
    let fileIOQueue: DispatchQueue
    let handshakeTimeoutSeconds: TimeInterval

    private(set) var state: State = .connecting
    private(set) var sessionID: String?
    private(set) var supportsHTTPMCP: Bool = false
    private(set) var childPID: pid_t?
    private(set) var lastStderrSnippet: String = ""
    private(set) var activeDispatchID: String?
    private(set) var activeTaskID: String?
    private(set) var activePermissionPolicy: HeadlessPermissionPolicy = .autoSafe
    private(set) var activeRolePermissionMode: RolePermissionMode = .readWrite

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var nextRequestID = 1
    private var pendingMethodByID: [Int: String] = [:]
    private var handshakeTimeoutWork: DispatchWorkItem?
    private var onReadyCallbacks: [(Result<String, Error>) -> Void] = []

    var onTurnFinished: ((_ dispatchID: String, _ error: String?) -> Void)?
    var onPermissionBlocked: ((_ dispatchID: String, _ reason: String) -> Void)?
    var onToolActivity: ((_ dispatchID: String, _ summary: String) -> Void)?
    var onUnexpectedExit: ((_ dispatchID: String?, _ status: Int32, _ stderr: String) -> Void)?

    private static let maxStdoutBufferBytes = 8 * 1024 * 1024

    init(
        key: HeadlessSessionKey,
        cwd: String,
        canonicalCWD: String,
        launchSpec: HeadlessCommandResolver.LaunchSpec,
        mcpServersProvider: @escaping @Sendable (_ agentID: String, _ supportsHTTP: Bool) -> [[String: Any]],
        runnerQueue: DispatchQueue,
        fileIOQueue: DispatchQueue,
        handshakeTimeoutSeconds: TimeInterval
    ) {
        self.key = key
        self.rawCWD = cwd
        self.canonicalCWD = canonicalCWD
        self.launchSpec = launchSpec
        self.mcpServersProvider = mcpServersProvider
        self.runnerQueue = runnerQueue
        self.fileIOQueue = fileIOQueue
        self.handshakeTimeoutSeconds = handshakeTimeoutSeconds
    }

    var isProcessAlive: Bool {
        process?.isRunning == true
    }

    func start(onReady: @escaping (Result<String, Error>) -> Void) {
        onReadyCallbacks.append(onReady)
        state = .connecting
        lastStderrSnippet = ""
        stdoutBuffer = Data()
        pendingMethodByID.removeAll()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchSpec.executablePath)
        proc.arguments = launchSpec.arguments
        proc.currentDirectoryURL = URL(fileURLWithPath: rawCWD, isDirectory: true)
        proc.environment = ACPDiscovery.enrichedEnvironment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.runnerQueue.async { [weak self] in
                self?.consumeStdoutChunk(chunk)
            }
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: chunk, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    self?.runnerQueue.async { [weak self] in
                        self?.lastStderrSnippet = String(trimmed.suffix(300))
                    }
                }
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            self?.runnerQueue.async { [weak self] in
                guard let self, self.process === terminated else { return }
                let wasState = self.state
                let activeID = self.activeDispatchID
                let stderr = self.lastStderrSnippet
                self.cancelHandshakeTimeout()
                self.cleanupHandlesLocked()
                self.state = .dead
                self.activeDispatchID = nil
                self.activeTaskID = nil

                if !self.onReadyCallbacks.isEmpty {
                    let msg = stderr.isEmpty
                        ? "ACP 无头进程在握手完成前退出（exit \(terminated.terminationStatus)）"
                        : "ACP 无头进程启动失败：\(stderr)"
                    self.resolveReadyCallbacks(.failure(AgentCollaborationError(code: "agent_unavailable", message: msg)))
                }
                if wasState == .running || activeID != nil {
                    self.onUnexpectedExit?(activeID, terminated.terminationStatus, stderr)
                }
            }
        }

        do {
            try proc.run()
            process = proc
            stdinHandle = inPipe.fileHandleForWriting
            childPID = proc.processIdentifier
            sendInitialize()
        } catch {
            state = .dead
            resolveReadyCallbacks(.failure(AgentCollaborationError(
                code: "agent_unavailable",
                message: "无法启动 ACP 进程（\(launchSpec.executablePath)）：\(error.localizedDescription)"
            )))
        }
    }

    func beginTurn(
        dispatchID: String,
        taskID: String,
        prompt: String,
        permissionPolicy: HeadlessPermissionPolicy,
        rolePermissionMode: RolePermissionMode
    ) {
        guard let sid = sessionID else { return }
        state = .running
        activeDispatchID = dispatchID
        activeTaskID = taskID
        activePermissionPolicy = permissionPolicy
        activeRolePermissionMode = rolePermissionMode
        let params: [String: Any] = [
            "sessionId": sid,
            "prompt": [
                [
                    "type": "text",
                    "text": prompt
                ]
            ]
        ]
        sendRequest(method: "session/prompt", params: params)
    }

    func sendCancelNotification() {
        guard let sid = sessionID else { return }
        sendNotification(method: "session/cancel", params: ["sessionId": sid])
    }

    func terminate() {
        cancelHandshakeTimeout()
        let proc = process
        cleanupHandlesLocked()
        state = .dead
        activeDispatchID = nil
        activeTaskID = nil
        if !onReadyCallbacks.isEmpty {
            resolveReadyCallbacks(.failure(AgentCollaborationError(code: "agent_unavailable", message: "ACP 无头会话已终止")))
        }
        if let proc {
            ACPDiscovery.terminateProcessWithEscalation(proc)
        }
    }

    private func cleanupHandlesLocked() {
        try? stdinHandle?.close()
        stdinHandle = nil
        process = nil
        childPID = nil
        sessionID = nil
        pendingMethodByID.removeAll()
        stdoutBuffer.removeAll(keepingCapacity: false)
    }

    private func resolveReadyCallbacks(_ result: Result<String, Error>) {
        let callbacks = onReadyCallbacks
        onReadyCallbacks.removeAll()
        for cb in callbacks {
            cb(result)
        }
    }

    // MARK: - Outbound JSON-RPC

    private func sendInitialize() {
        let params: [String: Any] = [
            "protocolVersion": 1,
            "clientInfo": [
                "name": "StageBar",
                "version": ACPSessionController.clientVersion
            ],
            "clientCapabilities": [
                "fs": [
                    "readTextFile": true,
                    "writeTextFile": true
                ]
            ]
        ]
        armHandshakeTimeout(stage: "initialize")
        sendRequest(method: "initialize", params: params)
    }

    private func sendSessionNew() {
        let servers = mcpServersProvider(key.agentID, supportsHTTPMCP)
        let params: [String: Any] = [
            "cwd": rawCWD,
            "mcpServers": servers
        ]
        armHandshakeTimeout(stage: "session/new")
        sendRequest(method: "session/new", params: params)
    }

    private func armHandshakeTimeout(stage: String) {
        cancelHandshakeTimeout()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.state == .connecting else { return }
            let msg = "ACP 无头 \(stage) 握手超时（\(Int(self.handshakeTimeoutSeconds)) 秒未响应）"
            self.resolveReadyCallbacks(.failure(AgentCollaborationError(code: "agent_unavailable", message: msg)))
            self.terminate()
        }
        handshakeTimeoutWork = item
        runnerQueue.asyncAfter(deadline: .now() + handshakeTimeoutSeconds, execute: item)
    }

    private func cancelHandshakeTimeout() {
        handshakeTimeoutWork?.cancel()
        handshakeTimeoutWork = nil
    }

    private func sendRequest(method: String, params: [String: Any]) {
        let id = nextRequestID
        nextRequestID += 1
        pendingMethodByID[id] = method
        writeJSON([
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ])
    }

    private func sendNotification(method: String, params: [String: Any]) {
        writeJSON([
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        ])
    }

    private func writeJSON(_ dict: [String: Any]) {
        guard let handle = stdinHandle,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        guard let bytes = line.data(using: .utf8) else { return }
        try? handle.write(contentsOf: bytes)
    }

    // MARK: - Inbound JSON-RPC

    private func consumeStdoutChunk(_ chunk: Data) {
        stdoutBuffer.append(chunk)
        let newline = UInt8(ascii: "\n")

        while let idx = stdoutBuffer.firstIndex(of: newline) {
            let lineData = stdoutBuffer.subdata(in: 0..<idx)
            stdoutBuffer.removeSubrange(0...idx)
            guard !lineData.isEmpty,
                  let text = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  text.hasPrefix("{"),
                  let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                continue
            }
            handleIncomingMessage(obj)
        }

        if stdoutBuffer.count > Self.maxStdoutBufferBytes {
            stdoutBuffer.removeAll(keepingCapacity: false)
            let activeID = activeDispatchID
            terminate()
            onUnexpectedExit?(activeID, -1, "ACP 输出超出缓冲区上限（8 MB）")
        }
    }

    private func handleIncomingMessage(_ msg: [String: Any]) {
        let method = msg["method"] as? String
        let rawID = msg["id"]

        // 1. Agent → Client request
        if let method, let rawID {
            let rpcID = ACPJSONRPCID(raw: rawID)
            let params = msg["params"] as? [String: Any] ?? [:]
            handleAgentRequest(method: method, id: rpcID, params: params)
            return
        }

        // 2. Agent → Client notification
        if let method {
            if method == "session/update" {
                let params = msg["params"] as? [String: Any] ?? [:]
                handleSessionUpdate(params: params)
            }
            return
        }

        // 3. Response to our request
        if let intID = rawID as? Int, let origMethod = pendingMethodByID.removeValue(forKey: intID) {
            if let err = msg["error"] as? [String: Any] {
                let errMsg = (err["message"] as? String) ?? "ACP 请求失败（\(origMethod)）"
                if origMethod == "initialize" || origMethod == "session/new" {
                    cancelHandshakeTimeout()
                    resolveReadyCallbacks(.failure(AgentCollaborationError(code: "agent_unavailable", message: errMsg)))
                    terminate()
                    return
                }
                if origMethod == "session/prompt" {
                    let finishedID = activeDispatchID
                    activeDispatchID = nil
                    activeTaskID = nil
                    state = .idle
                    if let finishedID {
                        onTurnFinished?(finishedID, errMsg)
                    }
                }
                return
            }

            let result = msg["result"] as? [String: Any] ?? [:]
            handleResponse(for: origMethod, result: result)
        }
    }

    private func handleResponse(for method: String, result: [String: Any]) {
        switch method {
        case "initialize":
            cancelHandshakeTimeout()
            let agentCaps = result["agentCapabilities"] as? [String: Any]
            let mcpCaps = agentCaps?["mcpCapabilities"] as? [String: Any]
            supportsHTTPMCP = (mcpCaps?["http"] as? Bool) == true
            sendSessionNew()

        case "session/new":
            cancelHandshakeTimeout()
            if let sid = result["sessionId"] as? String, !sid.isEmpty {
                sessionID = sid
                state = .idle
                resolveReadyCallbacks(.success(sid))
            } else {
                resolveReadyCallbacks(.failure(AgentCollaborationError(
                    code: "agent_unavailable",
                    message: "ACP session/new 未返回有效的 sessionId"
                )))
                terminate()
            }

        case "session/prompt":
            let finishedID = activeDispatchID
            activeDispatchID = nil
            activeTaskID = nil
            state = .idle
            if let finishedID {
                onTurnFinished?(finishedID, nil)
            }

        default:
            break
        }
    }

    private func handleSessionUpdate(params: [String: Any]) {
        guard let dispatchID = activeDispatchID else { return }
        let update = (params["update"] as? [String: Any]) ?? params
        let kind = (update["sessionUpdate"] as? String) ?? ""
        guard kind == "tool_call" || kind == "tool_call_update" else { return }

        let title = ((update["title"] as? String) ?? (update["name"] as? String) ?? "工具调用")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let status = ((update["status"] as? String) ?? (kind == "tool_call" ? "in_progress" : "completed"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = status.isEmpty ? title : "\(title) (\(status))"
        onToolActivity?(dispatchID, summary)
    }

    private func handleAgentRequest(method: String, id: ACPJSONRPCID, params: [String: Any]) {
        switch method {
        case "session/request_permission":
            let toolCall = params["toolCall"] as? [String: Any] ?? [:]
            let rawOptions = params["options"] as? [[String: Any]] ?? []
            var options: [ACPPermissionOption] = rawOptions.compactMap { item in
                guard let optID = (item["optionId"] as? String) ?? (item["id"] as? String) else { return nil }
                let name = (item["name"] as? String) ?? optID
                let kind = (item["kind"] as? String) ?? ""
                return ACPPermissionOption(optionId: optID, name: name, kind: kind)
            }
            if options.isEmpty {
                options = [
                    ACPPermissionOption(optionId: "allow_once", name: "允许本次", kind: "allow_once"),
                    ACPPermissionOption(optionId: "reject_once", name: "拒绝", kind: "reject_once")
                ]
            }

            let decision = HeadlessPermissionEvaluator.evaluate(
                policy: activePermissionPolicy,
                rootPath: rawCWD,
                rolePermissionMode: activeRolePermissionMode,
                toolCall: toolCall,
                options: options
            )
            switch decision {
            case .allow(let optionID):
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id.jsonValue,
                    "result": [
                        "outcome": [
                            "outcome": "selected",
                            "optionId": optionID
                        ]
                    ]
                ])
            case .block(let reason):
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id.jsonValue,
                    "result": [
                        "outcome": [
                            "outcome": "cancelled"
                        ]
                    ]
                ])
                sendCancelNotification()
                if let dispatchID = activeDispatchID {
                    onPermissionBlocked?(dispatchID, reason)
                }
            }

        case "fs/read_text_file":
            let path = (params["path"] as? String) ?? ""
            let cwd = rawCWD
            let activeProc = process
            let reqID = id
            fileIOQueue.async { [weak self] in
                let result = ACPWorkspaceFileAccess.readTextFile(path: path, workingDirectory: cwd)
                self?.runnerQueue.async { [weak self] in
                    guard let self, self.process === activeProc else { return }
                    switch result {
                    case .success(let content):
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": reqID.jsonValue,
                            "result": ["content": content]
                        ])
                    case .failure(let error):
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": reqID.jsonValue,
                            "error": ["code": -32000, "message": error.localizedDescription]
                        ])
                    }
                }
            }

        case "fs/write_text_file":
            let path = (params["path"] as? String) ?? ""
            let content = (params["content"] as? String) ?? ""
            let cwd = rawCWD
            let activeProc = process
            let reqID = id
            if activeRolePermissionMode == .readOnly {
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": reqID.jsonValue,
                    "error": ["code": -32000, "message": "Access denied: role permission_mode is read_only"]
                ])
                if let dispatchID = activeDispatchID {
                    sendCancelNotification()
                    onPermissionBlocked?(dispatchID, "只读角色（read_only）尝试调用 fs/write_text_file(\(path))，已拦截")
                }
                return
            }
            fileIOQueue.async { [weak self] in
                let result = ACPWorkspaceFileAccess.writeTextFile(path: path, content: content, workingDirectory: cwd)
                self?.runnerQueue.async { [weak self] in
                    guard let self, self.process === activeProc else { return }
                    switch result {
                    case .success:
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": reqID.jsonValue,
                            "result": [:]
                        ])
                    case .failure(let error):
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": reqID.jsonValue,
                            "error": ["code": -32000, "message": error.localizedDescription]
                        ])
                    }
                }
            }

        default:
            writeJSON([
                "jsonrpc": "2.0",
                "id": id.jsonValue,
                "error": ["code": -32601, "message": "Method not supported by StageBar headless runner: \(method)"]
            ])
        }
    }
}

// MARK: - 5. HeadlessACPRunner（会话池、超时/崩溃兜底、进程监控、取消与清理）

struct HeadlessResourceUsage: Equatable, Sendable {
    var memoryBytes: UInt64
    var cpuPercent: Double
}

final class HeadlessACPRunner: @unchecked Sendable {
    private struct ActiveDispatchContext {
        let prepared: PreparedTaskDispatch
        let session: HeadlessACPSession
        var timeoutWork: DispatchWorkItem?
        var cancelWork: DispatchWorkItem?
        var cancelledByUser: Bool = false
        var blockedByPermission: Bool = false
    }

    let mailStore: AgentMailStore
    private let mcpServersProvider: @Sendable (_ agentID: String, _ supportsHTTP: Bool) -> [[String: Any]]
    private let commandResolver: @Sendable (AgentRecord) -> HeadlessCommandResolver.LaunchSpec?
    private let directoryExists: @Sendable (String) -> Bool
    private let handshakeTimeoutSeconds: TimeInterval
    private let cancelGraceSeconds: TimeInterval
    /// 测试用：若非 nil，用此秒数覆盖 `request.timeoutSeconds` 以便快速验证超时兜底。
    private let timeoutOverrideSeconds: TimeInterval?

    private let runnerQueue = DispatchQueue(label: "com.stagebar.headless.acp.runner", qos: .userInitiated)
    private let fileIOQueue = DispatchQueue(label: "com.stagebar.headless.acp.fileio", qos: .userInitiated)
    private let statsLock = NSLock()

    /// 按 `(project_id, role, agent_id)` 维护会话池，同一 key 下可并行多个会话（`multi_session`）。
    private var sessionPool: [HeadlessSessionKey: [HeadlessACPSession]] = [:]
    /// 当前运行中的派发：`dispatch_id → ActiveDispatchContext`。
    private var activeDispatches: [String: ActiveDispatchContext] = [:]
    /// 最新进程树采样：`pid → (memoryBytes, cpuPercent)`。
    private var resourceByPID: [pid_t: HeadlessResourceUsage] = [:]
    /// 供 `activeChildPIDs()` 线程安全读取的存活 PID 快照。
    private var knownChildPIDs: Set<pid_t> = []

    init(
        mailStore: AgentMailStore,
        mcpServersProvider: @escaping @Sendable (_ agentID: String, _ supportsHTTP: Bool) -> [[String: Any]],
        commandResolver: @escaping @Sendable (AgentRecord) -> HeadlessCommandResolver.LaunchSpec? = {
            HeadlessCommandResolver.resolve(agent: $0)
        },
        directoryExists: @escaping @Sendable (String) -> Bool = { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        },
        handshakeTimeoutSeconds: TimeInterval = 15,
        cancelGraceSeconds: TimeInterval = 2.5,
        timeoutOverrideSeconds: TimeInterval? = nil
    ) {
        self.mailStore = mailStore
        self.mcpServersProvider = mcpServersProvider
        self.commandResolver = commandResolver
        self.directoryExists = directoryExists
        self.handshakeTimeoutSeconds = handshakeTimeoutSeconds
        self.cancelGraceSeconds = cancelGraceSeconds
        self.timeoutOverrideSeconds = timeoutOverrideSeconds
    }

    deinit {
        shutdownAll()
    }

    // MARK: - 派发与取消

    func dispatch(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        runnerQueue.async { [weak self] in
            guard let self else {
                completion(.failure(AgentCollaborationError(code: "internal_error", message: "HeadlessACPRunner 已释放")))
                return
            }
            self.dispatchLocked(request, completion: completion)
        }
    }

    func cancel(
        _ request: TaskCancelDispatchRequest,
        completion: @escaping @Sendable (Result<TaskCancelDispatchResult, Error>) -> Void
    ) {
        runnerQueue.async { [weak self] in
            guard let self else {
                completion(.failure(AgentCollaborationError(code: "internal_error", message: "HeadlessACPRunner 已释放")))
                return
            }
            self.cancelLocked(request, completion: completion)
        }
    }

    /// 供 `ProcessMonitor.sampleSubprocessTrees(rootPIDs:)` 采集所有活跃与池化无头子进程。
    func activeChildPIDs() -> [pid_t] {
        statsLock.lock()
        defer { statsLock.unlock() }
        return Array(knownChildPIDs)
    }

    func updateResourceUsage(_ sampled: [pid_t: (memoryBytes: UInt64, cpuPercent: Double)]) {
        statsLock.lock()
        defer { statsLock.unlock() }
        var next: [pid_t: HeadlessResourceUsage] = [:]
        for pid in knownChildPIDs {
            if let s = sampled[pid] {
                next[pid] = HeadlessResourceUsage(memoryBytes: s.memoryBytes, cpuPercent: s.cpuPercent)
            }
        }
        resourceByPID = next
    }

    func resourceUsage(forPID pid: pid_t?) -> HeadlessResourceUsage? {
        guard let pid else { return nil }
        statsLock.lock()
        defer { statsLock.unlock() }
        return resourceByPID[pid]
    }

    /// 应用退出或测试结束时同步终止所有后台 ACP 子进程。
    func shutdownAll() {
        runnerQueue.sync {
            for (_, ctx) in activeDispatches {
                ctx.timeoutWork?.cancel()
                ctx.cancelWork?.cancel()
                _ = try? mailStore.finishTaskDispatch(
                    dispatchID: ctx.prepared.dispatch.dispatchID,
                    status: .cancelled,
                    errorMessage: "StageBar 退出，无头会话已终止"
                )
            }
            activeDispatches.removeAll()
            for (_, sessions) in sessionPool {
                for session in sessions {
                    session.terminate()
                }
            }
            sessionPool.removeAll()
            refreshPIDSnapshotLocked()
        }
    }

    // MARK: - 内部调度实现（runnerQueue）

    private func dispatchLocked(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        let prepared: PreparedTaskDispatch
        do {
            prepared = try mailStore.prepareTaskDispatch(
                request,
                supportedChannels: [.acp],
                directoryExists: directoryExists
            )
        } catch {
            completion(.failure(error))
            return
        }

        let dispatchID = prepared.dispatch.dispatchID
        guard let launchSpec = commandResolver(prepared.agent) else {
            let msg = "ACP Agent「\(prepared.agent.displayName)」命令路径不可执行：\(prepared.agent.commandPath)"
            _ = try? mailStore.finishTaskDispatch(dispatchID: dispatchID, status: .failed, errorMessage: msg)
            completion(.failure(AgentCollaborationError(code: "agent_unavailable", message: msg)))
            return
        }

        let key = HeadlessSessionKey(
            projectID: prepared.project.id,
            role: prepared.dispatch.role,
            agentID: prepared.agent.agentID
        )
        let canonicalCWD = URL(fileURLWithPath: prepared.dispatch.cwd, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path

        pruneDeadSessionsLocked()

        // 尝试复用已有空闲且 cwd 一致的会话
        if request.reuseSession,
           let reusable = sessionPool[key]?.first(where: {
               $0.state == .idle && $0.isProcessAlive && $0.sessionID != nil && $0.canonicalCWD == canonicalCWD
           }),
           let sid = reusable.sessionID {
            launchTurnOnSessionLocked(
                session: reusable,
                sessionID: sid,
                reused: true,
                prepared: prepared,
                completion: completion
            )
            return
        }

        // 不复用（或 cwd 变化）：释放该 key 下陈旧的空闲会话，避免僵尸进程堆积
        if !request.reuseSession || (sessionPool[key]?.contains(where: { $0.state == .idle && $0.canonicalCWD != canonicalCWD }) == true) {
            let existing = sessionPool[key] ?? []
            var kept: [HeadlessACPSession] = []
            for session in existing {
                if session.state == .idle {
                    session.terminate()
                } else {
                    kept.append(session)
                }
            }
            sessionPool[key] = kept
        }

        let session = HeadlessACPSession(
            key: key,
            cwd: prepared.dispatch.cwd,
            canonicalCWD: canonicalCWD,
            launchSpec: launchSpec,
            mcpServersProvider: mcpServersProvider,
            runnerQueue: runnerQueue,
            fileIOQueue: fileIOQueue,
            handshakeTimeoutSeconds: handshakeTimeoutSeconds
        )
        wireSessionCallbacksLocked(session)
        sessionPool[key, default: []].append(session)

        session.start { [weak self, weak session] result in
            guard let self, let session else {
                completion(.failure(AgentCollaborationError(code: "agent_unavailable", message: "无头会话已释放")))
                return
            }
            self.refreshPIDSnapshotLocked()
            switch result {
            case .success(let sid):
                self.launchTurnOnSessionLocked(
                    session: session,
                    sessionID: sid,
                    reused: false,
                    prepared: prepared,
                    completion: completion
                )
            case .failure(let error):
                self.removeSessionLocked(session)
                _ = try? self.mailStore.finishTaskDispatch(
                    dispatchID: dispatchID,
                    status: .failed,
                    errorMessage: error.localizedDescription
                )
                completion(.failure(error))
            }
        }
        refreshPIDSnapshotLocked()
    }

    private func launchTurnOnSessionLocked(
        session: HeadlessACPSession,
        sessionID: String,
        reused: Bool,
        prepared: PreparedTaskDispatch,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        let dispatchID = prepared.dispatch.dispatchID
        _ = try? mailStore.updateTaskDispatchSession(
            dispatchID: dispatchID,
            acpSessionID: sessionID,
            reusedSession: reused,
            childPID: session.childPID
        )

        let timeoutSecs = timeoutOverrideSeconds ?? TimeInterval(prepared.dispatch.timeoutSeconds)
        let timeoutWork = DispatchWorkItem { [weak self] in
            self?.handleDispatchTimeoutLocked(dispatchID: dispatchID)
        }
        runnerQueue.asyncAfter(deadline: .now() + timeoutSecs, execute: timeoutWork)

        activeDispatches[dispatchID] = ActiveDispatchContext(
            prepared: prepared,
            session: session,
            timeoutWork: timeoutWork
        )
        refreshPIDSnapshotLocked()

        let prompt = HeadlessPromptComposer.compose(prepared: prepared)
        session.beginTurn(
            dispatchID: dispatchID,
            taskID: prepared.task.taskID,
            prompt: prompt,
            permissionPolicy: prepared.dispatch.permissionPolicy,
            rolePermissionMode: prepared.roleRecord.permissionMode
        )

        let result = TaskDispatchResult(
            dispatchID: dispatchID,
            projectID: prepared.project.id,
            taskID: prepared.task.taskID,
            role: prepared.dispatch.role,
            agentID: prepared.agent.agentID,
            cwd: prepared.dispatch.cwd,
            acpSessionID: sessionID,
            status: .running,
            reusedSession: reused
        )
        completion(.success(result))
    }

    private func cancelLocked(
        _ request: TaskCancelDispatchRequest,
        completion: @escaping @Sendable (Result<TaskCancelDispatchResult, Error>) -> Void
    ) {
        let running: TaskDispatchRecord
        do {
            running = try mailStore.findRunningDispatch(
                project: request.project,
                taskID: request.taskID,
                dispatchID: request.dispatchID
            )
        } catch {
            completion(.failure(error))
            return
        }

        let reason = request.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalReason = reason.isEmpty ? "已通过 cancel_dispatch 取消" : String(reason.prefix(TaskDispatchLimits.reasonLength))

        if var ctx = activeDispatches[running.dispatchID] {
            ctx.cancelledByUser = true
            ctx.timeoutWork?.cancel()
            ctx.timeoutWork = nil
            ctx.session.sendCancelNotification()

            // 若子进程未在宽限期内响应 session/cancel，强杀并移除会话
            let session = ctx.session
            let dispatchID = running.dispatchID
            let escalate = DispatchWorkItem { [weak self, weak session] in
                guard let self, let session else { return }
                if session.state == .running || session.activeDispatchID == dispatchID {
                    session.terminate()
                    self.removeSessionLocked(session)
                }
                self.activeDispatches.removeValue(forKey: dispatchID)
                self.refreshPIDSnapshotLocked()
            }
            ctx.cancelWork?.cancel()
            ctx.cancelWork = escalate
            activeDispatches[running.dispatchID] = ctx
            runnerQueue.asyncAfter(deadline: .now() + cancelGraceSeconds, execute: escalate)
        }

        _ = try? mailStore.finishTaskDispatch(
            dispatchID: running.dispatchID,
            status: .cancelled,
            errorMessage: finalReason
        )

        completion(.success(TaskCancelDispatchResult(
            dispatchID: running.dispatchID,
            projectID: running.projectID,
            taskID: running.taskID,
            role: running.role,
            agentID: running.agentID,
            status: .cancelled,
            reason: finalReason
        )))
    }

    // MARK: - 会话回调（回合结束 / 权限拦截 / 崩溃 / 超时 / 活动流）

    private func wireSessionCallbacksLocked(_ session: HeadlessACPSession) {
        session.onToolActivity = { [weak self] dispatchID, summary in
            guard let self else { return }
            _ = try? self.mailStore.updateTaskDispatchActivity(dispatchID: dispatchID, lastToolCall: summary)
        }

        session.onPermissionBlocked = { [weak self] dispatchID, reason in
            guard let self, var ctx = self.activeDispatches[dispatchID] else { return }
            guard !ctx.cancelledByUser, !ctx.blockedByPermission else { return }
            ctx.blockedByPermission = true
            ctx.timeoutWork?.cancel()
            ctx.timeoutWork = nil
            self.activeDispatches[dispatchID] = ctx
            do {
                _ = try self.mailStore.escalateTaskForBlockedPermission(
                    projectID: ctx.prepared.project.id,
                    taskID: ctx.prepared.task.taskID,
                    dispatchID: dispatchID,
                    role: ctx.prepared.dispatch.role,
                    reason: reason
                )
            } catch {
                headlessACPLogger.error("escalateTaskForBlockedPermission failed: \(error.localizedDescription)")
            }
            // 给子进程一个短暂机会结束当前回合；若卡住则终止该会话
            let sess = ctx.session
            self.runnerQueue.asyncAfter(deadline: .now() + self.cancelGraceSeconds) { [weak self, weak sess] in
                guard let self, let sess else { return }
                if sess.state == .running || sess.activeDispatchID == dispatchID {
                    sess.terminate()
                    self.removeSessionLocked(sess)
                }
                self.activeDispatches.removeValue(forKey: dispatchID)
                self.refreshPIDSnapshotLocked()
            }
        }

        session.onTurnFinished = { [weak self] dispatchID, rpcError in
            guard let self, let ctx = self.activeDispatches.removeValue(forKey: dispatchID) else { return }
            ctx.timeoutWork?.cancel()
            ctx.cancelWork?.cancel()
            defer { self.refreshPIDSnapshotLocked() }

            if ctx.cancelledByUser || ctx.blockedByPermission {
                return
            }

            let reason: String
            let statusIfUpdated: TaskDispatchStatus
            if let rpcError, !rpcError.isEmpty {
                reason = "ACP 无头执行返回错误：\(rpcError)"
                statusIfUpdated = .failed
            } else {
                reason = "ACP 无头子 Agent 回合已结束，但未调用 update_task 回写任务状态（version 仍为 \(ctx.prepared.dispatch.baseTaskVersion)）"
                statusIfUpdated = .completed
            }
            do {
                _ = try self.mailStore.finalizeTaskDispatchWithFallback(
                    projectID: ctx.prepared.project.id,
                    taskID: ctx.prepared.task.taskID,
                    dispatchID: dispatchID,
                    baseVersion: ctx.prepared.dispatch.baseTaskVersion,
                    expectedRole: ctx.prepared.dispatch.role,
                    reason: reason,
                    statusIfTaskUpdated: statusIfUpdated
                )
            } catch {
                headlessACPLogger.error("finalizeTaskDispatchWithFallback (turn finished) failed: \(error.localizedDescription)")
            }
        }

        session.onUnexpectedExit = { [weak self, weak session] dispatchID, status, stderr in
            guard let self else { return }
            if let session {
                self.removeSessionLocked(session)
            }
            guard let dispatchID, let ctx = self.activeDispatches.removeValue(forKey: dispatchID) else {
                self.refreshPIDSnapshotLocked()
                return
            }
            ctx.timeoutWork?.cancel()
            ctx.cancelWork?.cancel()
            defer { self.refreshPIDSnapshotLocked() }

            if ctx.cancelledByUser || ctx.blockedByPermission {
                return
            }

            let detail = stderr.isEmpty ? "" : "：\(stderr)"
            let reason = "ACP 无头进程异常退出（exit \(status)）\(detail)"
            do {
                _ = try self.mailStore.finalizeTaskDispatchWithFallback(
                    projectID: ctx.prepared.project.id,
                    taskID: ctx.prepared.task.taskID,
                    dispatchID: dispatchID,
                    baseVersion: ctx.prepared.dispatch.baseTaskVersion,
                    expectedRole: ctx.prepared.dispatch.role,
                    reason: reason,
                    statusIfTaskUpdated: .failed
                )
            } catch {
                headlessACPLogger.error("finalizeTaskDispatchWithFallback (exit) failed: \(error.localizedDescription)")
            }
        }
    }

    private func handleDispatchTimeoutLocked(dispatchID: String) {
        guard let ctx = activeDispatches.removeValue(forKey: dispatchID) else { return }
        ctx.cancelWork?.cancel()
        guard !ctx.cancelledByUser, !ctx.blockedByPermission else { return }

        ctx.session.sendCancelNotification()
        let reason = "ACP 无头执行超时（超过 \(ctx.prepared.dispatch.timeoutSeconds) 秒未完成）"
        do {
            _ = try mailStore.finalizeTaskDispatchWithFallback(
                projectID: ctx.prepared.project.id,
                taskID: ctx.prepared.task.taskID,
                dispatchID: dispatchID,
                baseVersion: ctx.prepared.dispatch.baseTaskVersion,
                expectedRole: ctx.prepared.dispatch.role,
                reason: reason,
                statusIfTaskUpdated: .failed
            )
        } catch {
            headlessACPLogger.error("finalizeTaskDispatchWithFallback (timeout) failed: \(error.localizedDescription)")
        }

        // 超时后若未快速退出，强杀子进程并移出池
        let session = ctx.session
        runnerQueue.asyncAfter(deadline: .now() + cancelGraceSeconds) { [weak self, weak session] in
            guard let self, let session else { return }
            if session.state == .running || session.activeDispatchID == dispatchID {
                session.terminate()
                self.removeSessionLocked(session)
            }
            self.refreshPIDSnapshotLocked()
        }
    }

    private func pruneDeadSessionsLocked() {
        for (key, list) in sessionPool {
            let alive = list.filter { $0.state != .dead && ($0.state == .connecting || $0.isProcessAlive) }
            if alive.isEmpty {
                sessionPool.removeValue(forKey: key)
            } else {
                sessionPool[key] = alive
            }
        }
        refreshPIDSnapshotLocked()
    }

    private func removeSessionLocked(_ target: HeadlessACPSession) {
        if var list = sessionPool[target.key] {
            list.removeAll(where: { $0 === target })
            if list.isEmpty {
                sessionPool.removeValue(forKey: target.key)
            } else {
                sessionPool[target.key] = list
            }
        }
        refreshPIDSnapshotLocked()
    }

    private func refreshPIDSnapshotLocked() {
        var pids = Set<pid_t>()
        for (_, list) in sessionPool {
            for session in list {
                if let pid = session.childPID {
                    pids.insert(pid)
                }
            }
        }
        statsLock.lock()
        knownChildPIDs = pids
        statsLock.unlock()
    }
}

// MARK: - 6. 统一调度路由器（Phase 2 接 ACP，Phase 3 接 GUI）

final class TaskDispatchRouter: TaskDispatchRouting, @unchecked Sendable {
    let acpRunner: HeadlessACPRunner
    let guiDispatcher: GUIDispatcher?

    init(acpRunner: HeadlessACPRunner, guiDispatcher: GUIDispatcher? = nil) {
        self.acpRunner = acpRunner
        self.guiDispatcher = guiDispatcher
    }

    func dispatchTask(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        if let guiDispatcher,
           acpRunner.mailStore.resolveDispatchChannel(
            project: request.project,
            taskID: request.taskID,
            role: request.role
           ) == .gui {
            guiDispatcher.dispatch(request, completion: completion)
            return
        }
        acpRunner.dispatch(request, completion: completion)
    }

    func cancelDispatch(
        _ request: TaskCancelDispatchRequest,
        completion: @escaping @Sendable (Result<TaskCancelDispatchResult, Error>) -> Void
    ) {
        if let guiDispatcher,
           let running = try? acpRunner.mailStore.findRunningDispatch(
            project: request.project,
            taskID: request.taskID,
            dispatchID: request.dispatchID
           ),
           running.channelType == .gui {
            guiDispatcher.cancel(request, completion: completion)
            return
        }
        acpRunner.cancel(request, completion: completion)
    }
}
