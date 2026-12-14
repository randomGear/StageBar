import Foundation
import OSLog
import Security

// MARK: - Bearer Token

/// `/desktop-mcp` 的本地令牌：32 字节随机数的十六进制（64 个字符），存在 `~/.stagebar/desktop-mcp.token`，权限 0600。
/// 目录可以注入：测试用临时目录，不碰真实的家目录。
struct DesktopMCPTokenStore: Sendable {
    enum TokenError: Error, Equatable {
        case unusable(String)
        case writeFailed(String)
        case randomFailed(String)
    }

    static let fileName = "desktop-mcp.token"
    static let byteCount = 32

    let directoryURL: URL
    let fileURL: URL

    init(directoryURL: URL = DesktopMCPTokenStore.defaultDirectory) {
        self.directoryURL = directoryURL
        fileURL = directoryURL.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".stagebar", isDirectory: true)
    }

    /// 文件存在就读；不存在就生成一个写进去。文件在但读不了 / 格式不对时**不覆盖**，直接报错——
    /// 令牌一换所有客户端都要重新配置，得让人看一眼再决定。
    func loadOrCreate() throws -> String {
        if let token = try current() { return token }
        do {
            return try create()
        } catch {
            // 两个请求同时进来时，另一个可能刚好抢先建好了文件：以文件里的为准
            if let token = try current() { return token }
            throw error
        }
    }

    /// 现有的令牌；文件不存在时为 nil。
    func current() throws -> String? {
        let fileManager = FileManager.default
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw TokenError.unusable("\(Self.fileName) 不是普通文件（可能是符号链接），请手动删掉它后重试")
        }
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            throw TokenError.unusable("\(Self.fileName) 不是 UTF-8 文本，请手动删掉它后重试")
        }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValid(token) else {
            throw TokenError.unusable("\(Self.fileName) 的内容不是 64 位十六进制令牌，请手动删掉它后重试")
        }
        // 权限比 0600 宽（比如被手工 chmod 过）就收紧：这个文件等于本机桌面读取权限的钥匙
        if let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue, permissions & 0o077 != 0 {
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
        return token
    }

    /// 生成一个新令牌并写盘。文件已经存在时失败（不覆盖）。
    func create() throws -> String {
        let token = try Self.generate()
        try FileManager.default.createDirectory(
            at: directoryURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        // 直接以 0600 建文件（O_EXCL | O_NOFOLLOW）：先写再 chmod 会有一小段所有用户可读的窗口
        let descriptor = open(fileURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw TokenError.writeFailed(String(cString: strerror(errno)))
        }
        defer { close(descriptor) }
        let bytes = Array(token.utf8)
        let written = bytes.withUnsafeBytes { buffer in
            write(descriptor, buffer.baseAddress, buffer.count)
        }
        guard written == bytes.count else {
            // 刚建出来的文件没写全：留着一个空 / 残缺的令牌文件只会让后面每一次都报「格式不对」
            unlink(fileURL.path)
            throw TokenError.writeFailed(String(cString: strerror(errno)))
        }
        return token
    }

    static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        guard status == errSecSuccess else {
            throw TokenError.randomFailed("SecRandomCopyBytes 返回 \(status)")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func isValid(_ token: String) -> Bool {
        token.count == byteCount * 2
            && token.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// 逐字节异或后比较，不因第一个不同的字符提前返回。
    static func matches(_ candidate: String, _ expected: String) -> Bool {
        let left = Array(candidate.utf8)
        let right = Array(expected.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }

    /// `Authorization: Bearer <token>`。方案名不分大小写，令牌本身区分大小写。
    static func bearerToken(in header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return nil }
        return String(parts[1])
    }
}

// MARK: - 异步串行队列

/// 异步版的串行队列：同一时刻只跑一个任务，其余按先来后到排队。
/// 不占着线程等结果——`DispatchQueue` 串行队列配信号量的话，每个在途请求都要钉死一条线程。
final class DesktopSerialQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var isRunning = false
    private var waiters: [@Sendable () async -> Void] = []

    func enqueue(_ job: @escaping @Sendable () async -> Void) {
        lock.lock()
        if isRunning {
            waiters.append(job)
            lock.unlock()
            return
        }
        isRunning = true
        lock.unlock()
        Task.detached(priority: .utility) { [self] in
            await job()
            finish()
        }
    }

    private func finish() {
        lock.lock()
        if waiters.isEmpty {
            isRunning = false
            lock.unlock()
            return
        }
        let next = waiters.removeFirst()
        lock.unlock()
        Task.detached(priority: .utility) { [self] in
            await next()
            finish()
        }
    }
}

// MARK: - /desktop-mcp

/// `/desktop-mcp` 的全部逻辑：令牌鉴权、JSON-RPC、两个只读工具，以及「同一时刻只有一个桌面动作在途」。
/// 开关（`isEnabled`）默认关闭；不带正确的 Bearer Token 一律 401。
final class DesktopMCPService: @unchecked Sendable {
    static let path = "/desktop-mcp"
    static let serverName = "stagebar-desktop"
    static let maxCaptureLongEdge = DesktopSurfaceLimits.maximumCaptureLongEdge
    static let defaultAXLimit = 60

    /// 单个桌面请求从到达到拿到响应的上限，排队等别的动作的时间也算在内。
    /// 后端里的无障碍读取和截屏各有自己的超时，这是最后的兜底。
    let requestTimeout: TimeInterval
    let backend: any DesktopSurfaceBackend
    let tokens: DesktopMCPTokenStore

    private let isEnabled: @Sendable () -> Bool
    /// `/desktop-mcp` 的请求都在它上面执行，`/mcp` 的快速请求不经过这里
    private let desktopActionQueue = DesktopSerialQueue()
    private static let logger = Logger(subsystem: "com.stagebar.app", category: "DesktopMCP")

    var isEnabledNow: Bool { isEnabled() }

    init(
        backend: any DesktopSurfaceBackend,
        tokenDirectory: URL = DesktopMCPTokenStore.defaultDirectory,
        isEnabled: @escaping @Sendable () -> Bool,
        requestTimeout: TimeInterval = 20
    ) {
        self.backend = backend
        self.tokens = DesktopMCPTokenStore(directoryURL: tokenDirectory)
        self.isEnabled = isEnabled
        self.requestTimeout = requestTimeout
    }

    /// 服务启动后调用一次（开关打开时）：令牌文件不存在就现在生成，用户不必等到第一个请求才发现。
    func prepareToken() {
        Task.detached(priority: .utility) { [self] in
            do {
                _ = try tokens.loadOrCreate()
            } catch {
                Self.logger.error("desktop-mcp token unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 处理一个 `/desktop-mcp` 请求。`completion` 恰好调用一次，可能来自协作线程——调用方自己绕回它的队列。
    ///
    /// 超时从请求到达那一刻算起，排在别的动作后面的时间也算在内：卡住的动作不会让后面的请求跟着一起卡满。
    /// 已经回了 504 的请求如果之后才排到，不再执行——客户端已经按失败处理了，不能再有桌面动作悄悄发生。
    func handle(
        method: String,
        body: Data,
        authorization: String?,
        keepAlive: Bool,
        process: @escaping @Sendable (Data) async -> HTTPResponse,
        completion: @escaping @Sendable (HTTPResponse) -> Void
    ) {
        let gate = ResponseGate(completion)
        let timeout = requestTimeout
        gate.startTimer(after: timeout) {
            .desktopRejection(
                statusCode: 504, reason: "Gateway Timeout", code: HTTPResponse.desktopTimeoutCode,
                message: "桌面请求超过 \(Int(timeout)) 秒没有完成", keepAlive: keepAlive
            )
        }
        Task.detached(priority: .utility) { [self] in
            // 鉴权不算桌面动作：不排队，卡住的动作不会拖慢 401
            if let rejection = authorize(authorization) {
                gate.resume(with: rejection)
                return
            }
            // MCP Streamable HTTP：客户端结束会话时发 DELETE。这里没有会话状态，回 204 即可
            if method == "DELETE" {
                gate.resume(with: .empty(204, reason: "No Content", keepAlive: keepAlive))
                return
            }
            guard method == "POST" else {
                gate.resume(with: .empty(405, reason: "Method Not Allowed", keepAlive: keepAlive))
                return
            }
            desktopActionQueue.enqueue {
                // 排到自己之前已经超时回过 504 了：这个动作不再执行
                guard !gate.isResumed else { return }
                gate.resume(with: await process(body))
            }
        }
    }

    /// 令牌不对就返回应该回的响应；通过返回 nil。
    private func authorize(_ authorization: String?) -> HTTPResponse? {
        guard let presented = DesktopMCPTokenStore.bearerToken(in: authorization) else {
            return .desktopRejection(
                statusCode: 401, reason: "Unauthorized", code: "unauthorized",
                message: "需要 Authorization: Bearer <token>，令牌在 ~/.stagebar/desktop-mcp.token"
            )
        }
        let expected: String
        do {
            expected = try tokens.loadOrCreate()
        } catch {
            Self.logger.error("desktop-mcp token unavailable: \(error.localizedDescription, privacy: .public)")
            return .desktopRejection(
                statusCode: 500, reason: "Internal Server Error", code: "token_unavailable",
                message: "读不到 ~/.stagebar/desktop-mcp.token：" + error.localizedDescription
            )
        }
        guard DesktopMCPTokenStore.matches(presented, expected) else {
            return .desktopRejection(
                statusCode: 401, reason: "Unauthorized", code: "unauthorized",
                message: "令牌不匹配（~/.stagebar/desktop-mcp.token）"
            )
        }
        return nil
    }

    /// 一个请求的出口：先到的那一方（鉴权失败 / 执行结果 / 超时计时）回响应，之后不再有任何输出。
    private final class ResponseGate: @unchecked Sendable {
        private let lock = NSLock()
        private var completion: (@Sendable (HTTPResponse) -> Void)?
        private var timer: Task<Void, Never>?

        init(_ completion: @escaping @Sendable (HTTPResponse) -> Void) {
            self.completion = completion
        }

        var isResumed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return completion == nil
        }

        /// 到点还没人回的话，回 `timeoutResponse`。
        func startTimer(after timeout: TimeInterval, _ timeoutResponse: @escaping @Sendable () -> HTTPResponse) {
            let task = Task<Void, Never>.detached(priority: .utility) { [self] in
                try? await Task.sleep(for: .seconds(timeout))
                resume(with: timeoutResponse())
            }
            lock.lock()
            // 计时任务启动之前别人已经回了：这个计时器不再需要
            if completion == nil {
                task.cancel()
            } else {
                timer = task
            }
            lock.unlock()
        }

        func resume(with response: HTTPResponse) {
            lock.lock()
            guard let completion else {
                lock.unlock()
                return
            }
            self.completion = nil
            let timer = self.timer
            self.timer = nil
            lock.unlock()
            timer?.cancel()
            completion(response)
        }
    }

    // MARK: JSON-RPC

    func process(body: Data, keepAlive: Bool) async -> HTTPResponse {
        switch AgentMCPServer.parseJSONRPCBody(body, keepAlive: keepAlive) {
        case .rejected(let response):
            return response
        case .single(let request):
            guard let response = await processObject(request) else {
                return .empty(202, reason: "Accepted", keepAlive: keepAlive)
            }
            return .json(200, reason: "OK", data: AgentMCPServer.serializeCompactJSON(response), keepAlive: keepAlive)
        case .batch(let items):
            // 批里的请求一个接一个执行（还是同一时刻只有一个桌面动作），响应顺序和请求一致
            var responses: [[String: Any]] = []
            for item in items {
                switch item {
                case .object(let request):
                    if let response = await processObject(request) {
                        responses.append(response)
                    }
                case .invalid:
                    responses.append(AgentMCPServer.jsonRPCError(
                        id: NSNull(), code: -32600, message: "Invalid Request: batch element must be an object"
                    ))
                }
            }
            if responses.isEmpty {
                return .empty(202, reason: "Accepted", keepAlive: keepAlive)
            }
            return .json(200, reason: "OK", data: AgentMCPServer.serializeCompactJSON(responses), keepAlive: keepAlive)
        }
    }

    /// 单个 JSON-RPC 对象 → 响应对象。通知（没有 id）不回。
    private func processObject(_ object: [String: Any]) async -> [String: Any]? {
        let hasID = object.keys.contains("id")
        guard let method = object["method"] as? String, !method.isEmpty else {
            return hasID ? AgentMCPServer.jsonRPCError(id: object["id"] ?? NSNull(), code: -32600, message: "Invalid Request: missing method") : nil
        }
        let params = object["params"] as? [String: Any] ?? [:]
        guard hasID else { return nil }
        let id: Any = object["id"] ?? NSNull()

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"] as? String
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.10.0"
            return AgentMCPServer.jsonRPCResult(id: id, result: [
                "protocolVersion": (requestedVersion == "2024-11-05") ? "2024-11-05" : "2025-03-26",
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": Self.serverName, "version": appVersion],
                "instructions": "StageBar 桌面感知（只读）。desktop_list_surfaces 列出可观察的本机窗口（已过滤幽灵窗口与隐私黑名单）；desktop_observe 读取某个窗口的无障碍控件摘要与截屏元信息。本阶段不提供点击和输入。surface_id 形如 macos:win:<窗口编号>；窗口矩形是 Quartz 顶左原点的逻辑坐标，副屏可能是负值；归一化坐标取 0 ~ 1000。"
            ])

        case "notifications/initialized", "ping":
            return AgentMCPServer.jsonRPCResult(id: id, result: [:])

        case "tools/list":
            return AgentMCPServer.jsonRPCResult(id: id, result: ["tools": Self.toolDefinitions])

        case "tools/call":
            guard let toolName = params["name"] as? String, !toolName.isEmpty else {
                return AgentMCPServer.jsonRPCError(id: id, code: -32602, message: "Invalid params: tools/call missing required field 'name'")
            }
            // 规范：工具不存在属于请求本身不合法，回 JSON-RPC 错误，而不是一条 isError 的工具结果
            guard Self.toolDefinitions.contains(where: { ($0["name"] as? String) == toolName }) else {
                return AgentMCPServer.jsonRPCError(id: id, code: -32602, message: "Unknown tool: \(toolName)")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            return AgentMCPServer.jsonRPCResult(id: id, result: await callTool(name: toolName, arguments: arguments))

        default:
            return AgentMCPServer.jsonRPCError(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: 工具

    static let toolDefinitions: [[String: Any]] = [
        [
            "name": "desktop_list_surfaces",
            "description": "列出当前可观察的本机窗口（已过滤幽灵窗口与隐私黑名单，如钥匙串访问、密码管理器、系统设置、StageBar 自身）。按前后顺序返回，最前面的窗口在前；is_on_current_space 标明是否在当前桌面。",
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [:],
                "required": []
            ]
        ],
        [
            "name": "desktop_observe",
            "description": "观察一个窗口：返回它的状态、无障碍树里的可交互控件摘要（默认前 60 个；密码框不出现在清单里）以及一次真实截屏的元信息（pixel_size / logical_bounds / jpeg_bytes，不返回图片本身）。窗口被别的窗口挡住时照样能截。",
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "surface_id": ["type": "string", "description": "窗口 ID，形如 macos:win:12345（来自 desktop_list_surfaces）"],
                    "include_ax_tree": ["type": "boolean", "description": "可选，默认 true：读取无障碍树里的可交互控件摘要（需要 StageBar 有辅助功能权限）"],
                    "include_screenshot_meta": ["type": "boolean", "description": "可选，默认 false：截一次屏并返回尺寸元信息（需要 StageBar 有屏幕录制权限）"],
                    "ax_limit": ["type": "integer", "description": "可选，无障碍控件摘要最多返回几个，默认 60，上限 200"]
                ],
                "required": ["surface_id"]
            ]
        ]
    ]

    func callTool(name: String, arguments: [String: Any]) async -> [String: Any] {
        do {
            let payload: [String: Any]
            switch name {
            case "desktop_list_surfaces":
                let surfaces = try await backend.listSurfaces()
                payload = [
                    "count": surfaces.count,
                    "surfaces": surfaces.map(\.jsonObject)
                ]
            case "desktop_observe":
                payload = try await observe(arguments)
            default:
                // 到不了这里：未知工具在 JSON-RPC 层已经按规范回错误
                return Self.toolError(DesktopSurfaceError.observeFailed("未知工具：\(name)"))
            }
            let text = AgentMCPServer.serializePrettyJSONString(payload)
            return [
                "content": [
                    ["type": "text", "text": text]
                ],
                "isError": false
            ]
        } catch let error as DesktopSurfaceError {
            return Self.toolError(error)
        } catch {
            return Self.toolError(DesktopSurfaceError.observeFailed(error.localizedDescription))
        }
    }

    private func listSurface(_ surfaceID: String) async throws -> DesktopSurfaceInfo {
        // 先列一遍：窗口不在了（或本来就在黑名单里）就整次调用报错，不做任何读取
        guard let surface = try await backend.listSurfaces().first(where: { $0.id == surfaceID }) else {
            throw DesktopSurfaceError.surfaceNotFound(surfaceID)
        }
        return surface
    }

    private func observe(_ arguments: [String: Any]) async throws -> [String: Any] {
        guard let rawID = arguments["surface_id"] as? String,
              !rawID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DesktopSurfaceError.invalidArgument("缺少必填参数：surface_id")
        }
        let surfaceID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        let surface = try await listSurface(surfaceID)
        var payload: [String: Any] = ["surface": surface.jsonObject]

        // 可选值不直接进 JSON 字典：`JSONSerialization` 遇到它抛的是 Objective-C 异常，`try?` 拦不住，进程直接退
        if Self.optionalBool("include_ax_tree", in: arguments) ?? true {
            let limit = Self.clampedAXLimit(Self.optionalInt("ax_limit", in: arguments) ?? Self.defaultAXLimit)
            do {
                let summary = try await backend.semanticSummary(surfaceID: surfaceID, limit: limit)
                var ax: [String: Any] = [
                    "elements": summary.elements,
                    "count": summary.elements.count,
                    "limit": limit,
                    "truncated": summary.truncated,
                    // 走访过的节点里有密码框。这一段摘要里没有它，但窗口截图里可能有
                    "contains_secure_field": summary.containsSecureField,
                    "visited_nodes": summary.visitedNodes
                ]
                if let windowMatch = summary.windowMatch {
                    ax["window_match"] = windowMatch
                }
                payload["ax"] = ax
            } catch {
                payload["ax"] = ["elements": [], "count": 0, "error": Self.errorObject(error)]
            }
        }

        if Self.optionalBool("include_screenshot_meta", in: arguments) ?? false {
            do {
                let frame = try await backend.capture(surfaceID: surfaceID, maxLongEdge: Self.maxCaptureLongEdge)
                payload["screenshot"] = [
                    "pixel_size": frame.pixelSize.jsonObject,
                    "logical_bounds": frame.logicalBounds.jsonObject,
                    "jpeg_bytes": frame.jpegData.count,
                    "captured_at": frame.capturedAt.timeIntervalSince1970
                ]
            } catch {
                payload["screenshot"] = ["error": Self.errorObject(error)]
            }
        }
        return payload
    }

    /// 工具出错时的结果：文本是一段 JSON，调用方按 `error.code` 处理。
    static func toolError(_ error: DesktopSurfaceError) -> [String: Any] {
        [
            "content": [
                ["type": "text", "text": String(data: AgentMCPServer.serializeCompactJSON(["error": error.jsonObject]), encoding: .utf8) ?? "{}"]
            ],
            "isError": true
        ]
    }

    private static func errorObject(_ error: Error) -> [String: String] {
        (error as? DesktopSurfaceError)?.jsonObject
            ?? DesktopSurfaceError.observeFailed(error.localizedDescription).jsonObject
    }

    static func clampedAXLimit(_ limit: Int) -> Int {
        min(max(limit, 1), DesktopSurfaceLimits.maximumSemanticElements)
    }

    private static func optionalBool(_ key: String, in arguments: [String: Any]) -> Bool? {
        if let value = arguments[key] as? Bool { return value }
        return (arguments[key] as? NSNumber)?.boolValue
    }

    private static func optionalInt(_ key: String, in arguments: [String: Any]) -> Int? {
        if let value = arguments[key] as? Int { return value }
        return (arguments[key] as? NSNumber)?.intValue
    }
}

// MARK: - 接进 AgentMCPServer

extension AgentMCPServer {
    /// `/desktop-mcp` 一律走这里（可能要等几秒）；`/mcp` 的无头派发工具（`dispatch_task` / `cancel_dispatch`）
    /// 也走异步路径以避免阻塞 `serverQueue`（ACP 子进程握手期间可能反过来连本机 `/mcp`）；其余返回 nil，走同步快速路径。
    func deferredWork(for request: HTTPRequest) -> DeferredHTTPWork? {
        if request.pathWithoutQuery != DesktopMCPService.path {
            return deferredCollaborationMCPWork(for: request)
        }
        let keepAlive = request.shouldKeepAlive
        // 跨站 / Host / Content-Type 的筛查和别的路径一样，只看请求头，立刻回
        if let rejection = Self.rejection(for: request) {
            return { completion in completion(Self.rejectionResponse(for: rejection)) }
        }
        guard let desktop = desktopMCP, desktop.isEnabledNow else {
            return { completion in
                completion(.desktopRejection(
                    statusCode: 403, reason: "Forbidden", code: "desktop_mcp_disabled",
                    message: "/desktop-mcp 没有打开", keepAlive: keepAlive
                ))
            }
        }
        let method = request.method
        let body = request.body
        let authorization = request.headers["authorization"]
        return { [weak desktop] completion in
            guard let desktop else {
                completion(.empty(503, reason: "Service Unavailable", keepAlive: false))
                return
            }
            desktop.handle(
                method: method, body: body, authorization: authorization, keepAlive: keepAlive,
                process: { [weak desktop] body in
                    await desktop?.process(body: body, keepAlive: keepAlive)
                        ?? .empty(503, reason: "Service Unavailable", keepAlive: false)
                },
                completion: completion
            )
        }
    }
}

extension HTTPResponse {
    /// `/desktop-mcp` 在 HTTP 层的拒绝响应（开关关闭 / 鉴权失败 / 令牌不可用 / 超时）。
    /// 形状和这台服务器别的 HTTP 层拒绝一致：JSON-RPC 错误对象，机器可读的码放在 `error.data.code`。
    static let desktopRejectionRPCCode = -32002
    static let desktopTimeoutCode = "desktop_request_timeout"

    static func desktopRejection(
        statusCode: Int, reason: String, code: String, message: String, keepAlive: Bool = false
    ) -> HTTPResponse {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": NSNull(),
            "error": [
                "code": desktopRejectionRPCCode,
                "message": message,
                "data": ["code": code]
            ] as [String: Any]
        ]
        var response = HTTPResponse.json(
            statusCode,
            reason: reason,
            data: AgentMCPServer.serializeCompactJSON(payload),
            keepAlive: keepAlive
        )
        if statusCode == 401 {
            response.additionalHeaders["WWW-Authenticate"] = "Bearer realm=\"stagebar-desktop-mcp\""
        }
        return response
    }
}
