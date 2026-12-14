import AppKit
import Darwin
import Foundation

enum NativeAppAICategory: Equatable {
    case acpClient(label: String)
    case aiApp(label: String, note: String)
    case standard
}

enum ACPProbeStatus: Equatable {
    case probing
    case verified(protocolVersion: Int, title: String, version: String)
    case detectedUnverified(note: String)
}

struct ACPModelOption: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let description: String

    var jsonObject: [String: Any] {
        var dict: [String: Any] = ["id": id, "name": name]
        if !description.isEmpty { dict["description"] = description }
        return dict
    }
}

enum ACPModelSwitchMechanism: String, Equatable, Sendable {
    case setModel = "session/set_model"
    case setConfigOption = "session/set_config_option"
}

struct ACPSessionModelCatalog: Equatable, Sendable {
    var availableModels: [ACPModelOption] = []
    var currentModelID: String? = nil
    var mechanism: ACPModelSwitchMechanism = .setModel
    var configOptionID: String? = nil
    var availableModes: [ACPModelOption] = []
    var currentModeID: String? = nil
}

struct DiscoveredACPAgent: Identifiable, Equatable {
    let id: String
    let displayName: String
    let commandPath: String
    let arguments: [String]
    let symbolName: String
    let accentHex: String
    var probeStatus: ACPProbeStatus

    var isVerified: Bool {
        if case .verified = probeStatus { return true }
        return false
    }

    var badgeText: String {
        switch probeStatus {
        case .probing:
            return "探测中"
        case .verified(let v, _, _):
            return "ACP v\(v)"
        case .detectedUnverified:
            return "ACP CLI"
        }
    }

    var versionText: String {
        if case .verified(_, _, let ver) = probeStatus, !ver.isEmpty {
            return ver
        }
        return ""
    }
}

/// 第 1 层（支持目录 & 本机扫描）对单个 ACP Agent 的探测结论，只读不写库。
enum ACPCatalogScanState: Equatable {
    /// 本机已直接定位到 ACP 可执行文件，可直接加入 Agent Pool。
    case ready(commandPath: String, arguments: [String])
    /// 本机装了底层 CLI（如 `claude`），虽未全局装 ACP 适配器，但可通过 `npx` 一键桥接加入。
    case bridgeAvailable(nativeCLIPath: String, bridgeCommandPath: String, bridgeArguments: [String], adapterPackage: String)
    /// 本机装了底层 CLI，但缺少 `npx` 与 ACP 适配器，需手动安装适配器。
    case needsAdapter(nativeCLIPath: String, installHint: String)
    /// 本机未检测到该 CLI。
    case notInstalled(installHint: String)

    var isLocatable: Bool {
        switch self {
        case .ready, .bridgeAvailable: return true
        case .needsAdapter, .notInstalled: return false
        }
    }

    var isInstalledLocally: Bool {
        if case .notInstalled = self { return false }
        return true
    }

    var launchCommandPath: String? {
        switch self {
        case .ready(let path, _): return path
        case .bridgeAvailable(_, let bridgePath, _, _): return bridgePath
        case .needsAdapter, .notInstalled: return nil
        }
    }

    var launchArguments: [String] {
        switch self {
        case .ready(_, let args): return args
        case .bridgeAvailable(_, _, let args, _): return args
        case .needsAdapter, .notInstalled: return []
        }
    }

    var displayPath: String? {
        switch self {
        case .ready(let path, _): return path
        case .bridgeAvailable(let native, _, _, _): return native
        case .needsAdapter(let native, _): return native
        case .notInstalled: return nil
        }
    }

    var sortRank: Int {
        switch self {
        case .ready: return 0
        case .bridgeAvailable: return 1
        case .needsAdapter: return 2
        case .notInstalled: return 3
        }
    }
}

/// 第 1 层 ACP 目录扫描项（只读展示，用户点击「加入 Pool」才写入第 2 层 Agent Pool）。
struct DiscoveredACPCatalogItem: Identifiable, Equatable {
    let id: String
    let displayName: String
    let symbolName: String
    let accentHex: String
    let scanState: ACPCatalogScanState
    let installHint: String
    let note: String

    var poolAgentID: String { AgentID.acp(id) }
}

enum ACPDiscovery {
    struct AgentSpec {
        let id: String
        let displayName: String
        let binaryNames: [String]
        let arguments: [String]
        let symbolName: String
        let accentHex: String
        var fallbackBinaryNames: [String] = []
        var bridgeCommandName: String? = nil
        var bridgeArguments: [String] = []
        var adapterPackage: String = ""
        var installHint: String = ""
        var note: String = ""
    }

    static let knownSpecs: [AgentSpec] = [
        AgentSpec(
            id: "antigravity-acp",
            displayName: "Antigravity CLI",
            binaryNames: ["agy"],
            arguments: ["acp"],
            symbolName: "atom",
            accentHex: "4285F4",
            installHint: "随 Gemini / Antigravity 桌面端附带",
            note: "支持原生 ACP 与无头子任务派发"
        ),
        AgentSpec(
            id: "claude-code-acp",
            displayName: "Claude Code",
            binaryNames: ["claude-agent-acp", "claude-code-acp"],
            arguments: [],
            symbolName: "sparkles",
            accentHex: "D97757",
            fallbackBinaryNames: ["claude"],
            bridgeCommandName: "npx",
            bridgeArguments: ["-y", "@agentclientprotocol/claude-agent-acp"],
            adapterPackage: "@agentclientprotocol/claude-agent-acp",
            installHint: "npm i -g @agentclientprotocol/claude-agent-acp",
            note: "优先匹配 claude-agent-acp / claude-code-acp；检测到 claude CLI 时可通过 npx 桥接"
        ),
        AgentSpec(
            id: "opencode-acp",
            displayName: "OpenCode",
            binaryNames: ["opencode"],
            arguments: ["acp"],
            symbolName: "terminal.fill",
            accentHex: "4F9CF9",
            installHint: "brew install opencode 或 npm i -g opencode-ai",
            note: "原生 ACP v1 命令行编程代理"
        ),
        AgentSpec(
            id: "gemini-acp",
            displayName: "Gemini CLI",
            binaryNames: ["gemini"],
            arguments: ["--acp"],
            symbolName: "sparkle",
            accentHex: "5B8DEF",
            installHint: "npm i -g @google/gemini-cli",
            note: "Google Gemini 命令行代理（--acp）"
        ),
        AgentSpec(
            id: "codex-acp",
            displayName: "Codex CLI",
            binaryNames: ["codex-acp"],
            arguments: [],
            symbolName: "cpu",
            accentHex: "10A37F",
            fallbackBinaryNames: ["codex"],
            bridgeCommandName: "npx",
            bridgeArguments: ["-y", "@zed-industries/codex-acp"],
            adapterPackage: "@zed-industries/codex-acp",
            installHint: "npm i -g @zed-industries/codex-acp",
            note: "优先匹配 codex-acp；检测到 codex CLI 时可通过 npx 桥接"
        ),
        AgentSpec(
            id: "goose-acp",
            displayName: "Goose",
            binaryNames: ["goose"],
            arguments: ["acp"],
            symbolName: "bird.fill",
            accentHex: "A855F7",
            installHint: "brew install block/tap/goose",
            note: "Block Goose 开源编程代理"
        ),
        AgentSpec(
            id: "kimi-acp",
            displayName: "Kimi CLI",
            binaryNames: ["kimi"],
            arguments: ["acp"],
            symbolName: "moon.stars.fill",
            accentHex: "38BDF8",
            installHint: "安装 kimi CLI 后自动识别",
            note: "Kimi 命令行代理"
        )
    ]

    /// Classifies a native macOS .app for AI / ACP capability badges.
    static func classifyNativeApp(_ app: ManagedApp) -> NativeAppAICategory {
        let bid = app.bundleIdentifier.lowercased()
        let name = app.name.lowercased()

        if bid.contains("dev.zed") || name == "zed" {
            return .acpClient(label: "ACP 宿主")
        }
        if bid.contains("com.jetbrains") || name.contains("intellij") || name.contains("webstorm") || name.contains("pycharm") || name.contains("goland") || name.contains("rustrover") {
            return .acpClient(label: "ACP 宿主")
        }
        if bid.contains("com.anthropic.claudefordesktop") || name == "claude" {
            return .aiApp(label: "AI 应用", note: "桌面端不直接暴露 ACP，可通过 claude-code-acp 接入")
        }
        if bid.contains("todesktop") && name.contains("cursor") || name == "cursor" {
            return .aiApp(label: "AI IDE", note: "原生桌面 AI 编辑器（暂未对外开放 ACP 协议）")
        }
        if bid.contains("openai") || name.contains("chatgpt") || name.contains("codex") {
            return .aiApp(label: "AI 应用", note: "OpenAI 桌面端（CLI 可通过 codex-acp 接入）")
        }
        if name.contains("minimax") || name.contains("zcode") || name.contains("windsurf") || name.contains("trae") || name.contains("kiro") || name.contains("antigravity") || name.contains("cherry") || name.contains("ollama") || name.contains("lm studio") {
            return .aiApp(label: "AI 工具", note: "原生桌面 AI 软件")
        }
        if bid.contains("com.microsoft.vscode") || name.contains("visual studio code") {
            return .aiApp(label: "IDE", note: "代码编辑器")
        }
        return .standard
    }

    /// Builds an enriched PATH including Homebrew, nvm, bun, local, cargo, and login-shell paths.
    static func enrichedSearchPaths() -> [String] {
        let home = NSHomeDirectory()
        var dirs: [String] = []

        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            dirs.append(contentsOf: envPath.split(separator: ":").map(String.init))
        }

        // Standard macOS dev locations
        dirs.append(contentsOf: [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.antigravity/bin",
            "\(home)/.claude/local",
            "\(home)/.bun/bin",
            "\(home)/.opencode/bin",
            "\(home)/.cargo/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.fnm/current/bin",
            "\(home)/.asdf/shims",
            "\(home)/.mise/shims",
            "/Applications/Gemini.app/Contents/Helpers",
            "/usr/bin",
            "/bin"
        ])

        // Discover nvm node bin directories dynamically (sorted newest first)
        let nvmDir = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmDir) {
            let sorted = versions.sorted().reversed()
            for v in sorted {
                dirs.append("\(nvmDir)/\(v)/bin")
            }
        }

        var seen = Set<String>()
        return dirs.filter { dir in
            guard !dir.isEmpty, !seen.contains(dir) else { return false }
            seen.insert(dir)
            return FileManager.default.fileExists(atPath: dir)
        }
    }

    static func enrichedEnvironment() -> [String: String] {
        let paths = enrichedSearchPaths()
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = paths.joined(separator: ":")
        if env["HOME"] == nil {
            env["HOME"] = NSHomeDirectory()
        }
        if env["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }
        // 避免 @agentclientprotocol/claude-agent-acp 使用残缺/重复下载的内嵌 claude SDK 二进制，
        // 若用户未显式设置 CLAUDE_CODE_EXECUTABLE 且本机已有可用 claude CLI，优先复用本机 claude。
        if env["CLAUDE_CODE_EXECUTABLE"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true,
           let claudePath = findExecutable(named: ["claude"], in: paths) {
            env["CLAUDE_CODE_EXECUTABLE"] = claudePath
        }
        return env
    }

    /// 在增强 PATH 中按优先级查找第一个可执行文件。
    static func findExecutable(named binaryNames: [String], in paths: [String]? = nil) -> String? {
        let searchPaths = paths ?? enrichedSearchPaths()
        let fm = FileManager.default
        for binName in binaryNames {
            for dir in searchPaths {
                let full = (dir as NSString).appendingPathComponent(binName)
                if fm.isExecutableFile(atPath: full) {
                    return full
                }
            }
        }
        return nil
    }

    /// 第 1 层（只读）：扫描所有已知 ACP 目录项在本机的安装与桥接就绪状态。
    static func scanACPCatalog() -> [DiscoveredACPCatalogItem] {
        let paths = enrichedSearchPaths()
        var items: [DiscoveredACPCatalogItem] = []

        for spec in knownSpecs {
            let state: ACPCatalogScanState
            if let directPath = findExecutable(named: spec.binaryNames, in: paths) {
                state = .ready(commandPath: directPath, arguments: spec.arguments)
            } else if !spec.fallbackBinaryNames.isEmpty,
                      let nativePath = findExecutable(named: spec.fallbackBinaryNames, in: paths) {
                if let bridgeName = spec.bridgeCommandName,
                   let bridgePath = findExecutable(named: [bridgeName], in: paths) {
                    state = .bridgeAvailable(
                        nativeCLIPath: nativePath,
                        bridgeCommandPath: bridgePath,
                        bridgeArguments: spec.bridgeArguments,
                        adapterPackage: spec.adapterPackage
                    )
                } else {
                    state = .needsAdapter(nativeCLIPath: nativePath, installHint: spec.installHint)
                }
            } else {
                state = .notInstalled(installHint: spec.installHint)
            }

            items.append(DiscoveredACPCatalogItem(
                id: spec.id,
                displayName: spec.displayName,
                symbolName: spec.symbolName,
                accentHex: spec.accentHex,
                scanState: state,
                installHint: spec.installHint,
                note: spec.note
            ))
        }

        return items
    }

    /// Scans local PATH for known ACP agent executables (fast filesystem scan).
    static func scanLocalAgents() -> [DiscoveredACPAgent] {
        let paths = enrichedSearchPaths()
        var found: [DiscoveredACPAgent] = []

        for spec in knownSpecs {
            if let path = findExecutable(named: spec.binaryNames, in: paths) {
                found.append(
                    DiscoveredACPAgent(
                        id: spec.id,
                        displayName: spec.displayName,
                        commandPath: path,
                        arguments: spec.arguments,
                        symbolName: spec.symbolName,
                        accentHex: spec.accentHex,
                        probeStatus: .probing
                    )
                )
            }
        }

        return found
    }

    /// Performs a real ACP JSON-RPC 2.0 `initialize` handshake against `agent` with timeout.
    static func probeAgent(_ agent: DiscoveredACPAgent, cwd: String) -> ACPProbeStatus {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: agent.commandPath)
        process.arguments = agent.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = enrichedEnvironment()

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return .detectedUnverified(note: "启动失败: \(error.localizedDescription)")
        }

        let initReq: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": 1,
                "clientInfo": [
                    "name": "StageBar",
                    "version": (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.10.0"
                ],
                "clientCapabilities": [
                    "fs": [
                        "readTextFile": true,
                        "writeTextFile": true
                    ]
                ]
            ]
        ]

        if let data = try? JSONSerialization.data(withJSONObject: initReq),
           let line = String(data: data, encoding: .utf8) {
            let payload = (line + "\n").data(using: .utf8)!
            try? stdinPipe.fileHandleForWriting.write(contentsOf: payload)
        }

        let semaphore = DispatchSemaphore(value: 0)
        var capturedLine: String? = nil
        var buffer = Data()

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                semaphore.signal()
                return
            }
            buffer.append(chunk)
            if let text = String(data: buffer, encoding: .utf8) {
                for rawLine in text.split(separator: "\n") {
                    let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("{") && trimmed.contains("\"jsonrpc\"") {
                        capturedLine = trimmed
                        handle.readabilityHandler = nil
                        semaphore.signal()
                        return
                    }
                }
            }
        }

        let isBridgeLauncher = URL(fileURLWithPath: agent.commandPath).lastPathComponent.lowercased() == "npx"
        let timeoutSeconds: TimeInterval = isBridgeLauncher ? 12.0 : 4.0
        let waitResult = semaphore.wait(timeout: .now() + timeoutSeconds)
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        terminateProcessWithEscalation(process)

        if waitResult == .success, let jsonLine = capturedLine,
           let data = jsonLine.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let result = obj["result"] as? [String: Any] {
            let protoVersion = result["protocolVersion"] as? Int ?? 1
            let agentInfo = result["agentInfo"] as? [String: Any]
            let title = (agentInfo?["title"] as? String)
                ?? (agentInfo?["name"] as? String)
                ?? agent.displayName
            let version = (agentInfo?["version"] as? String) ?? ""
            return .verified(protocolVersion: protoVersion, title: title, version: version)
        }

        return .detectedUnverified(note: "已检测到本地 CLI，点击后将建立 ACP 会话")
    }

    /// 纯函数：从 ACP `session/new` 响应的 `result` 中解析可用模型列表、当前模型、切换方式与模式列表。
    /// - 优先采用 `models.availableModels`（例如 Antigravity CLI 的细粒度档位模型与 OpenCode）；
    /// - 若无 `models` 则读取 `configOptions` 中 `category == "model"` 或 `id == "model"` 的条目（例如 Claude Code）。
    static func parseSessionCapabilities(from result: [String: Any]) -> ACPSessionModelCatalog {
        var catalog = ACPSessionModelCatalog()

        // 1. 解析 models（Antigravity CLI / OpenCode）
        if let modelsObj = result["models"] as? [String: Any],
           let rawList = modelsObj["availableModels"] as? [[String: Any]],
           !rawList.isEmpty {
            var options: [ACPModelOption] = []
            var seen = Set<String>()
            for item in rawList {
                guard let mid = (item["modelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !mid.isEmpty,
                      seen.insert(mid).inserted else { continue }
                let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let desc = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                options.append(ACPModelOption(id: mid, name: (name?.isEmpty == false ? name! : mid), description: desc))
            }
            if !options.isEmpty {
                catalog.availableModels = options
                catalog.currentModelID = (modelsObj["currentModelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                catalog.mechanism = .setModel
            }
        }

        // 2. 若未从 models 拿到，解析 configOptions（Claude Code 等）
        if let configOptions = result["configOptions"] as? [[String: Any]] {
            if let modelCfg = configOptions.first(where: {
                ($0["category"] as? String) == "model" || ($0["id"] as? String) == "model"
            }) {
                let cfgID = (modelCfg["id"] as? String) ?? "model"
                let currentVal = (modelCfg["currentValue"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if catalog.availableModels.isEmpty {
                    var options: [ACPModelOption] = []
                    var seen = Set<String>()
                    if let rawOpts = modelCfg["options"] as? [[String: Any]] {
                        for opt in rawOpts {
                            guard let val = (opt["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !val.isEmpty,
                                  seen.insert(val).inserted else { continue }
                            let name = (opt["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            let desc = (opt["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            options.append(ACPModelOption(id: val, name: (name?.isEmpty == false ? name! : val), description: desc))
                        }
                    }
                    catalog.availableModels = options
                    catalog.currentModelID = currentVal
                    catalog.mechanism = .setConfigOption
                    catalog.configOptionID = cfgID
                } else {
                    // 同时存在 models 与 configOptions 时，记下 configOptionID 作为回退备用
                    catalog.configOptionID = cfgID
                    if catalog.currentModelID == nil || catalog.currentModelID?.isEmpty == true {
                        catalog.currentModelID = currentVal
                    }
                }
            }
        }

        // 3. 解析 modes（如 build / plan / auto / acceptEdits）
        if let modesObj = result["modes"] as? [String: Any] {
            catalog.currentModeID = (modesObj["currentModeId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let rawModes = modesObj["availableModes"] as? [[String: Any]] {
                var modes: [ACPModelOption] = []
                var seen = Set<String>()
                for item in rawModes {
                    guard let mid = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !mid.isEmpty,
                          seen.insert(mid).inserted else { continue }
                    let name = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let desc = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    modes.append(ACPModelOption(id: mid, name: (name?.isEmpty == false ? name! : mid), description: desc))
                }
                catalog.availableModes = modes
            }
        }

        return catalog
    }

    /// 一次性探测某个 ACP 可执行文件的真实可用模型列表（发 `initialize` → `session/new` 后立即回收子进程）。
    static func probeSessionModels(
        executablePath: String,
        arguments: [String],
        cwd: String
    ) -> Result<ACPSessionModelCatalog, Error> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = enrichedEnvironment()

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return .failure(AgentCollaborationError(code: "spawn_failed", message: "无法启动 \(executablePath)：\(error.localizedDescription)"))
        }

        func writeLine(_ obj: [String: Any]) {
            if let data = try? JSONSerialization.data(withJSONObject: obj),
               let line = String(data: data, encoding: .utf8),
               let bytes = (line + "\n").data(using: .utf8) {
                try? stdinPipe.fileHandleForWriting.write(contentsOf: bytes)
            }
        }

        writeLine([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": 1,
                "clientInfo": [
                    "name": "StageBar",
                    "version": (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.10.0"
                ],
                "clientCapabilities": [
                    "fs": ["readTextFile": true, "writeTextFile": true]
                ]
            ]
        ])
        writeLine([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "session/new",
            "params": [
                "cwd": cwd,
                "mcpServers": []
            ]
        ])

        final class CaptureBox: @unchecked Sendable {
            let lock = NSLock()
            var buffer = Data()
            var sessionResult: [String: Any]?
            var sessionError: String?
            var finished = false
        }
        let box = CaptureBox()
        let semaphore = DispatchSemaphore(value: 0)

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            box.lock.lock()
            defer { box.lock.unlock() }
            if box.finished { return }
            if chunk.isEmpty {
                box.finished = true
                handle.readabilityHandler = nil
                semaphore.signal()
                return
            }
            box.buffer.append(chunk)
            let newline = UInt8(ascii: "\n")
            while let idx = box.buffer.firstIndex(of: newline) {
                let lineData = box.buffer.subdata(in: 0..<idx)
                box.buffer.removeSubrange(0...idx)
                guard !lineData.isEmpty,
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let idVal = obj["id"] as? Int, idVal == 2 else { continue }
                if let err = obj["error"] as? [String: Any] {
                    box.sessionError = (err["message"] as? String) ?? "session/new 失败"
                } else if let res = obj["result"] as? [String: Any] {
                    box.sessionResult = res
                }
                box.finished = true
                handle.readabilityHandler = nil
                semaphore.signal()
                return
            }
        }

        let isBridgeLauncher = URL(fileURLWithPath: executablePath).lastPathComponent.lowercased() == "npx"
        let timeoutSeconds: TimeInterval = isBridgeLauncher ? 12.0 : 6.0
        let waitResult = semaphore.wait(timeout: .now() + timeoutSeconds)
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        terminateProcessWithEscalation(process)

        box.lock.lock()
        let resultDict = box.sessionResult
        let errText = box.sessionError
        box.lock.unlock()

        if let errText {
            return .failure(AgentCollaborationError(code: "acp_error", message: errText))
        }
        if waitResult == .success, let resultDict {
            return .success(parseSessionCapabilities(from: resultDict))
        }
        return .failure(AgentCollaborationError(code: "timeout", message: "拉取可用模型超时（\(Int(timeoutSeconds))s）"))
    }

    /// 先发 SIGTERM 礼貌终止子进程；若超过宽限期仍存活，则在后台升级为 SIGKILL，避免无响应子进程常驻。
    nonisolated static func terminateProcessWithEscalation(_ process: Process, graceSeconds: Double = 2.5) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        guard pid > 0 else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + graceSeconds) {
            if process.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }
}
