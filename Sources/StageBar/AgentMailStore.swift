import Foundation
import SQLite3

/// 本地共享时序邮局 SQLite 存储层。
/// 所有 SQLite 读写在独立串行队列执行，配合 WAL + busy_timeout 保证并发安全与事务隔离。
final class AgentMailStore: @unchecked Sendable {
    static let defaultDirectoryURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".stagebar", isDirectory: true)
            .appendingPathComponent("mail", isDirectory: true)
    }()

    static let defaultDatabaseURL: URL = {
        defaultDirectoryURL.appendingPathComponent("agent_mail.sqlite", isDirectory: false)
    }()

    let databaseURL: URL

    let queue = DispatchQueue(label: "com.stagebar.agentmail.sqlite", qos: .userInitiated)
    private let notifyQueue = DispatchQueue(label: "com.stagebar.agentmail.notify", qos: .utility)
    private let onChangeLock = NSLock()
    private var _onChange: (@Sendable () -> Void)?
    private var pendingNotifyWorkItem: DispatchWorkItem?
    var db: OpaquePointer?

    var onChange: (@Sendable () -> Void)? {
        get {
            onChangeLock.lock()
            defer { onChangeLock.unlock() }
            return _onChange
        }
        set {
            onChangeLock.lock()
            _onChange = newValue
            onChangeLock.unlock()
        }
    }

    init(databaseURL: URL = AgentMailStore.defaultDatabaseURL) throws {
        self.databaseURL = databaseURL
        try Self.ensureDirectoryExists(at: databaseURL.deletingLastPathComponent())
        try queue.sync {
            try openDatabaseLocked()
            try configurePragmasLocked()
            try createSchemaLocked()
        }
    }

    deinit {
        onChangeLock.lock()
        pendingNotifyWorkItem?.cancel()
        pendingNotifyWorkItem = nil
        onChangeLock.unlock()

        queue.sync {
            if let handle = db {
                sqlite3_close_v2(handle)
                db = nil
            }
        }
    }

    // MARK: - Directory & SQLite Lifecycle

    private static func ensureDirectoryExists(at directoryURL: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try fm.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
    }

    private func openDatabaseLocked() throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let errMsg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let handle { sqlite3_close_v2(handle) }
            throw AgentMailError.databaseError(errMsg)
        }
        db = opened
    }

    private func configurePragmasLocked() throws {
        try execLocked("PRAGMA journal_mode = WAL;")
        try execLocked("PRAGMA busy_timeout = 3000;")
        try execLocked("PRAGMA foreign_keys = ON;")
    }

    /// `messages` 的列定义。**`body` 必须排在最后一列**：SQLite 把一条记录里放不下的部分存进溢出页，
    /// 排在 `body` 后面的小字段会跟着进溢出链，读一个 400 字的摘要也得把整条正文走过的页挨个翻一遍
    /// （实测 60 MB 的库：摘要在 `body` 后面时一次概览 40 ms，`body` 放最后只要几毫秒）。
    private static let messagesColumnsSQL = """
            message_id       TEXT PRIMARY KEY,
            thread_id        TEXT NOT NULL,
            project_id       TEXT NOT NULL,
            from_role        TEXT NOT NULL,
            from_session_id  TEXT,
            to_role          TEXT NOT NULL,
            to_session_id    TEXT,
            subject          TEXT NOT NULL,
            attachments_json TEXT,
            status           TEXT NOT NULL DEFAULT 'unread',
            created_at       INTEGER NOT NULL,
            read_at          INTEGER,
            done_at          INTEGER,
            body_preview     TEXT NOT NULL DEFAULT '',
            body             TEXT NOT NULL,
            FOREIGN KEY (thread_id) REFERENCES threads(thread_id),
            FOREIGN KEY (project_id) REFERENCES projects(id)
        """
    private static let messagesInsertColumnsSQL =
        "message_id, thread_id, project_id, from_role, from_session_id, to_role, to_session_id, subject, attachments_json, status, created_at, read_at, done_at"
    private static let messagesIndexesSQL = """
        CREATE INDEX IF NOT EXISTS idx_messages_inbox
            ON messages(project_id, to_role, status, created_at);
        CREATE INDEX IF NOT EXISTS idx_messages_thread
            ON messages(thread_id, created_at);
        """
    /// 迁移时给已有邮件算摘要用；平时的新邮件在 Swift 里算好再入库。
    private static let bodyPreviewSQL =
        "trim(replace(replace(substr(body, 1, \(AgentMailLimits.bodyPreview)), char(13) || char(10), ' '), char(10), ' '))"

    private func createSchemaLocked() throws {
        let schemaSQL = """
        CREATE TABLE IF NOT EXISTS projects (
            id              TEXT PRIMARY KEY,
            display_name    TEXT NOT NULL,
            root_path       TEXT,
            created_at      INTEGER NOT NULL,
            updated_at      INTEGER NOT NULL,
            owner_bundle_id TEXT NOT NULL DEFAULT ''
        );

        CREATE TABLE IF NOT EXISTS sessions (
            session_id   TEXT PRIMARY KEY,
            project_id   TEXT NOT NULL,
            role         TEXT NOT NULL,
            agent_name   TEXT,
            bundle_id    TEXT,
            cwd          TEXT,
            status       TEXT NOT NULL DEFAULT 'active',
            last_seen_at INTEGER NOT NULL,
            FOREIGN KEY (project_id) REFERENCES projects(id)
        );

        CREATE TABLE IF NOT EXISTS threads (
            thread_id       TEXT PRIMARY KEY,
            project_id      TEXT NOT NULL,
            title           TEXT NOT NULL,
            status          TEXT NOT NULL DEFAULT 'open',
            created_by_role TEXT NOT NULL,
            created_at      INTEGER NOT NULL,
            updated_at      INTEGER NOT NULL,
            FOREIGN KEY (project_id) REFERENCES projects(id)
        );

        CREATE TABLE IF NOT EXISTS messages (
            \(Self.messagesColumnsSQL)
        );
        """
        try execLocked(schemaSQL)
        // 先迁移再建索引：重建 messages 会把它上面的索引一起带走
        try migrateSchemaLocked()
        try execLocked(Self.messagesIndexesSQL)
        try execLocked("""
            CREATE INDEX IF NOT EXISTS idx_sessions_project_role
                ON sessions(project_id, role, last_seen_at);
            """)
        // 版本化的增量迁移（`PRAGMA user_version`）：协作框架的几张表。老库打开即补上，幂等。
        try migrateCollaborationSchemaLocked()
    }

    /// 布局不是「`body` 在最后一列」的旧库（包括还没有 `body_preview` 列的）在这里整表重建，
    /// 顺手给已有邮件补上摘要。只跑一次；`body` 已经在末尾就直接返回。
    /// 后加的增量表也在这里建（`IF NOT EXISTS`，老库打开即补上）。
    private func migrateSchemaLocked() throws {
        // 用户手动把「项目 + 角色」关联到某个 App。bundle_id 存空串 = 明确取消关联、也不要自动推断。
        // window_title_hint：「去处理」在关联 App 里按它挑窗口（「指定匹配窗口」），空串 = 按项目名自动匹配。
        try execLocked("""
            CREATE TABLE IF NOT EXISTS role_bindings (
                project_id         TEXT NOT NULL,
                role               TEXT NOT NULL,
                bundle_id          TEXT NOT NULL,
                updated_at         INTEGER NOT NULL,
                window_title_hint  TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (project_id, role),
                FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE CASCADE
            );
        """)
        // 加列之前建的库：补上 window_title_hint 与 projects.owner_bundle_id
        if try !tableHasColumnLocked(table: "role_bindings", column: "window_title_hint") {
            try execLocked("ALTER TABLE role_bindings ADD COLUMN window_title_hint TEXT NOT NULL DEFAULT '';")
        }
        if try !tableHasColumnLocked(table: "projects", column: "owner_bundle_id") {
            try execLocked("ALTER TABLE projects ADD COLUMN owner_bundle_id TEXT NOT NULL DEFAULT '';")
        }

        let infoStmt = try prepareLocked("PRAGMA table_info(messages);")
        defer { sqlite3_finalize(infoStmt) }
        var lastColumnName = ""
        var hasPreviewColumn = false
        while sqlite3_step(infoStmt) == SQLITE_ROW {
            guard let name = sqlite3_column_text(infoStmt, 1) else { continue }
            lastColumnName = String(cString: name)
            if lastColumnName == "body_preview" { hasPreviewColumn = true }
        }
        // 两件事都满足才算当前布局：有 body_preview 列，且 body 排在最后
        if hasPreviewColumn, lastColumnName == "body" { return }

        let columns = Self.messagesInsertColumnsSQL
        try inTransactionLocked {
            try execLocked("CREATE TABLE messages_rebuilt (\(Self.messagesColumnsSQL));")
            try execLocked("""
                INSERT INTO messages_rebuilt (\(columns), body_preview, body)
                SELECT \(columns), \(Self.bodyPreviewSQL), body FROM messages ORDER BY rowid;
                """)
            try execLocked("DROP TABLE messages;")
            try execLocked("ALTER TABLE messages_rebuilt RENAME TO messages;")
        }
    }

    private func tableHasColumnLocked(table: String, column: String) throws -> Bool {
        let stmt = try prepareLocked("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let name = sqlite3_column_text(stmt, 1) else { continue }
            if String(cString: name) == column { return true }
        }
        return false
    }

    // MARK: - MCP Core Operations

    func registerSession(
        project rawProject: String,
        role rawRole: String,
        sessionID rawSessionID: String? = nil,
        agentName: String? = nil,
        bundleID: String? = nil,
        cwd: String? = nil
    ) throws -> MailRegisterSessionResult {
        guard let normProject = AgentMailNormalizer.normalizeProject(rawProject) else {
            throw AgentMailError.invalidArgument("project 不能为空")
        }
        guard let role = AgentMailNormalizer.normalizeRole(rawRole) else {
            throw AgentMailError.invalidArgument("role 不能为空")
        }
        if role == "self" {
            throw AgentMailError.invalidArgument("role 不能使用保留字 \"self\"，请指定具体角色名（如 planner / developer / reviewer）")
        }

        let cleanSessionID = rawSessionID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionID = (cleanSessionID?.isEmpty == false) ? cleanSessionID! : UUID().uuidString.lowercased()
        let cleanAgent = trimmedOrNil(agentName)
        let cleanBundleID = trimmedOrNil(bundleID)
        let cleanCWD = trimmedOrNil(cwd)
        try Self.checkLength(normProject.displayName, limit: AgentMailLimits.project, name: "project")
        try Self.checkLength(role, limit: AgentMailLimits.role, name: "role")
        try Self.checkLength(sessionID, limit: AgentMailLimits.sessionID, name: "session_id")
        try Self.checkLength(cleanAgent, limit: AgentMailLimits.agentName, name: "agent_name")
        try Self.checkLength(cleanBundleID, limit: AgentMailLimits.bundleID, name: "bundle_id")
        try Self.checkLength(cleanCWD, limit: AgentMailLimits.cwd, name: "cwd")
        let now = AgentMailNormalizer.currentTimestampMs()

        let result: MailRegisterSessionResult = try queue.sync {
            try inTransactionLocked {
                try pruneStaleSessionsLocked(now: now)
                var project = try ensureProjectLocked(
                    id: normProject.id,
                    displayName: normProject.displayName,
                    rootPath: cleanCWD,
                    now: now
                )
                if role == "owner", let bid = cleanBundleID, !bid.isEmpty, bid != (Bundle.main.bundleIdentifier ?? "com.stagebar.app") {
                    try updateProjectOwnerBundleLocked(projectID: project.id, bundleID: bid, now: now)
                    project.ownerBundleID = bid
                }

                let upsertSQL = """
                INSERT INTO sessions (session_id, project_id, role, agent_name, bundle_id, cwd, status, last_seen_at)
                VALUES (?, ?, ?, ?, ?, ?, 'active', ?)
                ON CONFLICT(session_id) DO UPDATE SET
                    project_id   = excluded.project_id,
                    role         = excluded.role,
                    agent_name   = COALESCE(excluded.agent_name, sessions.agent_name),
                    bundle_id    = COALESCE(excluded.bundle_id, sessions.bundle_id),
                    cwd          = COALESCE(excluded.cwd, sessions.cwd),
                    status       = 'active',
                    last_seen_at = excluded.last_seen_at;
                """
                let stmt = try prepareLocked(upsertSQL)
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, sessionID)
                bindText(stmt, 2, project.id)
                bindText(stmt, 3, role)
                bindOptionalText(stmt, 4, cleanAgent)
                bindOptionalText(stmt, 5, cleanBundleID)
                bindOptionalText(stmt, 6, cleanCWD)
                sqlite3_bind_int64(stmt, 7, now)
                try stepDoneLocked(stmt)

                guard let savedSession = try fetchSessionLocked(sessionID: sessionID) else {
                    throw AgentMailError.databaseError("注册会话后无法读取会话记录")
                }

                let unreadCount = try countUnreadMessagesLocked(projectID: project.id, toRole: role)
                let digests = try fetchUnreadDigestsLocked(projectID: project.id, role: role, limit: 50)
                let roles = try fetchRoleSummariesLocked(projectID: project.id)

                return MailRegisterSessionResult(
                    session: savedSession,
                    project: project,
                    unreadCount: unreadCount,
                    unreadMail: digests,
                    activeRoles: roles
                )
            }
        }

        notifyChange()
        return result
    }

    func sendMail(
        project rawProject: String,
        fromRole rawFromRole: String,
        toRole rawToRole: String,
        subject rawSubject: String,
        body rawBody: String,
        threadID rawThreadID: String? = nil,
        fromSessionID: String? = nil,
        toSessionID: String? = nil,
        files: [String]? = nil
    ) throws -> MailSendResult {
        guard let normProject = AgentMailNormalizer.normalizeProject(rawProject) else {
            throw AgentMailError.invalidArgument("project 不能为空")
        }
        guard let fromRole = AgentMailNormalizer.normalizeRole(rawFromRole) else {
            throw AgentMailError.invalidArgument("from_role 不能为空")
        }
        if fromRole == "self" {
            throw AgentMailError.invalidArgument("from_role 不能为 \"self\"，请填写发件人实际角色名")
        }
        guard let parsedToRole = AgentMailNormalizer.normalizeRole(rawToRole) else {
            throw AgentMailError.invalidArgument("to_role 不能为空")
        }
        let toRole = (parsedToRole == "self") ? fromRole : parsedToRole

        let subject = rawSubject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !subject.isEmpty else {
            throw AgentMailError.invalidArgument("subject 不能为空")
        }
        let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else {
            throw AgentMailError.invalidArgument("body 不能为空")
        }

        let cleanThreadID = trimmedOrNil(rawThreadID)
        let cleanFromSessionID = trimmedOrNil(fromSessionID)
        let cleanToSessionID = trimmedOrNil(toSessionID)
        let cleanFiles = (files ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        try Self.checkLength(normProject.displayName, limit: AgentMailLimits.project, name: "project")
        try Self.checkLength(fromRole, limit: AgentMailLimits.role, name: "from_role")
        try Self.checkLength(toRole, limit: AgentMailLimits.role, name: "to_role")
        try Self.checkLength(subject, limit: AgentMailLimits.subject, name: "subject")
        try Self.checkLength(body, limit: AgentMailLimits.body, name: "body")
        try Self.checkLength(cleanThreadID, limit: AgentMailLimits.sessionID, name: "thread_id")
        try Self.checkLength(cleanFromSessionID, limit: AgentMailLimits.sessionID, name: "from_session_id")
        try Self.checkLength(cleanToSessionID, limit: AgentMailLimits.sessionID, name: "to_session_id")
        guard cleanFiles.count <= AgentMailLimits.attachments else {
            throw AgentMailError.invalidArgument("files 最多 \(AgentMailLimits.attachments) 项，收到 \(cleanFiles.count) 项")
        }
        for file in cleanFiles {
            try Self.checkLength(file, limit: AgentMailLimits.attachmentPath, name: "files")
        }
        let attachmentsJSON = try encodeAttachments(cleanFiles)
        let now = AgentMailNormalizer.currentTimestampMs()

        let result: MailSendResult = try queue.sync {
            try inTransactionLocked {
                let project = try ensureProjectLocked(
                    id: normProject.id,
                    displayName: normProject.displayName,
                    rootPath: nil,
                    now: now
                )

                let thread: MailThread
                let isNewThread: Bool

                if let existingThreadID = cleanThreadID {
                    guard var found = try fetchThreadLocked(threadID: existingThreadID, projectID: project.id) else {
                        throw AgentMailError.threadNotFound(existingThreadID)
                    }
                    let updateThreadSQL = "UPDATE threads SET status = 'open', updated_at = ? WHERE thread_id = ?;"
                    let tStmt = try prepareLocked(updateThreadSQL)
                    defer { sqlite3_finalize(tStmt) }
                    sqlite3_bind_int64(tStmt, 1, now)
                    bindText(tStmt, 2, found.threadID)
                    try stepDoneLocked(tStmt)
                    found.status = .open
                    found.updatedAt = now
                    thread = found
                    isNewThread = false
                } else {
                    let newThreadID = UUID().uuidString.lowercased()
                    let insertThreadSQL = """
                    INSERT INTO threads (thread_id, project_id, title, status, created_by_role, created_at, updated_at)
                    VALUES (?, ?, ?, 'open', ?, ?, ?);
                    """
                    let tStmt = try prepareLocked(insertThreadSQL)
                    defer { sqlite3_finalize(tStmt) }
                    bindText(tStmt, 1, newThreadID)
                    bindText(tStmt, 2, project.id)
                    bindText(tStmt, 3, subject)
                    bindText(tStmt, 4, fromRole)
                    sqlite3_bind_int64(tStmt, 5, now)
                    sqlite3_bind_int64(tStmt, 6, now)
                    try stepDoneLocked(tStmt)

                    thread = MailThread(
                        threadID: newThreadID,
                        projectID: project.id,
                        title: subject,
                        status: .open,
                        createdByRole: fromRole,
                        createdAt: now,
                        updatedAt: now
                    )
                    isNewThread = true
                }

                let isSelfMail = (fromRole == toRole)
                let messageID = UUID().uuidString.lowercased()
                let insertMsgSQL = """
                INSERT INTO messages (
                    message_id, thread_id, project_id, from_role, from_session_id,
                    to_role, to_session_id, subject, body, body_preview, attachments_json,
                    status, created_at, read_at, done_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """
                let mStmt = try prepareLocked(insertMsgSQL)
                defer { sqlite3_finalize(mStmt) }
                bindText(mStmt, 1, messageID)
                bindText(mStmt, 2, thread.threadID)
                bindText(mStmt, 3, project.id)
                bindText(mStmt, 4, fromRole)
                bindOptionalText(mStmt, 5, cleanFromSessionID)
                bindText(mStmt, 6, toRole)
                bindOptionalText(mStmt, 7, cleanToSessionID)
                bindText(mStmt, 8, subject)
                bindText(mStmt, 9, body)
                bindText(mStmt, 10, String(MailMessage.condensedBody(body).prefix(AgentMailLimits.bodyPreview)))
                bindOptionalText(mStmt, 11, attachmentsJSON)
                bindText(mStmt, 12, isSelfMail ? MailMessageStatus.done.rawValue : MailMessageStatus.unread.rawValue)
                sqlite3_bind_int64(mStmt, 13, now)
                if isSelfMail {
                    sqlite3_bind_int64(mStmt, 14, now)
                    sqlite3_bind_int64(mStmt, 15, now)
                } else {
                    sqlite3_bind_null(mStmt, 14)
                    sqlite3_bind_null(mStmt, 15)
                }
                try stepDoneLocked(mStmt)

                if let sid = cleanFromSessionID {
                    let bumpSQL = "UPDATE sessions SET last_seen_at = ?, status = 'active' WHERE session_id = ? AND project_id = ?;"
                    let sStmt = try prepareLocked(bumpSQL)
                    defer { sqlite3_finalize(sStmt) }
                    sqlite3_bind_int64(sStmt, 1, now)
                    bindText(sStmt, 2, sid)
                    bindText(sStmt, 3, project.id)
                    try stepDoneLocked(sStmt)
                }

                let message = MailMessage(
                    messageID: messageID,
                    threadID: thread.threadID,
                    projectID: project.id,
                    fromRole: fromRole,
                    fromSessionID: cleanFromSessionID,
                    toRole: toRole,
                    toSessionID: cleanToSessionID,
                    subject: subject,
                    body: body,
                    attachments: cleanFiles,
                    status: .unread,
                    createdAt: now,
                    readAt: nil,
                    doneAt: nil
                )
                return MailSendResult(message: message, thread: thread, isNewThread: isNewThread)
            }
        }

        notifyChange()
        return result
    }

    func checkInbox(
        project rawProject: String,
        role rawRole: String,
        unreadOnly: Bool = true,
        limit: Int = 20,
        markReadOnFetch: Bool = true
    ) throws -> MailInboxResult {
        guard let normProject = AgentMailNormalizer.normalizeProject(rawProject) else {
            throw AgentMailError.invalidArgument("project 不能为空")
        }
        guard let role = AgentMailNormalizer.normalizeRole(rawRole) else {
            throw AgentMailError.invalidArgument("role 不能为空")
        }
        try Self.checkLength(normProject.displayName, limit: AgentMailLimits.project, name: "project")
        try Self.checkLength(role, limit: AgentMailLimits.role, name: "role")
        let clampedLimit = max(1, min(200, limit))
        let now = AgentMailNormalizer.currentTimestampMs()

        let (result, markedCount): (MailInboxResult, Int) = try queue.sync {
            try inTransactionLocked {
                let fetched = try fetchInboxLocked(projectID: normProject.id, role: role, unreadOnly: unreadOnly, limit: clampedLimit)
                guard markReadOnFetch else { return (fetched, 0) }
                let unreadIDs = fetched.messages.filter { $0.status == .unread }.map(\.messageID)
                guard !unreadIDs.isEmpty else { return (fetched, 0) }
                let updateStmt = try prepareLocked("""
                    UPDATE messages
                    SET status = 'read',
                        read_at = COALESCE(read_at, ?)
                    WHERE message_id = ? AND status = 'unread';
                    """)
                defer { sqlite3_finalize(updateStmt) }
                var changed = 0
                for mid in unreadIDs {
                    sqlite3_reset(updateStmt)
                    sqlite3_clear_bindings(updateStmt)
                    sqlite3_bind_int64(updateStmt, 1, now)
                    bindText(updateStmt, 2, mid)
                    try stepDoneLocked(updateStmt)
                    changed += Int(sqlite3_changes(db))
                }
                return (fetched, changed)
            }
        }
        if markedCount > 0 {
            notifyChange()
        }
        return result
    }

    /// 设置或清除项目的指挥端（Owner App）Bundle ID（传空串或 nil 表示清除）。
    func setProjectOwnerApp(project rawProject: String, bundleID rawBundleID: String?) throws {
        guard let norm = AgentMailNormalizer.normalizeProject(rawProject) else {
            throw AgentMailError.invalidArgument("project 不能为空")
        }
        let cleaned = rawBundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try Self.checkLength(cleaned, limit: AgentMailLimits.bundleID, name: "bundle_id")
        let now = AgentMailNormalizer.currentTimestampMs()
        try queue.sync {
            try inTransactionLocked {
                _ = try ensureProjectLocked(id: norm.id, displayName: norm.displayName, rootPath: nil, now: now)
                try updateProjectOwnerBundleLocked(projectID: norm.id, bundleID: cleaned, now: now)
            }
        }
        notifyChange()
    }

    func updateProjectOwnerBundleLocked(projectID: String, bundleID: String, now: Int64) throws {
        let stmt = try prepareLocked("UPDATE projects SET owner_bundle_id = ?, updated_at = ? WHERE id = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, bundleID)
        sqlite3_bind_int64(stmt, 2, now)
        bindText(stmt, 3, projectID)
        try stepDoneLocked(stmt)
    }

    func readThread(
        project rawProject: String,
        threadID rawThreadID: String,
        limit: Int = 50
    ) throws -> MailReadThreadResult {
        guard let normProject = AgentMailNormalizer.normalizeProject(rawProject) else {
            throw AgentMailError.invalidArgument("project 不能为空")
        }
        let threadID = rawThreadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !threadID.isEmpty else {
            throw AgentMailError.invalidArgument("thread_id 不能为空")
        }
        try Self.checkLength(normProject.displayName, limit: AgentMailLimits.project, name: "project")
        try Self.checkLength(threadID, limit: AgentMailLimits.sessionID, name: "thread_id")
        let clampedLimit = max(1, min(500, limit))

        return try queue.sync {
            guard let thread = try fetchThreadLocked(threadID: threadID, projectID: normProject.id) else {
                throw AgentMailError.threadNotFound(threadID)
            }
            // 长主题取最新的几封：当前上下文在末尾，截掉了就明确告诉调用方
            let messages = try fetchMessagesLocked(threadID: threadID, limit: clampedLimit)
            let totalCount = try countMessagesLocked(threadID: threadID)
            return MailReadThreadResult(thread: thread, messages: messages,
                                        totalCount: totalCount, truncated: totalCount > messages.count)
        }
    }

    /// 界面用的确认（用户看得到整个项目，不限定角色）。
    func ackMail(messageID rawMessageID: String, status targetStatus: MailMessageStatus) throws -> MailAckResult {
        try ackMail(messageID: rawMessageID, status: targetStatus, projectID: nil, toRole: nil)
    }

    /// MCP 用的确认：只有这封信所在项目里的收件角色能确认它，免得一个角色把别人的信结掉。
    func ackMail(messageID rawMessageID: String, status rawStatus: String, project rawProject: String, role rawRole: String) throws -> MailAckResult {
        guard let normProject = AgentMailNormalizer.normalizeProject(rawProject) else {
            throw AgentMailError.invalidArgument("project 不能为空")
        }
        guard let role = AgentMailNormalizer.normalizeRole(rawRole) else {
            throw AgentMailError.invalidArgument("role 不能为空")
        }
        let normalizedStatus = rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedStatus == "read" || normalizedStatus == "done",
              let targetStatus = MailMessageStatus(rawValue: normalizedStatus) else {
            throw AgentMailError.invalidArgument("status 仅支持 \"read\" 或 \"done\"，收到：\"\(rawStatus)\"")
        }
        try Self.checkLength(normProject.displayName, limit: AgentMailLimits.project, name: "project")
        try Self.checkLength(role, limit: AgentMailLimits.role, name: "role")
        return try ackMail(messageID: rawMessageID, status: targetStatus, projectID: normProject.id, toRole: role)
    }

    private func ackMail(
        messageID rawMessageID: String,
        status targetStatus: MailMessageStatus,
        projectID: String?,
        toRole: String?
    ) throws -> MailAckResult {
        let messageID = rawMessageID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !messageID.isEmpty else {
            throw AgentMailError.invalidArgument("message_id 不能为空")
        }
        try Self.checkLength(messageID, limit: AgentMailLimits.sessionID, name: "message_id")
        guard targetStatus == .read || targetStatus == .done else {
            throw AgentMailError.invalidArgument("ack_mail 仅支持将状态更新为 read 或 done")
        }

        let now = AgentMailNormalizer.currentTimestampMs()

        let (result, didChange): (MailAckResult, Bool) = try queue.sync {
            try inTransactionLocked {
                guard let existing = try fetchMessageLocked(messageID: messageID) else {
                    throw AgentMailError.messageNotFound(messageID)
                }
                if let projectID, let toRole {
                    guard existing.projectID == projectID else {
                        throw AgentMailError.forbidden("无权确认这封邮件：它不属于项目「\(projectID)」")
                    }
                    guard existing.toRole == toRole else {
                        throw AgentMailError.forbidden("无权确认这封邮件：只有收件角色「\(existing.toRole)」可以确认（调用方是「\(toRole)」）")
                    }
                }

                // 状态只前进（unread → read → done），已结单不会被降级，重复确认不改时间戳也不惊动线程
                let updateSQL: String
                if targetStatus == .done {
                    updateSQL = """
                    UPDATE messages
                    SET status = 'done',
                        read_at = COALESCE(read_at, ?),
                        done_at = COALESCE(done_at, ?)
                    WHERE message_id = ? AND status != 'done';
                    """
                } else {
                    updateSQL = """
                    UPDATE messages
                    SET status = 'read',
                        read_at = COALESCE(read_at, ?)
                    WHERE message_id = ? AND status = 'unread';
                    """
                }

                let stmt = try prepareLocked(updateSQL)
                defer { sqlite3_finalize(stmt) }
                if targetStatus == .done {
                    sqlite3_bind_int64(stmt, 1, now)
                    sqlite3_bind_int64(stmt, 2, now)
                    bindText(stmt, 3, messageID)
                } else {
                    sqlite3_bind_int64(stmt, 1, now)
                    bindText(stmt, 2, messageID)
                }
                try stepDoneLocked(stmt)

                let mutated = sqlite3_changes(db) > 0
                if mutated {
                    let touchThreadSQL = "UPDATE threads SET updated_at = ? WHERE thread_id = ?;"
                    let tStmt = try prepareLocked(touchThreadSQL)
                    defer { sqlite3_finalize(tStmt) }
                    sqlite3_bind_int64(tStmt, 1, now)
                    bindText(tStmt, 2, existing.threadID)
                    try stepDoneLocked(tStmt)
                }

                guard let updated = try fetchMessageLocked(messageID: messageID) else {
                    throw AgentMailError.databaseError("更新邮件状态后无法重新读取邮件")
                }

                let (remainingUnread, remainingNotDone) = try threadCompletionStatsLocked(threadID: updated.threadID)
                return (
                    MailAckResult(
                        message: updated,
                        remainingUnreadInThread: remainingUnread,
                        allMessagesDoneInThread: remainingNotDone == 0
                    ),
                    mutated
                )
            }
        }

        if didChange {
            notifyChange()
        }
        return result
    }

    func listProjectStatus(project rawProject: String? = nil) throws -> [MailProjectSummary] {
        let filterProjectID: String?
        if let rawProject, !rawProject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            filterProjectID = AgentMailNormalizer.normalizeProject(rawProject)?.id
        } else {
            filterProjectID = nil
        }

        return try queue.sync {
            let projects: [MailProject]
            if let pid = filterProjectID {
                if let single = try fetchProjectLocked(id: pid) {
                    projects = [single]
                } else {
                    projects = []
                }
            } else {
                projects = try fetchAllProjectsLocked()
            }

            return try projects.map { project in
                try buildProjectSummaryLocked(project: project, threadLimit: 20, collaborationCounts: true)
            }
        }
    }

    // MARK: - Human / StageBar UI Operations

    func fetchOverviewSnapshot() throws -> MailOverviewSnapshot {
        try queue.sync {
            let projects = try fetchAllProjectsLocked()
            // 带上协作框架的三个数：任务看板的左栏（进行中的任务数、熔断提示）靠它，任务一变快照就跟着变
            let summaries = try projects.map { project in
                try buildProjectSummaryLocked(project: project, threadLimit: 100, collaborationCounts: true)
            }
            // 顶层红点仅汇总各项目面向 Owner 的待收件数量（Worker 后台自动交棒，不再向人类顶栏刷噪音红点）
            let totalUnread = summaries.reduce(0) { $0 + $1.ownerUnreadCount }
            let unreadByBundle = try fetchUnreadCountByBundleIDLocked()
            return MailOverviewSnapshot(
                projects: summaries,
                totalUnreadCount: totalUnread,
                unreadByBundleID: unreadByBundle
            )
        }
    }

    func fetchThreads(projectID: String) throws -> [MailThreadSummary] {
        try queue.sync {
            try fetchThreadSummariesLocked(projectID: projectID, limit: 200)
        }
    }

    /// 游标分页拉取更早的主题（严格按 `updated_at DESC, created_at DESC, thread_id DESC` 续页）。
    /// `role` 非空时只续按这个角色筛选出来的主题（与 `fetchFilteredThreads` 同一套条件）。
    func fetchOlderThreads(
        projectID: String,
        beforeUpdatedAt: Int64,
        beforeCreatedAt: Int64,
        beforeThreadID: String,
        limit: Int = 30,
        role: String? = nil,
        direction: MailRoleFilterDirection = .received
    ) throws -> (threads: [MailThreadSummary], hasMore: Bool) {
        let clampedLimit = max(1, min(limit, 200))
        let roleFilter = role.flatMap(AgentMailNormalizer.normalizeRole).map { (role: $0, direction: direction) }
        return try queue.sync {
            let fetched = try fetchThreadSummariesLocked(
                projectID: projectID,
                limit: clampedLimit + 1,
                beforeCursor: (updatedAt: beforeUpdatedAt, createdAt: beforeCreatedAt, threadID: beforeThreadID),
                roleFilter: roleFilter
            )
            let hasMore = fetched.count > clampedLimit
            return (threads: Array(fetched.prefix(clampedLimit)), hasMore: hasMore)
        }
    }

    func fetchMessages(threadID: String) throws -> [MailMessage] {
        try queue.sync {
            try fetchMessagesLocked(threadID: threadID, limit: 500)
        }
    }

    // MARK: - 中栏列表（单封 / 按角色筛选的主题）与角色 App 绑定

    /// 「单封」视图的列表：一封封平铺，新的在前。`role` 非空时只取与这个角色相关、方向匹配的邮件。
    /// 只读列表要用的列，不把整条正文取出来；每行带上所在主题的总封数与它是第几封。
    func fetchProjectMessages(
        projectID: String,
        role: String? = nil,
        direction: MailRoleFilterDirection = .received,
        unreadOnly: Bool = false,
        limit: Int = 200
    ) throws -> [MailMessageListItem] {
        let clampedLimit = max(1, min(limit, 500))
        let cleanRole = role.flatMap(AgentMailNormalizer.normalizeRole)
        return try queue.sync {
            var sql = """
                SELECT
                    m.message_id, m.thread_id, m.project_id, m.from_role, m.to_role, m.subject, m.body_preview,
                    m.status, m.created_at,
                    (SELECT COUNT(*) FROM messages x WHERE x.thread_id = m.thread_id) AS thread_count,
                    (SELECT COUNT(*) FROM messages x WHERE x.thread_id = m.thread_id
                        AND (x.created_at < m.created_at OR (x.created_at = m.created_at AND x.rowid < m.rowid))) AS before_count
                FROM messages m
                WHERE m.project_id = ?
            """
            var roleBindings: [String] = []
            if unreadOnly {
                sql += " AND m.status = 'unread'"
            }
            if let role = cleanRole {
                switch direction {
                case .received:
                    sql += " AND m.to_role = ?"
                    roleBindings.append(role)
                case .sent:
                    sql += " AND m.from_role = ?"
                    roleBindings.append(role)
                case .involved:
                    sql += " AND (m.to_role = ? OR m.from_role = ?)"
                    roleBindings.append(role)
                    roleBindings.append(role)
                }
            }
            sql += " ORDER BY m.created_at DESC, m.rowid DESC LIMIT ?;"

            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            var index: Int32 = 1
            bindText(stmt, index, projectID)
            index += 1
            for value in roleBindings {
                bindText(stmt, index, value)
                index += 1
            }
            sqlite3_bind_int64(stmt, index, Int64(clampedLimit))

            var items: [MailMessageListItem] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                items.append(MailMessageListItem(
                    messageID: columnText(stmt, 0),
                    threadID: columnText(stmt, 1),
                    projectID: columnText(stmt, 2),
                    fromRole: columnText(stmt, 3),
                    toRole: columnText(stmt, 4),
                    subject: columnText(stmt, 5),
                    bodyPreview: MailMessage.preview(of: columnText(stmt, 6), limit: 160),
                    status: MailMessageStatus(rawValue: columnText(stmt, 7)) ?? .unread,
                    createdAt: sqlite3_column_int64(stmt, 8),
                    threadMessageCount: Int(sqlite3_column_int64(stmt, 9)),
                    indexInThread: Int(sqlite3_column_int64(stmt, 10)) + 1
                ))
            }
            return items
        }
    }

    /// 「主题」视图按角色筛选时的列表：主题里只要有一封与这个角色相关（方向匹配）的信就算。
    /// 不能只看最后一封的收件人——来回回复时最后一封往往不是发给它的，那样会漏掉它参与过的主题。
    func fetchFilteredThreads(
        projectID: String,
        role: String,
        direction: MailRoleFilterDirection,
        statusFilter: MailThreadStatus? = nil,
        limit: Int = 200
    ) throws -> [MailThreadSummary] {
        guard let role = AgentMailNormalizer.normalizeRole(role) else { return [] }
        let clampedLimit = max(1, min(limit, 500))
        return try queue.sync {
            try fetchThreadSummariesLocked(
                projectID: projectID,
                limit: clampedLimit,
                roleFilter: (role: role, direction: direction),
                statusFilter: statusFilter
            )
        }
    }

    /// 单独取一条主题的概要（点开一封不在已加载列表里的邮件时，右栏要知道它所属的主题）。
    func fetchThreadSummary(projectID: String, threadID: String) throws -> MailThreadSummary? {
        try queue.sync {
            try fetchThreadSummariesLocked(projectID: projectID, limit: 1, onlyThreadID: threadID).first
        }
    }

    /// 将项目下的角色绑定到指定桌面 App（直接落入 `project_roles` 单一真相源，不再写入遗留 `role_bindings` 表）。
    func setRoleBinding(projectID rawProjectID: String, role rawRole: String, bundleID rawBundleID: String?) throws {
        let projectID = rawProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !projectID.isEmpty else {
            throw AgentMailError.invalidArgument("project_id 不能为空")
        }
        guard let role = AgentMailNormalizer.normalizeRole(rawRole) else {
            throw AgentMailError.invalidArgument("role 不能为空")
        }
        let bundleID = rawBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.checkLength(bundleID, limit: AgentMailLimits.bundleID, name: "bundle_id")
        let now = AgentMailNormalizer.currentTimestampMs()

        try queue.sync {
            try inTransactionLocked {
                guard try fetchProjectLocked(id: projectID) != nil else {
                    throw AgentMailError.projectNotFound(projectID)
                }
                try assignGUIBundleToProjectRoleLocked(projectID: projectID, role: role, bundleID: bundleID, now: now)
            }
        }
        notifyChange()
    }

    /// 给角色指定「匹配窗口」的关键字（仅对绑定了 GUI Agent 的角色生效，直接写入 `project_roles.window_title_hint`）。
    func setRoleWindowHint(projectID rawProjectID: String, role rawRole: String, hint rawHint: String) throws {
        let projectID = rawProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !projectID.isEmpty else {
            throw AgentMailError.invalidArgument("project_id 不能为空")
        }
        guard let role = AgentMailNormalizer.normalizeRole(rawRole) else {
            throw AgentMailError.invalidArgument("role 不能为空")
        }
        let hint = rawHint
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        try Self.checkLength(hint, limit: AgentMailLimits.windowTitleHint, name: "window_title_hint")
        let now = AgentMailNormalizer.currentTimestampMs()

        try queue.sync {
            try inTransactionLocked {
                guard try fetchProjectLocked(id: projectID) != nil else {
                    throw AgentMailError.projectNotFound(projectID)
                }
                try setProjectRoleWindowHintLocked(projectID: projectID, role: role, hint: hint, now: now)
            }
        }
        notifyChange()
    }

    @discardableResult
    func createProject(name rawName: String, rootPath: String? = nil) throws -> MailProject {
        guard let norm = AgentMailNormalizer.normalizeProject(rawName) else {
            throw AgentMailError.invalidArgument("项目名称不能为空")
        }
        let cleanRootPath = trimmedOrNil(rootPath)
        try Self.checkLength(norm.displayName, limit: AgentMailLimits.project, name: "project")
        try Self.checkLength(cleanRootPath, limit: AgentMailLimits.cwd, name: "root_path")
        let now = AgentMailNormalizer.currentTimestampMs()
        let project: MailProject = try queue.sync {
            try inTransactionLocked {
                try ensureProjectLocked(id: norm.id, displayName: norm.displayName, rootPath: cleanRootPath, now: now)
            }
        }
        notifyChange()
        return project
    }

    @discardableResult
    func sendOwnerMail(
        project: String,
        fromRole: String = "owner",
        toRole: String,
        subject: String,
        body: String,
        threadID: String? = nil,
        files: [String]? = nil
    ) throws -> MailSendResult {
        try sendMail(
            project: project,
            fromRole: fromRole,
            toRole: toRole,
            subject: subject,
            body: body,
            threadID: threadID,
            fromSessionID: nil,
            toSessionID: nil,
            files: files
        )
    }

    func resolveThread(threadID rawThreadID: String, resolved: Bool = true) throws {
        let threadID = rawThreadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !threadID.isEmpty else {
            throw AgentMailError.invalidArgument("thread_id 不能为空")
        }
        let targetStatus: MailThreadStatus = resolved ? .resolved : .open
        let now = AgentMailNormalizer.currentTimestampMs()

        try queue.sync {
            try inTransactionLocked {
                let sql = "UPDATE threads SET status = ?, updated_at = ? WHERE thread_id = ?;"
                let stmt = try prepareLocked(sql)
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, targetStatus.rawValue)
                sqlite3_bind_int64(stmt, 2, now)
                bindText(stmt, 3, threadID)
                try stepDoneLocked(stmt)

                if sqlite3_changes(db) == 0 {
                    throw AgentMailError.threadNotFound(threadID)
                }
            }
        }
        notifyChange()
    }

    func markThreadAllRead(threadID rawThreadID: String) throws {
        let threadID = rawThreadID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !threadID.isEmpty else { return }
        let now = AgentMailNormalizer.currentTimestampMs()

        try queue.sync {
            try inTransactionLocked {
                let sql = """
                UPDATE messages
                SET status = 'read', read_at = COALESCE(read_at, ?)
                WHERE thread_id = ? AND status = 'unread';
                """
                let stmt = try prepareLocked(sql)
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, now)
                bindText(stmt, 2, threadID)
                try stepDoneLocked(stmt)
            }
        }
        notifyChange()
    }

    /// 将指定 `(project_id, to_role)` 下所有 `status = 'unread'` 的消息批量标为 `'done'`（人工一键清除角色未读兜底）。
    @discardableResult
    func markAllRoleUnreadDone(projectID rawProjectID: String, role rawRole: String) throws -> Int {
        let projectID = rawProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !projectID.isEmpty else {
            throw AgentMailError.invalidArgument("project_id 不能为空")
        }
        guard let role = AgentMailNormalizer.normalizeRole(rawRole) else {
            throw AgentMailError.invalidArgument("role 不能为空")
        }
        let now = AgentMailNormalizer.currentTimestampMs()

        let changed: Int = try queue.sync {
            try inTransactionLocked {
                let affectedStmt = try prepareLocked("""
                    SELECT DISTINCT thread_id FROM messages
                    WHERE project_id = ? AND to_role = ? AND status = 'unread';
                    """)
                defer { sqlite3_finalize(affectedStmt) }
                bindText(affectedStmt, 1, projectID)
                bindText(affectedStmt, 2, role)
                var affectedThreads: [String] = []
                while sqlite3_step(affectedStmt) == SQLITE_ROW {
                    affectedThreads.append(columnText(affectedStmt, 0))
                }
                guard !affectedThreads.isEmpty else { return 0 }

                let sql = """
                UPDATE messages
                SET status = 'done',
                    read_at = COALESCE(read_at, ?),
                    done_at = COALESCE(done_at, ?)
                WHERE project_id = ? AND to_role = ? AND status = 'unread';
                """
                let stmt = try prepareLocked(sql)
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int64(stmt, 1, now)
                sqlite3_bind_int64(stmt, 2, now)
                bindText(stmt, 3, projectID)
                bindText(stmt, 4, role)
                try stepDoneLocked(stmt)
                let count = Int(sqlite3_changes(db))

                if count > 0 {
                    let touchStmt = try prepareLocked("UPDATE threads SET updated_at = ? WHERE thread_id = ?;")
                    defer { sqlite3_finalize(touchStmt) }
                    for tid in affectedThreads {
                        sqlite3_reset(touchStmt)
                        sqlite3_clear_bindings(touchStmt)
                        sqlite3_bind_int64(touchStmt, 1, now)
                        bindText(touchStmt, 2, tid)
                        try stepDoneLocked(touchStmt)
                    }
                }
                return count
            }
        }
        if changed > 0 {
            notifyChange()
        }
        return changed
    }

    func deleteProject(projectID rawProjectID: String) throws {
        let projectID = rawProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !projectID.isEmpty else { return }

        try queue.sync {
            try inTransactionLocked {
                for sql in [
                    "DELETE FROM messages WHERE project_id = ?;",
                    "DELETE FROM threads WHERE project_id = ?;",
                    "DELETE FROM sessions WHERE project_id = ?;",
                    "DELETE FROM role_bindings WHERE project_id = ?;",
                    "DELETE FROM projects WHERE id = ?"
                ] {
                    let stmt = try prepareLocked(sql)
                    defer { sqlite3_finalize(stmt) }
                    bindText(stmt, 1, projectID)
                    try stepDoneLocked(stmt)
                }
            }
        }
        notifyChange()
    }

    // MARK: - Internal SQLite Queries (Locked)

    func ensureProjectLocked(id: String, displayName: String, rootPath: String?, now: Int64) throws -> MailProject {
        let insertSQL = """
        INSERT OR IGNORE INTO projects (id, display_name, root_path, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?);
        """
        let stmt = try prepareLocked(insertSQL)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        bindText(stmt, 2, displayName)
        bindOptionalText(stmt, 3, rootPath)
        sqlite3_bind_int64(stmt, 4, now)
        sqlite3_bind_int64(stmt, 5, now)
        try stepDoneLocked(stmt)

        let updateSQL = """
        UPDATE projects
        SET updated_at = ?,
            root_path = COALESCE(NULLIF(root_path, ''), ?)
        WHERE id = ?;
        """
        let uStmt = try prepareLocked(updateSQL)
        defer { sqlite3_finalize(uStmt) }
        sqlite3_bind_int64(uStmt, 1, now)
        bindOptionalText(uStmt, 2, rootPath)
        bindText(uStmt, 3, id)
        try stepDoneLocked(uStmt)

        guard let project = try fetchProjectLocked(id: id) else {
            throw AgentMailError.databaseError("创建项目后无法读取项目记录：\(id)")
        }
        return project
    }

    func fetchProjectLocked(id: String) throws -> MailProject? {
        let sql = "SELECT id, display_name, root_path, created_at, updated_at, owner_bundle_id FROM projects WHERE id = ?;"
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return MailProject(
            id: columnText(stmt, 0),
            displayName: columnText(stmt, 1),
            rootPath: columnOptionalText(stmt, 2),
            ownerBundleID: columnText(stmt, 5),
            createdAt: sqlite3_column_int64(stmt, 3),
            updatedAt: sqlite3_column_int64(stmt, 4)
        )
    }

    private func fetchAllProjectsLocked() throws -> [MailProject] {
        let sql = "SELECT id, display_name, root_path, created_at, updated_at, owner_bundle_id FROM projects ORDER BY updated_at DESC, created_at DESC;"
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        var projects: [MailProject] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            projects.append(MailProject(
                id: columnText(stmt, 0),
                displayName: columnText(stmt, 1),
                rootPath: columnOptionalText(stmt, 2),
                ownerBundleID: columnText(stmt, 5),
                createdAt: sqlite3_column_int64(stmt, 3),
                updatedAt: sqlite3_column_int64(stmt, 4)
            ))
        }
        return projects
    }

    private func fetchSessionLocked(sessionID: String) throws -> MailSession? {
        let sql = """
        SELECT session_id, project_id, role, agent_name, bundle_id, cwd, status, last_seen_at
        FROM sessions WHERE session_id = ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sessionID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return MailSession(
            sessionID: columnText(stmt, 0),
            projectID: columnText(stmt, 1),
            role: columnText(stmt, 2),
            agentName: columnOptionalText(stmt, 3),
            bundleID: columnOptionalText(stmt, 4),
            cwd: columnOptionalText(stmt, 5),
            status: MailSessionStatus(rawValue: columnText(stmt, 6)) ?? .active,
            lastSeenAt: sqlite3_column_int64(stmt, 7)
        )
    }

    private func fetchThreadLocked(threadID: String, projectID: String) throws -> MailThread? {
        let sql = """
        SELECT thread_id, project_id, title, status, created_by_role, created_at, updated_at
        FROM threads WHERE thread_id = ? AND project_id = ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, threadID)
        bindText(stmt, 2, projectID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readThreadRow(stmt)
    }

    private func fetchMessageLocked(messageID: String) throws -> MailMessage? {
        let sql = """
        SELECT message_id, thread_id, project_id, from_role, from_session_id,
               to_role, to_session_id, subject, body, attachments_json,
               status, created_at, read_at, done_at
        FROM messages WHERE message_id = ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, messageID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readMessageRow(stmt)
    }

    /// 注册 / 续期时带回的未读摘要：只取标题和预存的正文摘要，不读整条正文（每次心跳都会走到这里）。
    private func fetchUnreadDigestsLocked(projectID: String, role: String, limit: Int) throws -> [MailUnreadDigest] {
        let sql = """
        SELECT message_id, thread_id, from_role, subject, body_preview, created_at
        FROM messages
        WHERE project_id = ? AND to_role = ? AND status = 'unread'
        ORDER BY created_at ASC, rowid ASC
        LIMIT ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        bindText(stmt, 2, role)
        sqlite3_bind_int64(stmt, 3, Int64(limit))

        var digests: [MailUnreadDigest] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            digests.append(MailUnreadDigest(
                messageID: columnText(stmt, 0),
                threadID: columnText(stmt, 1),
                fromRole: columnText(stmt, 2),
                subject: columnText(stmt, 3),
                bodyPreview: MailMessage.preview(of: columnText(stmt, 4), limit: 120),
                createdAt: sqlite3_column_int64(stmt, 5)
            ))
        }
        return digests
    }

    /// 收件箱。未读：按时间正序（先到先处理）；全部邮件：最新的 `limit` 封、按时间正序。
    private func fetchInboxLocked(projectID: String, role: String, unreadOnly: Bool, limit: Int) throws -> MailInboxResult {
        let condition = unreadOnly ? "status = 'unread'" : "1 = 1"
        let order = unreadOnly ? "ASC" : "DESC"
        let sql = """
        SELECT message_id, thread_id, project_id, from_role, from_session_id,
               to_role, to_session_id, subject, body, attachments_json,
               status, created_at, read_at, done_at
        FROM messages
        WHERE project_id = ? AND to_role = ? AND \(condition)
        ORDER BY created_at \(order), rowid \(order)
        LIMIT ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        bindText(stmt, 2, role)
        sqlite3_bind_int64(stmt, 3, Int64(limit))

        var messages: [MailMessage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            messages.append(readMessageRow(stmt))
        }
        if !unreadOnly {
            messages.reverse()
        }

        let countSQL = "SELECT COUNT(*) FROM messages WHERE project_id = ? AND to_role = ? AND \(condition);"
        let countStmt = try prepareLocked(countSQL)
        defer { sqlite3_finalize(countStmt) }
        bindText(countStmt, 1, projectID)
        bindText(countStmt, 2, role)
        let totalCount = (sqlite3_step(countStmt) == SQLITE_ROW) ? Int(sqlite3_column_int64(countStmt, 0)) : 0
        return MailInboxResult(messages: messages, totalCount: totalCount, truncated: totalCount > messages.count)
    }

    /// 主题里最新的 `limit` 封、按时间正序：长主题的当前上下文在末尾，从尾部取才不会把最新的几封截掉。
    private func fetchMessagesLocked(threadID: String, limit: Int) throws -> [MailMessage] {
        let sql = """
        SELECT message_id, thread_id, project_id, from_role, from_session_id,
               to_role, to_session_id, subject, body, attachments_json,
               status, created_at, read_at, done_at
        FROM messages
        WHERE thread_id = ?
        ORDER BY created_at DESC, rowid DESC
        LIMIT ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, threadID)
        sqlite3_bind_int64(stmt, 2, Int64(limit))

        var messages: [MailMessage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            messages.append(readMessageRow(stmt))
        }
        messages.reverse()
        return messages
    }

    private func countMessagesLocked(threadID: String) throws -> Int {
        let sql = "SELECT COUNT(*) FROM messages WHERE thread_id = ?;"
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, threadID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func countUnreadMessagesLocked(projectID: String, toRole: String) throws -> Int {
        let sql = "SELECT COUNT(*) FROM messages WHERE project_id = ? AND to_role = ? AND status = 'unread';"
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, projectID)
        bindText(stmt, 2, toRole)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    func threadCompletionStatsLocked(threadID: String) throws -> (unread: Int, notDone: Int) {
        let sql = """
        SELECT
            SUM(CASE WHEN status = 'unread' THEN 1 ELSE 0 END),
            SUM(CASE WHEN status != 'done' THEN 1 ELSE 0 END)
        FROM messages WHERE thread_id = ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, threadID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return (0, 0) }
        return (Int(sqlite3_column_int64(stmt, 0)), Int(sqlite3_column_int64(stmt, 1)))
    }

    /// 一个项目里的全部角色：`project_roles` 配置（物理 Agent 绑定唯一真相源）、会话、发过的信、收过的信。
    /// 未在 `project_roles` 里显式分配物理 Agent 的角色直接显示未分配，不再依据 `sessions.bundle_id` 或 `agent_name` 做假绑定。
    private func fetchRoleSummariesLocked(projectID: String) throws -> [MailRoleSummary] {
        let nowMs = AgentMailNormalizer.currentTimestampMs()
        struct RoleBucket {
            var latestAgentName: String?
            var bundleID: String?
            var latestSessionID: String?
            var status: MailSessionStatus
            var lastSeenAt: Int64
            var sessionCount: Int = 0
            var unreadCount: Int = 0
            var windowTitleHint: String = ""
            var agentID: String? = nil
            var agentDisplayName: String? = nil
            var agentChannelType: AgentChannelType? = nil
            var agentVerified: Bool = false

            static let placeholder = RoleBucket(latestAgentName: nil, bundleID: nil, latestSessionID: nil, status: .idle, lastSeenAt: 0)
        }
        var buckets: [String: RoleBucket] = [:]

        // 1. 各收件角色的未读数
        do {
            let sql = """
            SELECT to_role, COUNT(*)
            FROM messages
            WHERE project_id = ? AND status = 'unread'
            GROUP BY to_role;
            """
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, projectID)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let role = columnText(stmt, 0)
                buckets[role, default: .placeholder].unreadCount = Int(sqlite3_column_int64(stmt, 1))
            }
        }

        // 2. 会话（按 last_seen_at 倒序）：仅取活跃度与心跳，不再用会话上报的 bundle_id 冒充绑定。
        do {
            let sql = """
            SELECT session_id, role, agent_name, status, last_seen_at
            FROM sessions
            WHERE project_id = ?
            ORDER BY last_seen_at DESC, role COLLATE NOCASE ASC;
            """
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, projectID)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let sid = columnText(stmt, 0)
                let role = columnText(stmt, 1)
                let agentName = columnOptionalText(stmt, 2)
                let storedStatus = MailSessionStatus(rawValue: columnText(stmt, 3)) ?? .active
                let lastSeen = sqlite3_column_int64(stmt, 4)

                var bucket = buckets[role] ?? .placeholder
                bucket.sessionCount += 1
                if bucket.latestAgentName == nil, let agentName { bucket.latestAgentName = agentName }
                if bucket.latestSessionID == nil {
                    bucket.latestSessionID = sid
                    bucket.status = Self.displayedSessionStatus(stored: storedStatus, lastSeenAt: lastSeen, nowMs: nowMs)
                    bucket.lastSeenAt = lastSeen
                }
                buckets[role] = bucket
            }
        }

        // 3. 发过或收过信的角色
        do {
            let sql = """
            SELECT role, MAX(at) FROM (
                SELECT from_role AS role, MAX(created_at) AS at FROM messages WHERE project_id = ? GROUP BY from_role
                UNION ALL
                SELECT to_role, MAX(created_at) FROM messages WHERE project_id = ? GROUP BY to_role
            ) GROUP BY role;
            """
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, projectID)
            bindText(stmt, 2, projectID)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let role = columnText(stmt, 0)
                let latestMailAt = sqlite3_column_int64(stmt, 1)
                var bucket = buckets[role] ?? .placeholder
                if bucket.sessionCount == 0 { bucket.lastSeenAt = latestMailAt }
                buckets[role] = bucket
            }
        }

        // 4. `project_roles` 关联 `agents`（角色物理 Agent 绑定的唯一真相源）
        do {
            let sql = """
            SELECT pr.role, pr.agent_id, pr.window_title_hint,
                   a.display_name, a.channel_type, a.bundle_id, a.verified_at, a.capabilities_json
            FROM project_roles pr
            LEFT JOIN agents a ON a.agent_id = pr.agent_id
            WHERE pr.project_id = ?;
            """
            let stmt = try prepareLocked(sql)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, projectID)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let role = columnText(stmt, 0)
                let agentID = columnOptionalText(stmt, 1)
                let hint = columnText(stmt, 2)
                let agentName = columnOptionalText(stmt, 3)
                let channelRaw = columnOptionalText(stmt, 4)
                let agentBundle = columnOptionalText(stmt, 5) ?? ""
                let hasVerifiedAt = sqlite3_column_type(stmt, 6) != SQLITE_NULL
                let capsJSON = columnOptionalText(stmt, 7) ?? "[]"

                var bucket = buckets[role] ?? .placeholder
                bucket.windowTitleHint = hint
                if let agentID, !agentID.isEmpty {
                    let channel = channelRaw.flatMap(AgentChannelType.init(rawValue:))
                    bucket.agentID = agentID
                    bucket.agentDisplayName = agentName ?? agentID
                    bucket.agentChannelType = channel
                    bucket.agentVerified = hasVerifiedAt || capsJSON.contains("\"verified:")
                    if channel == .gui, !agentBundle.isEmpty {
                        bucket.bundleID = agentBundle
                    }
                }
                buckets[role] = bucket
            }
        }

        // 5. `owner` 指挥角色的关联桌面应用直接来自 `projects.owner_bundle_id`（支持多项目多 Owner App）
        if let project = try fetchProjectLocked(id: projectID) {
            var ownerBucket = buckets["owner"] ?? .placeholder
            if !project.ownerBundleID.isEmpty {
                ownerBucket.bundleID = project.ownerBundleID
            }
            buckets["owner"] = ownerBucket
        }

        return buckets.map { role, bucket in
            let isAssigned = (bucket.agentID != nil) || (role == "owner" && bucket.bundleID != nil)
            return MailRoleSummary(
                projectID: projectID,
                role: role,
                latestAgentName: bucket.latestAgentName,
                bundleID: bucket.bundleID,
                latestSessionID: bucket.latestSessionID,
                status: bucket.status,
                lastSeenAt: bucket.lastSeenAt,
                unreadCount: bucket.unreadCount,
                sessionCount: bucket.sessionCount,
                bindingSource: isAssigned ? .manual : .none,
                manualBundleID: bucket.bundleID,
                windowTitleHint: bucket.windowTitleHint,
                agentID: bucket.agentID,
                agentDisplayName: bucket.agentDisplayName,
                agentChannelType: bucket.agentChannelType,
                agentVerified: bucket.agentVerified
            )
        }
        .sorted { lhs, rhs in
            if lhs.unreadCount != rhs.unreadCount { return lhs.unreadCount > rhs.unreadCount }
            if lhs.lastSeenAt != rhs.lastSeenAt { return lhs.lastSeenAt > rhs.lastSeenAt }
            return lhs.role < rhs.role
        }
    }

    /// `roleFilter` 非空时只取「主题里至少有一封与这个角色相关（方向匹配）的信」的主题，用 `EXISTS` 看 history 里的每一封，
    /// 不看最后一封的收件人；`statusFilter` 按主题状态筛；`onlyThreadID` 只取一条主题。
    private func fetchThreadSummariesLocked(
        projectID: String,
        limit: Int,
        beforeCursor: (updatedAt: Int64, createdAt: Int64, threadID: String)? = nil,
        roleFilter: (role: String, direction: MailRoleFilterDirection)? = nil,
        statusFilter: MailThreadStatus? = nil,
        onlyThreadID: String? = nil
    ) throws -> [MailThreadSummary] {
        var clauses = ["t.project_id = ?"]
        if onlyThreadID != nil { clauses.append("t.thread_id = ?") }
        if statusFilter != nil { clauses.append("t.status = ?") }
        if let roleFilter {
            switch roleFilter.direction {
            case .received: clauses.append("EXISTS (SELECT 1 FROM messages m3 WHERE m3.thread_id = t.thread_id AND m3.to_role = ?)")
            case .sent: clauses.append("EXISTS (SELECT 1 FROM messages m3 WHERE m3.thread_id = t.thread_id AND m3.from_role = ?)")
            case .involved: clauses.append("EXISTS (SELECT 1 FROM messages m3 WHERE m3.thread_id = t.thread_id AND (m3.to_role = ? OR m3.from_role = ?))")
            }
        }
        let cursorClause = beforeCursor == nil ? "" : """
            AND (
                t.updated_at < ?
                OR (t.updated_at = ? AND t.created_at < ?)
                OR (t.updated_at = ? AND t.created_at = ? AND t.thread_id < ?)
            )
        """
        let sql = """
        SELECT
            t.thread_id, t.project_id, t.title, t.status, t.created_by_role, t.created_at, t.updated_at,
            COUNT(m.message_id) AS msg_count,
            COALESCE(SUM(CASE WHEN m.status = 'unread' THEN 1 ELSE 0 END), 0) AS unread_count,
            (SELECT m2.from_role FROM messages m2 WHERE m2.thread_id = t.thread_id ORDER BY m2.created_at DESC, m2.rowid DESC LIMIT 1) AS last_from,
            (SELECT m2.to_role FROM messages m2 WHERE m2.thread_id = t.thread_id ORDER BY m2.created_at DESC, m2.rowid DESC LIMIT 1) AS last_to,
            (SELECT m2.body_preview FROM messages m2 WHERE m2.thread_id = t.thread_id ORDER BY m2.created_at DESC, m2.rowid DESC LIMIT 1) AS last_body,
            COALESCE(MAX(m.created_at), t.updated_at) AS last_msg_at
        FROM threads t
        LEFT JOIN messages m ON m.thread_id = t.thread_id
        WHERE \(clauses.joined(separator: " AND "))
        \(cursorClause)
        GROUP BY t.thread_id
        ORDER BY t.updated_at DESC, t.created_at DESC, t.thread_id DESC
        LIMIT ?;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        var index: Int32 = 1
        bindText(stmt, index, projectID)
        index += 1
        if let onlyThreadID {
            bindText(stmt, index, onlyThreadID)
            index += 1
        }
        if let statusFilter {
            bindText(stmt, index, statusFilter.rawValue)
            index += 1
        }
        if let roleFilter {
            bindText(stmt, index, roleFilter.role)
            index += 1
            if roleFilter.direction == .involved {
                bindText(stmt, index, roleFilter.role)
                index += 1
            }
        }
        if let cursor = beforeCursor {
            sqlite3_bind_int64(stmt, index, cursor.updatedAt); index += 1
            sqlite3_bind_int64(stmt, index, cursor.updatedAt); index += 1
            sqlite3_bind_int64(stmt, index, cursor.createdAt); index += 1
            sqlite3_bind_int64(stmt, index, cursor.updatedAt); index += 1
            sqlite3_bind_int64(stmt, index, cursor.createdAt); index += 1
            bindText(stmt, index, cursor.threadID); index += 1
        }
        sqlite3_bind_int64(stmt, index, Int64(limit))

        var summaries: [MailThreadSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let thread = readThreadRow(stmt)
            let msgCount = Int(sqlite3_column_int64(stmt, 7))
            let unreadCount = Int(sqlite3_column_int64(stmt, 8))
            let lastFrom = columnOptionalText(stmt, 9)
            let lastTo = columnOptionalText(stmt, 10)
            let rawLastBody = columnOptionalText(stmt, 11)
            let lastAt = sqlite3_column_int64(stmt, 12)

            summaries.append(MailThreadSummary(
                thread: thread,
                messageCount: msgCount,
                unreadCount: unreadCount,
                lastFromRole: lastFrom,
                lastToRole: lastTo,
                lastMessagePreview: rawLastBody.map { MailMessage.preview(of: $0, limit: 90) },
                lastMessageAt: lastAt
            ))
        }
        return summaries
    }

    /// `collaborationCounts`：要不要顺带数协作框架的三个数（角色数 / 未结任务 / 熔断过的任务）。
    /// `list_project_status` 和界面的概览快照都要（看板的左栏、速览浮层的任务行靠它，任务一变快照就跟着变）。
    func buildProjectSummaryLocked(
        project: MailProject, threadLimit: Int, collaborationCounts: Bool = false
    ) throws -> MailProjectSummary {
        let roles = try fetchRoleSummariesLocked(projectID: project.id)
        let threads = try fetchThreadSummariesLocked(projectID: project.id, limit: threadLimit)

        let unreadSQL = "SELECT COUNT(*) FROM messages WHERE project_id = ? AND status = 'unread';"
        let uStmt = try prepareLocked(unreadSQL)
        defer { sqlite3_finalize(uStmt) }
        bindText(uStmt, 1, project.id)
        let totalUnread = (sqlite3_step(uStmt) == SQLITE_ROW) ? Int(sqlite3_column_int64(uStmt, 0)) : 0

        let messageSQL = "SELECT COUNT(*) FROM messages WHERE project_id = ?;"
        let mStmt = try prepareLocked(messageSQL)
        defer { sqlite3_finalize(mStmt) }
        bindText(mStmt, 1, project.id)
        let totalMessages = (sqlite3_step(mStmt) == SQLITE_ROW) ? Int(sqlite3_column_int64(mStmt, 0)) : 0

        let openSQL = "SELECT COUNT(*), SUM(CASE WHEN status = 'open' THEN 1 ELSE 0 END) FROM threads WHERE project_id = ?;"
        let oStmt = try prepareLocked(openSQL)
        defer { sqlite3_finalize(oStmt) }
        bindText(oStmt, 1, project.id)
        let (totalThreads, openThreads): (Int, Int) = {
            guard sqlite3_step(oStmt) == SQLITE_ROW else { return (0, 0) }
            return (Int(sqlite3_column_int64(oStmt, 0)), Int(sqlite3_column_int64(oStmt, 1)))
        }()

        var summary = MailProjectSummary(
            project: project,
            roles: roles,
            unreadCount: totalUnread,
            openThreadCount: openThreads,
            recentThreads: threads,
            totalThreadCount: totalThreads,
            totalMessageCount: totalMessages
        )
        if collaborationCounts {
            let counts = try collaborationCountsLocked(projectID: project.id)
            summary.rolesCount = counts.roles
            summary.openTasksCount = counts.openTasks
            summary.circuitBrokenTasksCount = counts.circuitBrokenTasks
        }
        return summary
    }

    /// 各停靠栏桌面 App 的待收件红点：仅统计面向 `owner`（`to_role = 'owner'`）且未收件（`status = 'unread'`）的消息，
    /// 按每个项目各自识别/绑定的 `projects.owner_bundle_id` 汇总（原生支持多项目对应不同 Owner App）。
    private func fetchUnreadCountByBundleIDLocked() throws -> [String: Int] {
        let sql = """
        SELECT p.owner_bundle_id, COUNT(DISTINCT m.message_id)
        FROM messages m
        JOIN projects p ON p.id = m.project_id
        WHERE m.to_role = 'owner'
          AND m.status = 'unread'
          AND p.owner_bundle_id != ''
        GROUP BY p.owner_bundle_id;
        """
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        var map: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let bundleID = columnText(stmt, 0)
            let count = Int(sqlite3_column_int64(stmt, 1))
            if !bundleID.isEmpty && count > 0 {
                map[bundleID] = count
            }
        }
        return map
    }

    // MARK: - SQLite Helpers

    func inTransactionLocked<T>(_ body: () throws -> T) throws -> T {
        try execLocked("BEGIN IMMEDIATE;")
        do {
            let value = try body()
            try execLocked("COMMIT;")
            return value
        } catch {
            try? execLocked("ROLLBACK;")
            throw error
        }
    }

    func execLocked(_ sql: String) throws {
        guard let db else { throw AgentMailError.databaseError("数据库未打开") }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errPtr { sqlite3_free(errPtr) }
            throw AgentMailError.databaseError(msg)
        }
    }

    func prepareLocked(_ sql: String) throws -> OpaquePointer {
        guard let db else { throw AgentMailError.databaseError("数据库未打开") }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw AgentMailError.databaseError(String(cString: sqlite3_errmsg(db)))
        }
        return prepared
    }

    func stepDoneLocked(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_step failed (\(rc))"
            throw AgentMailError.databaseError(msg)
        }
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// 按字节长度绑定。传 `-1` 会让 SQLite 用 `strlen` 量长度，正文里的 U+0000 会把后面的内容整段吞掉。
    func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, Int32(value.utf8.count), Self.sqliteTransient)
    }

    func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, Int32(value.utf8.count), Self.sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    /// 同理，读的时候按 SQLite 给的字节数取，不在 U+0000 处停下。
    func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let bytes = sqlite3_column_text(stmt, index) else { return "" }
        let count = Int(sqlite3_column_bytes(stmt, index))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    func columnOptionalText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let bytes = sqlite3_column_text(stmt, index) else {
            return nil
        }
        let count = Int(sqlite3_column_bytes(stmt, index))
        return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    }

    func columnOptionalInt64(_ stmt: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    private func readThreadRow(_ stmt: OpaquePointer) -> MailThread {
        MailThread(
            threadID: columnText(stmt, 0),
            projectID: columnText(stmt, 1),
            title: columnText(stmt, 2),
            status: MailThreadStatus(rawValue: columnText(stmt, 3)) ?? .open,
            createdByRole: columnText(stmt, 4),
            createdAt: sqlite3_column_int64(stmt, 5),
            updatedAt: sqlite3_column_int64(stmt, 6)
        )
    }

    private func readMessageRow(_ stmt: OpaquePointer) -> MailMessage {
        let attachmentsJSON = columnOptionalText(stmt, 9)
        let attachments = decodeAttachments(attachmentsJSON)
        return MailMessage(
            messageID: columnText(stmt, 0),
            threadID: columnText(stmt, 1),
            projectID: columnText(stmt, 2),
            fromRole: columnText(stmt, 3),
            fromSessionID: columnOptionalText(stmt, 4),
            toRole: columnText(stmt, 5),
            toSessionID: columnOptionalText(stmt, 6),
            subject: columnText(stmt, 7),
            body: columnText(stmt, 8),
            attachments: attachments,
            status: MailMessageStatus(rawValue: columnText(stmt, 10)) ?? .unread,
            createdAt: sqlite3_column_int64(stmt, 11),
            readAt: columnOptionalInt64(stmt, 12),
            doneAt: columnOptionalInt64(stmt, 13)
        )
    }

    private func encodeAttachments(_ files: [String]) throws -> String? {
        guard !files.isEmpty else { return nil }
        let data = try JSONEncoder().encode(files)
        return String(data: data, encoding: .utf8)
    }

    private func decodeAttachments(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return decoded
    }

    private func trimmedOrNil(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 字段长度上限（见 `AgentMailLimits`）。超了直接拒绝，不悄悄截断。
    static func checkLength(_ value: String?, limit: Int, name: String) throws {
        guard let value else { return }
        guard value.count <= limit else {
            throw AgentMailError.invalidArgument("参数 \(name) 过长：\(value.count) 个字符，上限 \(limit)")
        }
    }

    /// 入库的会话状态只有 active 一种写法；超过 `sessionActiveIntervalMs` 没续期就按「空闲」展示。
    private static func displayedSessionStatus(stored: MailSessionStatus, lastSeenAt: Int64, nowMs: Int64) -> MailSessionStatus {
        guard stored == .active else { return stored }
        return (nowMs - lastSeenAt) <= AgentMailLimits.sessionActiveIntervalMs ? .active : .idle
    }

    /// 清掉太久没有续期的会话。放在注册事务里：每次有心跳就顺带整理，表不会只增不减。
    private func pruneStaleSessionsLocked(now: Int64) throws {
        let sql = "DELETE FROM sessions WHERE last_seen_at < ?;"
        let stmt = try prepareLocked(sql)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, now - AgentMailLimits.sessionRetentionMs)
        try stepDoneLocked(stmt)
    }

    // MARK: - Throttled Change Notification

    func notifyChange() {
        onChangeLock.lock()
        let callback = _onChange
        guard callback != nil else {
            onChangeLock.unlock()
            return
        }
        pendingNotifyWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.onChangeLock.lock()
            let currentCallback = self._onChange
            self.pendingNotifyWorkItem = nil
            self.onChangeLock.unlock()
            currentCallback?()
        }
        pendingNotifyWorkItem = item
        onChangeLock.unlock()

        notifyQueue.asyncAfter(deadline: .now() + 0.08, execute: item)
    }
}
