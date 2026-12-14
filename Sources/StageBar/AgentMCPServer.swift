import Foundation
import Network

// MARK: - HTTP Framing (防拆包 / 防粘包 / Keep-Alive / Chunked)

struct HTTPRequest: Equatable, Sendable {
    let method: String
    let path: String
    let httpVersion: String
    let headers: [String: String]
    let body: Data

    var pathWithoutQuery: String {
        if let qIdx = path.firstIndex(of: "?") {
            return String(path[..<qIdx])
        }
        return path
    }

    var shouldKeepAlive: Bool {
        let conn = headers["connection"]?.lowercased() ?? ""
        if conn.contains("close") { return false }
        if httpVersion == "HTTP/1.0" {
            return conn.contains("keep-alive")
        }
        return true
    }
}

struct HTTPResponse: Sendable {
    let statusCode: Int
    let reasonPhrase: String
    let contentType: String?
    let body: Data
    let keepAlive: Bool
    /// 个别路径才需要的响应头（如 `/desktop-mcp` 的 401 要带 `WWW-Authenticate`）
    var additionalHeaders: [String: String] = [:]

    static func json(_ statusCode: Int, reason: String = "OK", data: Data, keepAlive: Bool) -> HTTPResponse {
        HTTPResponse(
            statusCode: statusCode,
            reasonPhrase: reason,
            contentType: "application/json; charset=utf-8",
            body: data,
            keepAlive: keepAlive
        )
    }

    static func empty(_ statusCode: Int, reason: String, keepAlive: Bool) -> HTTPResponse {
        HTTPResponse(
            statusCode: statusCode,
            reasonPhrase: reason,
            contentType: nil,
            body: Data(),
            keepAlive: keepAlive
        )
    }

    func serialized() -> Data {
        var header = "HTTP/1.1 \(statusCode) \(reasonPhrase)\r\n"
        if let contentType {
            header += "Content-Type: \(contentType)\r\n"
        }
        for (name, value) in additionalHeaders.sorted(by: { $0.key < $1.key }) {
            header += "\(name): \(value)\r\n"
        }
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n"
        header += "Cache-Control: no-store\r\n"
        header += "\r\n"

        var output = Data(header.utf8)
        output.append(body)
        return output
    }
}

/// 可能耗时好几秒的请求：执行体在任意队列上把 `completion` 恰好调用一次。
typealias DeferredHTTPWork = (_ completion: @escaping @Sendable (HTTPResponse) -> Void) -> Void

struct HTTPRequestFramer: Sendable {
    enum ParseResult: Equatable, Sendable {
        case incomplete
        case request(HTTPRequest)
        case error(statusCode: Int, reason: String)
    }

    private static let crlf2 = Data([0x0D, 0x0A, 0x0D, 0x0A])
    private static let crlf = Data([0x0D, 0x0A])
    private static let maxHeaderBytes = 64 * 1024
    /// 块长度行（一串十六进制 + 可选扩展）正常只有几十个字节。
    private static let maxChunkLineBytes = 1024
    /// 最后一个块之后的 trailer 部分的上限。
    private static let maxTrailerBytes = 16 * 1024

    let maxBodyBytes: Int
    private(set) var buffer = Data()

    init(maxBodyBytes: Int = 4 * 1024 * 1024) {
        self.maxBodyBytes = maxBodyBytes
    }

    mutating func append(_ chunk: Data) {
        buffer.append(chunk)
    }

    mutating func nextRequest() -> ParseResult {
        guard !buffer.isEmpty else { return .incomplete }

        guard let headerEndRange = buffer.range(of: Self.crlf2) else {
            if buffer.count > Self.maxHeaderBytes {
                buffer.removeAll(keepingCapacity: false)
                return .error(statusCode: 431, reason: "Request Header Fields Too Large")
            }
            return .incomplete
        }

        let headerData = buffer.subdata(in: buffer.startIndex..<headerEndRange.lowerBound)
        if headerData.count > Self.maxHeaderBytes {
            buffer.removeAll(keepingCapacity: false)
            return .error(statusCode: 431, reason: "Request Header Fields Too Large")
        }

        guard let headerString = String(data: headerData, encoding: .utf8) else {
            buffer.removeAll(keepingCapacity: false)
            return .error(statusCode: 400, reason: "Bad Request")
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            buffer.removeAll(keepingCapacity: false)
            return .error(statusCode: 400, reason: "Bad Request")
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3 else {
            buffer.removeAll(keepingCapacity: false)
            return .error(statusCode: 400, reason: "Bad Request")
        }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])
        let version = String(parts[2]).uppercased()
        guard version.hasPrefix("HTTP/") else {
            buffer.removeAll(keepingCapacity: false)
            return .error(statusCode: 400, reason: "Bad Request")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let colonIdx = line.firstIndex(of: ":") else {
                buffer.removeAll(keepingCapacity: false)
                return .error(statusCode: 400, reason: "Bad Request")
            }
            let key = line[..<colonIdx].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[key] {
                headers[key] = "\(existing), \(val)"
            } else {
                headers[key] = val
            }
        }

        let bodyStart = headerEndRange.upperBound

        if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            switch decodeChunkedBody(startingAt: bodyStart) {
            case .incomplete:
                return .incomplete
            case .error(let code, let reason):
                buffer.removeAll(keepingCapacity: false)
                return .error(statusCode: code, reason: reason)
            case .complete(let body, let consumedEnd):
                buffer.removeSubrange(buffer.startIndex..<consumedEnd)
                return .request(HTTPRequest(
                    method: method,
                    path: path,
                    httpVersion: version,
                    headers: headers,
                    body: body
                ))
            }
        }

        let contentLength: Int
        if let rawCL = headers["content-length"] {
            let trimmedCL = rawCL.trimmingCharacters(in: .whitespaces)
            guard let parsed = Int(trimmedCL), parsed >= 0 else {
                buffer.removeAll(keepingCapacity: false)
                return .error(statusCode: 400, reason: "Bad Request")
            }
            if parsed > maxBodyBytes {
                buffer.removeAll(keepingCapacity: false)
                return .error(statusCode: 413, reason: "Payload Too Large")
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        let availableBodyBytes = buffer.endIndex - bodyStart
        guard availableBodyBytes >= contentLength else {
            return .incomplete
        }

        let bodyEnd = bodyStart + contentLength
        let body = contentLength > 0 ? buffer.subdata(in: bodyStart..<bodyEnd) : Data()
        buffer.removeSubrange(buffer.startIndex..<bodyEnd)

        return .request(HTTPRequest(
            method: method,
            path: path,
            httpVersion: version,
            headers: headers,
            body: body
        ))
    }

    private enum ChunkedDecodeResult {
        case incomplete
        case complete(body: Data, consumedEnd: Data.Index)
        case error(statusCode: Int, reason: String)
    }

    private func decodeChunkedBody(startingAt start: Data.Index) -> ChunkedDecodeResult {
        var cursor = start
        var decoded = Data()

        while true {
            guard let sizeLineEnd = buffer.range(of: Self.crlf, in: cursor..<buffer.endIndex) else {
                // 请求体上限管不到「还没解码的原始字节」：块长度行迟迟不来换行就是在灌垃圾，缓冲不能一直涨
                if buffer.endIndex - cursor > Self.maxChunkLineBytes {
                    return .error(statusCode: 400, reason: "Bad Request")
                }
                return .incomplete
            }
            let sizeLineData = buffer.subdata(in: cursor..<sizeLineEnd.lowerBound)
            guard let sizeLineStr = String(data: sizeLineData, encoding: .ascii) else {
                return .error(statusCode: 400, reason: "Bad Request")
            }
            let hexPart = sizeLineStr.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            let isHexDigits = !hexPart.isEmpty && hexPart.utf8.allSatisfy { b in
                (0x30...0x39).contains(b) || (0x41...0x46).contains(b) || (0x61...0x66).contains(b)
            }
            guard isHexDigits, let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                return .error(statusCode: 400, reason: "Bad Request")
            }

            cursor = sizeLineEnd.upperBound

            if chunkSize == 0 {
                // Consume trailers until empty line (\r\n)
                let trailersStart = cursor
                while true {
                    if buffer.endIndex - trailersStart > Self.maxTrailerBytes {
                        return .error(statusCode: 400, reason: "Bad Request")
                    }
                    guard let trailerLineEnd = buffer.range(of: Self.crlf, in: cursor..<buffer.endIndex) else {
                        return .incomplete
                    }
                    let isEmptyLine = (trailerLineEnd.lowerBound == cursor)
                    cursor = trailerLineEnd.upperBound
                    if isEmptyLine {
                        return .complete(body: decoded, consumedEnd: cursor)
                    }
                }
            }

            if chunkSize > maxBodyBytes - decoded.count {
                return .error(statusCode: 413, reason: "Payload Too Large")
            }

            // Need chunkSize bytes + trailing \r\n
            guard buffer.endIndex - cursor >= chunkSize + 2 else {
                return .incomplete
            }
            let chunkEnd = cursor + chunkSize
            guard buffer[chunkEnd] == 0x0D && buffer[chunkEnd + 1] == 0x0A else {
                return .error(statusCode: 400, reason: "Bad Request")
            }
            decoded.append(buffer.subdata(in: cursor..<chunkEnd))
            cursor = chunkEnd + 2
        }
    }
}

// MARK: - Local MCP HTTP Server (127.0.0.1 only)

final class AgentMCPServer: @unchecked Sendable {
    static let defaultPort = 18421
    static let supportedProtocolVersions = ["2025-03-26", "2024-11-05"]

    static let defaultBridgeScriptURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".stagebar", isDirectory: true)
            .appendingPathComponent("bin", isDirectory: true)
            .appendingPathComponent("stagebar-mcp-bridge.sh", isDirectory: false)
    }()

    let mailStore: AgentMailStore
    let bridgeScriptURL: URL?
    /// `/desktop-mcp`（默认 nil：这条路等同于开关关闭，回 403）。
    let desktopMCP: DesktopMCPService?
    /// Phase 2/3 统一任务派发路由器（`dispatch_task` / `cancel_dispatch`）。默认 nil。
    let dispatchRouter: (any TaskDispatchRouting)?
    /// 统一物理 Agent 注册表（供 `verify_agent` 连通性验证使用；未显式传入时自动从 `TaskDispatchRouter` 获取）。
    let agentRegistry: AgentRegistry?
    /// 启动项目角色实例回调（供 `start_project_roles` 工具在主线程拉起项目 ACP 会话或桌面应用）。默认 nil。
    let projectRoleStarter: (@Sendable (StartProjectRolesRequest, @escaping @Sendable (Result<StartProjectRolesResult, Error>) -> Void) -> Void)?

    var resolvedAgentRegistry: AgentRegistry? {
        agentRegistry ?? (dispatchRouter as? TaskDispatchRouter)?.registry
    }
    /// 异步请求在连接上最多等多久。比 `DesktopMCPService.requestTimeout` 留出余量：服务自己先超时回 504，
    /// 这里只是执行体压根不回调时的兜底。
    var deferredRequestTimeout: TimeInterval = 30

    private let serverQueue = DispatchQueue(label: "com.stagebar.agentmcp.server", qos: .userInitiated)
    /// 用来判断「现在是不是正跑在 serverQueue 上」，见 `stop()`。
    private let serverQueueKey = DispatchSpecificKey<Bool>()
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: ConnectionHandler] = [:]
    /// 当前正在 `serverQueue` 上处理的 HTTP 连接客户端端口与握手客户端标识（供 `OwnerAppResolver` 精准识别宿主桌面软件）。
    private var currentCallerClientPort: UInt16?
    private var lastClientInfoByPort: [UInt16: String] = [:]
    private var _status: AgentMCPServerStatus = .stopped
    private var _boundPort: Int = AgentMCPServer.defaultPort
    private var _onStatusChanged: (@Sendable (AgentMCPServerStatus) -> Void)?

    var status: AgentMCPServerStatus {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _status
    }

    var boundPort: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _boundPort
    }

    var onStatusChanged: (@Sendable (AgentMCPServerStatus) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onStatusChanged
        }
        set {
            stateLock.lock()
            _onStatusChanged = newValue
            stateLock.unlock()
        }
    }

    init(
        mailStore: AgentMailStore,
        bridgeScriptURL: URL? = AgentMCPServer.defaultBridgeScriptURL,
        desktopMCP: DesktopMCPService? = nil,
        dispatchRouter: (any TaskDispatchRouting)? = nil,
        agentRegistry: AgentRegistry? = nil,
        projectRoleStarter: (@Sendable (StartProjectRolesRequest, @escaping @Sendable (Result<StartProjectRolesResult, Error>) -> Void) -> Void)? = nil
    ) {
        self.mailStore = mailStore
        self.bridgeScriptURL = bridgeScriptURL
        self.desktopMCP = desktopMCP
        self.dispatchRouter = dispatchRouter
        self.agentRegistry = agentRegistry
        self.projectRoleStarter = projectRoleStarter
        serverQueue.setSpecific(key: serverQueueKey, value: true)
    }

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    func start(port: Int) {
        serverQueue.async { [weak self] in
            self?.startLocked(port: port)
        }
    }

    func stop() {
        // 回调都在 serverQueue 上执行，并且会在执行期间临时持有 self（`guard let self`）。最后一个外部引用
        // 恰好在这段时间被放掉时，deinit 就发生在 serverQueue 上并从这里调 stop()——这时再对同一个队列 sync
        // 会被 libdispatch 判定为 bug 直接 abort（不是静默等待）。所以已经在队列上就直接执行。
        if DispatchQueue.getSpecific(key: serverQueueKey) == true {
            stopLocked()
            return
        }
        serverQueue.sync {
            stopLocked()
        }
    }

    private func startLocked(port: Int) {
        stopLocked()

        guard port == 0 || (port >= 1024 && port <= 65535) else {
            updateStatus(.failed("端口无效（需在 1024 ~ 65535 之间）"))
            return
        }

        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else if let valid = NWEndpoint.Port(rawValue: UInt16(port)) {
            nwPort = valid
        } else {
            updateStatus(.failed("端口无效：\(port)"))
            return
        }

        updateStatus(.starting)

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // 严格仅绑定本机回环 127.0.0.1，绝不监听 0.0.0.0 或对外暴露
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: nwPort
        )

        do {
            let newListener = try NWListener(using: parameters)
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                guard let self, let newListener, self.listener === newListener else { return }
                switch state {
                case .ready:
                    let actualPort = Int(newListener.port?.rawValue ?? UInt16(port))
                    self.stateLock.lock()
                    self._boundPort = actualPort
                    self.stateLock.unlock()
                    if let scriptURL = self.bridgeScriptURL {
                        _ = try? Self.writeBridgeScript(port: actualPort, to: scriptURL)
                    }
                    // 桌面感知开关打开时，现在就把令牌文件备好（不存在的话生成）
                    if let desktop = self.desktopMCP, desktop.isEnabledNow {
                        desktop.prepareToken()
                    }
                    self.updateStatus(.running(port: actualPort))
                case .failed(let error):
                    self.listener = nil
                    newListener.stateUpdateHandler = nil
                    newListener.newConnectionHandler = nil
                    newListener.cancel()
                    self.updateStatus(.failed(error.localizedDescription))
                case .waiting(let error):
                    // 端口被占用时 listener 会停在 waiting。不取消的话它一直留着，之后若有网络变化事件还可能
                    // 自己转成就绪、把「失败」翻成「运行中」；要重试就显式再 start。
                    // 进到这个分支时上面的守卫已保证 self.listener === newListener，先清掉它：下面 cancel 引起的
                    // .cancelled 才会被守卫挡下，失败原因不会被盖成「已停止」。
                    self.listener = nil
                    newListener.stateUpdateHandler = nil
                    newListener.newConnectionHandler = nil
                    newListener.cancel()
                    self.updateStatus(.failed(error.localizedDescription))
                case .cancelled:
                    self.updateStatus(.stopped)
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                self.acceptConnectionLocked(connection)
            }

            self.listener = newListener
            newListener.start(queue: serverQueue)
        } catch {
            updateStatus(.failed(error.localizedDescription))
        }
    }

    private func stopLocked() {
        if let existing = listener {
            existing.stateUpdateHandler = nil
            existing.newConnectionHandler = nil
            existing.cancel()
            listener = nil
        }
        let handlers = Array(activeConnections.values)
        activeConnections.removeAll()
        for handler in handlers {
            handler.cancel()
        }
        updateStatus(.stopped)
    }

    private func acceptConnectionLocked(_ connection: NWConnection) {
        let remotePort: UInt16? = {
            if case .hostPort(_, let port) = connection.endpoint {
                return port.rawValue
            }
            return nil
        }()
        let handler = ConnectionHandler(
            connection: connection,
            queue: serverQueue,
            requestHandler: { [weak self] request in
                guard let self else {
                    return HTTPResponse.empty(503, reason: "Service Unavailable", keepAlive: false)
                }
                self.currentCallerClientPort = remotePort
                defer { self.currentCallerClientPort = nil }
                return self.handleHTTPRequest(request)
            },
            deferredRequest: { [weak self] request in
                // 回调怎么绕回这条队列由 ConnectionHandler 负责（见 beginDeferred），这里只管路由
                self?.deferredWork(for: request)
            },
            deferredTimeout: deferredRequestTimeout,
            onClose: { [weak self] id in
                if let remotePort {
                    self?.lastClientInfoByPort.removeValue(forKey: remotePort)
                }
                self?.activeConnections.removeValue(forKey: id)
            }
        )
        activeConnections[handler.id] = handler
        handler.start()
    }

    /// 按当前 MCP HTTP 连接端口与进程树反查调用方的桌面宿主应用 Bundle ID（StageBar 自身拉起的 ACP 子进程自动排除返回 nil）。
    func resolveCurrentCallerOwnerBundleID(explicitBundleID: String? = nil) -> String? {
        let serverPort = boundPort > 0 ? UInt16(boundPort) : nil
        let clientName = currentCallerClientPort.flatMap { lastClientInfoByPort[$0] }
        return OwnerAppResolver.resolveOwnerBundleID(
            clientPort: currentCallerClientPort,
            serverPort: serverPort,
            explicitBundleID: explicitBundleID,
            clientInfoName: clientName
        )
    }

    /// 客户端发完了（半关闭）之后能不能马上关连接：待发送的响应都发完了，而且没有在途的异步请求。
    ///
    /// 在途的异步请求回来之前不读连接，所以「关闭」一般是请求回完之后才看到的；数据和关闭信号同一次读取
    /// 一起到的话会先走到这里——这时必须等，否则响应还没回来连接就关了。
    static func mayCloseAfterPeerFinished(pendingSends: Int, deferredTicket: UInt64) -> Bool {
        pendingSends == 0 && deferredTicket == 0
    }

    private func updateStatus(_ newStatus: AgentMCPServerStatus) {
        stateLock.lock()
        let changed = (_status != newStatus)
        _status = newStatus
        let callback = _onStatusChanged
        stateLock.unlock()

        if changed {
            callback?(newStatus)
        }
    }

    // MARK: - HTTP Routing

    func handleHTTPRequest(_ request: HTTPRequest) -> HTTPResponse {
        let path = request.pathWithoutQuery
        let keepAlive = request.shouldKeepAlive

        if let rejection = Self.rejection(for: request) {
            return Self.rejectionResponse(for: rejection)
        }

        switch (request.method, path) {
        case ("GET", "/health"):
            let payload: [String: Any] = [
                "status": "ok",
                "service": "stagebar-agent-mail",
                "port": boundPort,
                "protocolVersions": Self.supportedProtocolVersions
            ]
            let data = Self.serializeCompactJSON(payload)
            return .json(200, reason: "OK", data: data, keepAlive: keepAlive)

        case ("POST", "/mcp"):
            return handleMCPPost(body: request.body, keepAlive: keepAlive)

        case ("DELETE", "/mcp"):
            return .empty(204, reason: "No Content", keepAlive: keepAlive)

        case ("GET", "/mcp"):
            // MCP Streamable HTTP 规范：不提供 SSE 流时返回 405 Method Not Allowed
            return .empty(405, reason: "Method Not Allowed", keepAlive: keepAlive)

        case (_, "/mcp"), (_, "/health"):
            return .empty(405, reason: "Method Not Allowed", keepAlive: keepAlive)

        case (_, DesktopMCPService.path):
            // 这条路径一律走 `deferredWork`（可能要等几秒）。同步入口只会在被直接调用时碰到：
            // 不在 serverQueue 上做任何桌面工作，也不做鉴权（那要读令牌文件）。
            return .empty(501, reason: "Not Implemented", keepAlive: false)

        default:
            let errPayload: [String: Any] = ["error": "Not Found", "path": path]
            return .json(404, reason: "Not Found", data: Self.serializeCompactJSON(errPayload), keepAlive: keepAlive)
        }
    }

    static func rejectionResponse(for rejection: (statusCode: Int, reasonPhrase: String, message: String)) -> HTTPResponse {
        let err = Self.jsonRPCError(id: NSNull(), code: -32001, message: rejection.message)
        return .json(rejection.statusCode, reason: rejection.reasonPhrase, data: Self.serializeCompactJSON(err), keepAlive: false)
    }

    // MARK: - Request Screening

    /// 哪些请求一律不受理。MCP 的 Streamable HTTP 规范要求服务端**必须**校验 `Origin`，只绑回环地址并不够：
    ///
    /// - 带 `Origin` 或浏览器 Fetch Metadata（`Sec-Fetch-Site`）的请求来自网页。浏览器对 `text/plain` 这类「简单请求」
    ///   不发预检，任何网页都能把一条 `send_mail` / `dispatch_task` 直接送到本机端口——这等于一条现成的指令注入通道；
    /// - 带非回环 `Referer` 的请求同样来自外部网页；
    /// - `Host` 不是本机回环：DNS 重绑定之后，网页把本机服务当成自己的同源资源，连响应都能读走；
    /// - `POST /mcp`、`POST /desktop-mcp` 不是 `application/json`：MCP 客户端和桥接脚本都发 JSON，别的内容类型没有理由放进来。
    static func rejection(for request: HTTPRequest) -> (statusCode: Int, reasonPhrase: String, message: String)? {
        if request.headers["origin"] != nil {
            return (403, "Forbidden", "Rejected: requests carrying an Origin header (web pages) are not allowed")
        }
        if request.headers["sec-fetch-site"] != nil {
            return (403, "Forbidden", "Rejected: browser Fetch Metadata header (Sec-Fetch-Site) is not allowed")
        }
        if let referer = request.headers["referer"], !isLoopbackReferer(referer) {
            return (403, "Forbidden", "Rejected: non-loopback Referer header is not allowed")
        }
        guard let host = request.headers["host"], isLoopbackHost(host) else {
            return (403, "Forbidden", "Rejected: Host header must be 127.0.0.1 or localhost")
        }
        let path = request.pathWithoutQuery
        if request.method == "POST", path == "/mcp" || path == DesktopMCPService.path,
           !isJSONContentType(request.headers["content-type"]) {
            return (415, "Unsupported Media Type", "Rejected: Content-Type must be application/json")
        }
        return nil
    }

    /// 仅当 `Referer` 指向 `http(s)://127.0.0.1[:port]/...` 或 `http(s)://localhost[:port]/...`（且不含 userinfo）时视为本机回环。
    static func isLoopbackReferer(_ header: String) -> Bool {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" else {
            return false
        }
        return true
    }

    /// `Host` 只认 `127.0.0.1` 或 `localhost`（可带端口，不区分大小写）。
    /// 只接受 `127.0.0.1` / `localhost`，后面至多跟一个 `:端口`（1 ~ 5 位数字）。
    /// 端口必须整段校验：按「最后一个冒号」切开就等于放行了 `127.0.0.1:18421, evil.example` 这种值。
    static func isLoopbackHost(_ header: String) -> Bool {
        let host = header.trimmingCharacters(in: .whitespaces).lowercased()
        let parts = host.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return false }
        guard parts[0] == "127.0.0.1" || parts[0] == "localhost" else { return false }
        if parts.count == 2 {
            let port = parts[1]
            let isDigits = (1...5).contains(port.count) && port.utf8.allSatisfy { (0x30...0x39).contains($0) }
            guard isDigits, let value = Int(port), (1...65535).contains(value) else { return false }
        }
        return true
    }

    static func isJSONContentType(_ value: String?) -> Bool {
        guard let value else { return false }
        let mediaType = value.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return mediaType == "application/json"
    }

    // MARK: - MCP JSON-RPC 2.0 Dispatcher

    private func handleMCPPost(body: Data, keepAlive: Bool) -> HTTPResponse {
        let responses: [[String: Any]]
        switch Self.parseJSONRPCBody(body, keepAlive: keepAlive) {
        case .rejected(let response):
            return response
        case .single(let requestDict):
            guard let response = processJSONRPCObject(requestDict) else {
                return .empty(202, reason: "Accepted", keepAlive: keepAlive)
            }
            return .json(200, reason: "OK", data: Self.serializeCompactJSON(response), keepAlive: keepAlive)
        case .batch(let items):
            responses = items.map { item in
                switch item {
                case .object(let dict):
                    return processJSONRPCObject(dict)
                case .invalid:
                    return Self.jsonRPCError(id: NSNull(), code: -32600, message: "Invalid Request: batch element must be an object")
                }
            }.compactMap { $0 }
        }
        if responses.isEmpty {
            return .empty(202, reason: "Accepted", keepAlive: keepAlive)
        }
        return .json(200, reason: "OK", data: Self.serializeCompactJSON(responses), keepAlive: keepAlive)
    }

    enum JSONRPCBatchItem {
        case object([String: Any])
        case invalid
    }

    enum JSONRPCBodyParse {
        /// 请求体不合法，带上该回的响应
        case rejected(HTTPResponse)
        case batch([JSONRPCBatchItem])
        case single([String: Any])
    }

    /// 请求体的 JSON 解析与形状校验（`/mcp` 与 `/desktop-mcp` 共用）。解析不了时直接给出该回的响应。
    static func parseJSONRPCBody(_ body: Data, keepAlive: Bool) -> JSONRPCBodyParse {
        func rejected(code: Int, _ message: String) -> JSONRPCBodyParse {
            let data = Self.serializeCompactJSON(Self.jsonRPCError(id: NSNull(), code: code, message: message))
            return .rejected(.json(400, reason: "Bad Request", data: data, keepAlive: keepAlive))
        }
        guard !body.isEmpty else {
            return rejected(code: -32700, "Parse error: empty request body")
        }
        let parsedObject: Any
        do {
            parsedObject = try JSONSerialization.jsonObject(with: body, options: [])
        } catch {
            return rejected(code: -32700, "Parse error: invalid JSON (\(error.localizedDescription))")
        }
        // 支持 JSON-RPC 2.0 Batch 请求；不是对象的元素原位记下来，响应里各回一个错误
        if let batch = parsedObject as? [Any] {
            guard !batch.isEmpty else {
                return rejected(code: -32600, "Invalid Request: empty batch")
            }
            return .batch(batch.map { element in
                (element as? [String: Any]).map(JSONRPCBatchItem.object) ?? .invalid
            })
        }
        guard let requestDict = parsedObject as? [String: Any] else {
            return rejected(code: -32600, "Invalid Request: expected JSON object")
        }
        return .single(requestDict)
    }

    func processJSONRPCObject(_ obj: [String: Any]) -> [String: Any]? {
        let hasID = obj.keys.contains("id")
        let idValue: Any = obj["id"] ?? NSNull()

        guard let method = obj["method"] as? String, !method.isEmpty else {
            return hasID ? Self.jsonRPCError(id: idValue, code: -32600, message: "Invalid Request: missing method") : nil
        }

        let params = obj["params"] as? [String: Any] ?? [:]

        // JSON-RPC Notification（无 id）：如 notifications/initialized、notifications/cancelled
        if !hasID {
            return nil
        }

        switch method {
        case "initialize":
            if let port = currentCallerClientPort,
               let clientInfo = params["clientInfo"] as? [String: Any],
               let clientName = (clientInfo["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !clientName.isEmpty {
                lastClientInfoByPort[port] = clientName
            }
            let requestedVersion = params["protocolVersion"] as? String
            let negotiatedVersion = (requestedVersion == "2024-11-05") ? "2024-11-05" : "2025-03-26"
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.10.0"
            let result: [String: Any] = [
                "protocolVersion": negotiatedVersion,
                "capabilities": [
                    "tools": [
                        "listChanged": false
                    ],
                    "prompts": [
                        "listChanged": false
                    ]
                ],
                "serverInfo": [
                    "name": "stagebar-agent-mail",
                    "version": appVersion
                ],
                "instructions": "StageBar 本地多项目共享时序邮局。先调用 register_session(project, role) 注册角色并获取未读邮件；用 send_mail 跨角色或给 self 发信；用 check_inbox / read_thread 查收并读取完整时序（返回的是最新的若干封，truncated 为真表示还有更早的邮件）；处理完成后用 ack_mail(message_id, status, project, role) 标记已读或结单——只有收件角色能确认自己的邮件。"
                    + "多 Agent 协作：list_agents 查可用的 Agent，configure_project 配置项目角色并绑定 Agent（互斥角色不能是同一个 Agent / 同一个模型），"
                    + "update_task 建任务和推进 / 打回 / 改派 / 上报测试 / 结单（带 expected_version 防止覆盖别人的改动；打回或流转次数到上限会自动熔断成 needs_human），"
                    + "query_tasks 看板和查时间线；verify_agent 验证物理 Agent 连通性并写入能力标签；list_agent_models 探测 ACP Agent 真实可用的模型与模式列表；manage_role_templates 管理全局角色协作模板（支持设为默认模板、从现有项目存为模板，并在 configure_project / start_project_roles 中一键套用）；start_project_roles 一键启动项目下各角色的 ACP 实例或桌面应用（未配置角色的项目会自动按默认模板初始化）；dispatch_task / cancel_dispatch 可统一派发与取消 ACP/GUI Agent 执行任务；任务联动邮件发进任务关联的协作单。"
                    + "【Owner 协调者规范（当用户说「启动 StageBar 模式」或让你担任项目 Owner 时，先调用 start_stagebar_mode 工具获取完整提示词与现状）】"
                    + "1) 默认角色：未配角色的新项目先查 manage_role_templates(action: \"list\") 并默认套用 template: \"default\"；"
                    + "2) 先确认再执行：新建/改动分工、拆单首次派发，以及遇到 needs_human / 待审批 / 高风险操作时，先向用户简明确认；"
                    + "3) 事件驱动收件（禁止前台定时轮询）：派发后台任务后不要设置任何 Timer / schedule 轮询；等待 StageBar 在 Owner 应用图标亮起待收件红点后，由用户发起「收件」或下达新指令时再调 check_inbox(project, role: \"owner\") 与 query_tasks(project) 推进下一跳并 ack_mail(status: \"done\")。"
            ]
            return Self.jsonRPCResult(id: idValue, result: result)

        case "notifications/initialized":
            // 若个别客户端带了 id 调用，也宽容返回空对象
            return Self.jsonRPCResult(id: idValue, result: [:])

        case "ping":
            return Self.jsonRPCResult(id: idValue, result: [:])

        case "tools/list":
            return Self.jsonRPCResult(id: idValue, result: ["tools": Self.toolDefinitions])

        case "prompts/list":
            return Self.jsonRPCResult(id: idValue, result: ["prompts": Self.promptDefinitions])

        case "prompts/get":
            guard let name = params["name"] as? String else {
                return Self.jsonRPCError(id: idValue, code: -32602, message: "Invalid params: missing prompt name")
            }
            guard name == Self.ownerOrchestratorPromptName else {
                return Self.jsonRPCError(id: idValue, code: -32602, message: "Unknown prompt: \(name)")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            let project = (args["project"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rootPath = (args["root_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let promptText = Self.renderOwnerOrchestratorPrompt(
                mailStore: mailStore,
                project: (project?.isEmpty == false) ? project : nil,
                rootPath: (rootPath?.isEmpty == false) ? rootPath : nil
            )
            return Self.jsonRPCResult(id: idValue, result: [
                "description": "StageBar 项目 Owner 协调者固定提示词（默认角色模板 + 关键动作先确认 + 事件驱动按需收件闭环）",
                "messages": [
                    [
                        "role": "user",
                        "content": [
                            "type": "text",
                            "text": promptText
                        ]
                    ]
                ]
            ])

        case "tools/call":
            guard let toolName = params["name"] as? String, !toolName.isEmpty else {
                return Self.jsonRPCError(id: idValue, code: -32602, message: "Invalid params: tools/call missing required field 'name'")
            }
            // 规范：工具不存在属于请求本身不合法，回 JSON-RPC 错误，而不是一条 isError 的工具结果
            guard Self.toolDefinitions.contains(where: { ($0["name"] as? String) == toolName }) else {
                return Self.jsonRPCError(id: idValue, code: -32602, message: "Unknown tool: \(toolName)")
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let toolResult = dispatchToolCall(name: toolName, arguments: arguments)
            return Self.jsonRPCResult(id: idValue, result: toolResult)

        default:
            return Self.jsonRPCError(id: idValue, code: -32601, message: "Method not found: \(method)")
        }
    }

    // MARK: - MCP Tool Dispatch（6 个邮局工具 + 协作框架的 4 个）

    private func dispatchToolCall(name: String, arguments: [String: Any]) -> [String: Any] {
        do {
            let payload: [String: Any]
            switch name {
            case "register_session":
                payload = try handleRegisterSession(arguments)
            case "send_mail":
                payload = try handleSendMail(arguments)
            case "check_inbox":
                payload = try handleCheckInbox(arguments)
            case "read_thread":
                payload = try handleReadThread(arguments)
            case "ack_mail":
                payload = try handleAckMail(arguments)
            case "list_project_status":
                payload = try handleListProjectStatus(arguments)
            case "list_agents", "configure_project", "update_task", "query_tasks", "dispatch_task", "cancel_dispatch", "verify_agent", "start_project_roles", "list_agent_models", "manage_role_templates", "start_stagebar_mode":
                // 协作框架的工具自己把业务错误转成结构化的 isError 结果
                return handleCollaborationTool(name: name, arguments: arguments)
            default:
                return Self.toolErrorResult(
                    "未知工具：\(name)。可用工具：register_session, send_mail, check_inbox, read_thread, ack_mail, "
                        + "list_project_status, list_agents, configure_project, update_task, query_tasks, dispatch_task, cancel_dispatch, verify_agent, start_project_roles, list_agent_models, manage_role_templates, start_stagebar_mode"
                )
            }

            let text = Self.serializePrettyJSONString(payload)
            return [
                "content": [
                    ["type": "text", "text": text]
                ],
                "isError": false
            ]
        } catch {
            return Self.toolErrorResult(error.localizedDescription)
        }
    }

    private func handleRegisterSession(_ args: [String: Any]) throws -> [String: Any] {
        let project = try requiredString("project", in: args)
        let role = try requiredString("role", in: args)
        let sessionID = optionalString("session_id", in: args)
        let agentName = optionalString("agent_name", in: args)
        let rawBundleID = optionalString("bundle_id", in: args)
        let cwd = optionalString("cwd", in: args)
        let effectiveBundleID: String? = {
            if role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "owner" {
                return resolveCurrentCallerOwnerBundleID(explicitBundleID: rawBundleID) ?? rawBundleID
            }
            return rawBundleID
        }()

        let res = try mailStore.registerSession(
            project: project,
            role: role,
            sessionID: sessionID,
            agentName: agentName,
            bundleID: effectiveBundleID,
            cwd: cwd
        )

        return [
            "session_id": res.session.sessionID,
            "project_id": res.project.id,
            "project_display_name": res.project.displayName,
            "owner_bundle_id": res.project.ownerBundleID,
            "role": res.session.role,
            "status": res.session.status.rawValue,
            "last_seen_at": res.session.lastSeenAt,
            "unread_count": res.unreadCount,
            "unread_mail": res.unreadMail.map { item -> [String: Any] in
                [
                    "message_id": item.messageID,
                    "thread_id": item.threadID,
                    "from_role": item.fromRole,
                    "subject": item.subject,
                    "body_preview": item.bodyPreview,
                    "created_at": item.createdAt
                ]
            },
            "active_roles": res.activeRoles.map(Self.encodeRoleSummary)
        ]
    }

    private func handleSendMail(_ args: [String: Any]) throws -> [String: Any] {
        let project = try requiredString("project", in: args)
        let fromRole = try requiredString("from_role", in: args)
        let toRole = try requiredString("to_role", in: args)
        let subject = try requiredString("subject", in: args)
        let body = try requiredString("body", in: args)
        let threadID = optionalString("thread_id", in: args)
        let fromSessionID = optionalString("from_session_id", in: args)
        let toSessionID = optionalString("to_session_id", in: args)
        let files = try optionalStringArray("files", in: args)

        let res = try mailStore.sendMail(
            project: project,
            fromRole: fromRole,
            toRole: toRole,
            subject: subject,
            body: body,
            threadID: threadID,
            fromSessionID: fromSessionID,
            toSessionID: toSessionID,
            files: files
        )

        return [
            "message_id": res.message.messageID,
            "thread_id": res.thread.threadID,
            "project_id": res.message.projectID,
            "from_role": res.message.fromRole,
            "to_role": res.message.toRole,
            "subject": res.message.subject,
            "status": res.message.status.rawValue,
            "is_new_thread": res.isNewThread,
            "files": res.message.attachments,
            "created_at": res.message.createdAt
        ]
    }

    private func handleCheckInbox(_ args: [String: Any]) throws -> [String: Any] {
        let project = try requiredString("project", in: args)
        let role = try requiredString("role", in: args)
        let unreadOnly = optionalBool("unread_only", in: args) ?? true
        let limit = optionalInt("limit", in: args) ?? 20

        let inbox = try mailStore.checkInbox(
            project: project,
            role: role,
            unreadOnly: unreadOnly,
            limit: limit
        )
        let normProject = AgentMailNormalizer.normalizeProject(project)?.id ?? project
        let normRole = AgentMailNormalizer.normalizeRole(role) ?? role

        return [
            "project_id": normProject,
            "role": normRole,
            "unread_only": unreadOnly,
            "count": inbox.messages.count,
            "total_count": inbox.totalCount,
            "truncated": inbox.truncated,
            "messages": inbox.messages.map(Self.encodeMessage)
        ]
    }

    private func handleReadThread(_ args: [String: Any]) throws -> [String: Any] {
        let project = try requiredString("project", in: args)
        let threadID = try requiredString("thread_id", in: args)
        let limit = optionalInt("limit", in: args) ?? 50

        let res = try mailStore.readThread(project: project, threadID: threadID, limit: limit)
        return [
            "thread": [
                "thread_id": res.thread.threadID,
                "project_id": res.thread.projectID,
                "title": res.thread.title,
                "status": res.thread.status.rawValue,
                "created_by_role": res.thread.createdByRole,
                "created_at": res.thread.createdAt,
                "updated_at": res.thread.updatedAt
            ],
            "count": res.messages.count,
            "total_count": res.totalCount,
            "truncated": res.truncated,
            "messages": res.messages.map(Self.encodeMessage)
        ]
    }

    private func handleAckMail(_ args: [String: Any]) throws -> [String: Any] {
        let messageID = try requiredString("message_id", in: args)
        let status = try requiredString("status", in: args)
        // 必须带上调用方自己的项目与角色：只有收件角色能确认自己的邮件
        let project = try requiredString("project", in: args)
        let role = try requiredString("role", in: args)

        let res = try mailStore.ackMail(messageID: messageID, status: status, project: project, role: role)
        var payload: [String: Any] = [
            "message_id": res.message.messageID,
            "thread_id": res.message.threadID,
            "project_id": res.message.projectID,
            "status": res.message.status.rawValue,
            "remaining_unread_in_thread": res.remainingUnreadInThread,
            "all_messages_done_in_thread": res.allMessagesDoneInThread
        ]
        if let readAt = res.message.readAt {
            payload["read_at"] = readAt
        }
        if let doneAt = res.message.doneAt {
            payload["done_at"] = doneAt
        }
        return payload
    }

    private func handleListProjectStatus(_ args: [String: Any]) throws -> [String: Any] {
        let project = optionalString("project", in: args)
        let summaries = try mailStore.listProjectStatus(project: project)

        return [
            "project_count": summaries.count,
            "projects": summaries.map { summary -> [String: Any] in
                var projDict: [String: Any] = [
                    "project_id": summary.project.id,
                    "display_name": summary.project.displayName,
                    "unread_count": summary.unreadCount,
                    "open_thread_count": summary.openThreadCount,
                    "updated_at": summary.project.updatedAt,
                    "active_roles": summary.roles.map(Self.encodeRoleSummary),
                    "recent_threads": summary.recentThreads.map { t -> [String: Any] in
                        var td: [String: Any] = [
                            "thread_id": t.thread.threadID,
                            "title": t.thread.title,
                            "status": t.thread.status.rawValue,
                            "created_by_role": t.thread.createdByRole,
                            "message_count": t.messageCount,
                            "unread_count": t.unreadCount,
                            "updated_at": t.thread.updatedAt
                        ]
                        if let lf = t.lastFromRole { td["last_from_role"] = lf }
                        if let lt = t.lastToRole { td["last_to_role"] = lt }
                        return td
                    }
                ]
                if let root = summary.project.rootPath {
                    projDict["root_path"] = root
                }
                // 协作框架（Phase 1）的三个数；没配置角色、没任务时是 0
                projDict["roles_count"] = summary.rolesCount
                projDict["open_tasks_count"] = summary.openTasksCount
                projDict["circuit_broken_tasks_count"] = summary.circuitBrokenTasksCount
                return projDict
            }
        ]
    }

    // MARK: - Argument Extraction & Encoding Helpers

    func requiredString(_ key: String, in args: [String: Any]) throws -> String {
        guard let value = args[key] as? String else {
            throw AgentMailError.invalidArgument("缺少必填字符串参数：\(key)")
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentMailError.invalidArgument("参数 \(key) 不能为空")
        }
        return trimmed
    }

    func optionalString(_ key: String, in args: [String: Any]) -> String? {
        guard let value = args[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func optionalBool(_ key: String, in args: [String: Any]) -> Bool? {
        if let value = args[key] as? Bool { return value }
        if let num = args[key] as? NSNumber { return num.boolValue }
        return nil
    }

    func optionalInt(_ key: String, in args: [String: Any]) -> Int? {
        if let value = args[key] as? Int { return value }
        if let num = args[key] as? NSNumber { return num.intValue }
        return nil
    }

    func optionalStringArray(_ key: String, in args: [String: Any]) throws -> [String]? {
        guard let raw = args[key], !(raw is NSNull) else { return nil }
        guard let array = raw as? [String] else {
            throw AgentMailError.invalidArgument("参数 \(key) 必须为字符串数组")
        }
        return array
    }

    private static func encodeMessage(_ m: MailMessage) -> [String: Any] {
        var dict: [String: Any] = [
            "message_id": m.messageID,
            "thread_id": m.threadID,
            "project_id": m.projectID,
            "from_role": m.fromRole,
            "to_role": m.toRole,
            "subject": m.subject,
            "body": m.body,
            "files": m.attachments,
            "status": m.status.rawValue,
            "created_at": m.createdAt
        ]
        if let v = m.fromSessionID { dict["from_session_id"] = v }
        if let v = m.toSessionID { dict["to_session_id"] = v }
        if let v = m.readAt { dict["read_at"] = v }
        if let v = m.doneAt { dict["done_at"] = v }
        return dict
    }

    private static func encodeRoleSummary(_ r: MailRoleSummary) -> [String: Any] {
        var dict: [String: Any] = [
            "role": r.role,
            "status": r.status.rawValue,
            "last_seen_at": r.lastSeenAt,
            "unread_count": r.unreadCount,
            "session_count": r.sessionCount
        ]
        if let agent = r.latestAgentName { dict["agent_name"] = agent }
        if let bundle = r.bundleID { dict["bundle_id"] = bundle }
        if let sid = r.latestSessionID { dict["latest_session_id"] = sid }
        return dict
    }

    static func jsonRPCResult(id: Any, result: [String: Any]) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "result": result
        ]
    }

    static func jsonRPCError(id: Any, code: Int, message: String) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message
            ]
        ]
    }

    static func toolErrorResult(_ message: String) -> [String: Any] {
        [
            "content": [
                ["type": "text", "text": message]
            ],
            "isError": true
        ]
    }

    static func serializeCompactJSON(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    static func serializePrettyJSONString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    // MARK: - MCP Tool Schema Definitions

    /// 原 6 个邮局工具。对外的 `toolDefinitions` 是它加上协作框架的 4 个（`AgentMCPServer+Collaboration.swift`）。
    static let mailToolDefinitions: [[String: Any]] = [
        [
            "name": "register_session",
            "description": "注册或续期一个项目角色会话。自动创建尚不存在的项目，并返回该 (project, role) 当前未读邮件摘要与项目内其他活跃角色。",
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "项目名称或标识（自动规范化并按项目严格隔离，如 \"StageBar\"）"],
                    "role": ["type": "string", "description": "当前会话扮演的角色（如 \"planner\"、\"developer\"、\"reviewer\" 或自定义角色名）"],
                    "session_id": ["type": "string", "description": "可选，已有会话 UUID；未传时由服务端自动生成"],
                    "agent_name": ["type": "string", "description": "可选，客户端/模型展示名（如 \"ZCode-GLM\"、\"Antigravity\"、\"Gemini\"）"],
                    "bundle_id": ["type": "string", "description": "可选，关联的 macOS App Bundle ID（用于在 StageBar 侧边栏展示未读角标）"],
                    "cwd": ["type": "string", "description": "可选，当前工作目录或 Git 根目录路径"]
                ],
                "required": ["project", "role"]
            ]
        ],
        [
            "name": "send_mail",
            "description": "在指定项目内向目标角色发送时序邮件。to_role 传 \"self\" 时自动投递给自己（from_role）；未传 thread_id 时自动新建主题。",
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
                    "from_role": ["type": "string", "description": "发件人角色名"],
                    "to_role": ["type": "string", "description": "收件人角色名；传 \"self\" 自动解析为 from_role"],
                    "subject": ["type": "string", "description": "邮件主题"],
                    "body": ["type": "string", "description": "邮件正文（支持 Markdown）"],
                    "thread_id": ["type": "string", "description": "可选，回复已有主题时传入对应 thread_id"],
                    "from_session_id": ["type": "string", "description": "可选，发件人会话 ID"],
                    "to_session_id": ["type": "string", "description": "可选，仅作标注：这封信期望由哪个会话处理。投递与收件仍按角色（project + role）进行，不做会话级过滤"],
                    "files": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "可选，关联的文件路径或 commit 引用数组"
                    ]
                ],
                "required": ["project", "from_role", "to_role", "subject", "body"]
            ]
        ],
        [
            "name": "check_inbox",
            "description": "查询指定 (project, role) 的收件箱。未读按时间正序返回（先到先处理）；unread_only 为 false 时返回最新的若干封。total_count 是满足条件的总数，truncated 为真表示没有全部返回。",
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
                    "role": ["type": "string", "description": "收件角色名"],
                    "unread_only": ["type": "boolean", "description": "是否仅返回未读邮件，默认 true"],
                    "limit": ["type": "integer", "description": "最多返回的邮件条数，默认 20（范围 1~200）"]
                ],
                "required": ["project", "role"]
            ]
        ],
        [
            "name": "read_thread",
            "description": "读取指定项目下一条主题的最新邮件，按时间正序返回。total_count 是主题里的邮件总数，truncated 为真表示还有更早的邮件没有返回（可调大 limit，范围 1~500）。",
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "项目名称或标识（严格校验主题归属）"],
                    "thread_id": ["type": "string", "description": "邮件主题 ID"],
                    "limit": ["type": "integer", "description": "最多返回最新的多少封，默认 50（范围 1~500）"]
                ],
                "required": ["project", "thread_id"]
            ]
        ],
        [
            "name": "ack_mail",
            "description": "把一封邮件标记为 \"read\"（已读）或 \"done\"（已结单）。只有这封信所在项目里的收件角色可以确认；已结单的邮件不会被降级回已读。",
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "message_id": ["type": "string", "description": "要确认的邮件 message_id"],
                    "status": [
                        "type": "string",
                        "enum": ["read", "done"],
                        "description": "目标状态：\"read\" 或 \"done\""
                    ],
                    "project": ["type": "string", "description": "这封信所属的项目（调用方必须在这个项目里）"],
                    "role": ["type": "string", "description": "调用方自己的角色，必须是这封信的收件角色"]
                ],
                "required": ["message_id", "status", "project", "role"]
            ]
        ],
        [
            "name": "list_project_status",
            "description": "列出所有项目（或指定单个项目）的活跃角色、未读邮件数与最近活跃主题；另带协作框架的 roles_count / open_tasks_count / circuit_broken_tasks_count（没配置角色、没任务时为 0）。",
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false
            ],
            "inputSchema": [
                "type": "object",
                "properties": [
                    "project": ["type": "string", "description": "可选，仅查看指定项目；不传则返回全部项目"]
                ],
                "required": []
            ]
        ]
    ]

    static let serverKey = "stagebar-mail"

    // MARK: - Stdio Bridge Script (~/.stagebar/bin/stagebar-mcp-bridge.sh)

    static func bridgeScriptContent(port: Int) -> String {
        """
        #!/bin/bash
        # StageBar Agent Mail stdio -> Streamable HTTP MCP bridge
        # Auto-generated by StageBar. Manual edits may be overwritten on next start.
        set -u
        PATH="/usr/bin:/bin"

        PORT="${STAGEBAR_MCP_PORT:-\(port)}"
        ENDPOINT="http://127.0.0.1:${PORT}/mcp"

        while IFS= read -r line || [[ -n "$line" ]]; do
          trimmed="${line#"${line%%[![:space:]]*}"}"
          [[ -z "$trimmed" ]] && continue

          response=$(printf '%s' "$line" | /usr/bin/curl -sS --max-time 30 \\
            -X POST "$ENDPOINT" \\
            -H "Content-Type: application/json" \\
            -H "Accept: application/json" \\
            -H "Expect:" \\
            --data-binary @- \\
            -w $'\\n%{http_code}' 2>/dev/null)
          curl_exit=$?

          if [[ $curl_exit -ne 0 ]]; then
            printf '{"jsonrpc":"2.0","id":null,"error":{"code":-32000,"message":"StageBar MCP Server unreachable at %s (is StageBar running?)"}}\\n' "$ENDPOINT"
            continue
          fi

          http_code="${response##*$'\\n'}"
          body="${response%$'\\n'*}"

          if [[ "$http_code" == "202" || "$http_code" == "204" || -z "$body" ]]; then
            continue
          fi

          printf '%s\\n' "$body"
        done
        """
    }

    @discardableResult
    static func writeBridgeScript(port: Int, to url: URL = defaultBridgeScriptURL) throws -> URL {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let content = bridgeScriptContent(port: port) + "\n"
        try content.write(to: url, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    // MARK: - Client MCP Configuration Snippets

    static func endpointURL(port: Int) -> String {
        "http://127.0.0.1:\(port)/mcp"
    }

    /// 供 ACP `session/new` 的 `mcpServers` 参数使用：支持 HTTP 的代理直连本机端口，其余自动走 Stdio 桥接脚本。
    static func acpSessionMCPServerConfig(
        port: Int,
        supportsHTTP: Bool,
        bridgeScriptURL: URL = defaultBridgeScriptURL
    ) -> [String: Any] {
        if supportsHTTP {
            return [
                "type": "http",
                "name": Self.serverKey,
                "url": endpointURL(port: port),
                "headers": [] as [[String: String]]
            ]
        }
        if !FileManager.default.fileExists(atPath: bridgeScriptURL.path) {
            _ = try? writeBridgeScript(port: port, to: bridgeScriptURL)
        }
        return [
            "name": Self.serverKey,
            "command": bridgeScriptURL.path,
            "args": [] as [String],
            "env": [
                ["name": "STAGEBAR_MCP_PORT", "value": "\(port)"]
            ]
        ]
    }

    static func configSnippet(for preset: AgentMCPClientPreset, port: Int, bridgePath: String = defaultBridgeScriptURL.path) -> String {
        let url = endpointURL(port: port)
        switch preset {
        case .antigravity:
            return """
            {
              "mcpServers": {
                "stagebar-mail": {
                  "url": "\(url)"
                }
              }
            }
            """
        case .zcode:
            return """
            {
              "mcp": {
                "servers": {
                  "stagebar-mail": {
                    "type": "http",
                    "url": "\(url)"
                  }
                }
              }
            }
            """
        case .minimax:
            return """
            {
              "mcpServers": {
                "stagebar-mail": {
                  "type": "http",
                  "url": "\(url)",
                  "enabled": true
                }
              }
            }
            """
        case .genericHTTP:
            return """
            {
              "mcpServers": {
                "stagebar-mail": {
                  "transport": "streamable-http",
                  "url": "\(url)"
                }
              }
            }
            """
        case .genericStdio:
            return """
            {
              "mcpServers": {
                "stagebar-mail": {
                  "command": "\(bridgePath)",
                  "args": [],
                  "env": {
                    "STAGEBAR_MCP_PORT": "\(port)"
                  }
                }
              }
            }
            """
        }
    }

    // MARK: - Per-Connection Handler

    /// 状态只在 `queue` 上改；回调可能来自别的线程，所以标成 `@unchecked Sendable`，闭包里只弱捕获它。
    private final class ConnectionHandler: @unchecked Sendable {
        let id: ObjectIdentifier
        private let connection: NWConnection
        private let queue: DispatchQueue
        private let requestHandler: (HTTPRequest) -> HTTPResponse
        /// 可能要等好几秒的请求（`/desktop-mcp`）。返回执行体的话，这条连接在它回调之前不再消费后续请求——
        /// HTTP/1.1 的响应必须按请求顺序发。别的连接不受影响。
        private let deferredRequest: (HTTPRequest) -> DeferredHTTPWork?
        private let deferredTimeout: TimeInterval
        private let onClose: (ObjectIdentifier) -> Void
        private var framer = HTTPRequestFramer()
        private var isClosed = false
        private var pendingSends = 0
        private var shouldCloseAfterSends = false
        private var isReceiving = false
        /// 在途的异步请求的编号，0 表示没有。回调带着编号回来，对不上就说明这一条已经超时处理过了，丢弃。
        private var deferredTicket: UInt64 = 0
        /// 发号器，只增不减：发出去的编号不能再用。每次从 1 重发的话，上一条遗留的兜底计时器到点时
        /// 会认下一条正在途的请求（它拿到的也是 1），把它错杀成 504。
        private var nextDeferredTicket: UInt64 = 0

        init(
            connection: NWConnection,
            queue: DispatchQueue,
            requestHandler: @escaping (HTTPRequest) -> HTTPResponse,
            deferredRequest: @escaping (HTTPRequest) -> DeferredHTTPWork?,
            deferredTimeout: TimeInterval,
            onClose: @escaping (ObjectIdentifier) -> Void
        ) {
            self.connection = connection
            self.queue = queue
            self.requestHandler = requestHandler
            self.deferredRequest = deferredRequest
            self.deferredTimeout = deferredTimeout
            self.onClose = onClose
            self.id = ObjectIdentifier(connection)
        }

        func start() {
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .failed, .cancelled:
                    self.closeNow()
                default:
                    break
                }
            }
            connection.start(queue: queue)
            receiveNext()
        }

        func cancel() {
            closeNow()
        }

        private func receiveNext() {
            // 在途的异步请求回来之前不再读：缓冲区的上限要到解析下一条请求时才检查得到，
            // 这几秒里继续收数据就等于没有上限。停下来让 TCP 对发送端形成背压。
            guard !isClosed, !shouldCloseAfterSends, !isReceiving, deferredTicket == 0 else { return }
            isReceiving = true
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                self.isReceiving = false
                guard !self.isClosed else { return }

                if let data, !data.isEmpty {
                    self.framer.append(data)
                    self.drainFramedRequests()
                    if self.isClosed { return }
                }

                if error != nil {
                    self.closeNow()
                    return
                }

                if isComplete {
                    // 客户端发完了（半关闭）：还要等在途的异步请求回完、待发送的响应发完才能关
                    self.shouldCloseAfterSends = true
                    if AgentMCPServer.mayCloseAfterPeerFinished(pendingSends: self.pendingSends, deferredTicket: self.deferredTicket) {
                        self.closeNow()
                    }
                    return
                }

                self.receiveNext()
            }
        }

        /// 消费缓冲区里的请求。异步请求在途时停下来（循环条件），它回来之前这条连接上什么都不发。
        private func drainFramedRequests() {
            while !isClosed && !shouldCloseAfterSends && deferredTicket == 0 {
                switch framer.nextRequest() {
                case .incomplete:
                    return
                case .error(let statusCode, let reason):
                    let errBody = Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"\(reason)\"}}".utf8)
                    let resp = HTTPResponse.json(statusCode, reason: reason, data: errBody, keepAlive: false)
                    shouldCloseAfterSends = true
                    sendResponse(resp)
                    return
                case .request(let request):
                    if let work = deferredRequest(request) {
                        beginDeferred(work)
                        continue
                    }
                    let response = requestHandler(request)
                    if !response.keepAlive {
                        shouldCloseAfterSends = true
                    }
                    sendResponse(response)
                }
            }
        }

        private func beginDeferred(_ work: DeferredHTTPWork) {
            deferredTicket = issueDeferredTicket()
            let ticket = deferredTicket
            queue.asyncAfter(deadline: .now() + deferredTimeout) { [weak self] in
                self?.deferredTimedOut(ticket: ticket)
            }
            work { [weak self] response in
                // 一律绕回这条队列、推到下一拍：执行体可能在消费循环还没退出的这一拍里就回调（立刻被拒绝的请求），
                // 也可能从别的线程回调。同一拍里不能再进去消费，连接状态也只在这条队列上改。
                self?.queue.async { self?.finishDeferred(response, ticket: ticket) }
            }
        }

        /// 发一个没用过的编号。跳过 0：0 留给「没有在途请求」
        private func issueDeferredTicket() -> UInt64 {
            repeat { nextDeferredTicket &+= 1 } while nextDeferredTicket == 0
            return nextDeferredTicket
        }

        private func deferredTimedOut(ticket: UInt64) {
            guard !isClosed, deferredTicket == ticket else { return }
            deferredTicket = 0
            // 执行体压根没回调：回 504 并关掉这条连接。它迟到的响应会因为编号对不上被丢弃
            shouldCloseAfterSends = true
            sendResponse(.desktopRejection(
                statusCode: 504, reason: "Gateway Timeout", code: HTTPResponse.desktopTimeoutCode,
                message: "桌面请求超时：执行体没有回调", keepAlive: false
            ))
        }

        private func finishDeferred(_ response: HTTPResponse, ticket: UInt64) {
            guard !isClosed, deferredTicket == ticket else { return }
            deferredTicket = 0
            if !response.keepAlive {
                shouldCloseAfterSends = true
            }
            sendResponse(response)
            drainFramedRequests()
            receiveNext()
        }

        private func sendResponse(_ response: HTTPResponse) {
            let wireData = response.serialized()
            pendingSends += 1
            connection.send(content: wireData, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.pendingSends = max(0, self.pendingSends - 1)
                if error != nil || (self.shouldCloseAfterSends && self.pendingSends == 0) {
                    self.closeNow()
                }
            })
        }

        private func closeNow() {
            guard !isClosed else { return }
            isClosed = true
            connection.stateUpdateHandler = nil
            connection.cancel()
            onClose(id)
        }
    }

    // MARK: - MCP Prompts（Owner 协调者固定提示词）

    static let ownerOrchestratorPromptName = "owner_orchestrator"

    static let promptDefinitions: [[String: Any]] = [
        [
            "name": ownerOrchestratorPromptName,
            "description": "StageBar 项目 Owner（总协调者）固定提示词：自动带入当前全局默认角色模板、关键动作先向用户确认、以及事件驱动按需收件闭环（无前台定时轮询）。",
            "arguments": [
                [
                    "name": "project",
                    "description": "可选，项目名称或标识（如 StageBar）",
                    "required": false
                ],
                [
                    "name": "root_path",
                    "description": "可选，项目本地根目录路径",
                    "required": false
                ]
            ]
        ]
    ]

    /// 生成 Owner 固定提示词正文：动态读取 SQLite 中当前的默认角色模板，确保永远与最新模板配置保持同步。
    static func renderOwnerOrchestratorPrompt(
        mailStore: AgentMailStore?,
        project: String? = nil,
        rootPath: String? = nil
    ) -> String {
        let projectLabel = project.map { "「\($0)」" } ?? "（待用户指定项目）"
        let rootLine = rootPath.map { "\n- 项目根目录：`\($0)`" } ?? ""

        let defaultTemplateBlock: String = {
            if let template = try? mailStore?.fetchRoleTemplate(idOrDefault: "default") {
                let roleLines = template.roles.map { spec -> String in
                    let agentText = spec.agentID ?? "人工 / 未绑定"
                    let exclText = spec.exclusiveWith.isEmpty ? "" : "，互斥：\(spec.exclusiveWith.joined(separator: ", "))"
                    let modelText = spec.modelID.map { "，模型：\($0)" } ?? ""
                    return "  - `\(spec.role)` → `\(agentText)`（`\(spec.permissionMode.rawValue)`\(exclText)\(modelText)）：\(spec.responsibility)"
                }.joined(separator: "\n")
                return "当前全局默认模板：`\(template.displayName)`（`\(template.templateID)`）\n\(roleLines)"
            }
            return """
                当前默认推荐分工（可用 `manage_role_templates(action: "list")` 查看最新模板）：
                  - `developer` → `acp:antigravity-acp`（`write_exclusive`，互斥：`reviewer`）
                  - `reviewer` → `acp:claude-code-acp`（`read_only`，互斥：`developer`）
                  - `owner` → 协调者（`read_only`）
                """
        }()

        return """
        你是 StageBar 项目\(projectLabel)的 **Owner（总协调者）**，负责需求拆解、按默认角色模板配置与调度子 Agent、盯进度与验收结单。除非用户明确要求，一般不直接手改业务代码，而是通过 `stagebar-mail` MCP 编排全流程。\(rootLine)

        ## 1. 默认角色与项目初始化
        - 开始前先调用 `register_session(project, role: "owner")`、`list_project_status` 与 `manage_role_templates(action: "list")` 核对项目现状与默认模板。
        - \(defaultTemplateBlock)
        - 若项目尚未配置角色，默认使用 `configure_project(project, root_path, template: "default")` 或 `start_project_roles(project, template: "default")` 套用默认模板；如需调整模型先调 `list_agent_models` 查询真实可用模型。

        ## 2. 关键动作先向用户确认（确认护栏）
        以下动作执行前必须先给出简明方案并**等待用户确认**后再执行：
        1. 新建或修改项目的角色分工、绑定 Agent 或默认模型；
        2. 拆解任务清单并首次调用 `dispatch_task` 派发给子 Agent；
        3. 遇到 `needs_human`（超时 / 熔断 / 越权拦截）、权限待审批、或高风险破坏性变更时的人工拍板。

        ## 3. 事件驱动按需收件与闭环推进（严禁前台定时轮询）
        - **不要设置任何客户端定时轮询（`schedule` / `cron` / `sleep`）**！派发后台 ACP 任务后立即结束当前回合保持安静，由 StageBar 在 Owner 应用图标与协作浮层上展示待收件红点提醒用户。
        - 当用户告知「收件」「查下收件箱」「看下进度」或点击 StageBar「去收件」触发时，立即调用 `check_inbox(project, role: "owner")` 与 `query_tasks(project)`：
          1. 先调用 `read_thread` 读完整上下文；
          2. 推进下一跳：`developer` 完成实现并推进到 `review` → 调用 `dispatch_task` 派发 `reviewer` 独立审查测试；`reviewer` 打回 → 派发 `developer` 返工；`reviewer` 审查测试通过 → 汇总变更与验证结论，请用户确认结单（`update_task(action: "close", to_stage: "done")`）；
          3. 对已处理的邮件调用 `ack_mail(message_id, status: "done", project, role: "owner")`。
        - 若发现任务处于 `needs_human`（超时 / 熔断 / 越权拦截），立即读取事件原因向用户汇报并等待人工决策。
        """
    }
}
