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

struct ACPPermissionRequest: Identifiable, Equatable {
    let id = UUID()
    let rawRequestID: AnyHashable
    let title: String
    let detail: String
    let options: [ACPPermissionOption]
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

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var nextRequestID: Int = 1
    private var pendingMethodByID: [Int: String] = [:]
    private var stdoutBuffer = Data()
    private let ioQueue = DispatchQueue(label: "com.stagebar.acp.io", qos: .userInitiated)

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
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
        process = nil
        stdinHandle = nil
        childPID = nil
        sessionID = nil
        pendingPermission = nil
        memoryBytes = 0
        cpuPercent = 0
        runState = .disconnected
    }

    func startNewSession() {
        messages.removeAll()
        pendingPermission = nil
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
        sendNotification(method: "session/cancel", params: ["sessionId": sid])
        pendingPermission = nil
        if runState == .thinking || runState == .needsApproval {
            runState = .ready
        }
    }

    func respondToPermission(_ option: ACPPermissionOption) {
        guard let req = pendingPermission else { return }
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": req.rawRequestID.base,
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
        guard let req = pendingPermission else { return }
        let response: [String: Any] = [
            "jsonrpc": "2.0",
            "id": req.rawRequestID.base,
            "result": [
                "outcome": [
                    "outcome": "cancelled"
                ]
            ]
        ]
        writeJSON(response)
        pendingPermission = nil
        runState = .thinking
    }

    // MARK: - JSON-RPC Outbound

    private func sendInitialize() {
        let params: [String: Any] = [
            "protocolVersion": 1,
            "clientInfo": [
                "name": "StageBar",
                "version": "0.7.0"
            ],
            "clientCapabilities": [
                "fs": [
                    "readTextFile": true,
                    "writeTextFile": true
                ]
            ]
        ]
        sendRequest(method: "initialize", params: params)
    }

    private func sendSessionNew() {
        runState = .connecting
        let params: [String: Any] = [
            "cwd": workingDirectory,
            "mcpServers": []
        ]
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
    }

    private func handleIncomingMessage(_ msg: [String: Any]) {
        let method = msg["method"] as? String
        let rawID = msg["id"]

        // 1. Incoming request FROM agent to client (has both method and id)
        if let method, let rawID {
            let hashableID: AnyHashable = (rawID as? Int).map(AnyHashable.init)
                ?? (rawID as? String).map(AnyHashable.init)
                ?? AnyHashable("\(rawID)")
            let params = msg["params"] as? [String: Any] ?? [:]
            handleAgentRequest(method: method, id: hashableID, params: params)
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
            let protoV = result["protocolVersion"] as? Int ?? 1
            let agentInfo = result["agentInfo"] as? [String: Any]
            let title = (agentInfo?["title"] as? String) ?? (agentInfo?["name"] as? String) ?? agent.displayName
            let ver = (agentInfo?["version"] as? String) ?? ""
            agent.probeStatus = .verified(protocolVersion: protoV, title: title, version: ver)
            sendSessionNew()

        case "session/new":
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

    private func handleAgentRequest(method: String, id: AnyHashable, params: [String: Any]) {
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
            if let content = try? String(contentsOfFile: path, encoding: .utf8) {
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id.base,
                    "result": ["content": content]
                ])
            } else {
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id.base,
                    "error": ["code": -32000, "message": "Unable to read file: \(path)"]
                ])
            }

        case "fs/write_text_file":
            let path = (params["path"] as? String) ?? ""
            let content = (params["content"] as? String) ?? ""
            do {
                try content.write(toFile: path, atomically: true, encoding: .utf8)
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id.base,
                    "result": [:]
                ])
            } catch {
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id.base,
                    "error": ["code": -32000, "message": error.localizedDescription]
                ])
            }

        default:
            writeJSON([
                "jsonrpc": "2.0",
                "id": id.base,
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
