import Foundation

// MARK: - ACP 默认实现（承载标准 ACP v1 无头通道）

final class ACPDefaultImplementation: ACPAgent, @unchecked Sendable {
    let record: AgentRecord
    private let runner: HeadlessACPRunner
    private let probeOverride: (@Sendable (AgentRecord, String) -> ACPProbeStatus)?

    var agentID: String { record.agentID }
    var channelType: AgentChannelType { record.channelType }
    var capabilities: Set<String> { Set(record.capabilities) }
    var commandSpec: HeadlessCommandResolver.LaunchSpec? { HeadlessCommandResolver.resolve(agent: record) }
    var supportsHTTPMCP: Bool { record.capabilities.contains(AgentCapabilityTokens.capMCPHTTP) }

    init(
        record: AgentRecord,
        runner: HeadlessACPRunner,
        probeOverride: (@Sendable (AgentRecord, String) -> ACPProbeStatus)? = nil
    ) {
        self.record = record
        self.runner = runner
        self.probeOverride = probeOverride
    }

    func verifyConnectivity(context: AgentVerificationContext) async -> AgentConnectivityReport {
        let nowMs = AgentMailNormalizer.currentTimestampMs()
        var checks: [AgentCheckItem] = []
        var caps = Set<String>()

        guard let spec = commandSpec else {
            let detail = record.commandPath.isEmpty
                ? "未配置 command_path"
                : "命令路径不可执行或未通过安全校验：\(record.commandPath)"
            checks.append(AgentCheckItem(key: "command_executable", label: "可执行文件", outcome: .failed, detail: detail))
            checks.append(AgentCheckItem(key: "acp_initialize", label: "ACP 协议握手", outcome: .skipped, detail: "前置命令校验未通过，跳过握手"))
            return AgentConnectivityReport(
                agentID: agentID,
                displayName: record.displayName,
                channelType: channelType,
                reachable: false,
                status: .offline,
                verifiedCapabilities: [],
                summary: "未通过 · \(detail)",
                checks: checks,
                checkedAt: nowMs
            )
        }

        checks.append(AgentCheckItem(
            key: "command_executable",
            label: "可执行文件",
            outcome: .passed,
            detail: spec.executablePath
        ))
        caps.insert(AgentCapabilityTokens.capHeadless)
        if record.concurrencyMode == .multiSession {
            caps.insert(AgentCapabilityTokens.capMultiSession)
        }

        let probeCWD = Self.resolvedProbeCWD(preferred: context.sampleRootPath)
        let probeStatus: ACPProbeStatus = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let status: ACPProbeStatus
                if let override = self.probeOverride {
                    status = override(self.record, probeCWD)
                } else {
                    let discovered = DiscoveredACPAgent(
                        id: self.record.agentID,
                        displayName: self.record.displayName,
                        commandPath: spec.executablePath,
                        arguments: spec.arguments,
                        symbolName: "terminal",
                        accentHex: "#3B82F6",
                        probeStatus: .probing
                    )
                    status = ACPDiscovery.probeAgent(discovered, cwd: probeCWD)
                }
                continuation.resume(returning: status)
            }
        }

        switch probeStatus {
        case .verified(let protoVersion, let title, let version):
            caps.insert(AgentCapabilityTokens.verifiedACPv1)
            if record.capabilities.contains(AgentCapabilityTokens.capMCPHTTP) {
                caps.insert(AgentCapabilityTokens.capMCPHTTP)
            } else {
                caps.insert(AgentCapabilityTokens.capMCPStdioBridge)
            }
            let verText = version.isEmpty ? "v\(protoVersion)" : "\(version) (ACP v\(protoVersion))"
            checks.append(AgentCheckItem(
                key: "acp_initialize",
                label: "ACP 协议握手",
                outcome: .passed,
                detail: "\(title) \(verText)"
            ))
            checks.append(AgentCheckItem(
                key: "headless_ready",
                label: "无头并行能力",
                outcome: .passed,
                detail: record.concurrencyMode == .multiSession ? "支持后台多会话并行" : "串行无头执行"
            ))
            return AgentConnectivityReport(
                agentID: agentID,
                displayName: record.displayName,
                channelType: channelType,
                reachable: true,
                status: .online,
                verifiedCapabilities: caps,
                summary: "已验证 · ACP \(verText) 就绪",
                checks: checks,
                checkedAt: nowMs
            )

        case .detectedUnverified(let note):
            let detail = note.isEmpty ? "initialize 握手超时或未返回合法 JSON-RPC 响应" : note
            checks.append(AgentCheckItem(
                key: "acp_initialize",
                label: "ACP 协议握手",
                outcome: .failed,
                detail: detail
            ))
            return AgentConnectivityReport(
                agentID: agentID,
                displayName: record.displayName,
                channelType: channelType,
                reachable: false,
                status: .offline,
                verifiedCapabilities: caps,
                summary: "握手未响应 · \(detail)",
                checks: checks,
                checkedAt: nowMs
            )

        case .probing:
            checks.append(AgentCheckItem(
                key: "acp_initialize",
                label: "ACP 协议握手",
                outcome: .failed,
                detail: "initialize 握手未完成"
            ))
            return AgentConnectivityReport(
                agentID: agentID,
                displayName: record.displayName,
                channelType: channelType,
                reachable: false,
                status: .offline,
                verifiedCapabilities: caps,
                summary: "握手未响应 · 请确认 CLI 支持 ACP 模式",
                checks: checks,
                checkedAt: nowMs
            )
        }
    }

    func dispatch(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    ) {
        runner.dispatch(request, completion: completion)
    }

    func cancel(
        _ request: TaskCancelDispatchRequest,
        completion: @escaping @Sendable (Result<TaskCancelDispatchResult, Error>) -> Void
    ) {
        runner.cancel(request, completion: completion)
    }

    func shutdown() {}

    func activeChildPIDs() -> [pid_t] {
        runner.activeChildPIDs()
    }

    func updateResourceUsage(_ sampled: [pid_t: (memoryBytes: UInt64, cpuPercent: Double)]) {
        runner.updateResourceUsage(sampled)
    }

    private static func resolvedProbeCWD(preferred: String?) -> String {
        if let preferred {
            let trimmed = preferred.trimmingCharacters(in: .whitespacesAndNewlines)
            var isDir: ObjCBool = false
            if !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir), isDir.boolValue {
                return trimmed
            }
        }
        return FileManager.default.temporaryDirectory.path
    }
}

// MARK: - 统一物理 ACP Agent 注册表

final class AgentRegistry: @unchecked Sendable {
    let mailStore: AgentMailStore
    let sharedACPRunner: HeadlessACPRunner
    private let acpProbeOverride: (@Sendable (AgentRecord, String) -> ACPProbeStatus)?

    private let lock = NSLock()
    private var reportsByAgentID: [String: AgentConnectivityReport] = [:]

    init(
        mailStore: AgentMailStore,
        sharedACPRunner: HeadlessACPRunner,
        acpProbeOverride: (@Sendable (AgentRecord, String) -> ACPProbeStatus)? = nil
    ) {
        self.mailStore = mailStore
        self.sharedACPRunner = sharedACPRunner
        self.acpProbeOverride = acpProbeOverride
    }

    func agent(for agentID: String) -> (any Agent)? {
        guard let record = try? mailStore.fetchAgent(id: agentID), !record.archived else {
            return nil
        }
        return makeAgent(for: record)
    }

    func allAgents(includeArchived: Bool = false) -> [any Agent] {
        guard let records = try? mailStore.listAgents(includeArchived: includeArchived) else {
            return []
        }
        return records.compactMap(makeAgent(for:))
    }

    func cachedReport(for agentID: String) -> AgentConnectivityReport? {
        lock.withLock {
            reportsByAgentID[agentID]
        }
    }

    private func cacheReport(_ report: AgentConnectivityReport) {
        lock.withLock {
            reportsByAgentID[report.agentID] = report
        }
    }

    @discardableResult
    func verifyAgent(
        id agentID: String,
        context: AgentVerificationContext = AgentVerificationContext()
    ) async throws -> AgentConnectivityReport {
        guard let record = try mailStore.fetchAgent(id: agentID), !record.archived else {
            throw AgentCollaborationError(code: "agent_not_found", message: "Agent 不存在或已归档：\(agentID)")
        }
        guard let agent = makeAgent(for: record) else {
            throw AgentCollaborationError(
                code: "unsupported_channel",
                message: "Agent「\(record.displayName)」通道类型为 \(record.channelType.rawValue)，当前仅支持 ACP 协议 Agent"
            )
        }
        let report = await agent.verifyConnectivity(context: context)
        _ = try mailStore.saveAgentVerification(
            agentID: record.agentID,
            status: report.status,
            verifiedCapabilities: report.verifiedCapabilities,
            summary: report.summary,
            checkedAt: report.checkedAt
        )
        cacheReport(report)
        return report
    }

    @discardableResult
    func verifyAll(context: AgentVerificationContext = AgentVerificationContext()) async -> [AgentConnectivityReport] {
        let agents = allAgents(includeArchived: false)
        var reports: [AgentConnectivityReport] = []
        for agent in agents {
            let report = await agent.verifyConnectivity(context: context)
            _ = try? mailStore.saveAgentVerification(
                agentID: agent.agentID,
                status: report.status,
                verifiedCapabilities: report.verifiedCapabilities,
                summary: report.summary,
                checkedAt: report.checkedAt
            )
            cacheReport(report)
            reports.append(report)
        }
        return reports
    }

    func shutdownAll() {
        sharedACPRunner.shutdownAll()
    }

    private func makeAgent(for record: AgentRecord) -> (any Agent)? {
        switch record.channelType {
        case .acp:
            return ACPDefaultImplementation(
                record: record,
                runner: sharedACPRunner,
                probeOverride: acpProbeOverride
            )
        case .gui, .cli:
            return nil
        }
    }
}
