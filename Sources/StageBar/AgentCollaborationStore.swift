import Foundation
import SQLite3

// MARK: - 多 Agent 协作框架（Phase 1）：存储层
//
// 类型和纯规则在 `AgentCollaborationModels.swift`，MCP 工具的入参出参在 `AgentMCPServer+Collaboration.swift`。
// 这里只管 SQLite。
//
// 约定：对外的方法都是 `queue.sync { try inTransactionLocked { … } }`，写成功之后才调 `notifyChange()`；
// 带 `Locked` 后缀的方法只在已有的事务里调用，自己不开事务（`inTransactionLocked` 不能嵌套）。

/// 自动发现交给 Agent 池的一条结果。
struct DiscoveredAgentUpdate: Equatable, Sendable {
    var agentID: String
    var displayName: String
    var channelType: AgentChannelType
    var bundleID: String = ""
    var commandPath: String = ""
    var commandArgs: [String] = []
    var concurrencyMode: AgentConcurrencyMode
    var status: AgentPoolStatus
}

/// `StageStore` 汇总出来的一个桌面 Agent App 的现状。纯数据，方便离线测。
struct GUIAgentObservation: Equatable, Sendable {
    /// 本机实际装的那个版本的 Bundle ID（MiniMax 有国内 / 国际两个标识）。
    var bundleID: String
    var displayName: String
    var isRunning: Bool
    /// 信号中心给的最新状态（`AgentWorkState.rawValue`）；没有快照时是 nil（空闲不在其中）。
    var workState: String?
    /// 有没有在采集它的状态：Hook 装好了，或者（Gemini）只读窗口探测开着。
    var hasLiveSignalSource: Bool
}

/// 自动发现的结果 → Agent 池的行。只有映射，不碰数据库。
enum AgentPoolMapping {
    /// 桌面 App 的运行态 → 池里的状态。没在运行就是 offline（装没装都一样，用不上）；
    /// 在运行但没有快照时，有信号来源说明它确实空闲（idle），没有信号来源只能说它在线（online）。
    static func guiStatus(isRunning: Bool, workState: String?, hasLiveSignalSource: Bool) -> AgentPoolStatus {
        guard isRunning else { return .offline }
        switch workState {
        case "working", "waiting": return .busy
        case "idle", "justFinished": return .idle
        default: return hasLiveSignalSource ? .idle : .online
        }
    }

    static func guiUpdate(_ observation: GUIAgentObservation) -> DiscoveredAgentUpdate {
        DiscoveredAgentUpdate(
            agentID: AgentID.gui(observation.bundleID),
            displayName: observation.displayName,
            channelType: .gui,
            bundleID: observation.bundleID,
            concurrencyMode: .exclusive,
            status: guiStatus(
                isRunning: observation.isRunning,
                workState: observation.workState,
                hasLiveSignalSource: observation.hasLiveSignalSource
            )
        )
    }

    static func acpUpdate(
        agentID: String,
        displayName: String,
        commandPath: String,
        commandArgs: [String] = [],
        isVerified: Bool
    ) -> DiscoveredAgentUpdate {
        DiscoveredAgentUpdate(
            agentID: AgentID.acp(agentID),
            displayName: displayName,
            channelType: .acp,
            commandPath: commandPath,
            commandArgs: commandArgs,
            concurrencyMode: .multiSession,
            status: isVerified ? .online : .offline
        )
    }
}

/// `configure_project` / `upsertAgent` 里的一条 Agent 元数据。nil = 没传（不改）。
struct AgentMetadataInput: Equatable, Sendable {
    var agentID: String
    var displayName: String?
    var channelType: AgentChannelType?
    /// 传空串 = 清掉模型标识。
    var modelID: String?
    var capabilities: [String]?
    var concurrencyMode: AgentConcurrencyMode?
    var bundleID: String?
    var commandPath: String?
    var commandArgs: [String]?
}

/// `configure_project` 里的一项角色配置。nil = 没传（不改）；只传 `{role, agent_id}` 就是热切换，只换映射。
struct ProjectRoleInput: Equatable, Sendable {
    var role: String
    var responsibility: String?
    var permissionMode: RolePermissionMode?
    var agentID: String?
    /// `agent_id` 这个键出现了没有：出现了但值是 null / 空串表示解除绑定。
    var agentIDProvided: Bool = false
    var exclusiveWith: [String]?
    var windowTitleHint: String?
}

struct ProjectConfigurationResult: Equatable, Sendable {
    let project: MailProject
    /// 改完之后项目里全部的角色。
    let roles: [ProjectRoleRecord]
    /// 这次调用登记 / 补充过的 Agent。
    let agents: [AgentRecord]
    /// 这次顺带改了「去处理」那边的关联 App（`role_bindings`）的角色。
    let syncedRoleBindings: [String]
}

struct TaskCreateInput: Equatable, Sendable {
    var project: String
    var title: String
    var fromRole: String
    var toRole: String
    var stage: String = TaskStage.design
    var description: String = ""
    var threadID: String?
    var maxRejections: Int = 3
    var maxTransitions: Int = 10
    var notifyMail: Bool = true
    /// 并发拆出来的子任务挂在哪个父任务下；nil = 顶层任务。
    var parentTaskID: String?
    /// 显式依赖的同项目上游任务（等它们做完自己再走）。
    var dependsOn: [String] = []
}

struct TaskTransitionInput: Equatable, Sendable {
    var project: String
    var taskID: String
    /// nil = 这次不改阶段，只改前置依赖（`dependsOn` 必须传了）。
    var action: TaskAction?
    var fromRole: String
    var toRole: String?
    var toStage: String?
    var expectedVersion: Int?
    var expectedStage: String?
    var deviationNote: String = ""
    var testCommand: String = ""
    var testSummary: String = ""
    var testPassed: Bool?
    /// 人工介入之后调高上限再推进（0 = 不限）；不传就沿用任务原来的上限。
    var maxRejections: Int?
    var maxTransitions: Int?
    var notifyMail: Bool = true
    /// 运行中补 / 改前置依赖。nil = 不改；空数组 = 清掉。
    var dependsOn: [String]?
}

/// 人工兜底：把停在 `needs_human` 的任务恢复到熔断前的阶段，并按需调高上限。
/// 协作台界面的 `Intervene` 用；操作人记 `owner`，不走「角色必须已配置」那一道（人工本来就在角色配置之外）。
struct TaskResumeInput: Equatable, Sendable {
    var project: String
    var taskID: String
    /// 不传 = 最后一次熔断记录里的「熔断前阶段」。
    var toStage: String?
    /// 不传 = 沿用；0 = 不限。
    var maxRejections: Int?
    var maxTransitions: Int?
    var deviationNote: String = ""
    var notifyMail: Bool = true
}

struct TaskWriteResult: Equatable, Sendable {
    var task: TaskRecord
    /// 这次调用写进去的事件，按 seq 升序。
    var events: [TaskEventRecord]
    var circuitBroken: Bool
    var threadID: String?
    var mailMessageID: String?
    /// 这次只改了前置依赖（没有流转事件）。
    var dependenciesUpdated: Bool = false
}

/// `query_tasks` 的 `parent_task_id` 筛选：只看顶层任务，或者只看某个任务的直接子任务。
enum TaskParentFilter: Equatable, Sendable {
    case root
    case children(of: String)
}

/// `query_tasks` 的 `summary`：整个项目的统计，不受筛选条件影响。
struct TaskSummary: Equatable, Sendable {
    var total: Int
    var byStage: [String: Int]
    var totalRejections: Int
    var testCounts: [String: Int]
    var circuitBrokenCount: Int
}

struct TaskQueryResult: Equatable, Sendable {
    /// 按 `task_id` 查时的那一条；列表查询时是 nil。
    var task: TaskRecord?
    var events: [TaskEventRecord]
    var tasks: [TaskRecord]
    /// 满足筛选条件的任务数（不受 `limit` 影响）。
    var matchedCount: Int
    var summary: TaskSummary
    /// 每个返回的任务随带的几个数（子任务数、做完的子任务数、还在等几个上游），按 task_id 索引。
    var relations: [String: TaskRelationCounts] = [:]
    /// 执行图，按 task_id 索引：按 `task_id` 查时是那一个任务的；列表查询带了 `include_graph` 时是每个返回任务各自的。
    var graphs: [String: TaskExecutionGraph] = [:]
}

struct CollaborationResetResult: Equatable, Sendable {
    /// 重置前自动留存的 `VACUUM INTO` 快照路径（空库或留存失败时为 nil）。
    let snapshotURL: URL?
    let deletedProjects: Int
    let preservedAgents: Int
}

extension AgentMailStore {

    // MARK: - 版本化迁移

    /// 协作框架表结构的版本，写在 `PRAGMA user_version` 里。
    /// - 1：`agents` / `project_roles` / `tasks` / `task_events` 四张表。
    /// - 2：`tasks` 多了 `parent_task_id` / `depends_on_json` 两列（父子与依赖）。
    /// - 3：新增 `task_dispatches` 表（Phase 2 无头子 Agent 派发记录）。
    /// - 4：`agents` 新增 `verified_at` / `verification_summary` 两列（统一连通性验证），并将遗留 `role_bindings` 幂等补齐到 `project_roles`。
    /// - 5：`agents` 新增 `command_args_json` 列，支持保存桥接 / 自定义 ACP CLI 启动参数（如 `npx -y @agentclientprotocol/claude-agent-acp`）。
    /// - 6：新增 `role_templates` 表，支持保存多套全局角色分工模板并指定默认模板（新建项目或启动未配置角色的项目时可一键套用）。
    /// - 7：`projects` 增加 `owner_bundle_id`（支持多项目多 Owner App 自动识别与独立红点），
    ///      归档历史 `gui` Worker Agent 并解除其在 `project_roles` 中的执行绑定（收敛为纯 ACP Worker Agent Pool），
    ///      同时清理已终态任务与自发联动邮件的历史僵尸未读。
    /// - 8：`task_dispatches` 增加 `stderr_tail` 与 `execution_log` 两列，持久化无头 ACP 工具调用时间线与标准错误尾部供看板与 MCP 诊断。
    /// - 9：`agents` 增加 `permission_policy` 列（空串表示跟随全局策略，支持为单个 ACP Agent 独立设置 `auto_all` 免审批等策略）。
    static let collaborationSchemaVersion: Int32 = 9

    /// 协作框架的四张表。长文本列（`capabilities_json` / `responsibility` / `description` / `deviation_note`）
    /// 一律排在最后，沿用 `messages.body` 的规矩（理由见 `messagesColumnsSQL` 上方）。
    private static let collaborationSchemaSQL = """
        CREATE TABLE IF NOT EXISTS agents (
            agent_id          TEXT PRIMARY KEY,
            display_name      TEXT NOT NULL,
            channel_type      TEXT NOT NULL,
            model_id          TEXT NOT NULL DEFAULT '',
            bundle_id         TEXT NOT NULL DEFAULT '',
            command_path      TEXT NOT NULL DEFAULT '',
            concurrency_mode  TEXT NOT NULL DEFAULT 'exclusive',
            source            TEXT NOT NULL DEFAULT 'manual',
            status            TEXT NOT NULL DEFAULT 'offline',
            archived          INTEGER NOT NULL DEFAULT 0,
            created_at        INTEGER NOT NULL,
            updated_at        INTEGER NOT NULL,
            capabilities_json TEXT NOT NULL DEFAULT '[]'
        );

        CREATE TABLE IF NOT EXISTS project_roles (
            project_id          TEXT NOT NULL,
            role                TEXT NOT NULL,
            agent_id            TEXT,
            permission_mode     TEXT NOT NULL DEFAULT 'read_write',
            window_title_hint   TEXT NOT NULL DEFAULT '',
            created_at          INTEGER NOT NULL,
            updated_at          INTEGER NOT NULL,
            exclusive_with_json TEXT NOT NULL DEFAULT '[]',
            responsibility      TEXT NOT NULL DEFAULT '',
            PRIMARY KEY (project_id, role),
            FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE,
            FOREIGN KEY (agent_id) REFERENCES agents(agent_id) ON DELETE RESTRICT
        );

        CREATE TABLE IF NOT EXISTS tasks (
            task_id          TEXT PRIMARY KEY,
            project_id       TEXT NOT NULL,
            thread_id        TEXT,
            title            TEXT NOT NULL,
            stage            TEXT NOT NULL DEFAULT 'design',
            owner_role       TEXT NOT NULL,
            transition_count INTEGER NOT NULL DEFAULT 0,
            rejection_count  INTEGER NOT NULL DEFAULT 0,
            max_rejections   INTEGER NOT NULL DEFAULT 3,
            max_transitions  INTEGER NOT NULL DEFAULT 10,
            test_status      TEXT NOT NULL DEFAULT 'untested',
            version          INTEGER NOT NULL DEFAULT 1,
            created_by_role  TEXT NOT NULL,
            created_at       INTEGER NOT NULL,
            updated_at       INTEGER NOT NULL,
            description      TEXT NOT NULL DEFAULT '',
            FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE,
            FOREIGN KEY (thread_id) REFERENCES threads(thread_id) ON DELETE SET NULL
        );
        CREATE INDEX IF NOT EXISTS idx_tasks_project_stage
            ON tasks(project_id, stage, updated_at);
        CREATE INDEX IF NOT EXISTS idx_tasks_project_owner
            ON tasks(project_id, owner_role, updated_at);

        CREATE TABLE IF NOT EXISTS task_events (
            event_id       TEXT PRIMARY KEY,
            task_id        TEXT NOT NULL,
            project_id     TEXT NOT NULL,
            seq            INTEGER NOT NULL,
            action         TEXT NOT NULL,
            from_stage     TEXT NOT NULL DEFAULT '',
            to_stage       TEXT NOT NULL,
            from_role      TEXT NOT NULL,
            to_role        TEXT NOT NULL,
            actor_agent_id TEXT NOT NULL DEFAULT '',
            actor_model_id TEXT NOT NULL DEFAULT '',
            test_passed    INTEGER,
            created_at     INTEGER NOT NULL,
            test_command   TEXT NOT NULL DEFAULT '',
            test_summary   TEXT NOT NULL DEFAULT '',
            deviation_note TEXT NOT NULL DEFAULT '',
            FOREIGN KEY (task_id) REFERENCES tasks(task_id) ON DELETE CASCADE
        );
        CREATE UNIQUE INDEX IF NOT EXISTS idx_task_events_task_seq
            ON task_events(task_id, seq);
        """

    /// 升级到当前版本，一步没升过的库一次升到位。整个升级在一个事务里，中途失败（或进程被杀）会整体回滚、
    /// `user_version` 停在原来的值，下次打开重新来；已经升过的库直接返回。
    /// - `0 → 1`：建协作框架的四张表，把旧库里「去处理」的角色绑定回填进来。
    /// - `1 → 2`：`tasks` 加父子与依赖两列和一个索引。
    func migrateCollaborationSchemaLocked() throws {
        let version = try currentUserVersionLocked()
        guard version < Self.collaborationSchemaVersion else { return }
        backupBeforeUpgradeLocked(from: version)
        try inTransactionLocked {
            if version < 1 {
                try execLocked(Self.collaborationSchemaSQL)
                try backfillFromRoleBindingsLocked()
                try execLocked("PRAGMA user_version = 1;")
            }
            if version < 2 {
                try migrateTaskLinksLocked()
                try execLocked("PRAGMA user_version = 2;")
            }
            if version < 3 {
                try migrateTaskDispatchesLocked()
                try execLocked("PRAGMA user_version = 3;")
            }
            if version < 4 {
                try migrateAgentVerificationLocked()
                try execLocked("PRAGMA user_version = 4;")
            }
            if version < 5 {
                try migrateAgentCommandArgsLocked()
                try execLocked("PRAGMA user_version = 5;")
            }
            if version < 6 {
                try migrateRoleTemplatesLocked()
                try execLocked("PRAGMA user_version = 6;")
            }
            if version < 7 {
                try migratePureACPAndOwnerAppsLocked()
                try execLocked("PRAGMA user_version = 7;")
            }
            if version < 8 {
                try migrateTaskDispatchTraceLocked()
                try execLocked("PRAGMA user_version = 8;")
            }
            if version < 9 {
                try migrateAgentPermissionPolicyLocked()
                try execLocked("PRAGMA user_version = 9;")
            }
        }
    }

    /// `7 → 8`：`task_dispatches` 表尾新增 `stderr_tail` 与 `execution_log`，用于持久化无头 ACP 执行轨迹与 stderr 摘要。
    private func migrateTaskDispatchTraceLocked() throws {
        try addColumnIfMissingLocked(table: "task_dispatches", column: "stderr_tail", definition: "TEXT NOT NULL DEFAULT ''")
        try addColumnIfMissingLocked(table: "task_dispatches", column: "execution_log", definition: "TEXT NOT NULL DEFAULT ''")
    }

    /// `8 → 9`：`agents` 表新增 `permission_policy`，支持按单个 Agent 独立配置权限审批策略（空串 = 跟随全局）。
    private func migrateAgentPermissionPolicyLocked() throws {
        try addColumnIfMissingLocked(table: "agents", column: "permission_policy", definition: "TEXT NOT NULL DEFAULT ''")
    }

    /// `6 → 7`：多项目 `owner_bundle_id` 回填、纯 ACP Agent Pool 归档迁移、以及历史已结单任务僵尸未读一次性清理。
    private func migratePureACPAndOwnerAppsLocked() throws {
        try addColumnIfMissingLocked(table: "projects", column: "owner_bundle_id", definition: "TEXT NOT NULL DEFAULT ''")
        let now = AgentMailNormalizer.currentTimestampMs()

        // 1) 从原 `project_roles(role='owner') -> agents(channel_type='gui')` 或最近一次 `sessions(role='owner')` 回填 owner_bundle_id
        try execLocked("""
            UPDATE projects
            SET owner_bundle_id = COALESCE(
                (
                    SELECT a.bundle_id
                    FROM project_roles pr
                    JOIN agents a ON a.agent_id = pr.agent_id
                    WHERE pr.project_id = projects.id
                      AND pr.role = 'owner'
                      AND a.channel_type = 'gui'
                      AND a.bundle_id != ''
                    LIMIT 1
                ),
                (
                    SELECT s.bundle_id
                    FROM sessions s
                    WHERE s.project_id = projects.id
                      AND s.role = 'owner'
                      AND s.bundle_id IS NOT NULL
                      AND s.bundle_id != ''
                    ORDER BY s.last_seen_at DESC
                    LIMIT 1
                ),
                owner_bundle_id
            )
            WHERE owner_bundle_id = '';
            """)

        // 2) 解除 `project_roles` 中指向历史 `gui` Agent 的绑定，并将所有 `gui` Agent 归档
        try execLocked("""
            UPDATE project_roles
            SET agent_id = NULL, updated_at = \(now)
            WHERE agent_id IN (SELECT agent_id FROM agents WHERE channel_type = 'gui');
            """)
        try execLocked("""
            UPDATE agents
            SET archived = 1, updated_at = \(now)
            WHERE channel_type = 'gui' AND archived = 0;
            """)

        // 3) 一次性清理已结单/已取消任务以及自发自收的历史僵尸未读
        try execLocked("""
            UPDATE messages
            SET status = 'done',
                read_at = COALESCE(read_at, \(now)),
                done_at = COALESCE(done_at, \(now))
            WHERE status = 'unread'
              AND (
                  from_role = to_role
                  OR thread_id IN (
                      SELECT thread_id FROM tasks
                      WHERE stage IN ('done', 'cancelled') AND thread_id IS NOT NULL
                  )
              );
            """)
    }

    /// `5 → 6`：新增全局角色协作模板表 `role_templates`，并在空表时预置一套「反重力开发 + Claude Code 审查测试」默认模板。
    private func migrateRoleTemplatesLocked() throws {
        try execLocked("""
            CREATE TABLE IF NOT EXISTS role_templates (
                template_id  TEXT PRIMARY KEY,
                display_name TEXT NOT NULL,
                is_default   INTEGER NOT NULL DEFAULT 0,
                created_at   INTEGER NOT NULL,
                updated_at   INTEGER NOT NULL,
                description  TEXT NOT NULL DEFAULT '',
                roles_json   TEXT NOT NULL DEFAULT '[]'
            );
            """)
        let count = (try? scalarIntLocked("SELECT COUNT(*) FROM role_templates;")) ?? 0
        if count == 0 {
            let now = AgentMailNormalizer.currentTimestampMs()
            let defaultRoles: [RoleTemplateRoleSpec] = [
                RoleTemplateRoleSpec(
                    role: "developer",
                    agentID: "acp:antigravity-acp",
                    permissionMode: .writeExclusive,
                    exclusiveWith: ["reviewer"],
                    responsibility: "负责功能实现、Bug 修复、代码重构与构建验证，完成后流转至 review 阶段"
                ),
                RoleTemplateRoleSpec(
                    role: "reviewer",
                    agentID: "acp:claude-code-acp",
                    permissionMode: .readOnly,
                    exclusiveWith: ["developer"],
                    responsibility: "负责代码审查、边界与回归测试验证，出具测试结论、通过结单或打回整改意见"
                ),
                RoleTemplateRoleSpec(
                    role: "owner",
                    agentID: nil,
                    permissionMode: .readOnly,
                    exclusiveWith: [],
                    responsibility: "负责需求拆解、任务派发、进度协同与最终验收结单"
                )
            ]
            let json = try Self.encodeRoleTemplateSpecs(defaultRoles)
            let stmt = try prepareLocked("""
                INSERT OR IGNORE INTO role_templates
                    (template_id, display_name, is_default, created_at, updated_at, description, roles_json)
                VALUES (?, ?, 1, ?, ?, ?, ?);
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, "antigravity-dev-cc-review")
            bindText(stmt, 2, "Antigravity 开发 + Claude Code 审查测试")
            sqlite3_bind_int64(stmt, 3, now)
            sqlite3_bind_int64(stmt, 4, now)
            bindText(stmt, 5, "默认双 ACP 分工模板：developer 走 Antigravity CLI（唯一写权限），reviewer 走 Claude Code（只读审查与测试，与 developer 互斥）")
            bindText(stmt, 6, json)
            try stepDoneLocked(stmt)
        }
    }

    /// `4 → 5`：`agents` 增加 `command_args_json` 列，持久化自定义 / 桥接 ACP CLI 启动参数。
    private func migrateAgentCommandArgsLocked() throws {
        try addColumnIfMissingLocked(table: "agents", column: "command_args_json", definition: "TEXT NOT NULL DEFAULT '[]'")
    }

    /// `3 → 4`：`agents` 增加连通性自检时间戳与摘要两列，并做一次幂等 `role_bindings → project_roles` 回填，
    /// 确保旧库里残留的 App 绑定在收口为 `project_roles` 单一真相源前全部无损归位。
    private func migrateAgentVerificationLocked() throws {
        try addColumnIfMissingLocked(table: "agents", column: "verified_at", definition: "INTEGER")
        try addColumnIfMissingLocked(table: "agents", column: "verification_summary", definition: "TEXT NOT NULL DEFAULT ''")
        try backfillFromRoleBindingsLocked()
    }

    /// `1 → 2`：`tasks` 加 `parent_task_id`（父任务，删除父任务时置空）和 `depends_on_json`（显式依赖的上游任务），
    /// 外加按父任务找子任务的索引。
    ///
    /// 两列用 `ALTER TABLE ADD COLUMN` 追加在表尾，不重建表：这个库开着外键（`PRAGMA foreign_keys = ON`），
    /// 迁移又在事务里（这个 pragma 在事务里改不动），重建表要 `DROP` 旧的 `tasks`，那一步会按
    /// `ON DELETE CASCADE` 把 `task_events` 全删掉。代价是两列排在 `description` 后面，读它们要越过
    /// `description` 的溢出页；一次列表最多 200 行，可以忽略。
    ///
    /// 外键只管「父任务还在不在」：「必须同项目」由 `TaskLinkRules` 在写入前把关。
    /// 每一句都先看一眼现状：万一有库被人手工加过列、`user_version` 却没跟上，也不会因为「列已存在」升级失败。
    private func migrateTaskLinksLocked() throws {
        try addColumnIfMissingLocked(table: "tasks", column: "parent_task_id",
                                    definition: "TEXT REFERENCES tasks(task_id) ON DELETE SET NULL")
        try addColumnIfMissingLocked(table: "tasks", column: "depends_on_json",
                                    definition: "TEXT NOT NULL DEFAULT '[]'")
        try execLocked("""
            CREATE INDEX IF NOT EXISTS idx_tasks_project_parent
                ON tasks(project_id, parent_task_id, updated_at);
            """)
    }

    private func addColumnIfMissingLocked(table: String, column: String, definition: String) throws {
        let stmt = try prepareLocked("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if columnText(stmt, 1) == column { return }
        }
        try execLocked("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
    }

    private func currentUserVersionLocked() throws -> Int32 {
        let stmt = try prepareLocked("PRAGMA user_version;")
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int(stmt, 0)
    }

    /// 升级前留一份只读快照：`<库名>.pre-v<旧版本>-<时间>.sqlite`，权限 0600，放在库旁边。
    /// 这一步不在需求单里，是加的一道保险。空库（还没有项目）不留；留失败也不拦升级——
    /// 迁移本身在事务里，失败会整体回滚，快照只是多一条手工退路。
    private func backupBeforeUpgradeLocked(from oldVersion: Int32) {
        let projectCount = (try? scalarIntLocked("SELECT COUNT(*) FROM projects;")) ?? 0
        guard projectCount > 0 else { return }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let backupURL = Self.backupURL(
            directory: databaseURL.deletingLastPathComponent(),
            baseName: databaseURL.deletingPathExtension().lastPathComponent,
            oldVersion: oldVersion,
            stamp: formatter.string(from: Date()),
            exists: { FileManager.default.fileExists(atPath: $0) }
        )
        do {
            // VACUUM INTO 走当前连接读库（WAL 里还没落盘的也算），产出一份不依赖 WAL 的独立库。不能在事务里跑；
            // 目标文件已存在时它直接失败、不会覆盖，所以文件名一定是上面刚挑出来的空名。
            let stmt = try prepareLocked("VACUUM INTO ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, backupURL.path)
            try stepDoneLocked(stmt)
        } catch {
            // 没写完的快照没有用处，收掉。这个路径上只可能是这一次自己写的半成品，不会是上一份好的
            try? FileManager.default.removeItem(at: backupURL)
            return
        }
        // 收紧权限失败不影响快照本身（主库也是默认权限），这份已经写好的快照照常留着，不跟着删
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
    }

    /// 快照的文件名：`<库名>.pre-v<旧版本>-<时间>.sqlite`；同一个时间戳下已经有同名文件（升级前一步就崩了、
    /// 又在同一秒里重启）就在后面加 -2、-3…，绝不覆盖已有的快照。
    /// `exists` 收到的是完整路径。
    static func backupURL(
        directory: URL, baseName: String, oldVersion: Int32, stamp: String, exists: (String) -> Bool
    ) -> URL {
        let base = "\(baseName).pre-v\(oldVersion)-\(stamp)"
        var candidate = base
        var attempt = 1
        var url = directory.appendingPathComponent(candidate + ".sqlite", isDirectory: false)
        while exists(url.path) {
            attempt += 1
            candidate = base + "-" + String(attempt)
            url = directory.appendingPathComponent(candidate + ".sqlite", isDirectory: false)
        }
        return url
    }

    /// 重置协作台所有项目、虚拟角色、任务、执行历史、派发记录与协作单邮件；
    /// 保留 `agents` 物理池，绝不删除磁盘上的任何本地项目源码目录。
    /// 非空库清空前**必须**通过 `VACUUM INTO` 成功留存 `0600` 的 `*.pre-reset-<时间>.sqlite` 快照；
    /// 若快照创建失败（如目录不可写、磁盘空间不足），立即中止重置并抛错，绝不在无快照保护下删库。
    func resetCollaborationData() throws -> CollaborationResetResult {
        let result: CollaborationResetResult = try queue.sync {
            let deletedProjects = Int((try? scalarIntLocked("SELECT COUNT(*) FROM projects;")) ?? 0)
            let messageCount = Int((try? scalarIntLocked("SELECT COUNT(*) FROM messages;")) ?? 0)
            let taskCount = Int((try? scalarIntLocked("SELECT COUNT(*) FROM tasks;")) ?? 0)
            let snapshotURL: URL?
            if deletedProjects > 0 || messageCount > 0 || taskCount > 0 {
                snapshotURL = try backupBeforeResetLocked()
            } else {
                snapshotURL = nil
            }

            try inTransactionLocked {
                for sql in [
                    "DELETE FROM task_dispatches;",
                    "DELETE FROM task_events;",
                    "DELETE FROM tasks;",
                    "DELETE FROM messages;",
                    "DELETE FROM threads;",
                    "DELETE FROM sessions;",
                    "DELETE FROM role_bindings;",
                    "DELETE FROM project_roles;",
                    "DELETE FROM projects;"
                ] {
                    try execLocked(sql)
                }
            }

            let preservedAgents = Int((try? scalarIntLocked("SELECT COUNT(*) FROM agents;")) ?? 0)
            return CollaborationResetResult(
                snapshotURL: snapshotURL,
                deletedProjects: deletedProjects,
                preservedAgents: preservedAgents
            )
        }
        notifyChange()
        return result
    }

    private func backupBeforeResetLocked() throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let dir = databaseURL.deletingLastPathComponent()
        let baseName = databaseURL.deletingPathExtension().lastPathComponent
        let base = "\(baseName).pre-reset-\(stamp)"
        var candidate = base
        var attempt = 1
        var backupURL = dir.appendingPathComponent(candidate + ".sqlite", isDirectory: false)
        while FileManager.default.fileExists(atPath: backupURL.path) {
            attempt += 1
            candidate = base + "-" + String(attempt)
            backupURL = dir.appendingPathComponent(candidate + ".sqlite", isDirectory: false)
        }
        do {
            let stmt = try prepareLocked("VACUUM INTO ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, backupURL.path)
            try stepDoneLocked(stmt)
        } catch {
            try? FileManager.default.removeItem(at: backupURL)
            throw AgentCollaborationError(
                code: "reset_backup_failed",
                message: "重置已中止：无法创建重置前快照（\(error.localizedDescription)），原有数据未被清空"
            )
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        return backupURL
    }

    /// 旧库里的「角色 → App」手动绑定（「去处理」用的那张表）搬一份到协作框架：
    /// App 进物理 Agent 池（`gui:<bundle_id>`，显示名先拿 Bundle ID 占位），角色进 `project_roles`。
    /// `bundle_id` 为空串的那一行是「用户明确取消关联」，角色照样建出来、只是不绑 Agent。只在 `0 → 1` 这一步跑。
    private func backfillFromRoleBindingsLocked() throws {
        let now = AgentMailNormalizer.currentTimestampMs()
        try execLocked("""
            INSERT OR IGNORE INTO agents
                (agent_id, display_name, channel_type, bundle_id, concurrency_mode, source, status, created_at, updated_at)
            SELECT 'gui:' || bundle_id, bundle_id, 'gui', bundle_id, 'exclusive', 'discovered', 'offline', \(now), \(now)
            FROM role_bindings WHERE bundle_id != '';
            """)
        try execLocked("""
            INSERT OR IGNORE INTO project_roles
                (project_id, role, agent_id, permission_mode, window_title_hint, created_at, updated_at)
            SELECT b.project_id, b.role,
                   CASE WHEN b.bundle_id = '' THEN NULL ELSE 'gui:' || b.bundle_id END,
                   'read_write', b.window_title_hint, \(now), \(now)
            FROM role_bindings AS b
            WHERE EXISTS (SELECT 1 FROM projects WHERE id = b.project_id);
            """)
    }

    // MARK: - 角色与 GUI Bundle 解析（project_roles 单一真相源）

    /// `agentID` 对应的桌面 App 的 Bundle ID；不是 GUI Agent（或没绑、行不存在）时是 nil。
    func guiBundleLocked(agentID: String?) throws -> String? {
        guard let agentID, let agent = try agentLocked(id: agentID) else { return nil }
        guard agent.channelType == .gui, !agent.bundleID.isEmpty else { return nil }
        return agent.bundleID
    }

    /// 供 `AgentMailStore.setRoleBinding` / `setRoleWindowHint` 在 `project_roles` 单一真相源上直接更新角色绑定。
    func assignGUIBundleToProjectRoleLocked(projectID: String, role: String, bundleID: String?, now: Int64) throws {
        var record = try projectRoleLocked(projectID: projectID, role: role)
            ?? ProjectRoleRecord(
                projectID: projectID, role: role, agentID: nil, permissionMode: .readWrite,
                windowTitleHint: "", exclusiveWith: [], responsibility: "", createdAt: now, updatedAt: now
            )
        let cleanBundle = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleanBundle.isEmpty {
            record.agentID = nil
            record.windowTitleHint = ""
        } else {
            let currentBundle = try guiBundleLocked(agentID: record.agentID) ?? ""
            if currentBundle != cleanBundle {
                try ensureDiscoveredGUIAgentLocked(bundleID: cleanBundle, now: now)
                record.agentID = AgentID.gui(cleanBundle)
                record.windowTitleHint = ""
            }
        }
        record.updatedAt = now
        try upsertProjectRoleLocked(record, now: now)
    }

    /// 供 `AgentMailStore.setRoleWindowHint` 直接写入 `project_roles.window_title_hint`（仅限已绑定 GUI Agent 的角色）。
    func setProjectRoleWindowHintLocked(projectID: String, role: String, hint: String, now: Int64) throws {
        guard var record = try projectRoleLocked(projectID: projectID, role: role),
              let bundle = try guiBundleLocked(agentID: record.agentID), !bundle.isEmpty else {
            throw AgentMailError.invalidArgument("该角色尚未分配桌面（GUI）Agent，无法指定匹配窗口")
        }
        record.windowTitleHint = hint
        record.updatedAt = now
        try upsertProjectRoleLocked(record, now: now)
    }

    /// 协作框架的三个数（`list_project_status` 用）：角色数、未结任务、熔断过的任务。
    func collaborationCountsLocked(projectID: String) throws -> (roles: Int, openTasks: Int, circuitBrokenTasks: Int) {
        let stmt = try prepareLocked("""
            SELECT
                (SELECT COUNT(*) FROM project_roles WHERE project_id = ?1),
                (SELECT COUNT(*) FROM tasks WHERE project_id = ?1 AND stage NOT IN ('done', 'cancelled')),
                (SELECT COUNT(*) FROM tasks AS t
                 WHERE t.project_id = ?1 AND EXISTS (
                     SELECT 1 FROM task_events AS e WHERE e.task_id = t.task_id AND e.action = 'circuit_break'));
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return (
                Int(sqlite3_column_int64(stmt, 0)),
                Int(sqlite3_column_int64(stmt, 1)),
                Int(sqlite3_column_int64(stmt, 2))
            )
        }
        return (0, 0, 0)
    }

    // MARK: - 物理 Agent 池

    private static let agentColumnsSQL =
        "agent_id, display_name, channel_type, model_id, bundle_id, command_path, concurrency_mode, source, status, archived, created_at, updated_at, capabilities_json, verified_at, verification_summary, command_args_json, permission_policy"

    func listAgents(
        channelType: AgentChannelType? = nil, capability: String? = nil, includeArchived: Bool = false
    ) throws -> [AgentRecord] {
        try queue.sync {
            let stmt = try prepareLocked("""
                SELECT \(Self.agentColumnsSQL) FROM agents
                WHERE (?1 IS NULL OR channel_type = ?1) AND (?2 = 1 OR archived = 0)
                ORDER BY channel_type, display_name, agent_id;
                """)
            defer { sqlite3_finalize(stmt) }
            bindOptionalText(stmt, 1, channelType?.rawValue)
            sqlite3_bind_int(stmt, 2, includeArchived ? 1 : 0)
            var records: [AgentRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                records.append(readAgentRow(stmt))
            }
            guard let capability else { return records }
            let wanted = capability.lowercased()
            return records.filter { record in
                record.capabilities.contains { $0.lowercased() == wanted }
            }
        }
    }

    /// 把一轮发现 / 运行态探测结果同步进 Agent 池，返回有没有行真的变了（没变就不发变更通知）。
    ///
    /// - `insertMissing == true`（默认，兼容历史调用与单测）：尚未登记的发现项也会写入 `agents`。
    /// - `insertMissing == false`（第 2 层 Opt-in 模式）：**只刷新已在 Pool 中的成员运行态**，绝不把未加入的本机工具偷偷塞回 Pool。
    ///
    /// 合并纪律：只刷新运行态（`status` / `command_path` / `bundle_id`）和还是占位的显示名；
    /// `model_id` / `capabilities` / 并发模式和人起的名字一律不碰，`manual` 来源的行整行不碰。
    /// 这一轮里没出现的该通道的自动发现行记为下线。
    @discardableResult
    func syncDiscoveredAgents(_ updates: [DiscoveredAgentUpdate], insertMissing: Bool = true) throws -> Bool {
        for update in updates {
            try Self.validateDiscovered(update)
        }
        let now = AgentMailNormalizer.currentTimestampMs()
        let changed: Bool = try queue.sync {
            try inTransactionLocked {
                var changed = false
                for update in updates {
                    if try mergeDiscoveredAgentLocked(update, insertMissing: insertMissing, now: now) { changed = true }
                }
                for channel in AgentChannelType.allCases {
                    let listed = updates.filter { $0.channelType == channel }.map(\.agentID)
                    if try markMissingDiscoveredOfflineLocked(channel: channel, listed: listed, now: now) {
                        changed = true
                    }
                }
                return changed
            }
        }
        if changed { notifyChange() }
        return changed
    }

    /// 第 1 层（目录 / 本机扫描）→ 第 2 层（我的 Agent Pool）：显式加入或恢复一个已定位的 GUI / ACP Agent。
    /// - 若 Pool 中尚未存在：以 `source = .discovered`、`archived = false` 写入；
    /// - 若已存在但处于归档状态：自动恢复启用，并按需刷新路径与参数；
    /// - 若已存在且启用中：按需刷新路径与参数后直接返回。
    @discardableResult
    func addCatalogAgentToPool(
        agentID rawAgentID: String,
        displayName rawDisplayName: String,
        channelType: AgentChannelType,
        bundleID rawBundleID: String = "",
        commandPath rawCommandPath: String = "",
        commandArgs rawCommandArgs: [String] = [],
        concurrencyMode: AgentConcurrencyMode? = nil,
        status: AgentPoolStatus = .offline
    ) throws -> AgentRecord {
        guard let agentID = AgentID.normalizeExisting(rawAgentID) else {
            throw AgentCollaborationError.invalid("agent_id 不合法：「\(rawAgentID)」")
        }
        let expectedPrefix = channelType == .gui ? AgentID.guiPrefix : AgentID.acpPrefix
        guard channelType != .cli, agentID.hasPrefix(expectedPrefix), agentID.count > expectedPrefix.count else {
            throw AgentCollaborationError.invalid("目录 Agent 标识与通道不匹配：\(agentID)（\(channelType.rawValue)）")
        }
        let cleanName = try Self.normalizedText(
            rawDisplayName, limit: AgentCollaborationLimits.displayName, name: "display_name", singleLine: true, required: true
        )
        let cleanBundle = try Self.normalizedText(
            rawBundleID, limit: AgentMailLimits.bundleID, name: "bundle_id", singleLine: true
        )
        let cleanCmd = try Self.normalizedText(
            rawCommandPath, limit: AgentCollaborationLimits.commandPath, name: "command_path", singleLine: true
        )
        let cleanArgs = try Self.normalizedCommandArgs(rawCommandArgs)
        if channelType == .gui {
            guard !cleanBundle.isEmpty else {
                throw AgentCollaborationError.invalid("GUI Agent（\(agentID)）缺少 bundle_id")
            }
        } else if !cleanCmd.isEmpty {
            _ = try AgentCommandPathGuard.validate(cleanCmd)
        }

        let now = AgentMailNormalizer.currentTimestampMs()
        let result: AgentRecord = try queue.sync {
            try inTransactionLocked {
                if var existing = try agentLocked(id: agentID) {
                    existing.archived = false
                    if existing.hasPlaceholderDisplayName {
                        existing.displayName = cleanName
                    }
                    if !cleanBundle.isEmpty { existing.bundleID = cleanBundle }
                    if !cleanCmd.isEmpty { existing.commandPath = cleanCmd }
                    if !cleanArgs.isEmpty || cleanCmd != existing.commandPath {
                        existing.commandArgs = cleanArgs
                    }
                    existing.status = status
                    existing.updatedAt = now
                    try updateAgentLocked(existing)
                    return existing
                }
                let fresh = AgentRecord(
                    agentID: agentID,
                    displayName: cleanName,
                    channelType: channelType,
                    modelID: "",
                    bundleID: cleanBundle,
                    commandPath: cleanCmd,
                    commandArgs: cleanArgs,
                    concurrencyMode: concurrencyMode ?? channelType.defaultConcurrencyMode,
                    source: .discovered,
                    status: status,
                    archived: false,
                    createdAt: now,
                    updatedAt: now,
                    capabilities: []
                )
                try insertAgentLocked(fresh)
                return fresh
            }
        }
        notifyChange()
        return result
    }

    /// 登记或补充一个 Agent，语义同 `configure_project` 的 `agents_metadata`：
    /// 新行只能是 `manual:*`；已有的行只改 `model_id` / `capabilities` / `concurrency_mode` 里传了的项。
    @discardableResult
    func upsertAgent(_ input: AgentMetadataInput) throws -> AgentRecord {
        let now = AgentMailNormalizer.currentTimestampMs()
        let record: AgentRecord = try queue.sync {
            try inTransactionLocked { try applyAgentMetadataLocked(input, now: now) }
        }
        notifyChange()
        return record
    }

    /// 供「Agent Pool 管理」界面编辑任意已有 Agent：
    /// - 所有来源均支持修改 `displayName`、`modelID`、`concurrencyMode` 与自定义能力标签（系统 `verified:*` / `cap:*` 标签自动保留）；
    /// - `manual` 来源额外支持修改 `bundleID`（GUI）；
    /// - 所有非 GUI Agent（含目录加入与手动登记的 ACP / CLI）均支持调整 `commandPath`（经 `AgentCommandPathGuard` 校验）与 `commandArgs`。
    @discardableResult
    func updateAgentProfile(
        agentID rawAgentID: String,
        displayName rawDisplayName: String,
        modelID rawModelID: String,
        customCapabilities rawCustomCapabilities: [String],
        concurrencyMode: AgentConcurrencyMode,
        bundleID rawBundleID: String? = nil,
        commandPath rawCommandPath: String? = nil,
        commandArgs rawCommandArgs: [String]? = nil,
        updatePermissionPolicy: Bool = false,
        permissionPolicyOverride: HeadlessPermissionPolicy? = nil
    ) throws -> AgentRecord {
        guard let agentID = AgentID.normalizeExisting(rawAgentID) else {
            throw AgentCollaborationError.invalid("agent_id 不合法：「\(rawAgentID)」")
        }
        let cleanName = try Self.normalizedText(
            rawDisplayName, limit: AgentCollaborationLimits.displayName, name: "display_name", singleLine: true, required: true
        )
        let cleanModel = try Self.normalizedText(
            rawModelID, limit: AgentCollaborationLimits.modelID, name: "model_id", singleLine: true
        )
        let cleanCustom = try Self.normalizedCapabilities(
            rawCustomCapabilities.filter { !AgentCapabilityTokens.isSystemCapability($0) }
        )
        let cleanArgs = try rawCommandArgs.map { try Self.normalizedCommandArgs($0) }
        let now = AgentMailNormalizer.currentTimestampMs()

        let updated: AgentRecord = try queue.sync {
            try inTransactionLocked {
                guard var record = try agentLocked(id: agentID) else {
                    throw AgentCollaborationError(code: "agent_not_found", message: "Agent 不存在：\(agentID)")
                }
                record.displayName = cleanName
                record.modelID = cleanModel
                record.concurrencyMode = concurrencyMode
                let existingSystem = Set(record.capabilities.filter(AgentCapabilityTokens.isSystemCapability))
                record.capabilities = AgentCapabilityTokens.merge(existing: cleanCustom, verifiedCapabilities: existingSystem)

                if record.channelType == .gui {
                    if record.source == .manual, let rawBundleID {
                        let cleanBundle = try Self.normalizedText(
                            rawBundleID, limit: AgentMailLimits.bundleID, name: "bundle_id", singleLine: true, required: true
                        )
                        record.bundleID = cleanBundle
                    }
                } else {
                    if let rawCommandPath {
                        let cleanCmd = try Self.normalizedText(
                            rawCommandPath, limit: AgentCollaborationLimits.commandPath, name: "command_path", singleLine: true
                        )
                        if !cleanCmd.isEmpty {
                            _ = try AgentCommandPathGuard.validate(cleanCmd)
                        }
                        record.commandPath = cleanCmd
                    }
                    if let cleanArgs {
                        record.commandArgs = cleanArgs
                    }
                }
                if updatePermissionPolicy {
                    record.permissionPolicyOverride = permissionPolicyOverride
                }
                record.updatedAt = now
                try updateAgentLocked(record)
                return record
            }
        }
        notifyChange()
        return updated
    }

    /// 单独修改某个 Agent 的权限审批策略覆写（`nil` 表示恢复跟随全局默认策略）。
    @discardableResult
    func setAgentPermissionPolicy(
        agentID rawAgentID: String,
        policyOverride: HeadlessPermissionPolicy?
    ) throws -> AgentRecord {
        guard let agentID = AgentID.normalizeExisting(rawAgentID) else {
            throw AgentCollaborationError.invalid("agent_id 不合法：「\(rawAgentID)」")
        }
        let now = AgentMailNormalizer.currentTimestampMs()
        let updated: AgentRecord = try queue.sync {
            try inTransactionLocked {
                guard var record = try agentLocked(id: agentID) else {
                    throw AgentCollaborationError(code: "agent_not_found", message: "Agent 不存在：\(agentID)")
                }
                record.permissionPolicyOverride = policyOverride
                record.updatedAt = now
                try updateAgentLocked(record)
                return record
            }
        }
        notifyChange()
        return updated
    }

    /// 归档或恢复一个 Agent（归档后不再出现在角色分配下拉菜单中，但保留历史任务事件引用）。
    @discardableResult
    func setAgentArchived(agentID rawAgentID: String, archived: Bool) throws -> AgentRecord {
        guard let agentID = AgentID.normalizeExisting(rawAgentID) else {
            throw AgentCollaborationError.invalid("agent_id 不合法：「\(rawAgentID)」")
        }
        let now = AgentMailNormalizer.currentTimestampMs()
        let updated: AgentRecord = try queue.sync {
            try inTransactionLocked {
                guard var record = try agentLocked(id: agentID) else {
                    throw AgentCollaborationError(code: "agent_not_found", message: "Agent 不存在：\(agentID)")
                }
                record.archived = archived
                record.updatedAt = now
                try updateAgentLocked(record)
                return record
            }
        }
        notifyChange()
        return updated
    }

    /// 从「我的 Agent Pool」中彻底移出任意未被项目角色绑定的 Agent（支持目录加入的 GUI/ACP 与手动登记的 `manual:*`）。
    /// 移出后不会卸载本机软件，也不会破坏历史任务事件快照；日后随时可从「+ 添加 Agent」重新加入。
    func removeAgentFromPool(agentID rawAgentID: String) throws {
        guard let agentID = AgentID.normalizeExisting(rawAgentID) else {
            throw AgentCollaborationError.invalid("agent_id 不合法：「\(rawAgentID)」")
        }
        try queue.sync {
            try inTransactionLocked {
                guard try agentLocked(id: agentID) != nil else {
                    throw AgentCollaborationError(code: "agent_not_found", message: "Agent 不存在：\(agentID)")
                }
                let refStmt = try prepareLocked("SELECT COUNT(*) FROM project_roles WHERE agent_id = ?;")
                defer { sqlite3_finalize(refStmt) }
                bindText(refStmt, 1, agentID)
                let refCount = (sqlite3_step(refStmt) == SQLITE_ROW) ? Int(sqlite3_column_int64(refStmt, 0)) : 0
                guard refCount == 0 else {
                    throw AgentCollaborationError(
                        code: "agent_in_use",
                        message: "该 Agent 正被 \(refCount) 个项目角色使用，请先在项目角色中切换或解绑，或直接将其归档"
                    )
                }
                let delStmt = try prepareLocked("DELETE FROM agents WHERE agent_id = ?;")
                defer { sqlite3_finalize(delStmt) }
                bindText(delStmt, 1, agentID)
                try stepDoneLocked(delStmt)
            }
        }
        notifyChange()
    }

    /// 彻底删除一个未被任何项目角色引用的手动登记（`manual:*`）Agent；自动发现的 Agent 若走此旧入口仍按原约束报错。
    func deleteManualAgent(agentID rawAgentID: String) throws {
        guard let agentID = AgentID.normalizeExisting(rawAgentID) else {
            throw AgentCollaborationError.invalid("agent_id 不合法：「\(rawAgentID)」")
        }
        try queue.sync {
            try inTransactionLocked {
                guard let record = try agentLocked(id: agentID) else {
                    throw AgentCollaborationError(code: "agent_not_found", message: "Agent 不存在：\(agentID)")
                }
                guard record.source == .manual else {
                    throw AgentCollaborationError.invalid("自动发现的 Agent 不支持删除，请改用「归档」隐藏")
                }
                let refStmt = try prepareLocked("SELECT COUNT(*) FROM project_roles WHERE agent_id = ?;")
                defer { sqlite3_finalize(refStmt) }
                bindText(refStmt, 1, agentID)
                let refCount = (sqlite3_step(refStmt) == SQLITE_ROW) ? Int(sqlite3_column_int64(refStmt, 0)) : 0
                guard refCount == 0 else {
                    throw AgentCollaborationError(
                        code: "agent_in_use",
                        message: "该 Agent 正被 \(refCount) 个项目角色使用，请先在项目角色中切换或解绑，或直接将其归档"
                    )
                }
                let delStmt = try prepareLocked("DELETE FROM agents WHERE agent_id = ?;")
                defer { sqlite3_finalize(delStmt) }
                bindText(delStmt, 1, agentID)
                try stepDoneLocked(delStmt)
            }
        }
        notifyChange()
    }

    private static func normalizedCommandArgs(_ raw: [String]) throws -> [String] {
        var cleaned: [String] = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            guard !trimmed.contains("\0"), !trimmed.contains("\n"), !trimmed.contains("\r") else {
                throw AgentCollaborationError.invalid("启动参数不能包含控制字符或换行")
            }
            guard trimmed.count <= 256 else {
                throw AgentCollaborationError.invalid("单个启动参数不能超过 256 个字符")
            }
            cleaned.append(trimmed)
        }
        guard cleaned.count <= 16 else {
            throw AgentCollaborationError.invalid("启动参数不能超过 16 项")
        }
        return cleaned
    }

    private static func validateDiscovered(_ update: DiscoveredAgentUpdate) throws {
        let expectedPrefix = update.channelType == .gui ? AgentID.guiPrefix : AgentID.acpPrefix
        guard update.channelType != .cli, update.agentID.hasPrefix(expectedPrefix),
              update.agentID.count > expectedPrefix.count,
              !update.displayName.isEmpty, update.displayName.count <= AgentCollaborationLimits.displayName,
              update.bundleID.count <= AgentMailLimits.bundleID,
              update.commandPath.count <= AgentCollaborationLimits.commandPath else {
            throw AgentCollaborationError.invalid(
                "自动发现的结果和通道对不上：\(update.agentID)（\(update.channelType.rawValue)）"
            )
        }
    }

    /// 新发现就整行写入（仅 `insertMissing == true` 时）；已有的行按合并纪律只换运行态。返回这次有没有写。
    private func mergeDiscoveredAgentLocked(_ update: DiscoveredAgentUpdate, insertMissing: Bool, now: Int64) throws -> Bool {
        guard let original = try agentLocked(id: update.agentID) else {
            guard insertMissing else { return false }
            try insertAgentLocked(AgentRecord(
                agentID: update.agentID,
                displayName: update.displayName,
                channelType: update.channelType,
                modelID: "",
                bundleID: update.bundleID,
                commandPath: update.commandPath,
                commandArgs: update.commandArgs,
                concurrencyMode: update.concurrencyMode,
                source: .discovered,
                status: update.status,
                archived: false,
                createdAt: now,
                updatedAt: now,
                capabilities: []
            ))
            return true
        }
        // 人 / MCP 登记的行、已归档的行，自动发现都不碰
        guard original.source == .discovered, original.channelType == update.channelType, !original.archived else {
            return false
        }
        var record = original
        if original.hasPlaceholderDisplayName { record.displayName = update.displayName }
        record.status = update.status
        if !update.commandPath.isEmpty {
            let pathChanged = (record.commandPath != update.commandPath)
            record.commandPath = update.commandPath
            if pathChanged {
                record.commandArgs = update.commandArgs
            } else if !update.commandArgs.isEmpty && original.commandArgs.isEmpty {
                record.commandArgs = update.commandArgs
            }
        }
        if !update.bundleID.isEmpty { record.bundleID = update.bundleID }
        guard record != original else { return false }
        record.updatedAt = now
        try updateAgentLocked(record)
        return true
    }

    private func markMissingDiscoveredOfflineLocked(channel: AgentChannelType, listed: [String], now: Int64) throws -> Bool {
        var sql = """
            UPDATE agents SET status = 'offline', updated_at = ?
            WHERE channel_type = ? AND source = 'discovered' AND archived = 0 AND status != 'offline'
            """
        if !listed.isEmpty {
            let placeholders = listed.map { _ in "?" }.joined(separator: ", ")
            sql += " AND agent_id NOT IN (\(placeholders))"
        }
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, now)
        bindText(stmt, 2, channel.rawValue)
        for (offset, agentID) in listed.enumerated() {
            bindText(stmt, Int32(3 + offset), agentID)
        }
        try stepDoneLocked(stmt)
        return (db.map { sqlite3_changes($0) } ?? 0) > 0
    }

    /// 界面那边绑了一个协作框架还没见过的 App：先登记成自动发现的 GUI Agent，显示名拿 Bundle ID 占位。
    private func ensureDiscoveredGUIAgentLocked(bundleID: String, now: Int64) throws {
        guard try agentLocked(id: AgentID.gui(bundleID)) == nil else { return }
        try insertAgentLocked(AgentRecord(
            agentID: AgentID.gui(bundleID),
            displayName: bundleID,
            channelType: .gui,
            modelID: "",
            bundleID: bundleID,
            commandPath: "",
            concurrencyMode: .exclusive,
            source: .discovered,
            status: .offline,
            archived: false,
            createdAt: now,
            updatedAt: now,
            capabilities: []
        ))
    }

    /// 一条 Agent 元数据落库。新行必须是 `manual:*`；已有的行只补 `model_id` / `capabilities` / `concurrency_mode`。
    private func applyAgentMetadataLocked(_ input: AgentMetadataInput, now: Int64) throws -> AgentRecord {
        let rawID = input.agentID.trimmingCharacters(in: .whitespacesAndNewlines)
        let manualID = AgentID.normalizeManual(rawID)
        guard let agentID = manualID ?? AgentID.normalizeExisting(rawID) else {
            throw AgentCollaborationError.invalid("agent_id 不合法：「\(rawID)」")
        }
        let existing = try agentLocked(id: agentID)
        if existing == nil, manualID == nil {
            throw AgentCollaborationError(
                code: "agent_not_found",
                message: "Agent 不存在：\(agentID)。新 Agent 的 ID 必须以 manual: 开头（如 manual:my-cli）"
            )
        }

        let modelID = try input.modelID.map {
            try Self.normalizedText($0, limit: AgentCollaborationLimits.modelID, name: "model_id", singleLine: true)
        }
        let capabilities = try input.capabilities.map { try Self.normalizedCapabilities($0) }
        if let existing {
            return try supplementingLocked(existing, input: input, modelID: modelID, capabilities: capabilities, now: now)
        }

        // 新行：只能是手动登记的
        let channel = input.channelType ?? .cli
        guard let rawName = input.displayName else {
            throw AgentCollaborationError.invalid("新 Agent（\(agentID)）需要 display_name")
        }
        let bundleID = try input.bundleID.map {
            try Self.normalizedText($0, limit: AgentMailLimits.bundleID, name: "bundle_id", singleLine: true)
        } ?? ""
        let commandPath = try input.commandPath.map {
            try Self.normalizedText($0, limit: AgentCollaborationLimits.commandPath, name: "command_path", singleLine: true)
        } ?? ""
        let commandArgs = try input.commandArgs.map { try Self.normalizedCommandArgs($0) } ?? []
        if channel == .gui {
            guard !bundleID.isEmpty else {
                throw AgentCollaborationError.invalid("channel_type 是 gui 的 Agent（\(agentID)）需要 bundle_id")
            }
            guard commandPath.isEmpty else {
                throw AgentCollaborationError.invalid("channel_type 是 gui 的 Agent 不允许设置 command_path")
            }
        } else {
            if !bundleID.isEmpty {
                throw AgentCollaborationError.invalid("只有 channel_type 是 gui 的 Agent 才能带 bundle_id")
            }
            if !commandPath.isEmpty {
                _ = try AgentCommandPathGuard.validate(commandPath)
            }
        }
        let fresh = AgentRecord(
            agentID: manualID ?? agentID,
            displayName: try Self.normalizedText(
                rawName, limit: AgentCollaborationLimits.displayName, name: "display_name", singleLine: true, required: true
            ),
            channelType: channel,
            modelID: modelID ?? "",
            bundleID: bundleID,
            commandPath: commandPath,
            commandArgs: channel == .gui ? [] : commandArgs,
            concurrencyMode: input.concurrencyMode ?? channel.defaultConcurrencyMode,
            source: .manual,
            status: .offline,
            archived: false,
            createdAt: now,
            updatedAt: now,
            capabilities: capabilities ?? []
        )
        try insertAgentLocked(fresh)
        return fresh
    }

    /// 已有的行：只补 `model_id` / `capabilities` / `concurrency_mode` 里传了的项。
    private func supplementingLocked(
        _ existing: AgentRecord, input: AgentMetadataInput,
        modelID: String?, capabilities: [String]?, now: Int64
    ) throws -> AgentRecord {
        if input.displayName != nil || input.channelType != nil || input.bundleID != nil || input.commandPath != nil {
            throw AgentCollaborationError.invalid(
                "已有的 Agent（\(existing.agentID)）只能补充 model_id / capabilities / concurrency_mode；显示名、通道和路径不让改"
            )
        }
        var record = existing
        if let modelID { record.modelID = modelID }
        if let capabilities { record.capabilities = capabilities }
        if let mode = input.concurrencyMode { record.concurrencyMode = mode }
        guard record != existing else { return record }
        record.updatedAt = now
        try updateAgentLocked(record)
        return record
    }

    func agentLocked(id: String) throws -> AgentRecord? {
        let stmt = try prepareLocked("SELECT \(Self.agentColumnsSQL) FROM agents WHERE agent_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readAgentRow(stmt)
    }

    private func allAgentsLocked() throws -> [String: AgentRecord] {
        let stmt = try prepareLocked("SELECT \(Self.agentColumnsSQL) FROM agents;")
        defer { sqlite3_finalize(stmt) }
        var records: [String: AgentRecord] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let record = readAgentRow(stmt)
            records[record.agentID] = record
        }
        return records
    }

    private func insertAgentLocked(_ record: AgentRecord) throws {
        let stmt = try prepareLocked("""
            INSERT INTO agents
                (agent_id, display_name, channel_type, model_id, bundle_id, command_path, concurrency_mode,
                 source, status, archived, created_at, updated_at, capabilities_json, verified_at, verification_summary, command_args_json, permission_policy)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.agentID)
        bindText(stmt, 2, record.displayName)
        bindText(stmt, 3, record.channelType.rawValue)
        bindText(stmt, 4, record.modelID)
        bindText(stmt, 5, record.bundleID)
        bindText(stmt, 6, record.commandPath)
        bindText(stmt, 7, record.concurrencyMode.rawValue)
        bindText(stmt, 8, record.source.rawValue)
        bindText(stmt, 9, record.status.rawValue)
        sqlite3_bind_int(stmt, 10, record.archived ? 1 : 0)
        sqlite3_bind_int64(stmt, 11, record.createdAt)
        sqlite3_bind_int64(stmt, 12, record.updatedAt)
        bindText(stmt, 13, try Self.encodeStringArray(record.capabilities))
        if let verifiedAt = record.verifiedAt {
            sqlite3_bind_int64(stmt, 14, verifiedAt)
        } else {
            sqlite3_bind_null(stmt, 14)
        }
        bindText(stmt, 15, record.verificationSummary)
        bindText(stmt, 16, try Self.encodeStringArray(record.commandArgs))
        bindText(stmt, 17, record.permissionPolicyOverride?.rawValue ?? "")
        try stepDoneLocked(stmt)
    }

    private func updateAgentLocked(_ record: AgentRecord) throws {
        // 通道和来源登记之后不改
        let stmt = try prepareLocked("""
            UPDATE agents SET display_name = ?, model_id = ?, bundle_id = ?, command_path = ?, concurrency_mode = ?,
                              status = ?, archived = ?, updated_at = ?, capabilities_json = ?,
                              verified_at = ?, verification_summary = ?, command_args_json = ?, permission_policy = ?
            WHERE agent_id = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.displayName)
        bindText(stmt, 2, record.modelID)
        bindText(stmt, 3, record.bundleID)
        bindText(stmt, 4, record.commandPath)
        bindText(stmt, 5, record.concurrencyMode.rawValue)
        bindText(stmt, 6, record.status.rawValue)
        sqlite3_bind_int(stmt, 7, record.archived ? 1 : 0)
        sqlite3_bind_int64(stmt, 8, record.updatedAt)
        bindText(stmt, 9, try Self.encodeStringArray(record.capabilities))
        if let verifiedAt = record.verifiedAt {
            sqlite3_bind_int64(stmt, 10, verifiedAt)
        } else {
            sqlite3_bind_null(stmt, 10)
        }
        bindText(stmt, 11, record.verificationSummary)
        bindText(stmt, 12, try Self.encodeStringArray(record.commandArgs))
        bindText(stmt, 13, record.permissionPolicyOverride?.rawValue ?? "")
        bindText(stmt, 14, record.agentID)
        try stepDoneLocked(stmt)
    }

    /// 将一次连通性验证结果持久化到 `agents` 表（一次验证、跨项目复用）：
    /// 保留用户/MCP 自定义无前缀标签，仅替换 `cap:` / `verified:` 系统标签，并更新 `status`、`verified_at`、`verification_summary`。
    @discardableResult
    func saveAgentVerification(
        agentID rawAgentID: String,
        status: AgentPoolStatus,
        verifiedCapabilities: Set<String>,
        summary: String,
        checkedAt: Int64 = AgentMailNormalizer.currentTimestampMs()
    ) throws -> AgentRecord {
        guard let agentID = AgentID.normalizeExisting(rawAgentID) else {
            throw AgentCollaborationError.invalid("agent_id 不合法：「\(rawAgentID)」")
        }
        let cleanSummary = String(
            summary.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(240)
        )
        let updated: AgentRecord = try queue.sync {
            try inTransactionLocked {
                guard var record = try agentLocked(id: agentID) else {
                    throw AgentCollaborationError(code: "agent_not_found", message: "Agent 不存在：\(agentID)")
                }
                record.status = status
                record.capabilities = AgentCapabilityTokens.merge(
                    existing: record.capabilities,
                    verifiedCapabilities: verifiedCapabilities
                )
                record.verifiedAt = checkedAt
                record.verificationSummary = cleanSummary
                record.updatedAt = checkedAt
                try updateAgentLocked(record)
                return record
            }
        }
        notifyChange()
        return updated
    }

    /// 供 `AgentRegistry` 或 MCP `verify_agent` 按 ID 读取单个 Agent。
    func fetchAgent(id rawAgentID: String) throws -> AgentRecord? {
        guard let agentID = AgentID.normalizeExisting(rawAgentID) else { return nil }
        return try queue.sync { try agentLocked(id: agentID) }
    }

    // MARK: - 项目角色（虚拟角色 → 物理 Agent 的映射）

    private static let projectRoleColumnsSQL =
        "project_id, role, agent_id, permission_mode, window_title_hint, exclusive_with_json, responsibility, created_at, updated_at"

    func projectRoles(projectID: String) throws -> [ProjectRoleRecord] {
        try queue.sync { try projectRolesLocked(projectID: projectID) }
    }

    private func projectRolesLocked(projectID: String) throws -> [ProjectRoleRecord] {
        let stmt = try prepareLocked("SELECT \(Self.projectRoleColumnsSQL) FROM project_roles WHERE project_id = ? ORDER BY role;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        var records: [ProjectRoleRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            records.append(readProjectRoleRow(stmt))
        }
        return records
    }

    func projectRoleLocked(projectID: String, role: String) throws -> ProjectRoleRecord? {
        let stmt = try prepareLocked("""
            SELECT \(Self.projectRoleColumnsSQL) FROM project_roles WHERE project_id = ? AND role = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        bindText(stmt, 2, role)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readProjectRoleRow(stmt)
    }

    private func upsertProjectRoleLocked(_ record: ProjectRoleRecord, now: Int64) throws {
        let stmt = try prepareLocked("""
            INSERT INTO project_roles
                (project_id, role, agent_id, permission_mode, window_title_hint, created_at, updated_at,
                 exclusive_with_json, responsibility)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(project_id, role) DO UPDATE SET
                agent_id            = excluded.agent_id,
                permission_mode     = excluded.permission_mode,
                window_title_hint   = excluded.window_title_hint,
                updated_at          = excluded.updated_at,
                exclusive_with_json = excluded.exclusive_with_json,
                responsibility      = excluded.responsibility;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, record.projectID)
        bindText(stmt, 2, record.role)
        bindOptionalText(stmt, 3, record.agentID)
        bindText(stmt, 4, record.permissionMode.rawValue)
        bindText(stmt, 5, record.windowTitleHint)
        sqlite3_bind_int64(stmt, 6, record.createdAt)
        sqlite3_bind_int64(stmt, 7, now)
        bindText(stmt, 8, try Self.encodeStringArray(record.exclusiveWith))
        bindText(stmt, 9, record.responsibility)
        try stepDoneLocked(stmt)
    }

    /// 配一个项目（幂等）：建项目、登记 / 补充 Agent、upsert 角色。整事务执行，任何一条规矩不满足就整体回滚。
    /// 没传的角色项不动；传了的角色只改传了的字段。
    func configureProject(
        project rawProject: String,
        rootPath: String? = nil,
        agents: [AgentMetadataInput] = [],
        roles: [ProjectRoleInput] = []
    ) throws -> ProjectConfigurationResult {
        let norm = try Self.normalizedProject(rawProject)
        let root = Self.cleaned(rootPath)
        try Self.requireLength(root, limit: AgentMailLimits.cwd, name: "root_path")
        guard agents.count <= AgentCollaborationLimits.agentsPerConfigure else {
            throw AgentCollaborationError.invalid("agents_metadata 一次最多 \(AgentCollaborationLimits.agentsPerConfigure) 项")
        }
        guard roles.count <= AgentCollaborationLimits.rolesPerConfigure else {
            throw AgentCollaborationError.invalid("roles 一次最多 \(AgentCollaborationLimits.rolesPerConfigure) 项")
        }
        let now = AgentMailNormalizer.currentTimestampMs()

        let result: ProjectConfigurationResult = try queue.sync {
            try inTransactionLocked {
                var project = try ensureProjectLocked(id: norm.id, displayName: norm.displayName, rootPath: root, now: now)
                // 邮局的 ensureProjectLocked 是「先到先得」：已经有根目录的项目不会被后来的覆盖。
                // configure_project 里显式传了 root_path 就是要改它，这里补一次更新。
                if let root, project.rootPath != root {
                    let stmt = try prepareLocked("UPDATE projects SET root_path = ? WHERE id = ?;")
                    defer { sqlite3_finalize(stmt) }
                    bindText(stmt, 1, root)
                    bindText(stmt, 2, project.id)
                    try stepDoneLocked(stmt)
                    project.rootPath = root
                }

                var touchedAgents: [AgentRecord] = []
                for input in agents {
                    touchedAgents.append(try applyAgentMetadataLocked(input, now: now))
                }
                let agentsByID = try allAgentsLocked()

                let original = try projectRolesLocked(projectID: project.id)
                var byRole = Dictionary(original.map { ($0.role, $0) }, uniquingKeysWith: { first, _ in first })
                var order: [String] = []
                for input in roles {
                    let role = try Self.normalizedRoleName(input.role)
                    guard !order.contains(role) else {
                        throw AgentCollaborationError.invalid("roles 里角色重复：\(role)")
                    }
                    byRole[role] = try applyingLocked(
                        input, role: role, projectID: project.id, previous: byRole[role], agents: agentsByID
                    )
                    order.append(role)
                }

                // 校验的是「应用完这次改动之后」的整个项目
                let resulting = Array(byRole.values)
                if let violation = ProjectRolePolicy.violation(roles: resulting, agents: agentsByID) {
                    throw violation
                }
                for record in resulting {
                    for other in record.exclusiveWith where byRole[other] == nil {
                        throw AgentCollaborationError.invalid(
                            "角色「\(record.role)」的 exclusive_with 里有项目里没有的角色：\(other)。互斥的双方都要在项目里配置"
                        )
                    }
                }

                // `project_roles` 已成为角色绑定的唯一真相源，不再向遗留 `role_bindings` 表双写
                for role in order {
                    guard let configured = byRole[role] else { continue }
                    var record = configured
                    let previous = original.first { $0.role == role }
                    if record != previous {
                        if previous == nil { record.createdAt = now }
                        record.updatedAt = now
                        try upsertProjectRoleLocked(record, now: now)
                    }
                }
                return ProjectConfigurationResult(
                    project: project,
                    roles: resulting.sorted { $0.role < $1.role },
                    agents: touchedAgents,
                    syncedRoleBindings: []
                )
            }
        }
        notifyChange()
        return result
    }

    /// 把一项角色配置套到已有的行（或一行默认值）上。只改传了的字段。
    private func applyingLocked(
        _ input: ProjectRoleInput,
        role: String,
        projectID: String,
        previous: ProjectRoleRecord?,
        agents: [String: AgentRecord]
    ) throws -> ProjectRoleRecord {
        var record = previous ?? ProjectRoleRecord.empty(projectID: projectID, role: role, now: 0)
        let oldBundle = try guiBundleLocked(agentID: record.agentID) ?? ""

        if let responsibility = input.responsibility {
            record.responsibility = try Self.normalizedText(
                responsibility, limit: AgentCollaborationLimits.responsibility, name: "responsibility", singleLine: false
            )
        }
        if let mode = input.permissionMode { record.permissionMode = mode }
        if let hint = input.windowTitleHint {
            record.windowTitleHint = try Self.normalizedText(
                hint, limit: AgentMailLimits.windowTitleHint, name: "window_title_hint", singleLine: true
            )
        }
        if let exclusiveWith = input.exclusiveWith {
            record.exclusiveWith = try Self.normalizedExclusiveWith(exclusiveWith, role: role)
        }
        if input.agentIDProvided {
            if let raw = input.agentID, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let agentID = AgentID.normalizeExisting(raw) else {
                    throw AgentCollaborationError.invalid("角色「\(role)」的 agent_id 不合法：「\(raw)」")
                }
                record.agentID = agentID
            } else {
                record.agentID = nil
            }
            let newBundle = try guiBundleLocked(agentID: record.agentID) ?? ""
            // 换了 App、又没给新的关键字：旧关键字是针对原来那个 App 的，清掉（和界面那边换 App 的规矩一致）
            if newBundle != oldBundle, input.windowTitleHint == nil { record.windowTitleHint = "" }
        }
        // Agent 行要真的存在；找不到时这里先给一个按角色说的原因
        if let agentID = record.agentID, agents[agentID] == nil {
            throw AgentCollaborationError(
                code: "agent_not_found", message: "角色「\(role)」绑定的 Agent 不存在：\(agentID)"
            )
        }
        return record
    }

    // MARK: - 任务流转台账

    /// 读任务行用的列。`includeDescription` 为假时不读 8000 字的正文（列表、看板、执行图都用不着）。
    /// 读行时按列名取值（`readTaskRow`），所以这里的顺序和表里的顺序不必一致——`1 → 2` 迁移加的两列在表尾。
    static func taskColumns(includeDescription: Bool) -> [String] {
        var columns = [
            "task_id", "project_id", "thread_id", "title", "stage", "owner_role", "transition_count", "rejection_count",
            "max_rejections", "max_transitions", "test_status", "version", "created_by_role", "created_at", "updated_at",
            "parent_task_id", "depends_on_json",
        ]
        if includeDescription { columns.append("description") }
        return columns
    }

    private static func taskColumnsSQL(includeDescription: Bool) -> String {
        Self.taskColumns(includeDescription: includeDescription).joined(separator: ", ")
    }

    private static let taskColumnsSQL = taskColumnsSQL(includeDescription: true)

    private static let taskEventColumnsSQL =
        "event_id, task_id, project_id, seq, action, from_stage, to_stage, from_role, to_role, actor_agent_id, actor_model_id, test_passed, created_at, test_command, test_summary, deviation_note"

    /// 建任务：写任务行和第 1 个事件（`create`）。`notify_mail` 时往关联的协作单里写一封结构化邮件，
    /// 没有关联的就新建一单并挂上；不发信又没给 `thread_id` 时不建空主题，等第一次发信再建。
    func createTask(_ input: TaskCreateInput) throws -> TaskWriteResult {
        let norm = try Self.normalizedProject(input.project)
        let title = try Self.normalizedText(
            input.title, limit: AgentCollaborationLimits.taskTitle, name: "title", singleLine: true, required: true
        )
        let fromRole = try Self.normalizedRoleName(input.fromRole, name: "from_role")
        let toRole = try Self.normalizedRoleName(input.toRole, name: "to_role")
        let stage = try Self.normalizedStage(input.stage, name: "stage")
        let description = try Self.normalizedText(
            input.description, limit: AgentCollaborationLimits.taskDescription, name: "description", singleLine: false
        )
        let threadID = Self.cleaned(input.threadID)
        try Self.requireLength(threadID, limit: AgentMailLimits.sessionID, name: "thread_id")
        let parentTaskID = try input.parentTaskID.map { try Self.normalizedTaskReference($0, name: "parent_task_id") }
        let dependsOn = try TaskLinkRules.normalizedDependsOn(input.dependsOn) ?? []
        try Self.requireLimit(input.maxRejections, maximum: AgentCollaborationLimits.maxRejections, name: "max_rejections")
        try Self.requireLimit(input.maxTransitions, maximum: AgentCollaborationLimits.maxTransitions, name: "max_transitions")
        let now = AgentMailNormalizer.currentTimestampMs()

        let result: TaskWriteResult = try queue.sync {
            try inTransactionLocked {
                let project = try ensureProjectLocked(id: norm.id, displayName: norm.displayName, rootPath: nil, now: now)
                try assertTaskRolesConfiguredLocked(projectID: project.id, roles: [fromRole, toRole])
                // 建任务也是一次交接（创建人 → 负责人）：互斥的两个角色绑到了同一个 Agent / 模型上，在这里就拦下
                try assertNoExclusiveHandoffLocked(projectID: project.id, roles: [fromRole, toRole])
                if let threadID, try !threadExistsLocked(threadID: threadID, projectID: project.id) {
                    throw AgentMailError.threadNotFound(threadID)
                }
                let taskID = Self.newID()
                // 父任务和上游要在、要同项目、不能成环（新建的还没有人依赖它，环只可能出在父链上）
                try assertTaskLinksValidLocked(
                    taskID: taskID, projectID: project.id,
                    links: TaskLinkRules.Links(parent: parentTaskID, dependsOn: dependsOn)
                )

                var task = TaskRecord(
                    taskID: taskID,
                    projectID: project.id,
                    threadID: threadID,
                    title: title,
                    stage: stage,
                    ownerRole: toRole,
                    transitionCount: 0,
                    rejectionCount: 0,
                    maxRejections: input.maxRejections,
                    maxTransitions: input.maxTransitions,
                    testStatus: "untested",
                    version: 1,
                    createdByRole: fromRole,
                    createdAt: now,
                    updatedAt: now,
                    description: description,
                    parentTaskID: parentTaskID,
                    dependsOn: dependsOn
                )
                try insertTaskLocked(task)

                let actor = try actorSnapshotLocked(projectID: project.id, role: fromRole)
                let event = TaskEventRecord(
                    eventID: Self.newID(),
                    taskID: task.taskID,
                    projectID: project.id,
                    seq: 1,
                    action: .create,
                    fromStage: "",
                    toStage: stage,
                    fromRole: fromRole,
                    toRole: toRole,
                    actorAgentID: actor.agentID,
                    actorModelID: actor.modelID,
                    testPassed: nil,
                    createdAt: now,
                    testCommand: "",
                    testSummary: "",
                    deviationNote: ""
                )
                try insertTaskEventLocked(event)

                var mailMessageID: String?
                if input.notifyMail {
                    let mail = try writeTaskMailLocked(
                        projectID: project.id,
                        threadID: threadID,
                        fromRole: fromRole,
                        toRole: toRole,
                        subject: TaskMailComposer.subject(title: title),
                        body: TaskMailComposer.createBody(task: task),
                        now: now
                    )
                    mailMessageID = mail.messageID
                    if threadID == nil {
                        task.threadID = mail.threadID
                        try updateTaskThreadLocked(task)
                    }
                }
                return TaskWriteResult(
                    task: task, events: [event], circuitBroken: false, threadID: task.threadID, mailMessageID: mailMessageID
                )
            }
        }
        notifyChange()
        return result
    }

    /// 流转一个任务（推进 / 打回 / 改派 / 测试上报 / 结单），或者只改它的前置依赖。
    /// 顺序：角色存在性 → 乐观锁 → 已结单 → 依赖关系（要在、同项目、不成环）→ 纯规则 → 互斥 → 熔断；
    /// 任何一步不过就什么都不写。
    func transitionTask(_ input: TaskTransitionInput) throws -> TaskWriteResult {
        let norm = try Self.normalizedProject(input.project)
        let fromRole = try Self.normalizedRoleName(input.fromRole, name: "from_role")
        guard let taskID = AgentID.normalizeExisting(input.taskID) else {
            throw AgentCollaborationError.invalid("task_id 不合法")
        }
        // 不带 action 只有一种用法：只改前置依赖
        if input.action == nil, input.dependsOn == nil {
            throw AgentCollaborationError.invalid("action 必须是 advance / reject / reassign / test_report / close；只改前置依赖时要带 depends_on")
        }
        let newDependsOn = try TaskLinkRules.normalizedDependsOn(input.dependsOn)
        let toStage = try input.toStage.map { try Self.normalizedStage($0, name: "to_stage") }
        if input.action == nil, toStage != nil || input.toRole != nil || input.testPassed != nil {
            throw AgentCollaborationError.invalid("只改前置依赖（不带 action）时不要带 to_stage / to_role / test_passed")
        }
        let expectedStage = try input.expectedStage.map { try Self.normalizedStage($0, name: "expected_stage") }
        let deviationNote = try Self.normalizedText(
            input.deviationNote, limit: AgentCollaborationLimits.deviationNote, name: "deviation_note", singleLine: false
        )
        let testCommand = try Self.normalizedText(
            input.testCommand, limit: AgentCollaborationLimits.testCommand, name: "test_command", singleLine: true
        )
        let testSummary = try Self.normalizedText(
            input.testSummary, limit: AgentCollaborationLimits.testSummary, name: "test_summary", singleLine: false
        )
        try Self.requireLimit(input.maxRejections, maximum: AgentCollaborationLimits.maxRejections, name: "max_rejections")
        try Self.requireLimit(input.maxTransitions, maximum: AgentCollaborationLimits.maxTransitions, name: "max_transitions")
        let now = AgentMailNormalizer.currentTimestampMs()

        let result: TaskWriteResult = try queue.sync {
            try inTransactionLocked {
                guard try fetchProjectLocked(id: norm.id) != nil else {
                    throw AgentMailError.projectNotFound(norm.id)
                }
                guard let task = try taskLocked(projectID: norm.id, taskID: taskID) else {
                    throw AgentCollaborationError(
                        code: "task_not_found", message: "任务不存在或不属于项目「\(norm.id)」：\(taskID)"
                    )
                }
                let toRole = try input.toRole.map { try Self.normalizedRoleName($0, name: "to_role") } ?? task.ownerRole
                try assertTaskRolesConfiguredLocked(projectID: task.projectID, roles: [fromRole, toRole])

                // 乐观锁：带了期望值就必须和现在的一致
                if let expected = input.expectedVersion, expected != task.version {
                    throw AgentCollaborationError.versionConflict(
                        expected: expected, current: task.version, currentStage: task.stage
                    )
                }
                if let expected = expectedStage, expected != task.stage {
                    throw AgentCollaborationError.stageConflict(
                        expected: expected, current: task.stage, currentVersion: task.version
                    )
                }
                guard !TaskStage.closed.contains(task.stage) else {
                    throw AgentCollaborationError(
                        code: "task_closed", message: "任务已经结单（\(task.stage)），不能再流转：\(task.taskID)"
                    )
                }

                // 前置依赖：传了就先过一遍规则，再和动作写在同一个事务里。父任务建完就不改，照原样带过去。
                var updated = task
                var dependenciesChanged = false
                if let newDependsOn {
                    try assertTaskLinksValidLocked(
                        taskID: task.taskID, projectID: task.projectID,
                        links: TaskLinkRules.Links(parent: task.parentTaskID, dependsOn: newDependsOn)
                    )
                    dependenciesChanged = newDependsOn != task.dependsOn
                    updated.dependsOn = newDependsOn
                }

                guard let action = input.action else {
                    // 只调依赖：不记事件、不发信、不吃流转次数。依赖没变就什么都不写。
                    guard dependenciesChanged else {
                        return TaskWriteResult(
                            task: task, events: [], circuitBroken: false, threadID: task.threadID, mailMessageID: nil
                        )
                    }
                    updated.version += 1
                    updated.updatedAt = now
                    try updateTaskLocked(updated)
                    return TaskWriteResult(
                        task: updated, events: [], circuitBroken: false, threadID: updated.threadID, mailMessageID: nil,
                        dependenciesUpdated: true
                    )
                }

                let transition = TaskFlow.Transition(
                    toStage: toStage,
                    toRole: input.toRole == nil ? nil : toRole,
                    testPassed: input.testPassed,
                    maxRejections: input.maxRejections,
                    maxTransitions: input.maxTransitions
                )
                let outcome = try TaskFlow.apply(action: action, to: task, transition: transition)

                // 互斥的两个角色不能经手同一次流转。结单和测试上报除外：结单是收尾，测试上报只有负责人自己
                if action != .close, action != .testReport {
                    try assertNoExclusiveHandoffLocked(projectID: task.projectID, roles: [fromRole, toRole, task.ownerRole])
                }
                // 已经在人手里（needs_human）的任务，不调高上限的流转仍然会撞限：直接拒绝，不再记事件、不再发信
                if outcome.circuitBroken, task.stage == TaskStage.needsHuman {
                    throw AgentCollaborationError(
                        code: "circuit_broken",
                        message: "任务已经在 needs_human，这次流转仍然会撞上限（打回 \(outcome.rejectionCount)/\(outcome.maxRejections)，"
                            + " 流转 \(outcome.transitionCount)/\(outcome.maxTransitions)，0 = 不限）。"
                            + "确认要继续就带上调高后的 max_rejections / max_transitions 再推进"
                    )
                }

                let actor = try actorSnapshotLocked(projectID: task.projectID, role: fromRole)
                updated.stage = outcome.stage
                updated.ownerRole = outcome.ownerRole
                updated.transitionCount = outcome.transitionCount
                updated.rejectionCount = outcome.rejectionCount
                updated.maxRejections = outcome.maxRejections
                updated.maxTransitions = outcome.maxTransitions
                updated.testStatus = outcome.testStatus
                updated.version = outcome.version
                updated.updatedAt = now
                try updateTaskLocked(updated)

                let seq = try nextEventSeqLocked(taskID: task.taskID)
                let event = TaskEventRecord(
                    eventID: Self.newID(),
                    taskID: task.taskID,
                    projectID: task.projectID,
                    seq: seq,
                    action: action,
                    fromStage: task.stage,
                    toStage: outcome.intendedStage,
                    fromRole: fromRole,
                    toRole: toRole,
                    actorAgentID: actor.agentID,
                    actorModelID: actor.modelID,
                    testPassed: input.testPassed,
                    createdAt: now,
                    testCommand: testCommand,
                    testSummary: testSummary,
                    deviationNote: deviationNote
                )
                try insertTaskEventLocked(event)
                var events = [event]
                // 触发熔断：动作本身照常记一条，再追加一条 circuit_break 说明任务为什么停在 needs_human
                if outcome.circuitBroken {
                    let breaker = TaskEventRecord(
                        eventID: Self.newID(),
                        taskID: task.taskID,
                        projectID: task.projectID,
                        seq: seq + 1,
                        action: .circuitBreak,
                        fromStage: outcome.intendedStage,
                        toStage: TaskStage.needsHuman,
                        fromRole: fromRole,
                        toRole: toRole,
                        actorAgentID: actor.agentID,
                        actorModelID: actor.modelID,
                        testPassed: nil,
                        createdAt: now,
                        testCommand: "",
                        testSummary: "",
                        deviationNote: ""
                    )
                    try insertTaskEventLocked(breaker)
                    events.append(breaker)
                }

                // 发生新一轮流转或熔断时，先把此前旧的 unread 任务邮件自动标为 done，确保同一任务最多只保留最新一条待处理红点
                if action == .advance || action == .reject || action == .reassign || outcome.circuitBroken,
                   let existingThreadID = updated.threadID {
                    try markThreadUnreadMessagesDoneLocked(
                        threadID: existingThreadID,
                        projectID: task.projectID,
                        now: now
                    )
                }

                var mailMessageID: String?
                if input.notifyMail {
                    var body = TaskMailComposer.transitionBody(task: updated, event: event)
                    if outcome.circuitBroken {
                        body += "\n\n" + TaskMailComposer.circuitBreakNote()
                    }
                    if dependenciesChanged {
                        body += "\n\n" + TaskMailComposer.dependenciesNote(task: updated)
                    }
                    // 触发熔断进入 needs_human 时，通知邮件强制归口发给 owner，确保指挥端桌面 App 图标必亮红点
                    let mailFromRole = (outcome.circuitBroken && fromRole == Self.humanOperatorRole) ? "system" : fromRole
                    let mailToRole = outcome.circuitBroken ? Self.humanOperatorRole : toRole
                    let mail = try writeTaskMailLocked(
                        projectID: task.projectID,
                        threadID: updated.threadID,
                        fromRole: mailFromRole,
                        toRole: mailToRole,
                        subject: TaskMailComposer.subject(title: updated.title),
                        body: body,
                        now: now
                    )
                    mailMessageID = mail.messageID
                    if updated.threadID == nil {
                        updated.threadID = mail.threadID
                        try updateTaskThreadLocked(updated)
                    }
                }
                // 任务进入终态（done / cancelled）：将关联协作单下所有未结单邮件批量标为 done，全部结单时同步将主题置为 resolved
                if action == .close, let threadID = updated.threadID {
                    try closeThreadMessagesLocked(
                        threadID: threadID,
                        projectID: task.projectID,
                        now: now
                    )
                }
                return TaskWriteResult(
                    task: updated,
                    events: events,
                    circuitBroken: outcome.circuitBroken,
                    threadID: updated.threadID,
                    mailMessageID: mailMessageID,
                    dependenciesUpdated: dependenciesChanged
                )
            }
        }
        notifyChange()
        return result
    }

    /// 协作台里人工操作记在哪个角色名下（和发信框默认的发起人一致）。
    static let humanOperatorRole = "owner"

    /// 人工兜底（协作台的 `Intervene`）：把停在 `needs_human` 的任务恢复到熔断前的阶段，按需调高上限。
    /// 记一条 `advance` 事件——和 MCP 里「调高上限再推进」是同一种记录；操作人记 `owner`，不走「角色必须已配置」那一道。
    /// 调高后的上限还是不够（恢复完仍会熔断）就什么都不写。
    func resumeTask(_ input: TaskResumeInput) throws -> TaskWriteResult {
        let norm = try Self.normalizedProject(input.project)
        guard let taskID = AgentID.normalizeExisting(input.taskID) else {
            throw AgentCollaborationError.invalid("task_id 不合法")
        }
        let toStage = try input.toStage.map { try Self.normalizedStage($0, name: "to_stage") }
        let deviationNote = try Self.normalizedText(
            input.deviationNote, limit: AgentCollaborationLimits.deviationNote, name: "deviation_note", singleLine: false
        )
        try Self.requireLimit(input.maxRejections, maximum: AgentCollaborationLimits.maxRejections, name: "max_rejections")
        try Self.requireLimit(input.maxTransitions, maximum: AgentCollaborationLimits.maxTransitions, name: "max_transitions")
        let now = AgentMailNormalizer.currentTimestampMs()

        let result: TaskWriteResult = try queue.sync {
            try inTransactionLocked {
                guard try fetchProjectLocked(id: norm.id) != nil else {
                    throw AgentMailError.projectNotFound(norm.id)
                }
                guard let task = try taskLocked(projectID: norm.id, taskID: taskID) else {
                    throw AgentCollaborationError(
                        code: "task_not_found", message: "任务不存在或不属于项目「\(norm.id)」：\(taskID)"
                    )
                }
                guard task.stage == TaskStage.needsHuman else {
                    throw AgentCollaborationError(
                        code: "task_not_interrupted",
                        message: "任务不在 needs_human（现在是「\(task.stage)」），不用人工恢复；要流转请用 update_task"
                    )
                }
                // 恢复到哪：调用方指定了就用它，没指定就看最后一次熔断记录
                var target = toStage
                if target == nil {
                    target = try taskEventsLocked(taskID: task.taskID).last(where: { $0.action == .circuitBreak })?.fromStage
                }
                guard let target, !target.isEmpty, !TaskStage.terminal.contains(target) else {
                    throw AgentCollaborationError(
                        code: "resume_stage_unknown",
                        message: "找不到这个任务熔断前的阶段，恢复时请带上 to_stage：\(task.taskID)"
                    )
                }
                let outcome = try TaskFlow.apply(
                    action: .advance, to: task,
                    transition: TaskFlow.Transition(
                        toStage: target, toRole: nil, testPassed: nil,
                        maxRejections: input.maxRejections, maxTransitions: input.maxTransitions
                    )
                )
                guard !outcome.circuitBroken else {
                    throw AgentCollaborationError(
                        code: "limits_still_exceeded",
                        message: "调高后的上限还是不高于已经用掉的次数（打回 \(outcome.rejectionCount)/\(outcome.maxRejections)，"
                            + " 流转 \(outcome.transitionCount)/\(outcome.maxTransitions)，0 = 不限），恢复完仍会熔断，这次没有写入"
                    )
                }

                var updated = task
                updated.stage = outcome.stage
                updated.transitionCount = outcome.transitionCount
                updated.maxRejections = outcome.maxRejections
                updated.maxTransitions = outcome.maxTransitions
                updated.version = outcome.version
                updated.updatedAt = now
                try updateTaskLocked(updated)

                let fromRole = Self.humanOperatorRole
                let event = TaskEventRecord(
                    eventID: Self.newID(),
                    taskID: task.taskID,
                    projectID: task.projectID,
                    seq: try nextEventSeqLocked(taskID: task.taskID),
                    action: .advance,
                    fromStage: task.stage,
                    toStage: outcome.stage,
                    fromRole: fromRole,
                    toRole: task.ownerRole,
                    actorAgentID: "",
                    actorModelID: "",
                    testPassed: nil,
                    createdAt: now,
                    testCommand: "",
                    testSummary: "",
                    deviationNote: deviationNote
                )
                try insertTaskEventLocked(event)

                if let existingThreadID = task.threadID {
                    try markThreadUnreadMessagesDoneLocked(
                        threadID: existingThreadID,
                        projectID: task.projectID,
                        now: now
                    )
                }

                var mailMessageID: String?
                if input.notifyMail {
                    var body = TaskMailComposer.transitionBody(task: updated, event: event)
                    body += "\n\n" + TaskMailComposer.resumeNote(task: updated)
                    let mail = try writeTaskMailLocked(
                        projectID: task.projectID,
                        threadID: task.threadID,
                        fromRole: fromRole,
                        toRole: task.ownerRole,
                        subject: TaskMailComposer.subject(title: task.title),
                        body: body,
                        now: now
                    )
                    mailMessageID = mail.messageID
                    if task.threadID == nil {
                        updated.threadID = mail.threadID
                        try updateTaskThreadLocked(updated)
                    }
                }
                return TaskWriteResult(
                    task: updated, events: [event], circuitBroken: false, threadID: updated.threadID, mailMessageID: mailMessageID
                )
            }
        }
        notifyChange()
        return result
    }

    /// 看板（不传 `task_id`）或单个任务的完整时间线（传 `task_id`）。
    /// `summary` 永远是整个项目的统计，不受筛选影响；`matchedCount` 才是筛选条件下的数量。
    /// 每个（`limit` 以内的）任务都带 `relations`；按 `task_id` 查、或者带了 `includeGraph` 时还带执行图 `graphs`。
    func queryTasks(
        project rawProject: String,
        taskID rawTaskID: String? = nil,
        stage rawStage: String? = nil,
        ownerRole rawOwnerRole: String? = nil,
        testStatus rawTestStatus: String? = nil,
        limit: Int = 50,
        parentFilter: TaskParentFilter? = nil,
        includeGraph: Bool = false
    ) throws -> TaskQueryResult {
        let projectID = try Self.normalizedProject(rawProject).id
        let wantedStage = try rawStage.map { try Self.normalizedStage($0, name: "stage") }
        let wantedOwner = try rawOwnerRole.map { try Self.normalizedRoleName($0, name: "owner_role") }
        let wantedTest = try Self.normalizedTestStatus(rawTestStatus)
        let cappedLimit = min(max(limit, 1), AgentCollaborationLimits.taskQueryLimit)
        let rawID = Self.cleaned(rawTaskID)

        return try queue.sync {
            guard try fetchProjectLocked(id: projectID) != nil else {
                throw AgentMailError.projectNotFound(projectID)
            }
            let summary = try taskSummaryLocked(projectID: projectID)
            let index = TaskIndex(try taskGraphTasksLocked(projectID: projectID))
            if let rawID {
                guard let taskID = AgentID.normalizeExisting(rawID), let task = try taskLocked(projectID: projectID, taskID: taskID) else {
                    throw AgentCollaborationError(
                        code: "task_not_found", message: "任务不存在或不属于项目「\(projectID)」：\(rawID)"
                    )
                }
                var result = TaskQueryResult(
                    task: task, events: try taskEventsLocked(taskID: taskID), tasks: [], matchedCount: 1, summary: summary
                )
                result.relations[taskID] = index.relationCounts(of: taskID)
                // 按单个任务查时总是带执行图
                result.graphs[taskID] = try executionGraphLocked(rootTaskID: taskID, index: index)
                return result
            }

            // 只看某个任务的直接子任务时，那个任务得真的在这个项目里（拼错了要报出来，不能安静地回一个空列表）
            if case .children(let parentID)? = parentFilter, index.byID[parentID] == nil {
                throw AgentCollaborationError(
                    code: "task_not_found", message: "parent_task_id 对应的任务不存在或不属于项目「\(projectID)」：\(parentID)"
                )
            }
            let filterSQL = "FROM tasks WHERE project_id = ?1 AND (?2 IS NULL OR stage = ?2) AND (?3 IS NULL OR owner_role = ?3)"
                + " AND (?4 IS NULL OR test_status = ?4) AND (?5 IS NULL OR parent_task_id = ?5)"
                + " AND (?6 IS NULL OR (?6 = 1 AND parent_task_id IS NULL))"
            let listStmt = try prepareLocked(
                "SELECT \(Self.taskColumnsSQL(includeDescription: false)) \(filterSQL) ORDER BY updated_at DESC, task_id LIMIT ?7;"
            )
            defer { sqlite3_finalize(listStmt) }
            try bindTaskFilter(listStmt, projectID: projectID, stage: wantedStage, owner: wantedOwner, test: wantedTest, parent: parentFilter)
            sqlite3_bind_int64(listStmt, 7, Int64(cappedLimit))
            let columns = Self.taskColumns(includeDescription: false)
            var tasks: [TaskRecord] = []
            while sqlite3_step(listStmt) == SQLITE_ROW {
                tasks.append(readTaskRow(listStmt, columns: columns))
            }

            let countStmt = try prepareLocked("SELECT COUNT(*) \(filterSQL)")
            defer { sqlite3_finalize(countStmt) }
            try bindTaskFilter(countStmt, projectID: projectID, stage: wantedStage, owner: wantedOwner, test: wantedTest, parent: parentFilter)
            var matched = 0
            if sqlite3_step(countStmt) == SQLITE_ROW {
                matched = Int(sqlite3_column_int64(countStmt, 0))
            }
            var result = TaskQueryResult(task: nil, events: [], tasks: tasks, matchedCount: matched, summary: summary)
            for task in tasks {
                result.relations[task.taskID] = index.relationCounts(of: task.taskID)
                if includeGraph {
                    result.graphs[task.taskID] = try executionGraphLocked(rootTaskID: task.taskID, index: index)
                }
            }
            return result
        }
    }

    private func bindTaskFilter(
        _ stmt: OpaquePointer, projectID: String, stage: String?, owner: String?, test: String?, parent: TaskParentFilter?
    ) throws {
        bindText(stmt, 1, projectID)
        bindOptionalText(stmt, 2, stage)
        bindOptionalText(stmt, 3, owner)
        bindOptionalText(stmt, 4, test)
        if case .children(let parentID)? = parent {
            bindText(stmt, 5, parentID)
        } else {
            sqlite3_bind_null(stmt, 5)
        }
        // 「只看顶层」：parent_task_id 没传（NULL）时 ?6 = 1；其余情况 ?6 是 NULL，这一个条件恒真
        if parent == .root {
            sqlite3_bind_int(stmt, 6, 1)
        } else {
            sqlite3_bind_null(stmt, 6)
        }
    }

    private func taskSummaryLocked(projectID: String) throws -> TaskSummary {
        var summary = TaskSummary(total: 0, byStage: [:], totalRejections: 0, testCounts: [:], circuitBrokenCount: 0)

        let stageStmt = try prepareLocked(
            "SELECT stage, COUNT(*), COALESCE(SUM(rejection_count), 0) FROM tasks WHERE project_id = ? GROUP BY stage;"
        )
        defer { sqlite3_finalize(stageStmt) }
        bindText(stageStmt, 1, projectID)
        while sqlite3_step(stageStmt) == SQLITE_ROW {
            let count = Int(sqlite3_column_int64(stageStmt, 1))
            summary.byStage[columnText(stageStmt, 0)] = count
            summary.total += count
            summary.totalRejections += Int(sqlite3_column_int64(stageStmt, 2))
        }

        let testStmt = try prepareLocked("SELECT test_status, COUNT(*) FROM tasks WHERE project_id = ? GROUP BY test_status;")
        defer { sqlite3_finalize(testStmt) }
        bindText(testStmt, 1, projectID)
        while sqlite3_step(testStmt) == SQLITE_ROW {
            summary.testCounts[columnText(testStmt, 0)] = Int(sqlite3_column_int64(testStmt, 1))
        }

        let brokenStmt = try prepareLocked("""
            SELECT COUNT(*) FROM tasks AS t
            WHERE t.project_id = ? AND EXISTS (
                SELECT 1 FROM task_events AS e WHERE e.task_id = t.task_id AND e.action = 'circuit_break');
            """)
        defer { sqlite3_finalize(brokenStmt) }
        bindText(brokenStmt, 1, projectID)
        if sqlite3_step(brokenStmt) == SQLITE_ROW {
            summary.circuitBrokenCount = Int(sqlite3_column_int64(brokenStmt, 0))
        }
        return summary
    }

    /// 角色存在性护栏：项目配置过角色之后，任务里出现的角色必须是其中之一（防拼错角色名把任务发进黑洞）。
    private func assertTaskRolesConfiguredLocked(projectID: String, roles: [String]) throws {
        let configured = try projectRolesLocked(projectID: projectID)
        guard !configured.isEmpty else { return }
        let names = Set(configured.map(\.role))
        let unknown = roles.filter { !names.contains($0) }
        guard unknown.isEmpty else {
            let unknownNames = unknown.joined(separator: "、")
            let configuredNames = configured.map(\.role).joined(separator: "、")
            throw AgentCollaborationError(
                code: "role_not_configured",
                message: "项目「\(projectID)」里没有配置这些角色：\(unknownNames)。已配置的有："
                    + "\(configuredNames)；要加角色先调 configure_project"
            )
        }
    }

    /// 互斥的两个角色不能经手同一次流转：同一次流转里出现的角色（操作人、流转后的负责人、流转前的负责人）
    /// 两两之间按配置时的同一条规矩校验。界面里改关联 App 不经过 `configure_project` 的校验，所以这里再兜一次。
    private func assertNoExclusiveHandoffLocked(projectID: String, roles: [String]) throws {
        let wanted = Set(roles)
        guard wanted.count >= 2 else { return }
        let involved = try projectRolesLocked(projectID: projectID).filter { wanted.contains($0.role) }
        guard involved.count >= 2 else { return }
        if let violation = ProjectRolePolicy.violation(roles: involved, agents: try allAgentsLocked()) {
            throw violation
        }
    }

    // MARK: - 父子与依赖（Phase 1.5）

    /// 父子 / 依赖关系写进去之前的把关：引用的任务要在、要同项目、不能是自己，而且不能成环（规则在 `TaskLinkRules`）。
    /// `taskID` 是被改的那个任务（新建的传它刚生成的 ID）；项目里其余任务的连接关系一起交给规则去看。
    private func assertTaskLinksValidLocked(taskID: String, projectID: String, links: TaskLinkRules.Links) throws {
        var known = try taskLinksLocked(projectID: projectID)
        known[taskID] = nil
        if let violation = TaskLinkRules.violation(
            taskID: taskID, proposed: links, known: known,
            // 不在 `known` 里、却确实存在于库里的，只能是别的项目的任务
            isForeign: { id in (try? taskExistsLocked(id: id)) == true }
        ) {
            throw violation
        }
    }

    /// 项目里每个任务现在的连接关系。
    private func taskLinksLocked(projectID: String) throws -> [String: TaskLinkRules.Links] {
        let stmt = try prepareLocked("SELECT task_id, parent_task_id, depends_on_json FROM tasks WHERE project_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        var links: [String: TaskLinkRules.Links] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            links[columnText(stmt, 0)] = TaskLinkRules.Links(
                parent: columnOptionalText(stmt, 1),
                dependsOn: Self.decodeStringArray(columnOptionalText(stmt, 2))
            )
        }
        return links
    }

    private func taskExistsLocked(id: String) throws -> Bool {
        let stmt = try prepareLocked("SELECT 1 FROM tasks WHERE task_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// 项目里的全部任务，只取执行图和计数要用的列（不带 `description`），按创建先后。
    private func taskGraphTasksLocked(projectID: String) throws -> [TaskGraphTask] {
        let stmt = try prepareLocked("""
            SELECT task_id, title, stage, owner_role, rejection_count, parent_task_id, depends_on_json, created_at, updated_at
            FROM tasks WHERE project_id = ? ORDER BY created_at, task_id;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        var tasks: [TaskGraphTask] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            tasks.append(TaskGraphTask(
                taskID: columnText(stmt, 0),
                title: columnText(stmt, 1),
                stage: columnText(stmt, 2),
                ownerRole: columnText(stmt, 3),
                rejectionCount: Int(sqlite3_column_int64(stmt, 4)),
                parentTaskID: columnOptionalText(stmt, 5),
                dependsOn: Self.decodeStringArray(columnOptionalText(stmt, 6)),
                createdAt: sqlite3_column_int64(stmt, 7),
                updatedAt: sqlite3_column_int64(stmt, 8)
            ))
        }
        return tasks
    }

    /// 一个任务的执行图。有子任务的画任务图（不需要事件）；没有子任务的按它自己的事件画阶段图。
    private func executionGraphLocked(rootTaskID: String, index: TaskIndex) throws -> TaskExecutionGraph {
        guard let root = index.byID[rootTaskID] else {
            throw AgentCollaborationError(code: "task_not_found", message: "任务不存在：\(rootTaskID)")
        }
        let all = Array(index.byID.values)
        if (index.children[rootTaskID] ?? []).isEmpty {
            return TaskExecutionGraph.build(root: root, tasks: all, events: try taskEventsLocked(taskID: rootTaskID))
        }
        return TaskExecutionGraph.build(root: root, tasks: all, events: [])
    }

    // MARK: - 协作台看板读数据

    /// 项目里的全部任务（不带 `description`），按创建先后。看板的中栏和执行图的聚合用。
    func listTasks(project rawProject: String) throws -> [TaskRecord] {
        let projectID = try Self.normalizedProject(rawProject).id
        let columns = Self.taskColumns(includeDescription: false)
        return try queue.sync {
            let stmt = try prepareLocked(
                "SELECT \(Self.taskColumnsSQL(includeDescription: false)) FROM tasks WHERE project_id = ? ORDER BY created_at, task_id;"
            )
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, projectID)
            var tasks: [TaskRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                tasks.append(readTaskRow(stmt, columns: columns))
            }
            return tasks
        }
    }

    /// 一个任务的完整信息、事件时间线和执行图，一次读齐（看板右栏用）。
    func taskDetail(
        project rawProject: String, taskID rawTaskID: String
    ) throws -> (task: TaskRecord, events: [TaskEventRecord], graph: TaskExecutionGraph) {
        let projectID = try Self.normalizedProject(rawProject).id
        let rawID = Self.cleaned(rawTaskID)
        return try queue.sync {
            guard let rawID, let taskID = AgentID.normalizeExisting(rawID),
                  let task = try taskLocked(projectID: projectID, taskID: taskID) else {
                throw AgentCollaborationError(
                    code: "task_not_found", message: "任务不存在或不属于项目「\(projectID)」：\(rawTaskID)"
                )
            }
            let index = TaskIndex(try taskGraphTasksLocked(projectID: projectID))
            return (task, try taskEventsLocked(taskID: taskID), try executionGraphLocked(rootTaskID: taskID, index: index))
        }
    }

    /// 一个任务的事件时间线，按 seq 升序。看板的活动流点到别的任务的节点时用。
    func taskEvents(taskID: String) throws -> [TaskEventRecord] {
        try queue.sync { try taskEventsLocked(taskID: taskID) }
    }

    /// 几个任务各自的事件（按 task_id 分组，各自按 seq 升序）。看板的活动流不选节点时，要把全图的事件合在一起按时间排。
    func eventsForTasks(taskIDs: [String]) throws -> [String: [TaskEventRecord]] {
        let ids = Array(Set(taskIDs)).sorted()
        guard !ids.isEmpty else { return [:] }
        return try queue.sync {
            var grouped: [String: [TaskEventRecord]] = [:]
            var start = 0
            // 一条语句里绑定的参数个数有上限，任务多时分几批查
            while start < ids.count {
                let batch = Array(ids[start..<min(start + 400, ids.count)])
                let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ", ")
                let stmt = try prepareLocked(
                    "SELECT \(Self.taskEventColumnsSQL) FROM task_events WHERE task_id IN (\(placeholders)) ORDER BY seq ASC;"
                )
                defer { sqlite3_finalize(stmt) }
                for (offset, id) in batch.enumerated() {
                    bindText(stmt, Int32(offset + 1), id)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let event = readTaskEventRow(stmt)
                    grouped[event.taskID, default: []].append(event)
                }
                start += batch.count
            }
            return grouped
        }
    }

    /// 事件发生那一刻 `role` 绑定的物理 Agent 和它的模型：以 `project_roles` 为唯一真相源；
    /// 未配置映射时返回空快照（若活跃会话显式上报了 bundle_id 则仅作为审计补录）。
    func actorSnapshotLocked(projectID: String, role: String) throws -> (agentID: String, modelID: String) {
        if let record = try projectRoleLocked(projectID: projectID, role: role), let agentID = record.agentID {
            let modelID = try agentLocked(id: agentID)?.modelID ?? ""
            return (agentID, modelID)
        }
        let stmt = try prepareLocked("""
            SELECT bundle_id FROM sessions
            WHERE project_id = ? AND role = ? AND bundle_id IS NOT NULL AND bundle_id != '' AND status != 'closed'
            ORDER BY last_seen_at DESC LIMIT 1;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        bindText(stmt, 2, role)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return ("", "") }
        let bundleID = columnText(stmt, 0)
        guard !bundleID.isEmpty else { return ("", "") }
        let agentID = AgentID.gui(bundleID)
        return (agentID, try agentLocked(id: agentID)?.modelID ?? "")
    }

    /// 将任务关联协作单下此前残留的 `unread` 邮件自动标为 `done`，确保同一任务最多只保留最新一条待处理红点。
    func markThreadUnreadMessagesDoneLocked(threadID: String, projectID: String, now: Int64) throws {
        let stmt = try prepareLocked("""
            UPDATE messages
            SET status = 'done',
                read_at = COALESCE(read_at, ?),
                done_at = ?
            WHERE project_id = ? AND thread_id = ? AND status = 'unread';
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, now)
        sqlite3_bind_int64(stmt, 2, now)
        bindText(stmt, 3, projectID)
        bindText(stmt, 4, threadID)
        try stepDoneLocked(stmt)
    }

    /// 任务进入终态（`done` / `cancelled`）时，将关联协作单下所有残留未结单邮件批量标为 `done`；
    /// 若该主题所有邮件均已结单，同步更新主题状态为 `resolved`。
    func closeThreadMessagesLocked(threadID: String, projectID: String, now: Int64) throws {
        let stmt = try prepareLocked("""
            UPDATE messages
            SET status = 'done',
                read_at = COALESCE(read_at, ?),
                done_at = ?
            WHERE project_id = ? AND thread_id = ? AND status != 'done';
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, now)
        sqlite3_bind_int64(stmt, 2, now)
        bindText(stmt, 3, projectID)
        bindText(stmt, 4, threadID)
        try stepDoneLocked(stmt)

        let (_, remainingNotDone) = try threadCompletionStatsLocked(threadID: threadID)
        if remainingNotDone == 0 {
            let tStmt = try prepareLocked("""
                UPDATE threads
                SET status = 'resolved', updated_at = ?
                WHERE project_id = ? AND thread_id = ?;
                """)
            defer { sqlite3_finalize(tStmt) }
            sqlite3_bind_int64(tStmt, 1, now)
            bindText(tStmt, 2, projectID)
            bindText(tStmt, 3, threadID)
            try stepDoneLocked(tStmt)
        }
    }

    /// 在已有事务里写一封任务联动邮件。入库规则和 `sendMail` 一致（新主题用主题当标题；老主题重新打开并刷新时间；
    /// 正文预览同一套算法），只是不开事务、不发变更通知——由调用方在最外层发。
    /// 当 `fromRole == toRole`（例如 `owner` 自己建单、结单、取消）时，初始状态直接记为 `done`（补齐 `read_at` / `done_at`），
    /// 保留完整协作单时间线但绝不制造假未读红点。
    func writeTaskMailLocked(
        projectID: String,
        threadID: String?,
        fromRole: String,
        toRole: String,
        subject: String,
        body: String,
        now: Int64
    ) throws -> (threadID: String, messageID: String) {
        guard !subject.isEmpty, !body.isEmpty else {
            throw AgentCollaborationError.invalid("任务联动邮件的标题和正文不能为空")
        }
        var targetThreadID = threadID
        if let threadID {
            let stmt = try prepareLocked("UPDATE threads SET status = 'open', updated_at = ? WHERE thread_id = ? AND project_id = ?;")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, now)
            bindText(stmt, 2, threadID)
            bindText(stmt, 3, projectID)
            try stepDoneLocked(stmt)
        } else {
            let newThreadID = Self.newID()
            let stmt = try prepareLocked("""
                INSERT INTO threads (thread_id, project_id, title, status, created_by_role, created_at, updated_at)
                VALUES (?, ?, ?, 'open', ?, ?, ?);
                """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, newThreadID)
            bindText(stmt, 2, projectID)
            bindText(stmt, 3, subject)
            bindText(stmt, 4, fromRole)
            sqlite3_bind_int64(stmt, 5, now)
            sqlite3_bind_int64(stmt, 6, now)
            try stepDoneLocked(stmt)
            targetThreadID = newThreadID
        }

        let isSelfMail = (fromRole == toRole)
        let messageID = Self.newID()
        let messageStmt = try prepareLocked("""
            INSERT INTO messages (
                message_id, thread_id, project_id, from_role, from_session_id,
                to_role, to_session_id, subject, body, body_preview, attachments_json,
                status, created_at, read_at, done_at
            ) VALUES (?, ?, ?, ?, NULL, ?, NULL, ?, ?, ?, NULL, ?, ?, ?, ?);
            """)
        defer { sqlite3_finalize(messageStmt) }
        bindText(messageStmt, 1, messageID)
        bindText(messageStmt, 2, targetThreadID ?? "")
        bindText(messageStmt, 3, projectID)
        bindText(messageStmt, 4, fromRole)
        bindText(messageStmt, 5, toRole)
        bindText(messageStmt, 6, subject)
        bindText(messageStmt, 7, body)
        bindText(messageStmt, 8, String(MailMessage.condensedBody(body).prefix(AgentMailLimits.bodyPreview)))
        bindText(messageStmt, 9, isSelfMail ? MailMessageStatus.done.rawValue : MailMessageStatus.unread.rawValue)
        sqlite3_bind_int64(messageStmt, 10, now)
        if isSelfMail {
            sqlite3_bind_int64(messageStmt, 11, now)
            sqlite3_bind_int64(messageStmt, 12, now)
        } else {
            sqlite3_bind_null(messageStmt, 11)
            sqlite3_bind_null(messageStmt, 12)
        }
        try stepDoneLocked(messageStmt)
        return (targetThreadID ?? "", messageID)
    }

    private func threadExistsLocked(threadID: String, projectID: String) throws -> Bool {
        let stmt = try prepareLocked("SELECT 1 FROM threads WHERE thread_id = ? AND project_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, threadID)
        bindText(stmt, 2, projectID)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func taskLocked(projectID: String, taskID: String) throws -> TaskRecord? {
        let stmt = try prepareLocked("SELECT \(Self.taskColumnsSQL) FROM tasks WHERE project_id = ? AND task_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        bindText(stmt, 2, taskID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readTaskRow(stmt, columns: Self.taskColumns(includeDescription: true))
    }

    private func insertTaskLocked(_ task: TaskRecord) throws {
        let stmt = try prepareLocked("""
            INSERT INTO tasks
                (task_id, project_id, thread_id, title, stage, owner_role, transition_count, rejection_count,
                 max_rejections, max_transitions, test_status, version, created_by_role, created_at, updated_at,
                 parent_task_id, depends_on_json, description)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, task.taskID)
        bindText(stmt, 2, task.projectID)
        bindOptionalText(stmt, 3, task.threadID)
        bindText(stmt, 4, task.title)
        bindText(stmt, 5, task.stage)
        bindText(stmt, 6, task.ownerRole)
        Self.bindInt(stmt, 7, task.transitionCount)
        Self.bindInt(stmt, 8, task.rejectionCount)
        Self.bindInt(stmt, 9, task.maxRejections)
        Self.bindInt(stmt, 10, task.maxTransitions)
        bindText(stmt, 11, task.testStatus)
        Self.bindInt(stmt, 12, task.version)
        bindText(stmt, 13, task.createdByRole)
        sqlite3_bind_int64(stmt, 14, task.createdAt)
        sqlite3_bind_int64(stmt, 15, task.updatedAt)
        bindOptionalText(stmt, 16, task.parentTaskID)
        bindText(stmt, 17, try Self.encodeStringArray(task.dependsOn))
        bindText(stmt, 18, task.description)
        try stepDoneLocked(stmt)
    }

    func updateTaskLocked(_ task: TaskRecord) throws {
        let stmt = try prepareLocked("""
            UPDATE tasks SET stage = ?, owner_role = ?, transition_count = ?, rejection_count = ?, max_rejections = ?,
                             max_transitions = ?, test_status = ?, version = ?, updated_at = ?, depends_on_json = ?
            WHERE task_id = ?;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, task.stage)
        bindText(stmt, 2, task.ownerRole)
        Self.bindInt(stmt, 3, task.transitionCount)
        Self.bindInt(stmt, 4, task.rejectionCount)
        Self.bindInt(stmt, 5, task.maxRejections)
        Self.bindInt(stmt, 6, task.maxTransitions)
        bindText(stmt, 7, task.testStatus)
        Self.bindInt(stmt, 8, task.version)
        sqlite3_bind_int64(stmt, 9, task.updatedAt)
        bindText(stmt, 10, try Self.encodeStringArray(task.dependsOn))
        bindText(stmt, 11, task.taskID)
        try stepDoneLocked(stmt)
    }

    func updateTaskThreadLocked(_ task: TaskRecord) throws {
        let stmt = try prepareLocked("UPDATE tasks SET thread_id = ? WHERE task_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindOptionalText(stmt, 1, task.threadID)
        bindText(stmt, 2, task.taskID)
        try stepDoneLocked(stmt)
    }

    func nextEventSeqLocked(taskID: String) throws -> Int {
        let stmt = try prepareLocked("SELECT COALESCE(MAX(seq), 0) + 1 FROM task_events WHERE task_id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, taskID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func insertTaskEventLocked(_ event: TaskEventRecord) throws {
        let stmt = try prepareLocked("""
            INSERT INTO task_events
                (event_id, task_id, project_id, seq, action, from_stage, to_stage, from_role, to_role,
                 actor_agent_id, actor_model_id, test_passed, created_at, test_command, test_summary, deviation_note)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, event.eventID)
        bindText(stmt, 2, event.taskID)
        bindText(stmt, 3, event.projectID)
        Self.bindInt(stmt, 4, event.seq)
        bindText(stmt, 5, event.action.rawValue)
        bindText(stmt, 6, event.fromStage)
        bindText(stmt, 7, event.toStage)
        bindText(stmt, 8, event.fromRole)
        bindText(stmt, 9, event.toRole)
        bindText(stmt, 10, event.actorAgentID)
        bindText(stmt, 11, event.actorModelID)
        if let passed = event.testPassed {
            sqlite3_bind_int(stmt, 12, passed ? 1 : 0)
        } else {
            sqlite3_bind_null(stmt, 12)
        }
        sqlite3_bind_int64(stmt, 13, event.createdAt)
        bindText(stmt, 14, event.testCommand)
        bindText(stmt, 15, event.testSummary)
        bindText(stmt, 16, event.deviationNote)
        try stepDoneLocked(stmt)
    }

    private func taskEventsLocked(taskID: String) throws -> [TaskEventRecord] {
        let stmt = try prepareLocked("SELECT \(Self.taskEventColumnsSQL) FROM task_events WHERE task_id = ? ORDER BY seq ASC;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, taskID)
        var events: [TaskEventRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            events.append(readTaskEventRow(stmt))
        }
        return events
    }

    // MARK: - 入参规范化与读写行

    static func newID() -> String {
        UUID().uuidString.lowercased()
    }

    private static func bindInt(_ stmt: OpaquePointer, _ index: Int32, _ value: Int) {
        sqlite3_bind_int64(stmt, index, Int64(value))
    }

    private static func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func normalizedProject(_ raw: String) throws -> (id: String, displayName: String) {
        guard let norm = AgentMailNormalizer.normalizeProject(raw) else {
            throw AgentCollaborationError.invalid("project 不能为空")
        }
        try requireLength(norm.displayName, limit: AgentMailLimits.project, name: "project")
        return (norm.id, norm.displayName)
    }

    /// 角色名：沿用邮局的规范化（去首尾空白、转小写），再卡邮局同样的长度上限——任务联动邮件的收发件人就是它。
    static func normalizedRoleName(_ raw: String, name: String = "role") throws -> String {
        guard let role = AgentMailNormalizer.normalizeRole(raw), role != "self" else {
            throw AgentCollaborationError.invalid("参数 \(name) 不能为空，也不能是 \"self\"（请写实际角色名）")
        }
        try requireLength(role, limit: AgentMailLimits.role, name: name)
        return role
    }

    private static func normalizedStage(_ raw: String, name: String) throws -> String {
        guard let stage = TaskStage.normalize(raw) else {
            throw AgentCollaborationError.invalid(
                "参数 \(name) 不合法（1 ~ \(AgentCollaborationLimits.stage) 个小写字母、数字、_ 或 -）：「\(raw)」"
            )
        }
        return stage
    }

    /// 任务引用（父任务、上游任务）：格式和 `task_id` 一样，只去首尾空白、卡长度、不许带空白和控制字符。
    private static func normalizedTaskReference(_ raw: String, name: String) throws -> String {
        guard let taskID = AgentID.normalizeExisting(raw) else {
            throw AgentCollaborationError.invalid("参数 \(name) 不合法：「\(raw)」")
        }
        return taskID
    }

    private static func normalizedTestStatus(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["untested", "passed", "failed"].contains(value) else {
            throw AgentCollaborationError.invalid("参数 test_status 只能是 untested / passed / failed，收到「\(raw)」")
        }
        return value
    }

    static func normalizedText(
        _ raw: String, limit: Int, name: String, singleLine: Bool, required: Bool = false
    ) throws -> String {
        let value = singleLine
            ? raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            : raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !required || !value.isEmpty else {
            throw AgentCollaborationError.invalid("参数 \(name) 不能为空")
        }
        try requireLength(value, limit: limit, name: name)
        return value
    }

    private static func normalizedExclusiveWith(_ raw: [String], role: String) throws -> [String] {
        guard raw.count <= AgentCollaborationLimits.exclusiveWith else {
            throw AgentCollaborationError.invalid("exclusive_with 最多 \(AgentCollaborationLimits.exclusiveWith) 项")
        }
        var result: [String] = []
        for item in raw {
            let other = try normalizedRoleName(item, name: "exclusive_with")
            guard other != role else {
                throw AgentCollaborationError.invalid("角色「\(role)」不能和自己互斥")
            }
            if !result.contains(other) { result.append(other) }
        }
        return result
    }

    private static func normalizedCapabilities(_ raw: [String]) throws -> [String] {
        guard raw.count <= AgentCollaborationLimits.capabilities else {
            throw AgentCollaborationError.invalid("capabilities 最多 \(AgentCollaborationLimits.capabilities) 项")
        }
        var result: [String] = []
        for item in raw {
            let capability = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !capability.isEmpty, capability.count <= AgentCollaborationLimits.capability,
                  !capability.contains(where: { $0.isWhitespace || $0.isNewline }),
                  !capability.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw AgentCollaborationError.invalid(
                    "capabilities 每一项是 1 ~ \(AgentCollaborationLimits.capability) 个字符、不含空白的标识，收到「\(item)」"
                )
            }
            if !result.contains(capability) { result.append(capability) }
        }
        return result
    }

    private static func requireLength(_ value: String?, limit: Int, name: String) throws {
        guard let value, value.count > limit else { return }
        throw AgentCollaborationError.invalid("参数 \(name) 过长：\(value.count) 个字符，上限 \(limit)")
    }

    private static func requireLimit(_ value: Int?, maximum: Int, name: String) throws {
        guard let value else { return }
        guard (0...maximum).contains(value) else {
            throw AgentCollaborationError.invalid("参数 \(name) 要在 0 ~ \(maximum) 之间（0 = 不限），收到 \(value)")
        }
    }

    private func scalarIntLocked(_ sql: String) throws -> Int64 {
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    private static func encodeStringArray(_ values: [String]) throws -> String {
        guard let data = try? JSONEncoder().encode(values), let json = String(data: data, encoding: .utf8) else {
            throw AgentMailError.databaseError("JSON 数组编码失败")
        }
        return json
    }

    private static func decodeStringArray(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return decoded
    }

    private func readAgentRow(_ stmt: OpaquePointer) -> AgentRecord {
        let verifiedAt: Int64? = sqlite3_column_type(stmt, 13) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 13)
        let rawPermPolicy = (columnOptionalText(stmt, 16) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentRecord(
            agentID: columnText(stmt, 0),
            displayName: columnText(stmt, 1),
            channelType: AgentChannelType(rawValue: columnText(stmt, 2)) ?? .cli,
            modelID: columnText(stmt, 3),
            bundleID: columnText(stmt, 4),
            commandPath: columnText(stmt, 5),
            commandArgs: Self.decodeStringArray(columnOptionalText(stmt, 15)),
            concurrencyMode: AgentConcurrencyMode(rawValue: columnText(stmt, 6)) ?? .exclusive,
            source: AgentSource(rawValue: columnText(stmt, 7)) ?? .discovered,
            status: AgentPoolStatus(rawValue: columnText(stmt, 8)) ?? .offline,
            archived: sqlite3_column_int64(stmt, 9) != 0,
            createdAt: sqlite3_column_int64(stmt, 10),
            updatedAt: sqlite3_column_int64(stmt, 11),
            capabilities: Self.decodeStringArray(columnOptionalText(stmt, 12)),
            verifiedAt: verifiedAt,
            verificationSummary: columnOptionalText(stmt, 14) ?? "",
            permissionPolicyOverride: HeadlessPermissionPolicy(rawValue: rawPermPolicy)
        )
    }

    private func readProjectRoleRow(_ stmt: OpaquePointer) -> ProjectRoleRecord {
        ProjectRoleRecord(
            projectID: columnText(stmt, 0),
            role: columnText(stmt, 1),
            agentID: columnOptionalText(stmt, 2),
            permissionMode: RolePermissionMode(rawValue: columnText(stmt, 3)) ?? .readWrite,
            windowTitleHint: columnText(stmt, 4),
            exclusiveWith: Self.decodeStringArray(columnOptionalText(stmt, 5)),
            responsibility: columnText(stmt, 6),
            createdAt: sqlite3_column_int64(stmt, 7),
            updatedAt: sqlite3_column_int64(stmt, 8)
        )
    }

    /// 按列名读一行任务：`columns` 就是 SELECT 里列的顺序（见 `taskColumns`）。没读的列取空值。
    private func readTaskRow(_ stmt: OpaquePointer, columns: [String]) -> TaskRecord {
        func text(_ name: String) -> String {
            guard let index = columns.firstIndex(of: name) else { return "" }
            return columnText(stmt, Int32(index))
        }
        func optional(_ name: String) -> String? {
            guard let index = columns.firstIndex(of: name) else { return nil }
            return columnOptionalText(stmt, Int32(index))
        }
        func integer(_ name: String) -> Int64 {
            guard let index = columns.firstIndex(of: name) else { return 0 }
            return sqlite3_column_int64(stmt, Int32(index))
        }
        return TaskRecord(
            taskID: text("task_id"),
            projectID: text("project_id"),
            threadID: optional("thread_id"),
            title: text("title"),
            stage: text("stage"),
            ownerRole: text("owner_role"),
            transitionCount: Int(integer("transition_count")),
            rejectionCount: Int(integer("rejection_count")),
            maxRejections: Int(integer("max_rejections")),
            maxTransitions: Int(integer("max_transitions")),
            testStatus: text("test_status"),
            version: Int(integer("version")),
            createdByRole: text("created_by_role"),
            createdAt: integer("created_at"),
            updatedAt: integer("updated_at"),
            description: text("description"),
            parentTaskID: optional("parent_task_id"),
            dependsOn: Self.decodeStringArray(optional("depends_on_json"))
        )
    }

    private func readTaskEventRow(_ stmt: OpaquePointer) -> TaskEventRecord {
        TaskEventRecord(
            eventID: columnText(stmt, 0),
            taskID: columnText(stmt, 1),
            projectID: columnText(stmt, 2),
            seq: Int(sqlite3_column_int64(stmt, 3)),
            action: TaskAction(rawValue: columnText(stmt, 4)) ?? .advance,
            fromStage: columnText(stmt, 5),
            toStage: columnText(stmt, 6),
            fromRole: columnText(stmt, 7),
            toRole: columnText(stmt, 8),
            actorAgentID: columnText(stmt, 9),
            actorModelID: columnText(stmt, 10),
            testPassed: columnOptionalInt64(stmt, 11).map { $0 != 0 },
            createdAt: sqlite3_column_int64(stmt, 12),
            testCommand: columnText(stmt, 13),
            testSummary: columnText(stmt, 14),
            deviationNote: columnText(stmt, 15)
        )
    }

    // MARK: - 全局角色协作模板（role_templates）

    private static let roleTemplateColumnsSQL =
        "template_id, display_name, is_default, created_at, updated_at, description, roles_json"

    static func encodeRoleTemplateSpecs(_ roles: [RoleTemplateRoleSpec]) throws -> String {
        let data = try JSONEncoder().encode(roles)
        guard let text = String(data: data, encoding: .utf8) else {
            throw AgentCollaborationError.invalid("无法编码角色模板 JSON")
        }
        return text
    }

    static func decodeRoleTemplateSpecs(_ raw: String?) -> [RoleTemplateRoleSpec] {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([RoleTemplateRoleSpec].self, from: data) else {
            return []
        }
        return decoded
    }

    static func normalizeTemplateID(_ raw: String) -> String? {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty, lowered.count <= 64 else { return nil }
        let allowed = lowered.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == ".")
        }
        guard allowed, lowered != "default" else { return nil }
        return lowered
    }

    func listRoleTemplates() throws -> [RoleTemplateRecord] {
        try queue.sync {
            let stmt = try prepareLocked("""
                SELECT \(Self.roleTemplateColumnsSQL) FROM role_templates
                ORDER BY is_default DESC, updated_at DESC, template_id ASC;
                """)
            defer { sqlite3_finalize(stmt) }
            var items: [RoleTemplateRecord] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                items.append(readRoleTemplateRow(stmt))
            }
            return items
        }
    }

    /// 按模板 ID、展示名或 `"default"` 查找角色模板。
    func fetchRoleTemplate(idOrDefault raw: String) throws -> RoleTemplateRecord? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try queue.sync {
            try fetchRoleTemplateLocked(idOrDefault: trimmed)
        }
    }

    private func fetchRoleTemplateLocked(idOrDefault raw: String) throws -> RoleTemplateRecord? {
        if raw.caseInsensitiveCompare("default") == .orderedSame {
            let stmt = try prepareLocked("""
                SELECT \(Self.roleTemplateColumnsSQL) FROM role_templates
                WHERE is_default = 1 ORDER BY updated_at DESC LIMIT 1;
                """)
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                return readRoleTemplateRow(stmt)
            }
            // 若无显式默认，回退取最新一条
            let fallback = try prepareLocked("""
                SELECT \(Self.roleTemplateColumnsSQL) FROM role_templates
                ORDER BY updated_at DESC LIMIT 1;
                """)
            defer { sqlite3_finalize(fallback) }
            guard sqlite3_step(fallback) == SQLITE_ROW else { return nil }
            return readRoleTemplateRow(fallback)
        }
        let lowered = raw.lowercased()
        let stmt = try prepareLocked("""
            SELECT \(Self.roleTemplateColumnsSQL) FROM role_templates
            WHERE LOWER(template_id) = ? OR LOWER(display_name) = ? LIMIT 1;
            """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, lowered)
        bindText(stmt, 2, lowered)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readRoleTemplateRow(stmt)
    }

    @discardableResult
    func saveRoleTemplate(
        templateID rawID: String,
        displayName rawName: String,
        description rawDesc: String = "",
        roles rawRoles: [RoleTemplateRoleSpec],
        setAsDefault: Bool = false
    ) throws -> RoleTemplateRecord {
        guard let templateID = Self.normalizeTemplateID(rawID) else {
            throw AgentCollaborationError.invalid(
                "template_id 不合法：「\(rawID)」（1~64 位小写字母/数字/-/_/.，且不能叫 default）"
            )
        }
        let cleanName = try Self.normalizedText(
            rawName, limit: 120, name: "display_name", singleLine: true, required: true
        )
        let cleanDesc = try Self.normalizedText(
            rawDesc, limit: 500, name: "description", singleLine: false
        )
        guard !rawRoles.isEmpty else {
            throw AgentCollaborationError.invalid("角色模板至少要包含 1 个角色")
        }
        var cleanRoles: [RoleTemplateRoleSpec] = []
        var seenRoles = Set<String>()
        for item in rawRoles {
            guard let normRole = AgentMailNormalizer.normalizeRole(item.role) else {
                throw AgentCollaborationError.invalid("模板中的角色名不合法：「\(item.role)」")
            }
            guard seenRoles.insert(normRole).inserted else {
                throw AgentCollaborationError.invalid("模板中存在重复角色：\(normRole)")
            }
            let cleanExclusive = item.exclusiveWith.compactMap { AgentMailNormalizer.normalizeRole($0) }
                .filter { $0 != normRole }
            let cleanAgentID = item.agentID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanModel = item.modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
            cleanRoles.append(RoleTemplateRoleSpec(
                role: normRole,
                agentID: (cleanAgentID?.isEmpty == false) ? cleanAgentID : nil,
                permissionMode: item.permissionMode,
                exclusiveWith: cleanExclusive,
                responsibility: item.responsibility.trimmingCharacters(in: .whitespacesAndNewlines),
                windowTitleHint: item.windowTitleHint.trimmingCharacters(in: .whitespacesAndNewlines),
                modelID: (cleanModel?.isEmpty == false) ? cleanModel : nil
            ))
        }
        let writeExclusiveCount = cleanRoles.filter { $0.permissionMode == .writeExclusive }.count
        guard writeExclusiveCount <= 1 else {
            throw AgentCollaborationError(code: "write_exclusive_conflict", message: "同一个模板里最多只能有 1 个 write_exclusive 角色")
        }

        let rolesJSON = try Self.encodeRoleTemplateSpecs(cleanRoles)
        let now = AgentMailNormalizer.currentTimestampMs()

        let saved: RoleTemplateRecord = try queue.sync {
            try inTransactionLocked {
                let existing = try fetchRoleTemplateLocked(idOrDefault: templateID)
                let totalCount = (try? scalarIntLocked("SELECT COUNT(*) FROM role_templates;")) ?? 0
                let shouldBeDefault = setAsDefault || (existing?.isDefault == true) || totalCount == 0
                if shouldBeDefault {
                    try execLocked("UPDATE role_templates SET is_default = 0 WHERE is_default = 1;")
                }
                let createdAt = existing?.createdAt ?? now
                let stmt = try prepareLocked("""
                    INSERT INTO role_templates
                        (template_id, display_name, is_default, created_at, updated_at, description, roles_json)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(template_id) DO UPDATE SET
                        display_name = excluded.display_name,
                        is_default   = excluded.is_default,
                        updated_at   = excluded.updated_at,
                        description  = excluded.description,
                        roles_json   = excluded.roles_json;
                    """)
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, templateID)
                bindText(stmt, 2, cleanName)
                sqlite3_bind_int(stmt, 3, shouldBeDefault ? 1 : 0)
                sqlite3_bind_int64(stmt, 4, createdAt)
                sqlite3_bind_int64(stmt, 5, now)
                bindText(stmt, 6, cleanDesc)
                bindText(stmt, 7, rolesJSON)
                try stepDoneLocked(stmt)
                return RoleTemplateRecord(
                    templateID: templateID,
                    displayName: cleanName,
                    description: cleanDesc,
                    isDefault: shouldBeDefault,
                    roles: cleanRoles,
                    createdAt: createdAt,
                    updatedAt: now
                )
            }
        }
        notifyChange()
        return saved
    }

    @discardableResult
    func setDefaultRoleTemplate(templateID rawID: String) throws -> RoleTemplateRecord {
        let now = AgentMailNormalizer.currentTimestampMs()
        let updated: RoleTemplateRecord = try queue.sync {
            try inTransactionLocked {
                guard var record = try fetchRoleTemplateLocked(idOrDefault: rawID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw AgentCollaborationError(code: "template_not_found", message: "角色模板不存在：\(rawID)")
                }
                try execLocked("UPDATE role_templates SET is_default = 0 WHERE is_default = 1;")
                let stmt = try prepareLocked("UPDATE role_templates SET is_default = 1, updated_at = ? WHERE template_id = ?;")
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, now)
                bindText(stmt, 2, record.templateID)
                try stepDoneLocked(stmt)
                record.isDefault = true
                record.updatedAt = now
                return record
            }
        }
        notifyChange()
        return updated
    }

    func deleteRoleTemplate(templateID rawID: String) throws {
        try queue.sync {
            try inTransactionLocked {
                guard let record = try fetchRoleTemplateLocked(idOrDefault: rawID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw AgentCollaborationError(code: "template_not_found", message: "角色模板不存在：\(rawID)")
                }
                let stmt = try prepareLocked("DELETE FROM role_templates WHERE template_id = ?;")
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, record.templateID)
                try stepDoneLocked(stmt)
            }
        }
        notifyChange()
    }

    /// 把指定模板展开为可直接传给 `configureProject` 的 `[ProjectRoleInput]`；
    /// 若模板里某个 `agent_id` 在本机 Agent Pool 里不存在或已归档，自动降级为未绑定（不阻断套用）。
    func resolveRoleInputs(fromTemplate rawTemplate: String) throws -> (template: RoleTemplateRecord, roles: [ProjectRoleInput]) {
        guard let template = try fetchRoleTemplate(idOrDefault: rawTemplate) else {
            throw AgentCollaborationError(code: "template_not_found", message: "找不到角色模板：「\(rawTemplate)」")
        }
        let activeAgents = Set((try listAgents(includeArchived: false)).map(\.agentID))
        let inputs: [ProjectRoleInput] = template.roles.map { spec in
            let resolvedAgent: String?
            if let aid = spec.agentID, activeAgents.contains(aid) {
                resolvedAgent = aid
            } else {
                resolvedAgent = nil
            }
            return ProjectRoleInput(
                role: spec.role,
                responsibility: spec.responsibility,
                permissionMode: spec.permissionMode,
                agentID: resolvedAgent,
                agentIDProvided: resolvedAgent != nil,
                exclusiveWith: spec.exclusiveWith,
                windowTitleHint: spec.windowTitleHint
            )
        }
        return (template, inputs)
    }

    private func readRoleTemplateRow(_ stmt: OpaquePointer) -> RoleTemplateRecord {
        RoleTemplateRecord(
            templateID: columnText(stmt, 0),
            displayName: columnText(stmt, 1),
            description: columnOptionalText(stmt, 5) ?? "",
            isDefault: sqlite3_column_int64(stmt, 2) != 0,
            roles: Self.decodeRoleTemplateSpecs(columnOptionalText(stmt, 6)),
            createdAt: sqlite3_column_int64(stmt, 3),
            updatedAt: sqlite3_column_int64(stmt, 4)
        )
    }
}

private extension ProjectRoleRecord {
    /// 还没有配置行时的默认值。`createdAt` 由调用方按需要填（新建时是 now）。
    static func empty(projectID: String, role: String, now: Int64) -> ProjectRoleRecord {
        ProjectRoleRecord(
            projectID: projectID, role: role, agentID: nil, permissionMode: .readWrite,
            windowTitleHint: "", exclusiveWith: [], responsibility: "", createdAt: now, updatedAt: now
        )
    }
}
