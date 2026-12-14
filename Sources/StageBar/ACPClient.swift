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
        case .disconnected, .ready: return "空闲"
        case .connecting, .thinking: return "运行中"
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

struct ACPPermissionOption: Identifiable, Equatable, Sendable {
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

struct ACPPermissionRequest: Identifiable, Equatable, Sendable {
    let id = UUID()
    let rawRequestID: ACPJSONRPCID
    let title: String
    let detail: String
    let options: [ACPPermissionOption]
}

/// 供 `ACPSessionController` 与 `HeadlessACPRunner` 共用的 ACP `session/update` 内容提取工具。
enum ACPContentParser {
    static func extractContentText(from raw: Any?) -> String? {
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

    static func extractToolDetail(from dict: [String: Any]) -> String {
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

    /// 校验路径在内核级解析全部符号链接（含尚不存在子路径的最近祖先及悬空软链追踪）后，是否严格位于系统安全临时目录（`/private/tmp`、`/private/var/folders` 或 `$TMPDIR`）内。
    /// 防止通过 `/tmp/evil_symlink -> ~/.ssh`（含目标尚不存在的悬空软链）绕过工作区隔离边界。
    static func isAllowedTemporaryPath(_ rawPath: String) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return false }
        let components = (trimmed as NSString).pathComponents
        if components.contains("..") { return false }

        guard let physicalPath = canonicalPhysicalPath(trimmed, maxSymlinkDepth: 16),
              !physicalPath.isEmpty else {
            return false
        }

        if physicalPath == "/private/tmp" || physicalPath.hasPrefix("/private/tmp/") {
            return true
        }
        if physicalPath.hasPrefix("/private/var/folders/") {
            return true
        }
        if let sysTmp = canonicalPhysicalPath(NSTemporaryDirectory(), maxSymlinkDepth: 16),
           !sysTmp.isEmpty, sysTmp != "/",
           (physicalPath == sysTmp || physicalPath.hasPrefix(sysTmp + "/")) {
            return true
        }
        return false
    }

    /// 使用 POSIX `realpath` + 悬空符号链接显式展开，还原路径的真实内核物理位置（不会像 `NSURL.resolvingSymlinksInPath` 那样剥离 `/private` 或放过悬空软链）。
    private static func canonicalPhysicalPath(_ rawPath: String, maxSymlinkDepth: Int) -> String? {
        guard maxSymlinkDepth >= 0 else { return nil }
        let fm = FileManager.default
        var cursor = URL(fileURLWithPath: rawPath).standardizedFileURL
        var trailingComponents: [String] = []

        while true {
            if let cResolved = realpath(cursor.path, nil) {
                defer { free(cResolved) }
                var base = URL(fileURLWithPath: String(cString: cResolved))
                for comp in trailingComponents.reversed() {
                    base.appendPathComponent(comp)
                }
                return base.standardizedFileURL.path
            }
            if isSymlink(atPath: cursor.path) {
                guard let dest = try? fm.destinationOfSymbolicLink(atPath: cursor.path) else {
                    return nil
                }
                let targetBase: URL
                if dest.hasPrefix("/") {
                    targetBase = URL(fileURLWithPath: dest)
                } else {
                    targetBase = cursor.deletingLastPathComponent().appendingPathComponent(dest)
                }
                var rebuilt = targetBase
                for comp in trailingComponents.reversed() {
                    rebuilt.appendPathComponent(comp)
                }
                return canonicalPhysicalPath(rebuilt.standardizedFileURL.path, maxSymlinkDepth: maxSymlinkDepth - 1)
            }
            if cursor.path == "/" {
                return nil
            }
            trailingComponents.append(cursor.lastPathComponent)
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                return nil
            }
            cursor = parent
        }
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
    @Published var runState: ACPAgentRunState = .disconnected {
        didSet {
            if oldValue != runState {
                onRunStateChanged?()
            }
        }
    }
    @Published var messages: [ACPChatMessage] = []
    /// 当前会话输入框草稿（支持 `fillOnly` 预填与多会话切换保留草稿）。
    @Published var inputText: String = ""
    @Published var pendingPermission: ACPPermissionRequest? = nil {
        didSet {
            if (oldValue == nil) != (pendingPermission == nil) {
                onApprovalStateChanged?()
            }
        }
    }
    @Published var workingDirectory: String
    @Published var sessionID: String? = nil
    @Published var childPID: pid_t? = nil
    @Published var memoryBytes: UInt64 = 0
    @Published var cpuPercent: Double = 0.0
    @Published var lastStderrSnippet: String = ""
    /// 代理在 `initialize` 里是否声明支持 Streamable HTTP MCP；未声明时回退到 Stdio 桥接脚本。
    @Published var supportsHTTPMCP: Bool = false
    /// 该 ACP 会话在 `session/new` 返回的全部可用模型列表（实时从底层 CLI 获取）。
    @Published var availableModels: [ACPModelOption] = []
    /// 当前会话实际生效的模型 ID。
    @Published var currentModelID: String? = nil
    /// 期望使用的模型 ID（来自 Agent Pool 默认模型、启动参数覆写或用户手动切换）；建立会话后自动下发。
    @Published var desiredModelID: String? = nil
    /// 正在向 ACP 子进程下发切换模型请求。
    @Published var isSwitchingModel: Bool = false
    /// 当前会话的权限策略（`ask_human` 逐次审批 / `auto_safe` 工作区安全放行 / `auto_all` 全部自动放行）。
    @Published var permissionPolicy: HeadlessPermissionPolicy
    /// 所属角色的读写权限边界（供 `auto_safe` 判断只读角色不得写文件）。
    var rolePermissionMode: RolePermissionMode
    /// 所属 Agent Pool 模板 ID（例如 `acp:claude-code-acp`、`manual:my-acp`）。
    let poolAgentID: String
    /// 所属项目 ID；nil 表示未登记项目的独立目录会话。
    let projectID: String?
    /// 所属项目展示名（供项目层级树与工作台面包屑展示）。
    @Published var projectDisplayName: String?
    /// 所属项目角色名（如 `developer` / `reviewer`）；普通手动交互实例为 nil。
    @Published var roleName: String?
    /// 同一项目下多开同类 ACP 时的实例名（如 `Claude Code #1`、`Claude Code #2`）。
    @Published var instanceTitle: String
    /// 后台任务派发挂载到 `ACPWorkspaceView` 时显示的「任务 · 角色名」徽标；普通交互标签为 nil。
    @Published var dispatchedRoleTag: String? = nil
    /// 后台派发任务标题（供标签 tooltip 与工作区头部展示）。
    @Published var dispatchedTaskTitle: String? = nil
    /// 当前或最近一次挂载的 `HeadlessACPRunner` 会话 ID（同项目角色再次派发时原地改绑复用，不另开僵尸标签）。
    var dispatchedTabID: String? = nil

    var isDispatchedSession: Bool { dispatchedRoleTag != nil }

    /// 当前会话是否正处于等待人工权限审批态（兼容 `runState` 与暂挂 `pendingPermission`）。
    var isAwaitingApproval: Bool {
        runState == .needsApproval || pendingPermission != nil
    }

    /// 停靠栏状态圆点与描边使用的聚合状态（有暂挂审批时统一视为 `.needsApproval`）。
    var effectiveSidebarRunState: ACPAgentRunState {
        isAwaitingApproval ? .needsApproval : runState
    }

    /// 58px 精简侧边栏子项右上角微缩角标：待审批显示 `!`，有角色显示短代号（如 `DEV` / `REV`），否则显示 `ACP`。
    var compactRoleBadgeText: String {
        if isAwaitingApproval { return "!" }
        guard let raw = roleName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "ACP"
        }
        switch raw.lowercased() {
        case "developer", "dev", "coder", "engineer":
            return "DEV"
        case "reviewer", "review":
            return "REV"
        case "tester", "test", "qa":
            return "QA"
        case "planner", "plan", "pm":
            return "PLN"
        case "architect", "arch":
            return "ARC"
        default:
            if raw.allSatisfy(\.isASCII) {
                return String(raw.prefix(3)).uppercased()
            }
            return String(raw.prefix(2))
        }
    }

    /// 由 `StageStore` 注入：建立 ACP 会话（`session/new`）时动态组装要携带的 `mcpServers` 列表。
    var mcpServersProvider: ((_ supportsHTTP: Bool) -> [[String: Any]])? = nil

    /// 由 `StageStore` 注入：真实的 `initialize` 握手把这个 Agent 升级成 verified 之后回调（在主线程上）。
    /// 协作框架的 Agent 池靠它知道这个 CLI 现在在线了——握手是用户开会话时才发生的，不在启动时的探测里。
    var onAgentVerified: (() -> Void)? = nil
    /// 由 `StageStore` 注入：`session/new` 拿到模型列表后回调，缓存到全局供设置页选择默认模型。
    var onModelsDiscovered: ((ACPSessionModelCatalog) -> Void)? = nil
    /// 由 `StageStore` 注入：待审批权限出现或解除时回调，驱动协作台顶栏实时更新「待审批」徽章。
    var onApprovalStateChanged: (() -> Void)? = nil
    var onRunStateChanged: (() -> Void)? = nil

    /// 停靠栏与标题展示用的所属项目名：优先项目展示名，未绑定项目的自由目录会话取目录末级文件夹名。
    var sidebarProjectLabel: String {
        if let proj = projectDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines), !proj.isEmpty {
            return proj
        }
        let leaf = URL(fileURLWithPath: workingDirectory).lastPathComponent
        if !leaf.isEmpty && leaf != "/" {
            return leaf
        }
        return instanceTitle
    }

    /// 后台派发会话桥接回调（非 nil 时所有交互控制直接驱动 `HeadlessACPRunner` 持有的真实进程）。
    var onDispatchedSendPrompt: ((String) -> Void)? = nil
    var onDispatchedCancel: (() -> Void)? = nil
    var onDispatchedPermissionRespond: ((ACPPermissionOption) -> Void)? = nil
    var onDispatchedPermissionCancel: (() -> Void)? = nil
    var onDispatchedDisconnect: (() -> Void)? = nil

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var nextRequestID: Int = 1
    private var pendingMethodByID: [Int: String] = [:]
    private var stdoutBuffer = Data()
    private var handshakeTimeoutTask: Task<Void, Never>?
    /// 会话尚未完成 `session/new` 时暂存的首轮指令（`start_project_roles` 带 `prompt` 时在就绪瞬间自动发出）。
    private var pendingInitialPrompt: String? = nil
    private var modelSwitchMechanism: ACPModelSwitchMechanism = .setModel
    private var modelConfigOptionID: String? = nil
    private var pendingModelByRequestID: [Int: String] = [:]
    /// 当前暂挂的权限请求对应的原始 `toolCall`（当用户实时放宽 `permissionPolicy` 时可立即重评放行）。
    private var pendingPermissionToolCall: [String: Any]? = nil
    private let ioQueue = DispatchQueue(label: "com.stagebar.acp.io", qos: .userInitiated)
    private let fileIOQueue = DispatchQueue(label: "com.stagebar.acp.fileio", qos: .userInitiated)
    private static let maxStdoutBufferBytes = 8 * 1024 * 1024 // 8 MB
    private static let handshakeTimeoutSeconds: Double = 15.0

    nonisolated static var clientVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.10.0"
    }

    init(
        agent: DiscoveredACPAgent,
        workingDirectory: String,
        idOverride: String? = nil,
        poolAgentID: String? = nil,
        projectID: String? = nil,
        projectDisplayName: String? = nil,
        roleName: String? = nil,
        instanceTitle: String? = nil,
        desiredModelID: String? = nil,
        permissionPolicy: HeadlessPermissionPolicy = .askHuman,
        rolePermissionMode: RolePermissionMode = .readWrite,
        dispatchedRoleTag: String? = nil,
        dispatchedTaskTitle: String? = nil
    ) {
        self.id = idOverride ?? agent.id
        self.agent = agent
        self.workingDirectory = workingDirectory
        self.poolAgentID = poolAgentID ?? (agent.id.contains(":") ? agent.id : AgentID.acp(agent.id))
        self.projectID = projectID
        self.projectDisplayName = projectDisplayName
        self.roleName = roleName
        self.instanceTitle = instanceTitle ?? agent.displayName
        let cleanModel = desiredModelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.desiredModelID = (cleanModel?.isEmpty == false) ? cleanModel : nil
        self.permissionPolicy = permissionPolicy
        self.rolePermissionMode = rolePermissionMode
        self.dispatchedRoleTag = dispatchedRoleTag
        self.dispatchedTaskTitle = dispatchedTaskTitle
        if dispatchedRoleTag != nil {
            self.dispatchedTabID = idOverride
        }
    }

    var currentModelDisplayName: String? {
        let activeID = currentModelID ?? desiredModelID
        guard let activeID, !activeID.isEmpty else { return nil }
        if let option = availableModels.first(where: { $0.id == activeID }) {
            return option.name
        }
        return activeID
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

    /// 切换当前会话底层运行的模型（向 ACP 子进程下发 `session/set_model` 或 `session/set_config_option`）。
    /// 若会话尚未完成 `session/new`，会先记录为 `desiredModelID` 并在建会话完成后自动下发。
    func setModel(_ rawModelID: String) {
        let modelID = rawModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else { return }
        desiredModelID = modelID
        guard let sid = sessionID else { return }
        guard !isDispatchedSession else { return }

        isSwitchingModel = true
        let reqID = nextRequestID
        pendingModelByRequestID[reqID] = modelID

        let shouldUseConfigOption: Bool
        switch modelSwitchMechanism {
        case .setConfigOption:
            shouldUseConfigOption = true
        case .setModel:
            // 若该模型不在 `models.availableModels` 里，但 `configOptions` 存在 model 项，则回退走 set_config_option
            if !availableModels.isEmpty,
               !availableModels.contains(where: { $0.id == modelID }),
               modelConfigOptionID != nil {
                shouldUseConfigOption = true
            } else {
                shouldUseConfigOption = false
            }
        }

        if shouldUseConfigOption {
            sendRequest(method: "session/set_config_option", params: [
                "sessionId": sid,
                "configId": modelConfigOptionID ?? "model",
                "value": modelID
            ])
        } else {
            sendRequest(method: "session/set_model", params: [
                "sessionId": sid,
                "modelId": modelID
            ])
        }
    }

    /// 若会话已就绪且未在切模型则立即发送；否则暂存并在就绪/切模型完成后自动发送。
    func enqueuePromptWhenReady(_ prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if runState == .ready, sessionID != nil, !isSwitchingModel {
            sendPrompt(trimmed)
        } else {
            pendingInitialPrompt = trimmed
        }
    }

    /// 实时切换当前会话的权限策略（免重启立即生效）；若此刻正卡在审批卡片且新策略允许放行，则立刻自动放行。
    func setPermissionPolicy(_ policy: HeadlessPermissionPolicy) {
        permissionPolicy = policy
        guard let req = pendingPermission else { return }
        if policy == .autoAll {
            if let allowOpt = HeadlessPermissionEvaluator.selectAllowOption(from: req.options, preferAlways: true) {
                pendingPermissionToolCall = nil
                respondToPermission(allowOpt)
            }
        } else if policy == .autoSafe, let toolCall = pendingPermissionToolCall {
            let decision = HeadlessPermissionEvaluator.evaluate(
                policy: .autoSafe,
                rootPath: workingDirectory,
                rolePermissionMode: rolePermissionMode,
                toolCall: toolCall,
                options: req.options
            )
            if case .allow(let optID) = decision,
               let matched = req.options.first(where: { $0.optionId == optID }) {
                pendingPermissionToolCall = nil
                respondToPermission(matched)
            }
        }
    }

    func disconnect() {
        pendingInitialPrompt = nil
        pendingPermissionToolCall = nil
        pendingModelByRequestID.removeAll()
        isSwitchingModel = false
        if let onDispatchedDisconnect {
            onDispatchedDisconnect()
            pendingPermission = nil
            childPID = nil
            sessionID = nil
            memoryBytes = 0
            cpuPercent = 0
            runState = .disconnected
            return
        }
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
        guard !isDispatchedSession else { return }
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

        // 若后台无头派发子进程仍存活，直接通过无头通道追加对话
        if let onDispatchedSendPrompt, childPID != nil {
            messages.append(ACPChatMessage(isUser: true, text: text))
            messages.append(ACPChatMessage(isUser: false, text: ""))
            runState = .thinking
            onDispatchedSendPrompt(text)
            return
        }

        // 若曾是后台派发会话但空闲子进程已休眠退出，原地接管唤醒为交互进程并自动发送
        if isDispatchedSession && childPID == nil {
            onDispatchedSendPrompt = nil
            onDispatchedCancel = nil
            onDispatchedPermissionRespond = nil
            onDispatchedPermissionCancel = nil
            onDispatchedDisconnect = nil
        }

        // 冷态自动唤醒并在握手就绪瞬间自动发出消息（无需用户重发一次）
        guard let sid = sessionID, process?.isRunning == true else {
            pendingInitialPrompt = text
            connect()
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
        if let onDispatchedCancel {
            pendingPermission = nil
            onDispatchedCancel()
            if runState == .thinking || runState == .needsApproval {
                runState = .ready
            }
            return
        }
        guard let sid = sessionID else { return }
        dismissPendingPermissionAsCancelled()
        sendNotification(method: "session/cancel", params: ["sessionId": sid])
        if runState == .thinking || runState == .needsApproval {
            runState = .ready
        }
    }

    func respondToPermission(_ option: ACPPermissionOption) {
        if let onDispatchedPermissionRespond {
            guard pendingPermission != nil else { return }
            pendingPermission = nil
            runState = .thinking
            onDispatchedPermissionRespond(option)
            return
        }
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
        if let onDispatchedPermissionCancel {
            guard pendingPermission != nil else { return }
            pendingPermission = nil
            runState = .thinking
            onDispatchedPermissionCancel()
            return
        }
        guard pendingPermission != nil else { return }
        dismissPendingPermissionAsCancelled()
        runState = .thinking
    }

    // MARK: - Dispatched Session Stream Ingestion (ACPWorkspaceView 实时同步)

    func ingestDispatchedReady(cwd: String, pid: pid_t?, acpSessionID: String, supportsHTTP: Bool, taskTitle: String) {
        workingDirectory = cwd
        childPID = pid
        sessionID = acpSessionID
        supportsHTTPMCP = supportsHTTP
        dispatchedTaskTitle = taskTitle
        if runState == .disconnected || runState == .connecting {
            runState = .ready
        }
    }

    func ingestDispatchedTurnStart(prompt: String, taskTitle: String) {
        dispatchedTaskTitle = taskTitle
        messages.append(ACPChatMessage(isUser: true, text: prompt))
        messages.append(ACPChatMessage(isUser: false, text: ""))
        pendingPermission = nil
        runState = .thinking
    }

    func ingestDispatchedMessageChunk(_ text: String) {
        appendAssistantText(text)
    }

    func ingestDispatchedThoughtChunk(_ text: String) {
        appendAssistantThought(text)
    }

    func ingestDispatchedToolCall(id: String, title: String, status: String, detail: String) {
        upsertToolCall(ACPToolCallEntry(id: id, title: title, status: status, detail: detail))
    }

    func ingestDispatchedPermission(_ request: ACPPermissionRequest) {
        runState = .needsApproval
        pendingPermission = request
    }

    func ingestDispatchedTurnFinish(error: String?) {
        pendingPermission = nil
        if let error, !error.isEmpty {
            appendAssistantText("\n\n[错误] \(error)")
        }
        if case .error = runState {
            // keep explicit error
        } else {
            runState = .ready
        }
    }

    func ingestDispatchedExit(status: Int32, stderr: String) {
        pendingPermission = nil
        childPID = nil
        sessionID = nil
        memoryBytes = 0
        cpuPercent = 0
        if !stderr.isEmpty {
            lastStderrSnippet = stderr
        }
        if status != 0 && !stderr.isEmpty {
            runState = .error(stderr)
        } else {
            runState = .disconnected
        }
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
            let requestedModel = pendingModelByRequestID.removeValue(forKey: intID)
            if let err = msg["error"] as? [String: Any] {
                let errMsg = (err["message"] as? String) ?? "ACP 请求失败 (\(origMethod))"
                if origMethod == "initialize" || origMethod == "session/new" {
                    cancelHandshakeTimeout()
                }
                if origMethod == "session/set_model" || origMethod == "session/set_config_option" {
                    isSwitchingModel = false
                    appendAssistantText("\n\n[提示] 切换模型（\(requestedModel ?? "")）未生效：\(errMsg)")
                    if let queued = pendingInitialPrompt {
                        pendingInitialPrompt = nil
                        sendPrompt(queued)
                    }
                    return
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
            handleResponse(for: origMethod, result: result, requestedModel: requestedModel)
        }
    }

    private func handleResponse(for method: String, result: [String: Any], requestedModel: String? = nil) {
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
                let catalog = ACPDiscovery.parseSessionCapabilities(from: result)
                self.availableModels = catalog.availableModels
                self.currentModelID = catalog.currentModelID
                self.modelSwitchMechanism = catalog.mechanism
                self.modelConfigOptionID = catalog.configOptionID
                if !catalog.availableModels.isEmpty {
                    onModelsDiscovered?(catalog)
                }
                self.runState = .ready

                // 若配置了默认模型或启动时指定了模型，且与当前会话默认模型不同，先下发切换模型，再发出待发指令
                if let target = desiredModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !target.isEmpty,
                   target != currentModelID {
                    setModel(target)
                } else if let queued = pendingInitialPrompt {
                    pendingInitialPrompt = nil
                    sendPrompt(queued)
                }
            } else {
                self.runState = .error("未收到有效的 ACP sessionId")
            }

        case "session/set_model", "session/set_config_option":
            isSwitchingModel = false
            let updatedCatalog = ACPDiscovery.parseSessionCapabilities(from: result)
            if !updatedCatalog.availableModels.isEmpty {
                self.availableModels = updatedCatalog.availableModels
            }
            if let confirmed = updatedCatalog.currentModelID, !confirmed.isEmpty {
                self.currentModelID = confirmed
            } else if let requestedModel, !requestedModel.isEmpty {
                self.currentModelID = requestedModel
            }
            if let queued = pendingInitialPrompt {
                pendingInitialPrompt = nil
                sendPrompt(queued)
            }

        case "session/prompt":
            self.pendingPermission = nil
            self.runState = .ready
            if let queued = pendingInitialPrompt {
                pendingInitialPrompt = nil
                sendPrompt(queued)
            }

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

            let decision = HeadlessPermissionEvaluator.evaluate(
                policy: permissionPolicy,
                rootPath: workingDirectory,
                rolePermissionMode: rolePermissionMode,
                toolCall: toolCall,
                options: options
            )
            if case .allow(let optionID) = decision {
                pendingPermissionToolCall = nil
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
                let tag = permissionPolicy == .autoAll ? "已自动放行（全放行）" : "已自动放行（工作区安全）"
                upsertToolCall(ACPToolCallEntry(
                    id: "perm-\(UUID().uuidString.prefix(8))",
                    title: "\(title) · \(tag)",
                    status: "completed",
                    detail: detail
                ))
                return
            }

            let blockDetail: String
            if case .block(let reason) = decision, permissionPolicy != .askHuman {
                blockDetail = detail.isEmpty ? reason : "\(detail)\n（\(reason)）"
            } else {
                blockDetail = detail
            }
            pendingPermissionToolCall = toolCall
            runState = .needsApproval
            pendingPermission = ACPPermissionRequest(
                rawRequestID: id,
                title: title,
                detail: blockDetail,
                options: options
            )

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
        ACPContentParser.extractContentText(from: raw)
    }

    private func extractToolDetail(from dict: [String: Any]) -> String {
        ACPContentParser.extractToolDetail(from: dict)
    }
}
