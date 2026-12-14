import Foundation

// MARK: - Agent Mail Core Models

enum MailMessageStatus: String, CaseIterable, Codable, Sendable {
    case unread
    case read
    case done

    var label: String {
        switch self {
        // 展示文案走「协作台」体系；rawValue 是落库、MCP 与 UserDefaults 共用的值，不跟着改
        case .unread: return "待处理"
        case .read: return "进行中"
        case .done: return "已完成"
        }
    }
}

enum MailThreadStatus: String, CaseIterable, Codable, Sendable {
    case open
    case resolved

    var label: String {
        switch self {
        case .open: return "进行中"
        case .resolved: return "已完成"
        }
    }
}

enum MailSessionStatus: String, CaseIterable, Codable, Sendable {
    case active
    case idle
    case closed

    var label: String {
        switch self {
        case .active: return "活跃"
        case .idle: return "空闲"
        case .closed: return "已关闭"
        }
    }
}

struct MailProject: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    var displayName: String
    var rootPath: String?
    /// 该项目当前识别/绑定的指挥端（Owner App）Bundle ID；支持不同项目各自对应不同的桌面软件。
    var ownerBundleID: String = ""
    var createdAt: Int64
    var updatedAt: Int64
}

struct MailSession: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String { sessionID }
    let sessionID: String
    let projectID: String
    let role: String
    var agentName: String?
    var bundleID: String?
    var cwd: String?
    var status: MailSessionStatus
    var lastSeenAt: Int64
}

struct MailThread: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String { threadID }
    let threadID: String
    let projectID: String
    var title: String
    var status: MailThreadStatus
    let createdByRole: String
    let createdAt: Int64
    var updatedAt: Int64
}

struct MailMessage: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String { messageID }
    let messageID: String
    let threadID: String
    let projectID: String
    let fromRole: String
    let fromSessionID: String?
    let toRole: String
    let toSessionID: String?
    let subject: String
    let body: String
    let attachments: [String]
    var status: MailMessageStatus
    let createdAt: Int64
    var readAt: Int64?
    var doneAt: Int64?

    var bodyPreview: String {
        Self.preview(of: body, limit: 120)
    }

    /// 把折行压成空格的正文。摘要都用它来截，免得一段开头全是换行的正文截出来只剩空白。
    static func condensedBody(_ body: String) -> String {
        body
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `limit` 个字符以内的摘要，超了补省略号。传入的可以是整条正文，也可以是库里预存的 `body_preview`——两者结果相同。
    static func preview(of condensedOrBody: String, limit: Int) -> String {
        let condensed = condensedBody(condensedOrBody)
        if condensed.count <= limit {
            return condensed
        }
        return String(condensed.prefix(limit)) + "…"
    }
}

struct MailRoleSummary: Identifiable, Equatable, Hashable, Sendable {
    var id: String { "\(projectID):\(role)" }
    let projectID: String
    let role: String
    let latestAgentName: String?
    /// 最终生效的关联 App（Bundle ID）：仅从 `project_roles.agent_id → agents.bundle_id` 派生（当绑定的是 GUI Agent 时非空）。
    var bundleID: String?
    let latestSessionID: String?
    let status: MailSessionStatus
    let lastSeenAt: Int64
    let unreadCount: Int
    let sessionCount: Int
    /// 绑定来源（`project_roles` 是唯一真相源：已分配 = `.manual`，未分配 = `.none`）。
    var bindingSource: MailRoleBindingSource = .none
    /// 兼容保留字段（与 `bundleID` 同源）。
    var manualBundleID: String? = nil
    /// 用户给这个角色指定的「匹配窗口」关键字（仅 GUI Agent 生效；空串 = 按项目名自动匹配）。
    var windowTitleHint: String = ""
    /// 统一 Agent Pool 绑定：`project_roles.agent_id`（nil = 未分配物理 Agent）。
    var agentID: String? = nil
    /// 绑定的物理 Agent 显示名。
    var agentDisplayName: String? = nil
    /// 绑定的物理 Agent 通道类型（`.acp` / `.gui` / `.cli`）。
    var agentChannelType: AgentChannelType? = nil
    /// 绑定的物理 Agent 是否已通过连通性验证。
    var agentVerified: Bool = false

    /// 距离最近一次续期还没超过 `AgentMailLimits.sessionActiveIntervalMs` 才算在线（存储层也是按这个间隔折算状态的）。
    var isRecentlyActive: Bool {
        guard status == .active else { return false }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return (nowMs - lastSeenAt) <= AgentMailLimits.sessionActiveIntervalMs
    }
}

// MARK: - 中栏「单封 / 主题」双视图、按角色筛选、角色与 App 的绑定

/// 协作台中栏的列表形态：一条条动态平铺，或按协作单折叠。
/// rawValue 是存进 UserDefaults 的旧值（「单封」「主题」），不能跟着文案改；界面上用 `title`。
enum MailListViewMode: String, CaseIterable, Identifiable, Sendable {
    case messages = "单封"
    case threads = "主题"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .messages: return "动态"
        case .threads: return "协作单"
        }
    }
}

/// 按某个角色筛选协作的方向。
enum MailRoleFilterDirection: String, CaseIterable, Identifiable, Sendable {
    /// 交给这个角色的（收件角色是它）。
    case received = "发给 ta"
    /// 这个角色发起的。
    case sent = "ta 发出"
    /// 交给它的 + 它发起的。
    case involved = "全部往来"
    var id: String { rawValue }

    /// 筛选胶囊上的文字：交给 glm / glm 发起 / 全部协作。
    func label(for role: String) -> String {
        switch self {
        case .received: return "交给 \(role)"
        case .sent: return "\(role) 发起"
        case .involved: return "全部协作"
        }
    }
}

/// 「单封」视图里的一行。只带列表要用的列，不把整条正文（上限 256 KB）取出来。
struct MailMessageListItem: Identifiable, Equatable, Sendable {
    let messageID: String
    let threadID: String
    let projectID: String
    let fromRole: String
    let toRole: String
    let subject: String
    let bodyPreview: String
    let status: MailMessageStatus
    let createdAt: Int64
    /// 所在主题一共几封。
    let threadMessageCount: Int
    /// 在所属主题里排第几封（从 1 起，按时间正序）。
    let indexInThread: Int
    var id: String { messageID }
}

/// 角色关联的 App 从哪儿来。
enum MailRoleBindingSource: Equatable, Hashable, Sendable {
    /// 用户在协作台里手动绑定的。
    case manual
    /// Agent 调 `register_session` 时上报的。
    case session
    /// 按 `agent_name` 推断出来的本机已安装应用。
    case inferred
    case none

    var label: String {
        switch self {
        case .manual: return "已分配"
        case .session: return "已分配"
        case .inferred: return "自动关联"
        case .none: return "未分配 Agent"
        }
    }
}

/// 可以把角色关联到的一个 App：停靠栏里的受管应用，或本机装了的 AI 桌面应用。
struct MailBindingCandidate: Identifiable, Equatable, Sendable {
    let bundleID: String
    let name: String
    /// 受管应用在停靠栏里的路径（取图标用）；其余为 nil，按 Bundle ID 找。
    var appPath: String?
    var isManaged: Bool
    var id: String { bundleID }
}

struct MailThreadSummary: Identifiable, Equatable, Hashable, Sendable {
    var id: String { thread.threadID }
    let thread: MailThread
    let messageCount: Int
    let unreadCount: Int
    let lastFromRole: String?
    let lastToRole: String?
    let lastMessagePreview: String?
    let lastMessageAt: Int64
}

struct MailProjectSummary: Identifiable, Equatable, Hashable, Sendable {
    var id: String { project.id }
    let project: MailProject
    var roles: [MailRoleSummary]
    let unreadCount: Int
    let openThreadCount: Int
    let recentThreads: [MailThreadSummary]
    var totalThreadCount: Int = 0
    /// 项目里一共几封邮件（「全部角色」那一行用）。
    var totalMessageCount: Int = 0
    /// 协作框架（Phase 1）的三个数：MCP 的 `list_project_status` 和界面的概览快照都会填（看板的左栏和速览浮层用）。
    var rolesCount: Int = 0
    var openTasksCount: Int = 0
    var circuitBrokenTasksCount: Int = 0

    /// 该项目发给 `owner` 的未收件数量（决定对应 Owner App 图标与浮层顶部的红点）。
    var ownerUnreadCount: Int {
        roles.first(where: { $0.role == "owner" })?.unreadCount ?? 0
    }
}

struct MailOverviewSnapshot: Equatable, Sendable {
    let projects: [MailProjectSummary]
    let totalUnreadCount: Int
    let unreadByBundleID: [String: Int]

    static let empty = MailOverviewSnapshot(projects: [], totalUnreadCount: 0, unreadByBundleID: [:])
}

struct MailUnreadDigest: Equatable, Sendable {
    let messageID: String
    let threadID: String
    let fromRole: String
    let subject: String
    let bodyPreview: String
    let createdAt: Int64
}

struct MailRegisterSessionResult: Equatable, Sendable {
    let session: MailSession
    let project: MailProject
    let unreadCount: Int
    let unreadMail: [MailUnreadDigest]
    let activeRoles: [MailRoleSummary]
}

struct MailSendResult: Equatable, Sendable {
    let message: MailMessage
    let thread: MailThread
    let isNewThread: Bool
}

/// `read_thread` 的结果：`messages` 是**最新**的 `limit` 封、按时间正序；主题更长时 `truncated` 为真。
struct MailReadThreadResult: Equatable, Sendable {
    let thread: MailThread
    let messages: [MailMessage]
    let totalCount: Int
    let truncated: Bool
}

/// `check_inbox` 的结果：未读按时间正序（先到先处理）；全部邮件是**最新**的 `limit` 封、按时间正序。
struct MailInboxResult: Equatable, Sendable {
    let messages: [MailMessage]
    let totalCount: Int
    let truncated: Bool
}

struct MailAckResult: Equatable, Sendable {
    let message: MailMessage
    let remainingUnreadInThread: Int
    let allMessagesDoneInThread: Bool
}

// MARK: - Limits

/// 邮局各个字段的长度上限。端点开在本机回环上、没有鉴权，任何本地进程都能调用——
/// 不能让一次请求（或一直不清理的会话）把数据库撑大。
enum AgentMailLimits {
    static let project = 120
    static let role = 64
    static let sessionID = 128
    static let agentName = 120
    static let bundleID = 200
    static let cwd = 1024
    static let subject = 500
    /// 正文字符数（HTTP 请求体另有 4 MB 上限）。
    static let body = 262_144
    /// 入库时预存的正文摘要长度（字符）。列表与未读摘要只读这一列，不必把整条正文取出来。
    static let bodyPreview = 400
    static let attachments = 50
    static let attachmentPath = 1024
    /// 「指定匹配窗口」的关键字长度（字符）。
    static let windowTitleHint = 200

    /// 会话这么久没有续期，就不再当作「活跃」显示。
    static let sessionActiveIntervalMs: Int64 = 15 * 60 * 1000
    /// 这么久没有续期的会话，在下次有会话注册时清掉。
    static let sessionRetentionMs: Int64 = 30 * 24 * 60 * 60 * 1000
}

// MARK: - Server Status & Client Config

enum AgentMCPServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case running(port: Int)
    case failed(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var shortLabel: String {
        switch self {
        case .stopped:
            return "已停止"
        case .starting:
            return "启动中…"
        case .running(let port):
            return "运行中 · http://127.0.0.1:\(port)/mcp"
        case .failed(let reason):
            return "启动失败 · \(reason)"
        }
    }
}

enum AgentMCPClientPreset: String, CaseIterable, Identifiable, Sendable {
    case antigravity = "Antigravity"
    case zcode = "ZCode"
    case minimax = "MiniMax Code"
    case genericHTTP = "通用 HTTP"
    case genericStdio = "通用 Stdio"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        // Antigravity 2.0 起 IDE / CLI 共用 ~/.gemini/config/ 下的全局配置（旧版本是 ~/.gemini/antigravity/mcp_config.json）
        case .antigravity: return "写入 ~/.gemini/config/mcp_config.json（Streamable HTTP）"
        case .zcode: return "写入 ~/.zcode/cli/config.json 的 mcp.servers（Streamable HTTP）"
        case .minimax: return "写入 ~/.minimax/mcp.json（Streamable HTTP）"
        case .genericHTTP: return "适用于支持 Streamable HTTP 的 MCP 客户端"
        case .genericStdio: return "适用于仅支持 Stdio 命令启动的 MCP 客户端"
        }
    }
}

// MARK: - Normalization & Errors

enum AgentMailNormalizer {
    /// 规范化项目名：保留去首尾空白后的原始展示名；project_id 转小写并将连续空白折叠为 `-`。
    static func normalizeProject(_ raw: String) -> (id: String, displayName: String)? {
        let display = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !display.isEmpty else { return nil }

        let parts = display.lowercased().components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        let normalizedID = parts.joined(separator: "-")
        guard !normalizedID.isEmpty else { return nil }
        return (id: normalizedID, displayName: display)
    }

    /// 规范化角色名：去首尾空白并转小写，避免大小写拼写不一致导致漏信。
    static func normalizeRole(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func currentTimestampMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    // 列表滚动时每一行都会格式化时间。DateFormatter 创建一次要十几微秒，所以复用；
    // macOS 10.9 起的 64 位进程里它本身是线程安全的，这里再限定只在主线程上用。
    @MainActor private static let monthDayTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()
    @MainActor private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    @MainActor
    static func formatRelativeTime(ms: Int64, now: Date = Date()) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let delta = max(0, now.timeIntervalSince(date))
        if delta < 45 {
            return "刚刚"
        }
        if delta < 3600 {
            return "\(Int(delta / 60)) 分钟前"
        }
        if delta < 86400 {
            return "\(Int(delta / 3600)) 小时前"
        }
        return monthDayTimeFormatter.string(from: date)
    }

    @MainActor
    static func formatClockTime(ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let formatter = Calendar.current.isDateInToday(date) ? clockFormatter : monthDayTimeFormatter
        return formatter.string(from: date)
    }
}

enum AgentMailError: LocalizedError, Equatable, Sendable {
    case invalidArgument(String)
    case projectNotFound(String)
    case threadNotFound(String)
    case messageNotFound(String)
    case forbidden(String)
    case databaseError(String)

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg): return msg
        case .projectNotFound(let project): return "项目不存在：\(project)"
        case .threadNotFound(let threadID): return "邮件主题不存在或不属于该项目：\(threadID)"
        case .messageNotFound(let messageID): return "邮件不存在：\(messageID)"
        case .forbidden(let msg): return msg
        case .databaseError(let msg): return "数据库错误：\(msg)"
        }
    }
}
