import Foundation

// MARK: - 统一物理 ACP Agent 协议抽象
//
// 所有后台/内置执行 Agent 均走标准 ACP v1 无头协议（`ACPDefaultImplementation`），
// 对外暴露「连通性自检（verifyConnectivity）」「任务派发（dispatch）」「取消（cancel）」「清理（shutdown）」。
// 验证结果回写 `agents` 表的 `capabilities_json`、`verified_at`、`verification_summary`，实现「一次验证、跨项目复用」。

enum AgentCapabilityTokens {
    static let systemPrefixes = ["cap:", "verified:"]

    // ACP 能力标签
    static let verifiedACPv1 = "verified:acp_v1"
    static let capHeadless = "cap:headless"
    static let capMultiSession = "cap:multi_session"
    static let capMCPHTTP = "cap:mcp_http"
    static let capMCPStdioBridge = "cap:mcp_stdio_bridge"

    static func isSystemCapability(_ tag: String) -> Bool {
        systemPrefixes.contains(where: { tag.hasPrefix($0) })
    }

    /// 保留原有非系统前缀标签，替换为最新的 `verifiedCapabilities`（按字母排序去重）。
    static func merge(existing: [String], verifiedCapabilities: Set<String>) -> [String] {
        var custom: [String] = []
        var seenCustom = Set<String>()
        for tag in existing {
            let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !isSystemCapability(trimmed) else { continue }
            if seenCustom.insert(trimmed).inserted {
                custom.append(trimmed)
            }
        }
        let systemSorted = verifiedCapabilities
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted()
        return custom + systemSorted
    }
}

/// 单项连通性检测明细（供 UI 展示与 MCP `verify_agent` 返回）。
struct AgentCheckItem: Equatable, Sendable, Identifiable {
    enum Outcome: String, Codable, Sendable {
        case passed
        case failed
        case skipped
    }

    var id: String { key }
    let key: String
    let label: String
    let outcome: Outcome
    let detail: String

    var jsonObject: [String: Any] {
        [
            "key": key,
            "label": label,
            "outcome": outcome.rawValue,
            "detail": detail
        ]
    }
}

/// 连通性自检报告。
struct AgentConnectivityReport: Equatable, Sendable {
    let agentID: String
    let displayName: String
    let channelType: AgentChannelType
    let reachable: Bool
    let status: AgentPoolStatus
    let verifiedCapabilities: Set<String>
    let summary: String
    let checks: [AgentCheckItem]
    let checkedAt: Int64

    var jsonObject: [String: Any] {
        [
            "agent_id": agentID,
            "display_name": displayName,
            "channel_type": channelType.rawValue,
            "reachable": reachable,
            "status": status.rawValue,
            "verified_capabilities": verifiedCapabilities.sorted(),
            "summary": summary,
            "checks": checks.map(\.jsonObject),
            "checked_at": checkedAt
        ]
    }
}

/// 验证上下文（可选传入项目目录作为 ACP 探测工作目录）。
struct AgentVerificationContext: Equatable, Sendable {
    var sampleProjectName: String? = nil
    var sampleRootPath: String? = nil

    init(sampleProjectName: String? = nil, sampleRootPath: String? = nil) {
        self.sampleProjectName = sampleProjectName
        self.sampleRootPath = sampleRootPath
    }
}

protocol Agent: AnyObject, Sendable {
    var agentID: String { get }
    var record: AgentRecord { get }
    var channelType: AgentChannelType { get }
    var capabilities: Set<String> { get }

    func verifyConnectivity(context: AgentVerificationContext) async -> AgentConnectivityReport
    func dispatch(
        _ request: TaskDispatchRequest,
        completion: @escaping @Sendable (Result<TaskDispatchResult, Error>) -> Void
    )
    func cancel(
        _ request: TaskCancelDispatchRequest,
        completion: @escaping @Sendable (Result<TaskCancelDispatchResult, Error>) -> Void
    )
    func shutdown()
}

protocol ACPAgent: Agent {
    var commandSpec: HeadlessCommandResolver.LaunchSpec? { get }
    var supportsHTTPMCP: Bool { get }
    func activeChildPIDs() -> [pid_t]
    func updateResourceUsage(_ sampled: [pid_t: (memoryBytes: UInt64, cpuPercent: Double)])
}
