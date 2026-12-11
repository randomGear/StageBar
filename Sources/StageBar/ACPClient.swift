import AppKit
import Darwin
import Foundation

enum ACPAgentRunState: Equatable {
    case disconnected
    case connecting
    case ready
    case thinking
    case needsApproval
    case error(String)

    var label: String {
        switch self {
        case .disconnected: return "未连接"
        case .connecting: return "连接中..."
        case .ready: return "就绪"
        case .thinking: return "运行中"
        case .needsApproval: return "待审批"
        case .error: return "异常"
        }
    }
}

struct ACPToolCallEntry: Identifiable, Equatable {
    let id: String
    var title: String
    var status: String // pending, in_progress, completed, failed
    var detail: String
}

struct ACPChatMessage: Identifiable, Equatable {
    let id: UUID
    let isUser: Bool
    var text: String
    var thought: String
    var toolCalls: [ACPToolCallEntry]
    let timestamp: Date

    init(
        id: UUID = UUID(),
        isUser: Bool,
        text: String,
        thought: String = "",
        toolCalls: [ACPToolCallEntry] = [],
        timestamp: Date = Date()
    ) {
        self.id = id
        self.isUser = isUser
        self.text = text
        self.thought = thought
        self.toolCalls = toolCalls
        self.timestamp = timestamp
    }
}

struct ACPPermissionOption: Identifiable, Equatable {
    var id: String { optionId }
    let optionId: String
    let name: String
    let kind: String
}

enum ACPJSONRPCID: Hashable, Sendable {
    case int(Int)
    case string(String)

    init(raw: Any) {
        if let value = raw as? Int {
            self = .int(value)
        } else if let value = raw as? String {
            self = .string(value)
        } else {
            self = .string("\(raw)")
        }
    }

    var jsonValue: Any {
        switch self {
        case .int(let v): return v
        case .string(let v): return v
        }
    }
}

struct ACPPermissionRequest: Identifiable, Equatable {
    let id = UUID()
    let rawRequestID: ACPJSONRPCID
    let title: String
    let detail: String
    let options: [ACPPermissionOption]
}

enum ACPFileAccessError: Error, LocalizedError, Equatable, Sendable {
    case emptyPath
    case outsideWorkspace(String)
    case unsupportedFileType(String)
    case fileTooLarge(Int)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyPath:
            return "File path is empty"
        case .outsideWorkspace(let path):
            return "Access denied: path is outside workspace directory (\(path))"
        case .unsupportedFileType(let path):
            return "Refusing to access non-regular file: \(path)"
        case .fileTooLarge(let limit):
            return "File exceeds maximum readable size (\(limit) bytes)"
        case .ioFailed(let message):
            return message
        }
    }
}

enum ACPWorkspaceFileAccess {
    static let maxReadBytes = 2 * 1024 * 1024 // 2 MB

    static func resolveAllowedURL(
        for requestedPath: String,
        within workingDirectory: String
    ) -> Result<URL, ACPFileAccessError> {
        let trimmed = requestedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyPath) }

        let rootURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let rootPath = rootURL.path == "/" ? "/" : rootURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalizedRoot = rootPath == "/" ? "/" : "/" + rootPath

        let rawURL: URL
        if trimmed.hasPrefix("/") {
            rawURL = URL(fileURLWithPath: trimmed)
        } else {
            rawURL = rootURL.appendingPathComponent(trimmed)
        }
        let standardized = rawURL.standardizedFileURL
        let resolved = resolveSymlinksSafely(standardized)

        let targetPath = resolved.path
        let isInside: Bool
        if normalizedRoot == "/" {
            isInside = targetPath.hasPrefix("/")
        } else {
            isInside = (targetPath == normalizedRoot) || targetPath.hasPrefix(normalizedRoot + "/")
        }
        guard isInside else {
            return .failure(.outsideWorkspace(requestedPath))
        }
        return .success(resolved)
    }

    /// Resolves symlinks on the target path, or on the nearest existing ancestor when the target does not yet exist.
    private static func resolveSymlinksSafely(_ standardizedURL: URL) -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: standardizedURL.path) || isSymlink(atPath: standardizedURL.path) {
            return standardizedURL.resolvingSymlinksInPath().standardizedFileURL
        }
        var trailingComponents: [String] = []
        var cursor = standardizedURL
        while cursor.path != "/" && !fm.fileExists(atPath: cursor.path) && !isSymlink(atPath: cursor.path) {
            trailingComponents.append(cursor.lastPathComponent)
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        var resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
        for component in trailingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    private static func isSymlink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func readTextFile(path: String, workingDirectory: String) -> Result<String, ACPFileAccessError> {
        let resolved: URL
        switch resolveAllowedURL(for: path, within: workingDirectory) {
        case .success(let url): resolved = url
        case .failure(let err): return .failure(err)
        }

        var st = stat()
        guard stat(resolved.path, &st) == 0 else {
            return .failure(.ioFailed("Unable to stat file: \(path)"))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .failure(.unsupportedFileType(path))
        }
        if st.st_size > Int64(maxReadBytes) {
            return .failure(.fileTooLarge(maxReadBytes))
        }

        do {
            let data = try Data(contentsOf: resolved)
            guard data.count <= maxReadBytes else {
                return .failure(.fileTooLarge(maxReadBytes))
            }
            guard let text = String(data: data, encoding: .utf8) else {
                return .failure(.ioFailed("File is not valid UTF-8: \(path)"))
            }
            return .success(text)
        } catch {
            return .failure(.ioFailed(error.localizedDescription))
        }
    }

    static func writeTextFile(path: String, content: String, workingDirectory: String) -> Result<Void, ACPFileAccessError> {
        let resolved: URL
        switch resolveAllowedURL(for: path, within: workingDirectory) {
        case .success(let url): resolved = url
        case .failure(let err): return .failure(err)
        }

        var st = stat()
        if stat(resolved.path, &st) == 0, (st.st_mode & S_IFMT) != S_IFREG {
            return .failure(.unsupportedFileType(path))
        }

        do {
            let parent = resolved.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: parent.path) {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            try content.write(to: resolved, atomically: true, encoding: .utf8)
            return .success(())
        } catch {
            return .failure(.ioFailed(error.localizedDescription))
        }
    }
}

@MainActor
final class ACPSessionController: ObservableObject, Identifiable {
    nonisolated let id: String

    @Published var agent: DiscoveredACPAgent
    @Published var runState: ACPAgentRunState = .disconnected
    @Published var messages: [ACPChatMessage] = []
    @Published var pendingPermission: ACPPermissionRequest? = nil
    @Published var workingDirectory: String
    @Published var sessionID: String? = nil
    @Published var childPID: pid_t? = nil
    @Published var memoryBytes: UInt64 = 0
    @Published var cpuPercent: Double = 0.0
    @Published var lastStderrSnippet: String = ""
    /// 代理在 `initialize` 里是否声明支持 Streamable HTTP MCP；未声明时回退到 Stdio 桥接脚本。
    @Published var supportsHTTPMCP: Bool = false

    /// 由 `StageStore` 注入：建立 ACP 会话（`session/new`）时动态组装要携带的 `mcpServers` 列表。
    var mcpServersProvider: ((_ supportsHTTP: Bool) -> [[String: Any]])? = nil

    /// 由 `StageStore` 注入：真实的 `initialize` 握手把这个 Agent 升级成 verified 之后回调（在主线程上）。
    /// 协作框架的 Agent 池靠它知道这个 CLI 现在在线了——握手是用户开会话时才发生的，不在启动时的探测里。
    var onAgentVerified: (() -> Void)? = nil

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var nextRequestID: Int = 1
    private var pendingMethodByID: [Int: String] = [:]
    private var stdoutBuffer = Data()
    private var handshakeTimeoutTask: Task<Void, Never>?
    private let ioQueue = DispatchQueue(label: "com.stagebar.acp.io", qos: .userInitiated)
    private let fileIOQueue = DispatchQueue(label: "com.stagebar.acp.fileio", qos: .userInitiated)
    private static let maxStdoutBufferBytes = 8 * 1024 * 1024 // 8 MB
    private static let handshakeTimeoutSeconds: Double = 15.0

    nonisolated static var clientVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.9.0"
    }

    init(agent: DiscoveredACPAgent, workingDirectory: String) {
        self.id = agent.id
        self.agent = agent
        self.workingDirectory = workingDirectory
    }

    var formattedMemory: String {
        guard childPID != nil else { return "-" }
        let gb = Double(memoryBytes) / (1024.0 * 1024.0 * 1024.0)
        if gb >= 1.0 { return String(format: "%.1f GB", gb) }
        let mb = Double(memoryBytes) / (1024.0 * 1024.0)
        return String(format: "%.0f MB", max(1, mb))
    }

    var formattedCPU: String {
        guard childPID != nil else { return "-" }
        return String(format: "%.0f%%", cpuPercent)
    }

    func connect(cwd: String? = nil) {
        if let cwd {
            self.workingDirectory = cwd
        }
        disconnect()

        runState = .connecting
        lastStderrSnippet = ""
        stdoutBuffer = Data()
        pendingMethodByID.removeAll()
        pendingPermission = nil

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: agent.commandPath)
        proc.arguments = agent.arguments
        proc.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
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
            Task { @MainActor [weak self] in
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
                    Task { @MainActor [weak self] in
                        self?.lastStderrSnippet = String(trimmed.suffix(300))
                    }
                }
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.process === terminated {
                    self.cancelHandshakeTimeout()
                    self.pendingMethodByID.removeAll()
                    self.stdoutBuffer.removeAll(keepingCapacity: false)
                    self.childPID = nil
                    self.sessionID = nil
                    self.pendingPermission = nil
                    if case .error = self.runState {
                        // Keep explicit error
                    } else if terminated.terminationStatus != 0 && !self.lastStderrSnippet.isEmpty {
                        self.runState = .error(self.lastStderrSnippet)
                    } else {
                        self.runState = .disconnected
                    }
                }
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.stdinHandle = inPipe.fileHandleForWriting
            self.childPID = proc.processIdentifier
            sendInitialize()
        } catch {
            self.runState = .error("无法启动 \(agent.displayName)：\(error.localizedDescription)")
        }
    }

    func disconnect() {
        cancelHandshakeTimeout()
        dismissPendingPermissionAsCancelled()
        if let proc = process {
            ACPDiscovery.terminateProcessWithEscalation(proc)
        }
        process = nil
        stdinHandle = nil
        childPID = nil
        sessionID = nil
        pendingMethodByID.removeAll()
        stdoutBuffer.removeAll(keepingCapacity: false)
        memoryBytes = 0
        cpuPercent = 0
        runState = .disconnected
    }

    func startNewSession() {
        messages.removeAll()
        dismissPendingPermissionAsCancelled()
        if process?.isRunning == true {
            sendSessionNew()
        } else {
            connect()
        }
    }

    func sendPrompt(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // Auto-connect if not yet connected
        guard let sid = sessionID, process?.isRunning == true else {
            connect()
            messages.append(ACPChatMessage(isUser: true, text: text))
            messages.append(ACPChatMessage(isUser: false, text: "正在建立 ACP 连接，请连接就绪后再发送一次。"))
            return
        }

        messages.append(ACPChatMessage(isUser: true, text: text))
        messages.append(ACPChatMessage(isUser: false, text: ""))
        runState = .thinking

        let params: [String: Any] = [
            "sessionId": sid,
            "prompt": [
                [
                    "type": "text",
                    "text": text
                ]
            ]
        ]
        sendRequest(method: "session/prompt", params: params)
    }

    func cancelCurrentTurn() {
        guard let sid = sessionID else { return }
        dismissPendingPermissionAsCancelled()
        sendNotification(method: "session/cancel", params: ["sessionId": sid])
        if runState == .thinking || runState == .needsApproval {
            runState = .ready
        }
    }

    func respondToPermission(_ option: ACPPermissionOption) {
        guard let req = pendingPermission else { return }
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": req.rawRequestID.jsonValue,
            "result": [
                "outcome": [
                    "outcome": "selected",
                    "optionId": option.optionId
                ]
            ]
        ]
        writeJSON(response)
        pendingPermission = nil
        runState = .thinking
    }

    func cancelPermission() {
        guard pendingPermission != nil else { return }
        dismissPendingPermissionAsCancelled()
        runState = .thinking
    }

    private func dismissPendingPermissionAsCancelled() {
        guard let req = pendingPermission else { return }
        pendingPermission = nil
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": req.rawRequestID.jsonValue,
            "result": [
                "outcome": [
                    "outcome": "cancelled"
                ]
            ]
        ]
        writeJSON(response)
    }

    private func armHandshakeTimeout(stage: String) {
        cancelHandshakeTimeout()
        let activeProcess = process
        handshakeTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.handshakeTimeoutSeconds))
            guard !Task.isCancelled, let self, self.process === activeProcess else { return }
            guard self.runState == .connecting else { return }
            self.disconnect()
            self.runState = .error("ACP \(stage) 握手超时（\(Int(Self.handshakeTimeoutSeconds)) 秒未响应）")
        }
    }

    private func cancelHandshakeTimeout() {
        handshakeTimeoutTask?.cancel()
        handshakeTimeoutTask = nil
    }

    // MARK: - JSON-RPC Outbound

    private func sendInitialize() {
        let params: [String: Any] = [
            "protocolVersion": 1,
            "clientInfo": [
                "name": "StageBar",
                "version": Self.clientVersion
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
        runState = .connecting
        let servers = mcpServersProvider?(supportsHTTPMCP) ?? []
        let params: [String: Any] = [
            "cwd": workingDirectory,
            "mcpServers": servers
        ]
        armHandshakeTimeout(stage: "session/new")
        sendRequest(method: "session/new", params: params)
    }

    private func sendRequest(method: String, params: [String: Any]) {
        let id = nextRequestID
        nextRequestID += 1
        pendingMethodByID[id] = method

        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        ]
        writeJSON(payload)
    }

    private func sendNotification(method: String, params: [String: Any]) {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        ]
        writeJSON(payload)
    }

    private func writeJSON(_ dict: [String: Any]) {
        guard let handle = stdinHandle,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        guard let bytes = line.data(using: .utf8) else { return }
        ioQueue.async {
            try? handle.write(contentsOf: bytes)
        }
    }

    // MARK: - JSON-RPC Inbound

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
            disconnect()
            runState = .error("ACP 输出超出缓冲区上限（8 MB）")
        }
    }

    private func handleIncomingMessage(_ msg: [String: Any]) {
        let method = msg["method"] as? String
        let rawID = msg["id"]

        // 1. Incoming request FROM agent to client (has both method and id)
        if let method, let rawID {
            let rpcID = ACPJSONRPCID(raw: rawID)
            let params = msg["params"] as? [String: Any] ?? [:]
            handleAgentRequest(method: method, id: rpcID, params: params)
            return
        }

        // 2. Incoming notification FROM agent (method, no id)
        if let method {
            let params = msg["params"] as? [String: Any] ?? [:]
            if method == "session/update" {
                handleSessionUpdate(params: params)
            }
            return
        }

        // 3. Response to our earlier request (no method, has id)
        if let intID = rawID as? Int, let origMethod = pendingMethodByID.removeValue(forKey: intID) {
            if let err = msg["error"] as? [String: Any] {
                let errMsg = (err["message"] as? String) ?? "ACP 请求失败 (\(origMethod))"
                if origMethod == "initialize" || origMethod == "session/new" {
                    cancelHandshakeTimeout()
                }
                if origMethod == "session/prompt" {
                    appendAssistantText("\n\n[错误] \(errMsg)")
                    runState = .ready
                } else {
                    runState = .error(errMsg)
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
            let protoV = result["protocolVersion"] as? Int ?? 1
            let agentInfo = result["agentInfo"] as? [String: Any]
            let title = (agentInfo?["title"] as? String) ?? (agentInfo?["name"] as? String) ?? agent.displayName
            let ver = (agentInfo?["version"] as? String) ?? ""
            let agentCaps = result["agentCapabilities"] as? [String: Any]
            let mcpCaps = agentCaps?["mcpCapabilities"] as? [String: Any]
            self.supportsHTTPMCP = (mcpCaps?["http"] as? Bool) == true
            agent.probeStatus = .verified(protocolVersion: protoV, title: title, version: ver)
            // 这里在 IO 队列上：回到主线程再通知，Agent 池里的在线状态才能跟着变
            DispatchQueue.main.async { [weak self] in self?.onAgentVerified?() }
            sendSessionNew()

        case "session/new":
            cancelHandshakeTimeout()
            if let sid = result["sessionId"] as? String {
                self.sessionID = sid
                self.runState = .ready
            } else {
                self.runState = .error("未收到有效的 ACP sessionId")
            }

        case "session/prompt":
            self.pendingPermission = nil
            self.runState = .ready

        default:
            break
        }
    }

    private func handleSessionUpdate(params: [String: Any]) {
        let update = (params["update"] as? [String: Any]) ?? params
        let kind = (update["sessionUpdate"] as? String) ?? ""

        switch kind {
        case "agent_message_chunk":
            if let text = extractContentText(from: update["content"]) {
                appendAssistantText(text)
            }

        case "agent_thought_chunk":
            if let text = extractContentText(from: update["content"]) {
                appendAssistantThought(text)
            }

        case "tool_call", "tool_call_update":
            let callID = (update["toolCallId"] as? String)
                ?? (update["id"] as? String)
                ?? UUID().uuidString
            let title = (update["title"] as? String)
                ?? (update["name"] as? String)
                ?? "工具调用"
            let status = (update["status"] as? String) ?? (kind == "tool_call" ? "in_progress" : "completed")
            let detail = extractToolDetail(from: update)
            upsertToolCall(ACPToolCallEntry(id: callID, title: title, status: status, detail: detail))

        default:
            break
        }
    }

    private func handleAgentRequest(method: String, id: ACPJSONRPCID, params: [String: Any]) {
        switch method {
        case "session/request_permission":
            let toolCall = params["toolCall"] as? [String: Any] ?? [:]
            let title = (toolCall["title"] as? String)
                ?? (toolCall["name"] as? String)
                ?? "请求执行操作"
            let detail = extractToolDetail(from: toolCall)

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

            pendingPermission = ACPPermissionRequest(
                rawRequestID: id,
                title: title,
                detail: detail,
                options: options
            )
            runState = .needsApproval

        case "fs/read_text_file":
            let path = (params["path"] as? String) ?? ""
            let cwd = workingDirectory
            let activeProcess = process
            let requestID = id
            fileIOQueue.async { [weak self] in
                let result = ACPWorkspaceFileAccess.readTextFile(path: path, workingDirectory: cwd)
                Task { @MainActor [weak self] in
                    guard let self, self.process === activeProcess else { return }
                    switch result {
                    case .success(let content):
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": requestID.jsonValue,
                            "result": ["content": content]
                        ])
                    case .failure(let error):
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": requestID.jsonValue,
                            "error": ["code": -32000, "message": error.localizedDescription]
                        ])
                    }
                }
            }

        case "fs/write_text_file":
            let path = (params["path"] as? String) ?? ""
            let content = (params["content"] as? String) ?? ""
            let cwd = workingDirectory
            let activeProcess = process
            let requestID = id
            fileIOQueue.async { [weak self] in
                let result = ACPWorkspaceFileAccess.writeTextFile(path: path, content: content, workingDirectory: cwd)
                Task { @MainActor [weak self] in
                    guard let self, self.process === activeProcess else { return }
                    switch result {
                    case .success:
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": requestID.jsonValue,
                            "result": [:]
                        ])
                    case .failure(let error):
                        self.writeJSON([
                            "jsonrpc": "2.0",
                            "id": requestID.jsonValue,
                            "error": ["code": -32000, "message": error.localizedDescription]
                        ])
                    }
                }
            }

        default:
            writeJSON([
                "jsonrpc": "2.0",
                "id": id.jsonValue,
                "error": ["code": -32601, "message": "Method not supported by StageBar: \(method)"]
            ])
        }
    }

    // MARK: - Message State Helpers

    private func ensureAssistantMessageIndex() -> Int {
        if let last = messages.last, !last.isUser {
            return messages.count - 1
        }
        messages.append(ACPChatMessage(isUser: false, text: ""))
        return messages.count - 1
    }

    private func appendAssistantText(_ chunk: String) {
        let idx = ensureAssistantMessageIndex()
        messages[idx].text.append(chunk)
    }

    private func appendAssistantThought(_ chunk: String) {
        let idx = ensureAssistantMessageIndex()
        messages[idx].thought.append(chunk)
    }

    private func upsertToolCall(_ entry: ACPToolCallEntry) {
        let idx = ensureAssistantMessageIndex()
        if let existing = messages[idx].toolCalls.firstIndex(where: { $0.id == entry.id }) {
            if !entry.title.isEmpty && entry.title != "工具调用" {
                messages[idx].toolCalls[existing].title = entry.title
            }
            messages[idx].toolCalls[existing].status = entry.status
            if !entry.detail.isEmpty {
                messages[idx].toolCalls[existing].detail = entry.detail
            }
        } else {
            messages[idx].toolCalls.append(entry)
        }
    }

    private func extractContentText(from raw: Any?) -> String? {
        if let dict = raw as? [String: Any] {
            if let text = dict["text"] as? String { return text }
            if let nested = dict["content"] as? [String: Any], let text = nested["text"] as? String {
                return text
            }
        } else if let array = raw as? [[String: Any]] {
            let texts = array.compactMap { $0["text"] as? String }
            return texts.isEmpty ? nil : texts.joined()
        }
        return nil
    }

    private func extractToolDetail(from dict: [String: Any]) -> String {
        if let rawInput = dict["rawInput"] as? [String: Any] {
            if let cmd = rawInput["command"] as? String { return cmd }
            if let path = rawInput["path"] as? String { return path }
            if let filePath = rawInput["file_path"] as? String { return filePath }
            if let data = try? JSONSerialization.data(withJSONObject: rawInput, options: [.sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                return String(str.prefix(240))
            }
        }
        if let args = dict["arguments"] as? [String: Any] {
            if let cmd = args["command"] as? String { return cmd }
            if let data = try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                return String(str.prefix(240))
            }
        }
        if let rawOutput = dict["rawOutput"] as? String {
            return String(rawOutput.prefix(200))
        }
        return ""
    }
}
