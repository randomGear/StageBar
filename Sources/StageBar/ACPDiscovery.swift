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

enum ACPDiscovery {
    struct AgentSpec {
        let id: String
        let displayName: String
        let binaryNames: [String]
        let arguments: [String]
        let symbolName: String
        let accentHex: String
    }

    static let knownSpecs: [AgentSpec] = [
        AgentSpec(
            id: "antigravity-acp",
            displayName: "Antigravity CLI",
            binaryNames: ["agy"],
            arguments: ["acp"],
            symbolName: "atom",
            accentHex: "4285F4"
        ),
        AgentSpec(
            id: "claude-code-acp",
            displayName: "Claude Code",
            binaryNames: ["claude-code-acp"],
            arguments: [],
            symbolName: "sparkles",
            accentHex: "D97757"
        ),
        AgentSpec(
            id: "opencode-acp",
            displayName: "OpenCode",
            binaryNames: ["opencode"],
            arguments: ["acp"],
            symbolName: "terminal.fill",
            accentHex: "4F9CF9"
        ),
        AgentSpec(
            id: "gemini-acp",
            displayName: "Gemini CLI",
            binaryNames: ["gemini"],
            arguments: ["--acp"],
            symbolName: "sparkle",
            accentHex: "5B8DEF"
        ),
        AgentSpec(
            id: "codex-acp",
            displayName: "Codex CLI",
            binaryNames: ["codex-acp"],
            arguments: [],
            symbolName: "cpu",
            accentHex: "10A37F"
        ),
        AgentSpec(
            id: "goose-acp",
            displayName: "Goose",
            binaryNames: ["goose"],
            arguments: ["acp"],
            symbolName: "bird.fill",
            accentHex: "A855F7"
        ),
        AgentSpec(
            id: "kimi-acp",
            displayName: "Kimi CLI",
            binaryNames: ["kimi"],
            arguments: ["acp"],
            symbolName: "moon.stars.fill",
            accentHex: "38BDF8"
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
            "\(home)/.bun/bin",
            "\(home)/.opencode/bin",
            "\(home)/.cargo/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.volta/bin",
            "\(home)/.asdf/shims",
            "\(home)/.mise/shims",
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
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = enrichedSearchPaths().joined(separator: ":")
        if env["HOME"] == nil {
            env["HOME"] = NSHomeDirectory()
        }
        if env["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }
        return env
    }

    /// Scans local PATH for known ACP agent executables (fast filesystem scan).
    static func scanLocalAgents() -> [DiscoveredACPAgent] {
        let paths = enrichedSearchPaths()
        let fm = FileManager.default
        var found: [DiscoveredACPAgent] = []

        for spec in knownSpecs {
            var matchedPath: String? = nil
            outer: for binName in spec.binaryNames {
                for dir in paths {
                    let full = (dir as NSString).appendingPathComponent(binName)
                    if fm.isExecutableFile(atPath: full) {
                        matchedPath = full
                        break outer
                    }
                }
            }
            if let path = matchedPath {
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
                    "version": (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.9.0"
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

        let waitResult = semaphore.wait(timeout: .now() + 4.0)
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
