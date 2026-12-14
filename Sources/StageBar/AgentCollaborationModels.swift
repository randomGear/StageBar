import Foundation

// MARK: - 多 Agent 协作框架（Phase 1）
//
// 把「物理 Agent」（一个 CLI、一个桌面 App）和「项目里的虚拟角色」（planner / developer / reviewer…）分开：
// 角色是项目里的分工，Agent 是干活的实体。角色可以热切换到另一个 Agent；流转事件里留下的是当时的物理快照，
// 之后再怎么改绑定，历史事件都不变。
//
// 这个文件只有类型和纯规则（不碰数据库、不碰 AppKit）。存储在 `AgentCollaborationStore.swift`，
// MCP 工具在 `AgentMCPServer+Collaboration.swift`。

/// Agent 走哪条通道干活。
enum AgentChannelType: String, Codable, Sendable, CaseIterable {
    case acp
    case cli
    case gui

    /// 这条通道的 Agent 默认能同时接几个会话：桌面 App 同一时刻只能有一个人在前台，子进程可以并行。
    var defaultConcurrencyMode: AgentConcurrencyMode {
        self == .gui ? .exclusive : .multiSession
    }
}

enum AgentConcurrencyMode: String, Codable, Sendable, CaseIterable {
    case multiSession = "multi_session"
    case serialQueue = "serial_queue"
    case exclusive
}

/// Agent 现在能不能接活。
enum AgentPoolStatus: String, Codable, Sendable, CaseIterable {
    /// 找得到、能联系上，但更细的状态不知道。
    case online
    /// 空闲。
    case idle
    /// 正在干活，或者停下来等人确认。
    case busy
    /// 没装、没在运行，或者探测不到。
    case offline
}

/// 这一行是谁建的：自动发现，还是人 / MCP 注册的。
enum AgentSource: String, Codable, Sendable {
    case discovered
    case manual
}

/// 项目里的角色能做什么。
enum RolePermissionMode: String, Codable, Sendable, CaseIterable {
    case writeExclusive = "write_exclusive"
    case readWrite = "read_write"
    case readOnly = "read_only"
}

/// 任务流转的动作。`create` / `circuit_break` 只出现在事件时间线里，不是调用方能发起的动作。
enum TaskAction: String, Codable, Sendable, CaseIterable {
    case create
    case advance
    case reject
    case reassign
    case testReport = "test_report"
    case circuitBreak = "circuit_break"
    case close

    /// 调用方在 `update_task` 里能发起的动作。
    static let callable: [TaskAction] = [.advance, .reject, .reassign, .testReport, .close]
}

/// 常用的阶段名。阶段本身是自由的标识，这里只是约定；熔断只认「是不是终态」。
enum TaskStage {
    static let design = "design"
    static let implement = "implement"
    static let review = "review"
    static let test = "test"
    static let done = "done"
    static let needsHuman = "needs_human"
    static let cancelled = "cancelled"

    /// 到了这些阶段，熔断不再管它：`done` / `cancelled` 是结单，`needs_human` 是已经交给人了。
    static let terminal: Set<String> = [done, cancelled, needsHuman]
    /// 结单：不再流转。
    static let closed: Set<String> = [done, cancelled]

    /// 阶段标识：1 ~ 32 个小写字母、数字、`_`、`-`。
    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (1...AgentCollaborationLimits.stage).contains(trimmed.count),
              trimmed.unicodeScalars.allSatisfy({ Self.isStageScalar($0) }) else { return nil }
        return trimmed
    }

    private static func isStageScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII
            && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-")
    }
}

// MARK: - 记录

struct AgentRecord: Equatable, Sendable, Identifiable {
    var id: String { agentID }
    let agentID: String
    var displayName: String
    var channelType: AgentChannelType
    var modelID: String
    /// GUI 通道的 Bundle ID；其余为空串。
    var bundleID: String
    /// ACP / CLI 通道的可执行文件路径；其余为空串。
    var commandPath: String
    /// ACP / CLI 通道的自定义/桥接启动参数（例如 `["-y", "@agentclientprotocol/claude-agent-acp"]`）；空数组表示按默认规格解析。
    var commandArgs: [String] = []
    var concurrencyMode: AgentConcurrencyMode
    var source: AgentSource
    var status: AgentPoolStatus
    var archived: Bool
    var createdAt: Int64
    var updatedAt: Int64
    var capabilities: [String]
    /// 上次连通性验证毫秒时间戳；nil = 从未验证。
    var verifiedAt: Int64? = nil
    /// 最近一次连通性验证的简洁结论。
    var verificationSummary: String = ""
    /// 单个 Agent 独立的无头/交互权限审批策略覆写；nil 表示跟随全局默认策略（`AppStorage.loadDefaultACPPermissionPolicy()`）。
    var permissionPolicyOverride: HeadlessPermissionPolicy? = nil

    /// 是否已通过至少一次连通性验证（`verified_at` 非空或包含 `verified:*` 能力标签）。
    var isConnectivityVerified: Bool {
        verifiedAt != nil || capabilities.contains(where: { $0.hasPrefix("verified:") })
    }

    /// 显示名还是自动写入的占位（就是 Bundle ID、命令路径或 ID 本身）。只有占位名字允许被之后的自动发现换成正经标签；
    /// 人或 MCP 起的名字一律不动。
    var hasPlaceholderDisplayName: Bool {
        displayName == agentID
            || (!bundleID.isEmpty && displayName == bundleID)
            || (!commandPath.isEmpty && displayName == commandPath)
    }

    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "agent_id": agentID,
            "display_name": displayName,
            "channel_type": channelType.rawValue,
            "model_id": modelID,
            "bundle_id": bundleID,
            "command_path": commandPath,
            "concurrency_mode": concurrencyMode.rawValue,
            "source": source.rawValue,
            "status": status.rawValue,
            "archived": archived,
            "capabilities": capabilities,
            "verification_summary": verificationSummary,
            "updated_at": updatedAt
        ]
        if !commandArgs.isEmpty { dict["command_args"] = commandArgs }
        if let verifiedAt { dict["verified_at"] = verifiedAt }
        dict["permission_policy"] = permissionPolicyOverride?.rawValue ?? "inherit"
        return dict
    }
}

struct ProjectRoleRecord: Equatable, Sendable, Identifiable {
    var id: String { "\(projectID):\(role)" }
    let projectID: String
    let role: String
    /// nil = 没绑定 Agent。
    var agentID: String?
    var permissionMode: RolePermissionMode
    var windowTitleHint: String
    /// 和哪些角色互斥（双向生效：写在任意一边都算）。存的是角色名。
    var exclusiveWith: [String]
    var responsibility: String
    var createdAt: Int64
    var updatedAt: Int64

    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "role": role,
            "permission_mode": permissionMode.rawValue,
            "exclusive_with": exclusiveWith,
            "window_title_hint": windowTitleHint,
            "responsibility": responsibility
        ]
        if let agentID { dict["agent_id"] = agentID }
        return dict
    }
}

struct TaskRecord: Equatable, Sendable, Identifiable {
    var id: String { taskID }
    let taskID: String
    let projectID: String
    /// 关联的协作单；那一单被删掉之后是 nil（下次联动发信会另开一单并重新关联）。
    var threadID: String?
    var title: String
    var stage: String
    var ownerRole: String
    var transitionCount: Int
    var rejectionCount: Int
    /// 打回这么多次就熔断；0 = 不限。
    var maxRejections: Int
    /// 流转这么多次就熔断；0 = 不限。
    var maxTransitions: Int
    var testStatus: String
    /// 乐观锁：每次改动加一。
    var version: Int
    let createdByRole: String
    let createdAt: Int64
    var updatedAt: Int64
    var description: String
    /// 并发拆出来的子任务挂在哪个父任务下；nil = 顶层任务。建任务时定下，之后不改。
    var parentTaskID: String? = nil
    /// 显式依赖的同项目上游任务（多分支汇合用），运行中可以补 / 改。
    var dependsOn: [String] = []

    /// `includeDescription`：列表里不带长正文（200 条 × 8000 字太占地方），按任务单查时才带。
    func jsonObject(includeDescription: Bool = true) -> [String: Any] {
        var dict: [String: Any] = [
            "task_id": taskID,
            "project_id": projectID,
            "title": title,
            "stage": stage,
            "owner_role": ownerRole,
            "transition_count": transitionCount,
            "rejection_count": rejectionCount,
            "max_rejections": maxRejections,
            "max_transitions": maxTransitions,
            "test_status": testStatus,
            "version": version,
            "created_by_role": createdByRole,
            "created_at": createdAt,
            "updated_at": updatedAt,
            "depends_on": dependsOn
        ]
        if let threadID { dict["thread_id"] = threadID }
        // 顶层任务写 null，不省略：调用方要靠它分清「顶层」和「字段不存在」
        dict["parent_task_id"] = parentTaskID ?? NSNull()
        if includeDescription { dict["description"] = description }
        return dict
    }
}

struct TaskEventRecord: Equatable, Sendable, Identifiable {
    var id: String { eventID }
    let eventID: String
    let taskID: String
    let projectID: String
    /// 同一个任务里从 1 严格递增。
    let seq: Int
    let action: TaskAction
    let fromStage: String
    let toStage: String
    let fromRole: String
    let toRole: String
    /// 事件发生那一刻 `from_role` 绑定的 Agent 和它的模型。之后改绑定不影响这一行。
    let actorAgentID: String
    let actorModelID: String
    let testPassed: Bool?
    let createdAt: Int64
    let testCommand: String
    let testSummary: String
    let deviationNote: String

    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "event_id": eventID,
            "task_id": taskID,
            "seq": seq,
            "action": action.rawValue,
            "to_stage": toStage,
            "from_role": fromRole,
            "to_role": toRole,
            "actor_agent_id": actorAgentID,
            "actor_model_id": actorModelID,
            "created_at": createdAt
        ]
        if !fromStage.isEmpty { dict["from_stage"] = fromStage }
        if let testPassed { dict["test_passed"] = testPassed }
        if !testCommand.isEmpty { dict["test_command"] = testCommand }
        if !testSummary.isEmpty { dict["test_summary"] = testSummary }
        if !deviationNote.isEmpty { dict["deviation_note"] = deviationNote }
        return dict
    }
}

// MARK: - 启动项目角色实例（`start_project_roles` MCP 工具入参 / 出参）

struct StartProjectRolesRequest: Equatable, Sendable {
    var project: String
    /// 要启动的角色列表；nil 或空数组表示启动该项目下所有已绑定 Agent 的角色。
    var roles: [String]? = nil
    /// true = 即使已有该角色的活跃 ACP 实例，也强制新建一个并行副本（如 `Claude Code #2`）。
    var forceNew: Bool = false
    /// 启动 ACP 实例后是否自动打开/聚焦「AI 协作台」ACP 会话视图，默认 true。
    var openWorkspace: Bool = true
    /// 可选：会话就绪后自动发送的首轮指令（如让角色先 `register_session` 并检查收件箱待命）。
    var prompt: String? = nil
    /// 可选：统一覆写本次启动的所有 ACP 角色模型 ID（优先级低于 `roleModels[role]`，高于 Agent Pool 默认模型）。
    var modelID: String? = nil
    /// 可选：按角色名分别覆写模型 ID（例如 `["developer": "gemini-4-neon-xhigh", "reviewer": "opus"]`）。
    var roleModels: [String: String] = [:]
    /// 可选：当项目尚未配置角色时，按指定模板 ID（或 `"default"`）自动初始化角色再启动；省略且项目无角色时自动尝试默认模板。
    var template: String? = nil
    /// 可选：当项目尚不存在或未设 `root_path` 时一并写入的项目根目录。
    var rootPath: String? = nil
}

// MARK: - 全局角色协作模板（Role Templates）

struct RoleTemplateRoleSpec: Codable, Equatable, Sendable {
    var role: String
    var agentID: String? = nil
    var permissionMode: RolePermissionMode = .readWrite
    var exclusiveWith: [String] = []
    var responsibility: String = ""
    var windowTitleHint: String = ""
    var modelID: String? = nil

    enum CodingKeys: String, CodingKey {
        case role
        case agentID = "agent_id"
        case permissionMode = "permission_mode"
        case exclusiveWith = "exclusive_with"
        case responsibility
        case windowTitleHint = "window_title_hint"
        case modelID = "model_id"
    }

    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "role": role,
            "permission_mode": permissionMode.rawValue,
            "exclusive_with": exclusiveWith,
            "responsibility": responsibility
        ]
        if let agentID, !agentID.isEmpty { dict["agent_id"] = agentID }
        if !windowTitleHint.isEmpty { dict["window_title_hint"] = windowTitleHint }
        if let modelID, !modelID.isEmpty { dict["model_id"] = modelID }
        return dict
    }
}

struct RoleTemplateRecord: Identifiable, Equatable, Sendable {
    var id: String { templateID }
    let templateID: String
    var displayName: String
    var description: String
    var isDefault: Bool
    var roles: [RoleTemplateRoleSpec]
    let createdAt: Int64
    var updatedAt: Int64

    var jsonObject: [String: Any] {
        [
            "template_id": templateID,
            "display_name": displayName,
            "description": description,
            "is_default": isDefault,
            "roles": roles.map(\.jsonObject),
            "created_at": createdAt,
            "updated_at": updatedAt
        ]
    }
}

struct StartProjectRoleOutcome: Equatable, Sendable {
    let role: String
    let agentID: String?
    let displayName: String
    let channelType: String
    /// `"started"` | `"reused"` | `"launched_app"` | `"already_running"` | `"skipped"` | `"error"`
    let state: String
    let sessionID: String?
    let instanceTitle: String?
    let modelID: String?
    let detail: String

    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "role": role,
            "display_name": displayName,
            "channel_type": channelType,
            "state": state,
            "detail": detail
        ]
        if let agentID { dict["agent_id"] = agentID }
        if let sessionID { dict["session_id"] = sessionID }
        if let instanceTitle { dict["instance_title"] = instanceTitle }
        if let modelID, !modelID.isEmpty { dict["model_id"] = modelID }
        return dict
    }
}

struct StartProjectRolesResult: Equatable, Sendable {
    let projectID: String
    let projectName: String
    let rootPath: String
    let outcomes: [StartProjectRoleOutcome]

    var jsonObject: [String: Any] {
        [
            "project_id": projectID,
            "project_name": projectName,
            "root_path": rootPath,
            "started_count": outcomes.filter { $0.state == "started" || $0.state == "launched_app" }.count,
            "reused_count": outcomes.filter { $0.state == "reused" || $0.state == "already_running" }.count,
            "outcomes": outcomes.map(\.jsonObject)
        ]
    }
}

// MARK: - 标识与上限

enum AgentID {
    /// 人 / MCP 手动注册的 Agent。
    static let manualPrefix = "manual:"
    static let guiPrefix = "gui:"
    static let acpPrefix = "acp:"

    static func gui(_ bundleID: String) -> String { guiPrefix + bundleID }
    static func acp(_ agentID: String) -> String { acpPrefix + agentID }

    /// `manual:<slug>`：slug 是 1 ~ 64 个小写字母、数字、`.`、`_`、`-`。
    static func normalizeManual(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix(manualPrefix) else { return nil }
        let slug = String(trimmed.dropFirst(manualPrefix.count))
        guard (1...64).contains(slug.count), slug.unicodeScalars.allSatisfy(isSlugScalar) else { return nil }
        return manualPrefix + slug
    }

    /// 已有 Agent 的 ID（任何前缀）：只去首尾空白、卡长度、不许带控制字符和空白。
    static func normalizeExisting(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= AgentCollaborationLimits.agentID else { return nil }
        guard !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return trimmed
    }

    private static func isSlugScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII
            && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "_" || scalar == "-")
    }
}

enum AgentCollaborationLimits {
    static let agentID = 128
    static let displayName = 120
    static let modelID = 120
    static let commandPath = 1024
    static let capability = 64
    static let capabilities = 32
    static let exclusiveWith = 32
    static let responsibility = 2000
    static let taskTitle = 200
    static let taskDescription = 8000
    static let stage = 32
    static let deviationNote = 2000
    static let testCommand = 500
    static let testSummary = 2000
    static let maxRejections = 100
    static let maxTransitions = 1000
    static let taskQueryLimit = 200
    /// 一个任务最多显式依赖几个上游任务。
    static let dependsOn = 32
    static let agentsPerConfigure = 64
    static let rolesPerConfigure = 64
}

/// 校验 `manual:*` 及无头 ACP/CLI 的 `command_path`，防止本地免鉴权 MCP 被滥用拉起通用 Shell / 解释器 / 高危系统工具。
enum AgentCommandPathGuard {
    static let blockedExecutables: Set<String> = [
        "sh", "bash", "zsh", "dash", "csh", "tcsh", "fish", "ksh", "rksh", "mksh", "ash",
        "env", "sudo", "su", "doas", "osascript", "open",
        "python", "python2", "python3", "perl", "ruby", "node", "nodejs", "deno", "bun", "php", "lua",
        "pwsh", "powershell", "tclsh", "expect", "awk", "gawk", "mawk", "sed", "xargs",
        "curl", "wget", "nc", "ncat", "netcat", "socat", "ssh", "scp", "sftp", "rsync",
        "rm", "rmdir", "dd", "mkfs", "diskutil", "launchctl", "kill", "killall", "pkill",
        "chmod", "chown", "chgrp", "eval", "exec", "nohup", "screen", "tmux", "at", "crontab",
        "security", "defaults", "plutil", "sqlite3", "base64", "xxd", "tar", "zip", "unzip"
    ]

    /// 校验 `command_path`：
    /// 1. 必须是绝对路径（以 `/` 开头），不含控制字符、换行或 `..` 路径段；
    /// 2. 路径本身的文件名及（若文件存在）符号链接解析后的真实文件名不得命中通用 Shell / 解释器 / 高危系统工具黑名单。
    @discardableResult
    static func validate(_ rawPath: String) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentCollaborationError(code: "invalid_command_path", message: "command_path 不能为空")
        }
        guard trimmed.hasPrefix("/") else {
            throw AgentCollaborationError(code: "invalid_command_path", message: "command_path 必须是绝对路径：\(trimmed)")
        }
        guard !trimmed.contains("\0"), !trimmed.contains("\n"), !trimmed.contains("\r") else {
            throw AgentCollaborationError(code: "invalid_command_path", message: "command_path 不能包含控制字符或换行")
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains("..") else {
            throw AgentCollaborationError(code: "invalid_command_path", message: "command_path 不能包含上级目录跳转（..）：\(trimmed)")
        }

        let rawName = URL(fileURLWithPath: trimmed).lastPathComponent.lowercased()
        guard !rawName.isEmpty, rawName != "/" else {
            throw AgentCollaborationError(code: "invalid_command_path", message: "command_path 必须指向具体的可执行文件：\(trimmed)")
        }
        if isBlockedExecutableName(rawName) {
            throw AgentCollaborationError(
                code: "invalid_command_path",
                message: "出于安全限制，command_path 不允许指向通用 Shell、解释器或系统危险工具（\(rawName)）"
            )
        }

        if FileManager.default.fileExists(atPath: trimmed) {
            let resolvedName = URL(fileURLWithPath: trimmed)
                .resolvingSymlinksInPath()
                .lastPathComponent
                .lowercased()
            if isBlockedExecutableName(resolvedName) {
                throw AgentCollaborationError(
                    code: "invalid_command_path",
                    message: "出于安全限制，command_path 解析符号链接后指向通用 Shell、解释器或系统危险工具（\(resolvedName)）"
                )
            }
        }

        return trimmed
    }

    static func isBlockedExecutableName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if blockedExecutables.contains(lower) {
            return true
        }
        let versionedPrefixes = ["python", "perl", "ruby", "php", "lua", "node"]
        for prefix in versionedPrefixes where lower.hasPrefix(prefix) && lower.count > prefix.count {
            let suffix = lower.dropFirst(prefix.count)
            if let first = suffix.first, first.isNumber || first == "." || first == "-" {
                if suffix.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }) {
                    return true
                }
            }
        }
        return false
    }
}

// MARK: - 错误

/// 协作工具的业务错误。`code` 原样进工具结果（JSON），调用方按码处理。
struct AgentCollaborationError: Error, Equatable {
    let code: String
    let message: String
    /// 乐观锁冲突时带上现在的值，调用方据此决定要不要重试。
    var currentVersion: Int?
    var currentStage: String?

    static func invalid(_ message: String) -> AgentCollaborationError {
        AgentCollaborationError(code: "invalid_argument", message: message)
    }

    static func versionConflict(expected: Int, current: Int, currentStage: String) -> AgentCollaborationError {
        AgentCollaborationError(
            code: "version_conflict",
            message: "任务已被别人改动：expected_version 是 \(expected)，现在是 \(current)（当前阶段 \(currentStage)）。先 query_tasks 看一眼最新情况再决定",
            currentVersion: current, currentStage: currentStage
        )
    }

    static func stageConflict(expected: String, current: String, currentVersion: Int) -> AgentCollaborationError {
        AgentCollaborationError(
            code: "stage_conflict",
            message: "任务已经不在「\(expected)」这个阶段了，现在是「\(current)」（version \(currentVersion)）。先 query_tasks 看一眼最新情况再决定",
            currentVersion: currentVersion, currentStage: current
        )
    }

    var jsonObject: [String: Any] {
        var dict: [String: Any] = ["code": code, "message": message]
        if let currentVersion { dict["current_version"] = currentVersion }
        if let currentStage { dict["current_stage"] = currentStage }
        return dict
    }
}

// MARK: - 任务流转的纯规则

/// 输入「任务现在是什么样」和「这次要做什么」，输出「之后是什么样」。不碰数据库，存储层只负责把它写进去。
enum TaskFlow {
    struct Transition: Equatable {
        var toStage: String?
        var toRole: String?
        var testPassed: Bool?
        /// 人工介入之后调高上限再推进；不传就沿用任务原来的上限。
        var maxRejections: Int?
        var maxTransitions: Int?
    }

    struct Outcome: Equatable {
        /// 流转之后的阶段；触发熔断时是 `needs_human`。
        var stage: String
        /// 这次动作本来要把任务挪到的阶段（没被熔断改写之前的那一个）。
        var intendedStage: String
        var ownerRole: String
        var transitionCount: Int
        var rejectionCount: Int
        var testStatus: String
        var maxRejections: Int
        var maxTransitions: Int
        var version: Int
        /// 这次流转之后触发了熔断（`stage` 已经是 `needs_human`）。
        var circuitBroken: Bool
    }

    static func apply(action: TaskAction, to task: TaskRecord, transition: Transition) throws -> Outcome {
        guard TaskAction.callable.contains(action) else {
            throw AgentCollaborationError.invalid("这个动作不能在这里发起：\(action.rawValue)")
        }
        var stage = task.stage
        var owner = task.ownerRole
        var transitionCount = task.transitionCount
        var rejectionCount = task.rejectionCount
        var testStatus = task.testStatus

        switch action {
        case .advance:
            guard let toStage = transition.toStage, !toStage.isEmpty else {
                throw AgentCollaborationError.invalid("advance 需要 to_stage（推进到哪个阶段）")
            }
            guard toStage != task.stage else {
                throw AgentCollaborationError.invalid("推进必须换一个阶段（任务已经在「\(task.stage)」）；只换负责人请用 reassign")
            }
            stage = toStage
            transitionCount += 1
        case .reject:
            // 不指定阶段就留在当前阶段，只记一次打回
            if let toStage = transition.toStage, !toStage.isEmpty { stage = toStage }
            rejectionCount += 1
            transitionCount += 1
        case .reassign:
            guard let toRole = transition.toRole, toRole != task.ownerRole else {
                throw AgentCollaborationError.invalid("reassign 需要 to_role，而且得是另一个角色（现在的负责人是「\(task.ownerRole)」）")
            }
            owner = toRole
            if let toStage = transition.toStage, !toStage.isEmpty { stage = toStage }
            transitionCount += 1
        case .testReport:
            // 上报测试不改阶段、不换负责人：否则就能绕开流转计数
            guard transition.toStage == nil, transition.toRole == nil else {
                throw AgentCollaborationError.invalid("test_report 只上报测试结果，不改阶段和负责人；要流转请用 advance / reassign")
            }
            guard transition.testPassed != nil else {
                throw AgentCollaborationError.invalid("test_report 需要 test_passed（true / false）")
            }
        case .close:
            let target = transition.toStage ?? TaskStage.done
            guard TaskStage.closed.contains(target) else {
                throw AgentCollaborationError.invalid("close 只能流向 \(TaskStage.done) 或 \(TaskStage.cancelled)，收到「\(target)」")
            }
            stage = target
        case .create, .circuitBreak:
            throw AgentCollaborationError.invalid("这个动作不能在这里发起：\(action.rawValue)")
        }

        if action != .reassign, let toRole = transition.toRole, !toRole.isEmpty { owner = toRole }
        // 任何动作都可以顺带上报测试结果
        if let passed = transition.testPassed { testStatus = passed ? "passed" : "failed" }
        let maxRejections = transition.maxRejections ?? task.maxRejections
        let maxTransitions = transition.maxTransitions ?? task.maxTransitions
        let broken = shouldCircuitBreak(
            stage: stage, rejectionCount: rejectionCount, maxRejections: maxRejections,
            transitionCount: transitionCount, maxTransitions: maxTransitions
        )
        return Outcome(
            stage: broken ? TaskStage.needsHuman : stage,
            intendedStage: stage,
            ownerRole: owner,
            transitionCount: transitionCount,
            rejectionCount: rejectionCount,
            testStatus: testStatus,
            maxRejections: maxRejections,
            maxTransitions: maxTransitions,
            version: task.version + 1,
            circuitBroken: broken
        )
    }

    /// 流转之后还没到终态，而且打回或流转的次数撞到了上限（上限是 0 = 不限）。
    static func shouldCircuitBreak(
        stage: String, rejectionCount: Int, maxRejections: Int,
        transitionCount: Int, maxTransitions: Int
    ) -> Bool {
        guard !TaskStage.terminal.contains(stage) else { return false }
        if maxRejections > 0, rejectionCount >= maxRejections { return true }
        if maxTransitions > 0, transitionCount >= maxTransitions { return true }
        return false
    }
}

// MARK: - 任务之间的连接（Phase 1.5）：父子与依赖的纯规则

/// 校验「把一个任务的父子 / 依赖关系改成这样」合不合规矩。只看纯数据，不碰数据库：
/// 存储层把项目里现有的连接关系读出来交给它，再把它的结论变成结构化错误。
///
/// 父子（`parent_task_id`）和依赖（`depends_on`）是两种不同的关系，分开查环：父子说的是「谁拆出来的」，
/// 必须是一片森林；依赖说的是「等谁做完」，必须是有向无环图。「A 是 B 的子任务、B 又依赖 A」合在一起看是个环，
/// 但 A 并不等 B，不是死锁，所以不拦。同一个任务里的 `reject` 是任务内部的返工，不经过这里。
enum TaskLinkRules {
    /// 一个任务的连接关系。
    struct Links: Equatable, Sendable {
        var parent: String?
        var dependsOn: [String]

        init(parent: String? = nil, dependsOn: [String] = []) {
            self.parent = parent
            self.dependsOn = dependsOn
        }
    }

    /// `depends_on` 的规范化：按任务 ID 的格式卡一遍（去首尾空白）、去重、卡上限。
    /// nil = 调用方没传这个参数（流转时不改）；空数组是「不依赖任何任务」。
    static func normalizedDependsOn(_ raw: [String]?) throws -> [String]? {
        guard let raw else { return nil }
        guard raw.count <= AgentCollaborationLimits.dependsOn else {
            throw AgentCollaborationError.invalid(
                "depends_on 最多 \(AgentCollaborationLimits.dependsOn) 项，收到 \(raw.count) 项"
            )
        }
        var result: [String] = []
        for item in raw {
            guard let taskID = AgentID.normalizeExisting(item) else {
                throw AgentCollaborationError.invalid("depends_on 里有不合法的任务 ID：「\(item)」")
            }
            if !result.contains(taskID) { result.append(taskID) }
        }
        return result
    }

    /// 校验「把 `taskID` 的连接关系换成 `proposed`」。返回第一条不合规矩的地方；没有就返回 nil。
    /// - `taskID`：nil = 新建任务（还没有 ID，不可能是别的任务的父任务或上游）。
    /// - `known`：项目里其余任务现在的连接关系。只有同项目的任务才算「找得到」；`isForeign` 用来区分
    ///   「不存在」和「在别的项目里」。
    static func violation(
        taskID: String?, proposed: Links, known: [String: Links], isForeign: (String) -> Bool
    ) -> AgentCollaborationError? {
        func referenceProblem(_ id: String, name: String) -> AgentCollaborationError? {
            if id == taskID {
                return AgentCollaborationError(code: "task_self_reference", message: "\(name) 不能指向任务自己：\(id)")
            }
            guard known[id] == nil else { return nil }
            if isForeign(id) {
                return AgentCollaborationError(
                    code: "task_cross_project", message: "\(name) 指向的任务「\(id)」不属于同一个项目"
                )
            }
            return AgentCollaborationError(code: "task_not_found", message: "\(name) 指向的任务不存在：\(id)")
        }

        if let parent = proposed.parent, let problem = referenceProblem(parent, name: "parent_task_id") {
            return problem
        }
        for upstream in proposed.dependsOn {
            if let problem = referenceProblem(upstream, name: "depends_on") { return problem }
        }

        // 父子关系必须是一片森林：沿「父任务的父任务」往上走，走回见过的就是环
        if let start = taskID ?? proposed.parent {
            var parents: [String: String] = [:]
            for (id, links) in known {
                if let parent = links.parent { parents[id] = parent }
            }
            if let taskID, let parent = proposed.parent { parents[taskID] = parent }
            var chain = [start]
            var current = start
            while let parent = parents[current] {
                if let revisit = chain.firstIndex(of: parent) {
                    let loop = Array(chain[revisit...]) + [parent]
                    return AgentCollaborationError(
                        code: "parent_cycle",
                        message: "parent_task_id 成环（父任务不能既是它的祖先又是它的后代）："
                            + loop.joined(separator: " → ")
                    )
                }
                chain.append(parent)
                current = parent
            }
        }

        // 依赖关系必须是有向无环图：从「改完之后它依赖谁」出发顺着依赖往下走，走回它自己就是环。
        // 新建的任务还没有人依赖，走不回来，不用查。
        guard let taskID, !proposed.dependsOn.isEmpty else { return nil }
        var dependsOn = known.mapValues(\.dependsOn)
        dependsOn[taskID] = proposed.dependsOn
        var previous: [String: String] = [:]
        var stack: [String] = []
        for upstream in proposed.dependsOn.reversed() {
            stack.append(upstream)
            previous[upstream] = taskID
        }
        var visited = Set<String>()
        while let current = stack.popLast() {
            if current == taskID {
                var loop = [taskID]
                var walker = previous[taskID] ?? taskID
                while walker != taskID, loop.count <= dependsOn.count + 1 {
                    loop.append(walker)
                    walker = previous[walker] ?? taskID
                }
                loop.append(taskID)
                return AgentCollaborationError(
                    code: "dependency_cycle",
                    message: "depends_on 成环（这个任务间接地等起了自己）：\(loop.joined(separator: " → "))"
                )
            }
            guard visited.insert(current).inserted else { continue }
            for next in (dependsOn[current] ?? []).reversed() {
                if next == taskID || previous[next] == nil { previous[next] = current }
                stack.append(next)
            }
        }
        return nil
    }
}

// MARK: - 项目角色的互斥规则

/// 校验「这个项目应用完这次改动之后」的角色配置。返回第一条不合规矩的地方；没有就返回 nil。
enum ProjectRolePolicy {
    static func violation(roles: [ProjectRoleRecord], agents: [String: AgentRecord]) -> AgentCollaborationError? {
        let ordered = roles.sorted { $0.role < $1.role }

        for role in ordered {
            guard let agentID = role.agentID else { continue }
            guard let agent = agents[agentID] else {
                return AgentCollaborationError(code: "agent_not_found", message: "角色「\(role.role)」绑定的 Agent 不存在：\(agentID)")
            }
            guard !agent.archived else {
                return AgentCollaborationError(code: "agent_archived", message: "角色「\(role.role)」绑定的 Agent 已归档：\(agentID)")
            }
        }

        let writers = ordered.filter { $0.permissionMode == .writeExclusive }.map { $0.role }
        guard writers.count <= 1 else {
            let names = writers.joined(separator: "、")
            return AgentCollaborationError(
                code: "write_exclusive_conflict", message: "一个项目里最多只有一个 write_exclusive 角色，现在有：\(names)"
            )
        }

        // 互斥声明在任意一边都算；两边都绑了 Agent 才需要真的比一比
        for first in 0..<ordered.count {
            for second in (first + 1)..<ordered.count {
                let lhs = ordered[first], rhs = ordered[second]
                guard lhs.exclusiveWith.contains(rhs.role) || rhs.exclusiveWith.contains(lhs.role),
                      let lhsAgentID = lhs.agentID, let rhsAgentID = rhs.agentID else { continue }
                if lhsAgentID == rhsAgentID {
                    return AgentCollaborationError(
                        code: "exclusive_agent_conflict",
                        message: "「\(lhs.role)」和「\(rhs.role)」互斥，不能绑同一个 Agent：\(lhsAgentID)"
                    )
                }
                guard let lhsAgent = agents[lhsAgentID], let rhsAgent = agents[rhsAgentID] else { continue }
                let lhsModel = lhsAgent.modelID.lowercased(), rhsModel = rhsAgent.modelID.lowercased()
                guard !lhsModel.isEmpty, !rhsModel.isEmpty, lhsModel == rhsModel else { continue }
                // 这条消息拆成两行拼：整个写在一条字面量里时，本机 Swift 词法器会把它误判成没写完的字符串
                return AgentCollaborationError(
                    code: "exclusive_model_conflict",
                    message: "「\(lhs.role)」和「\(rhs.role)」互斥，不能是同一个模型（\(lhsModel)）："
                        + "\(lhsAgentID) 和 \(rhsAgentID)"
                )
            }
        }
        return nil
    }
}

// MARK: - 任务联动发信的正文

enum TaskMailComposer {
    static func subject(title: String) -> String {
        "[任务] \(title)"
    }

    static func createBody(task: TaskRecord) -> String {
        var lines = [
            "## 任务已创建",
            "",
            "- 任务 ID：`\(task.taskID)`",
            "- 标题：\(task.title)",
            "- 初始阶段：\(task.stage)",
            "- 负责人：\(task.ownerRole)",
            "- 创建人：\(task.createdByRole)"
        ]
        if !task.description.isEmpty {
            lines += ["", task.description]
        }
        lines += ["", "推进 / 打回 / 结单请用 `update_task`（带上 `task_id` 和 `from_role`）；查看时间线用 `query_tasks`。"]
        return lines.joined(separator: "\n")
    }

    static func transitionBody(task: TaskRecord, event: TaskEventRecord) -> String {
        var lines = ["## 任务\(actionPhrase(event))", ""]
        lines.append("- 任务 ID：`\(task.taskID)`")
        lines.append("- 标题：\(task.title)")
        if event.fromStage != event.toStage {
            lines.append("- 阶段：\(event.fromStage) → \(event.toStage)")
        } else {
            lines.append("- 阶段：\(event.toStage)")
        }
        lines.append("- 负责人：\(task.ownerRole)")
        lines.append("- 操作人：\(event.fromRole)")
        lines.append("- 动作：`\(event.action.rawValue)`（第 \(event.seq) 个事件，version \(task.version)）")
        if !event.deviationNote.isEmpty {
            lines += ["", "### 偏差说明", "", event.deviationNote]
        }
        if event.testPassed != nil {
            // 插值里不能直接嵌字符串字面量，先算出来
            let verdict = event.testPassed == true ? "通过" : "失败"
            lines += ["", "### 测试", "", "- 命令：`\(event.testCommand)`", "- 结果：\(verdict)"]
            if !event.testSummary.isEmpty { lines += ["", event.testSummary] }
        }
        return lines.joined(separator: "\n")
    }

    /// 这次流转触发了熔断时，接在联动邮件正文后面的说明。
    static func circuitBreakNote() -> String {
        ["### 熔断", "", "打回或流转的次数到了上限，任务已经交给人处理（`needs_human`）。"
            + "确认要继续的话，用 `advance` 推进并按需调高 `max_rejections` / `max_transitions`（0 = 不限）。"]
            .joined(separator: "\n")
    }

    /// 这次调用顺带改了前置依赖时，接在联动邮件正文后面的说明。
    static func dependenciesNote(task: TaskRecord) -> String {
        var lines = ["### 前置依赖", "", "这次调用顺带调整了前置依赖。"]
        if task.dependsOn.isEmpty {
            lines.append("现在不依赖任何任务。")
        } else {
            let targets = task.dependsOn.map { "`" + $0 + "`" }.joined(separator: "、")
            lines.append("现在等这几个任务到 `done`：" + targets)
        }
        return lines.joined(separator: "\n")
    }

    /// 协作台里人工恢复（`Intervene`）时，接在联动邮件正文后面的说明。
    static func resumeNote(task: TaskRecord) -> String {
        let limits = "打回 \(task.maxRejections) 次、流转 \(task.maxTransitions) 次（0 = 不限）"
        return ["### 人工恢复", "", "有人在协作台里把这个任务从 `needs_human` 恢复到「\(task.stage)」，上限现在是：\(limits)。"
            + "接着做就行。"].joined(separator: "\n")
    }

    private static func actionPhrase(_ event: TaskEventRecord) -> String {
        switch event.action {
        case .advance: return "已推进"
        case .reject: return "被打回"
        case .reassign: return "已改派"
        case .testReport: return "有新的测试结果"
        case .circuitBreak: return "触发熔断"
        case .close: return "已结单"
        case .create: return "已创建"
        }
    }
}
