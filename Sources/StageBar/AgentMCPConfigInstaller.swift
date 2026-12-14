import Darwin
import Foundation

/// 支持一键写入本地 `stagebar-mail` MCP 配置的指挥端（Owner）桌面应用。
enum SupportedAgentKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case antigravity
    case zcode
    case gemini
    case minimaxCode

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .zcode: return "ZCode"
        case .gemini: return "Gemini"
        case .minimaxCode: return "MiniMax Code"
        }
    }

    /// 应用可能使用的 Bundle ID；第一个是主标识。
    var bundleIDs: [String] {
        switch self {
        case .antigravity: return ["com.google.antigravity"]
        case .zcode: return ["dev.zcode.app"]
        case .gemini: return ["com.google.GeminiMacOS"]
        case .minimaxCode: return ["com.minimax.agent.cn", "com.minimax.agent"]
        }
    }

    var primaryBundleID: String { bundleIDs[0] }

    static func matching(bundleID: String) -> SupportedAgentKind? {
        allCases.first { $0.bundleIDs.contains(bundleID) }
    }
}

/// 管理外部指挥端（Owner）桌面 AI 工具的本地邮局（MCP）配置写入、端口同步与无痕移除。
///
/// 安全红线：
/// - 只合并、不覆盖：保留用户原有的全部字段与其他 MCP Server，仅维护 `stagebar-mail` 一项；
/// - 改前先备份 `<原路径>.stagebar.bak`（已有备份不覆盖）；
/// - 文件含非法 JSON 或容器类型不符时直接拒绝，绝不写入；
/// - 0 字节 / 纯空白文件视为空 JSON 对象（例如 Antigravity 默认创建的 0 字节 `mcp_config.json`）；
/// - 原子临时文件 + `rename` 替换；卸载时连同 StageBar 自建的空容器一并收回。
enum AgentMCPConfigInstaller {
    static let serverKey = AgentMCPServer.serverKey
    static let backupSuffix = ".stagebar.bak"

    static func defaultStageBarDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".stagebar", isDirectory: true)
    }

    struct SetupState: Equatable, Sendable {
        var configFileURL: URL?
        var supportsAutoInstall: Bool
        var isInstalled: Bool = false
        var installedURL: String? = nil
        var readError: String? = nil

        var statusLabel: String {
            if !supportsAutoInstall {
                return "需在应用内手动添加"
            }
            if let readError {
                return "配置无法读取：\(readError)"
            }
            return isInstalled ? "已接入" : "未接入"
        }
    }

    struct InstallationSummary: Equatable, Sendable {
        let kind: SupportedAgentKind
        let configFile: URL
        let backupFile: URL?
        let endpointURL: String
        let changed: Bool
    }

    struct RemovalSummary: Equatable, Sendable {
        let kind: SupportedAgentKind
        let removedEntry: Bool
        let removedConfigFile: Bool
        let keptBackup: Bool
    }

    enum InstallerError: Error, LocalizedError, Equatable {
        case unsupportedAutoInstall(SupportedAgentKind)
        case unreadable(URL)
        case malformed(URL)
        case unexpectedType(key: String, file: URL)
        case writeFailed(URL, String)
        case backupFailed(URL, String)

        var errorDescription: String? {
            switch self {
            case .unsupportedAutoInstall(let kind):
                return "\(kind.displayName) 暂不支持自动写入 MCP 配置文件，请使用「复制配置」在应用内手动添加。"
            case .unreadable(let url):
                return "无法读取 \(url.path)"
            case .malformed(let url):
                return "\(url.path) 不是合法的 JSON 对象，StageBar 不会修改它"
            case .unexpectedType(let key, let file):
                return "\(file.path) 里的「\(key)」结构与预期不符，StageBar 不会修改它"
            case .writeFailed(let url, let reason):
                return "写入 \(url.path) 失败：\(reason)"
            case .backupFailed(let url, let reason):
                return "备份 \(url.path) 失败：\(reason)"
            }
        }
    }

    // MARK: - 各家已实测核对的路径与 Schema

    /// 是否已实测确认文件格式、支持自动合并写入。
    /// - ZCode：已从本地二进制核对 `~/.zcode/cli/config.json` 的 `mcp.servers` 严格 Schema。
    /// - MiniMax Code：已从本地 `LocalMcpService` 核对 `~/.minimax/mcp.json` 的 `mcpServers` Schema（权限 `0o600`）。
    /// - Gemini / Antigravity：已从官方文档与本地磁盘核对 `~/.gemini/config/mcp_config.json` 的 `mcpServers`。
    static func supportsAutoInstall(for kind: SupportedAgentKind) -> Bool {
        switch kind {
        case .zcode, .antigravity, .minimaxCode, .gemini:
            return true
        }
    }

    static func configRelativePath(for kind: SupportedAgentKind) -> String? {
        switch kind {
        case .zcode:
            return ".zcode/cli/config.json"
        case .minimaxCode:
            return ".minimax/mcp.json"
        case .gemini, .antigravity:
            return ".gemini/config/mcp_config.json"
        }
    }

    static func configURL(for kind: SupportedAgentKind, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        guard let rel = configRelativePath(for: kind) else { return nil }
        let raw = homeDirectory.appendingPathComponent(rel)
        return resolveSymlinkedConfigURL(raw)
    }

    /// 配置文件本身（或父目录）是符号链接时，解析到真实目标文件再读、备份、取权限与原子替换：
    /// 保持 dotfiles 软链接完好，并读取目标文件本身的 POSIX 权限（而非软链接的 0755）。
    static func resolveSymlinkedConfigURL(_ url: URL) -> URL {
        var current = url.standardizedFileURL
        let fm = FileManager.default
        for _ in 0..<16 {
            var st = stat()
            guard lstat(current.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK else {
                break
            }
            guard let dest = try? fm.destinationOfSymbolicLink(atPath: current.path) else {
                break
            }
            let next = dest.hasPrefix("/")
                ? URL(fileURLWithPath: dest)
                : current.deletingLastPathComponent().appendingPathComponent(dest)
            current = next.standardizedFileURL
        }
        return current.resolvingSymlinksInPath().standardizedFileURL
    }

    static func backupURL(forConfig config: URL) -> URL {
        URL(fileURLWithPath: config.path + backupSuffix)
    }

    private static func defaultFilePermissions(for kind: SupportedAgentKind) -> Int16 {
        // 新建配置文件统一使用 0o600，避免本地配置暴露给同机其他用户；已有文件写入时沿用原权限
        return 0o600
    }

    private static func desiredEntry(for kind: SupportedAgentKind, port: Int) -> NSDictionary {
        let url = AgentMCPServer.endpointURL(port: port)
        switch kind {
        case .zcode:
            // ZCode 的 mcp.servers 条目采用 strict Schema：http 传输只接受 type + url（及可选 headers/oauth）
            return ["type": "http", "url": url]
        case .minimaxCode:
            // MiniMax Code 的 ~/.minimax/mcp.json（assertStoredMcpServerConfig）：支持 http / streamable-http + url + enabled
            return ["type": "http", "url": url, "enabled": true]
        case .gemini, .antigravity:
            // Antigravity 官方 mcp_config.json 规范：Streamable HTTP 使用 url
            return ["url": url]
        }
    }

    // MARK: - 查询

    static func setupState(
        for kind: SupportedAgentKind,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> SetupState {
        guard supportsAutoInstall(for: kind), let config = configURL(for: kind, homeDirectory: homeDirectory) else {
            return SetupState(configFileURL: nil, supportsAutoInstall: false)
        }
        guard FileManager.default.fileExists(atPath: config.path) else {
            return SetupState(configFileURL: config, supportsAutoInstall: true, isInstalled: false)
        }
        do {
            let (root, _) = try readObjectAllowingEmpty(at: config)
            let entry = existingServerEntry(in: root, kind: kind)
            let installedURL = (entry?["url"] as? String) ?? (entry?["serverUrl"] as? String)
            return SetupState(
                configFileURL: config,
                supportsAutoInstall: true,
                isInstalled: entry != nil,
                installedURL: installedURL,
                readError: nil
            )
        } catch {
            return SetupState(
                configFileURL: config,
                supportsAutoInstall: true,
                isInstalled: false,
                installedURL: nil,
                readError: "不是合法 JSON 或无法读取"
            )
        }
    }

    // MARK: - 写入 / 同步 / 移除

    @discardableResult
    static func install(
        for kind: SupportedAgentKind,
        port: Int,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        stageBarDirectory: URL = defaultStageBarDirectory()
    ) throws -> InstallationSummary {
        guard supportsAutoInstall(for: kind), let config = configURL(for: kind, homeDirectory: homeDirectory) else {
            throw InstallerError.unsupportedAutoInstall(kind)
        }

        var states = loadStates(stageBarDirectory: stageBarDirectory)
        var record = states[kind.rawValue] ?? StateRecord(configPath: config.path)

        let fileExisted = FileManager.default.fileExists(atPath: config.path)
        let root: NSMutableDictionary
        let wasEmptyFile: Bool
        if fileExisted {
            (root, wasEmptyFile) = try readObjectAllowingEmpty(at: config)
        } else {
            root = NSMutableDictionary()
            wasEmptyFile = true
        }

        let desired = desiredEntry(for: kind, port: port)
        let changed = try mergeServerEntry(kind, desired: desired, into: root, record: &record, file: config)

        let stageBarOwnsFile = record.createdFile || !fileExisted
        if changed || !fileExisted || wasEmptyFile {
            if fileExisted && !wasEmptyFile && !stageBarOwnsFile {
                try backupOnce(original: config)
            }
            try write(root, to: config, isExistingFile: fileExisted, defaultPermissions: defaultFilePermissions(for: kind))
        }

        record.createdFile = stageBarOwnsFile
        record.installedAt = Date().timeIntervalSince1970
        states[kind.rawValue] = record
        try saveStates(states, stageBarDirectory: stageBarDirectory)

        let backup = backupURL(forConfig: config)
        return InstallationSummary(
            kind: kind,
            configFile: config,
            backupFile: FileManager.default.fileExists(atPath: backup.path) ? backup : nil,
            endpointURL: AgentMCPServer.endpointURL(port: port),
            changed: changed
        )
    }

    @discardableResult
    static func uninstall(
        for kind: SupportedAgentKind,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        stageBarDirectory: URL = defaultStageBarDirectory()
    ) throws -> RemovalSummary {
        guard supportsAutoInstall(for: kind), let config = configURL(for: kind, homeDirectory: homeDirectory) else {
            throw InstallerError.unsupportedAutoInstall(kind)
        }

        var states = loadStates(stageBarDirectory: stageBarDirectory)
        let record = states[kind.rawValue]

        guard FileManager.default.fileExists(atPath: config.path) else {
            states[kind.rawValue] = nil
            try saveStates(states, stageBarDirectory: stageBarDirectory)
            return RemovalSummary(kind: kind, removedEntry: false, removedConfigFile: false, keptBackup: false)
        }

        let (root, wasEmpty) = try readObjectAllowingEmpty(at: config)
        if wasEmpty {
            states[kind.rawValue] = nil
            try saveStates(states, stageBarDirectory: stageBarDirectory)
            return RemovalSummary(kind: kind, removedEntry: false, removedConfigFile: false, keptBackup: false)
        }

        var removedEntry = false
        var mutated = false

        switch kind {
        case .zcode:
            if let mcp = root["mcp"] as? NSMutableDictionary {
                if let servers = mcp["servers"] as? NSMutableDictionary {
                    if servers[serverKey] != nil {
                        servers.removeObject(forKey: serverKey)
                        removedEntry = true
                        mutated = true
                    }
                    if record?.createdContainers.contains("mcp.servers") == true, servers.count == 0 {
                        mcp.removeObject(forKey: "servers")
                        mutated = true
                    }
                }
                if record?.createdContainers.contains("mcp") == true, mcp.count == 0 {
                    root.removeObject(forKey: "mcp")
                    mutated = true
                }
            }

        case .gemini, .antigravity, .minimaxCode:
            if let servers = root["mcpServers"] as? NSMutableDictionary {
                if servers[serverKey] != nil {
                    servers.removeObject(forKey: serverKey)
                    removedEntry = true
                    mutated = true
                }
                if record?.createdContainers.contains("mcpServers") == true, servers.count == 0 {
                    root.removeObject(forKey: "mcpServers")
                    mutated = true
                }
            }
        }

        var removedConfigFile = false
        if record?.createdFile == true, root.count == 0 {
            try FileManager.default.removeItem(at: config)
            removedConfigFile = true
        } else if mutated {
            try write(root, to: config, isExistingFile: true, defaultPermissions: defaultFilePermissions(for: kind))
        }

        let backup = backupURL(forConfig: config)
        var keptBackup = false
        if FileManager.default.fileExists(atPath: backup.path) {
            let matchesBackup = !removedConfigFile
                && ((try? readObjectAllowingEmpty(at: backup).0)?.isEqual(to: root) ?? false)
            if removedConfigFile || matchesBackup {
                try? FileManager.default.removeItem(at: backup)
            } else {
                keptBackup = true
            }
        }

        states[kind.rawValue] = nil
        try saveStates(states, stageBarDirectory: stageBarDirectory)
        return RemovalSummary(
            kind: kind,
            removedEntry: removedEntry,
            removedConfigFile: removedConfigFile,
            keptBackup: keptBackup
        )
    }

    struct PortSyncReport: Equatable, Sendable {
        var updated: [SupportedAgentKind] = []
        var failed: [SupportedAgentKind: String] = [:]
    }

    /// 修改 MCP 端口后，自动同步已接入的外部桌面客户端配置中的端点 URL，并如实报告同步失败的客户端。
    @discardableResult
    static func syncPortIfInstalledWithReport(
        port: Int,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        stageBarDirectory: URL = defaultStageBarDirectory()
    ) -> PortSyncReport {
        var report = PortSyncReport()
        let targetURL = AgentMCPServer.endpointURL(port: port)
        for kind in SupportedAgentKind.allCases where supportsAutoInstall(for: kind) {
            let state = setupState(for: kind, homeDirectory: homeDirectory)
            if let readError = state.readError {
                report.failed[kind] = readError
                continue
            }
            guard state.isInstalled, state.installedURL != targetURL else { continue }
            do {
                let summary = try install(for: kind, port: port, homeDirectory: homeDirectory, stageBarDirectory: stageBarDirectory)
                if summary.changed {
                    report.updated.append(kind)
                }
            } catch {
                report.failed[kind] = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
        return report
    }

    /// 兼容旧调用点：仅返回成功更新的客户端列表。
    @discardableResult
    static func syncPortIfInstalled(
        port: Int,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        stageBarDirectory: URL = defaultStageBarDirectory()
    ) -> [SupportedAgentKind] {
        syncPortIfInstalledWithReport(port: port, homeDirectory: homeDirectory, stageBarDirectory: stageBarDirectory).updated
    }

    // MARK: - 合并细节

    private static func existingServerEntry(in root: NSDictionary, kind: SupportedAgentKind) -> NSDictionary? {
        switch kind {
        case .zcode:
            guard let mcp = root["mcp"] as? NSDictionary,
                  let servers = mcp["servers"] as? NSDictionary else { return nil }
            return servers[serverKey] as? NSDictionary
        case .gemini, .antigravity, .minimaxCode:
            guard let servers = root["mcpServers"] as? NSDictionary else { return nil }
            return servers[serverKey] as? NSDictionary
        }
    }

    private static func mergeServerEntry(
        _ kind: SupportedAgentKind,
        desired: NSDictionary,
        into root: NSMutableDictionary,
        record: inout StateRecord,
        file: URL
    ) throws -> Bool {
        let servers: NSMutableDictionary
        switch kind {
        case .zcode:
            let mcp = try childObject(of: root, key: "mcp", path: "mcp", record: &record, file: file)
            servers = try childObject(of: mcp, key: "servers", path: "mcp.servers", record: &record, file: file)
        case .gemini, .antigravity, .minimaxCode:
            servers = try childObject(of: root, key: "mcpServers", path: "mcpServers", record: &record, file: file)
        }

        if let existing = servers[serverKey] as? NSDictionary, existing.isEqual(to: desired) {
            return false
        }
        servers[serverKey] = desired
        return true
    }

    private static func childObject(
        of parent: NSMutableDictionary,
        key: String,
        path: String,
        record: inout StateRecord,
        file: URL
    ) throws -> NSMutableDictionary {
        if let existing = parent[key] {
            guard let object = existing as? NSMutableDictionary else {
                throw InstallerError.unexpectedType(key: key, file: file)
            }
            return object
        }
        let object = NSMutableDictionary()
        parent[key] = object
        if !record.createdContainers.contains(path) {
            record.createdContainers.append(path)
        }
        return object
    }

    // MARK: - 文件读写

    private static func readObjectAllowingEmpty(at url: URL) throws -> (NSMutableDictionary, Bool) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw InstallerError.unreadable(url)
        }
        if data.isEmpty || (String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true) {
            return (NSMutableDictionary(), true)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let dictionary = json as? [String: Any],
              let root = mutableDeepCopy(of: dictionary) as? NSMutableDictionary else {
            throw InstallerError.malformed(url)
        }
        return (root, false)
    }

    private static func mutableDeepCopy(of value: Any) -> Any {
        switch value {
        case let dictionary as [String: Any]:
            let copy = NSMutableDictionary()
            for (key, item) in dictionary { copy[key] = mutableDeepCopy(of: item) }
            return copy
        case let array as [Any]:
            return NSMutableArray(array: array.map { mutableDeepCopy(of: $0) })
        default:
            return value
        }
    }

    private static func write(
        _ root: NSMutableDictionary,
        to url: URL,
        isExistingFile: Bool,
        defaultPermissions: Int16 = 0o644
    ) throws {
        let data = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        var permissions: Int16 = defaultPermissions
        if isExistingFile,
           let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let mode = attributes[.posixPermissions] as? NSNumber {
            permissions = mode.int16Value
        }
        try writeAtomically(data, to: url, permissions: permissions)
    }

    private static func backupOnce(original: URL) throws {
        let backup = backupURL(forConfig: original)
        guard !FileManager.default.fileExists(atPath: backup.path) else { return }
        do {
            try FileManager.default.copyItem(at: original, to: backup)
        } catch {
            throw InstallerError.backupFailed(backup, error.localizedDescription)
        }
    }

    private static func writeAtomically(_ data: Data, to url: URL, permissions: Int16) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).stagebar-\(UUID().uuidString).tmp")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: permissions]) else {
                throw InstallerError.writeFailed(url, "无法创建临时文件")
            }
            if rename(temp.path, url.path) != 0 {
                throw InstallerError.writeFailed(url, String(cString: strerror(errno)))
            }
        } catch {
            if fm.fileExists(atPath: temp.path) { try? fm.removeItem(at: temp) }
            if let err = error as? InstallerError { throw err }
            throw InstallerError.writeFailed(url, error.localizedDescription)
        }
    }

    // MARK: - 安装记录

    private struct StateRecord: Codable, Equatable {
        var configPath: String
        var createdFile: Bool = false
        var createdContainers: [String] = []
        var installedAt: Double = 0
    }

    static func didCreateConfigFile(
        at config: URL,
        for kind: SupportedAgentKind,
        stageBarDirectory: URL = defaultStageBarDirectory()
    ) -> Bool {
        guard let record = loadStates(stageBarDirectory: stageBarDirectory)[kind.rawValue] else { return false }
        return record.createdFile && record.configPath == config.path
    }

    private static func stateFileURL(stageBarDirectory: URL) -> URL {
        stageBarDirectory.appendingPathComponent("mcp-config-state.json")
    }

    private static func loadStates(stageBarDirectory: URL) -> [String: StateRecord] {
        let url = stateFileURL(stageBarDirectory: stageBarDirectory)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: StateRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func saveStates(_ states: [String: StateRecord], stageBarDirectory: URL) throws {
        let url = stateFileURL(stageBarDirectory: stageBarDirectory)
        if states.isEmpty {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(states)
        try writeAtomically(data, to: url, permissions: 0o600)
    }
}
