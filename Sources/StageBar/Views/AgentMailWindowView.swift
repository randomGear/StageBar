import AppKit
import SwiftUI

// MARK: - Agent 邮局主窗口视图

struct AgentMailWindowView: View {
    /// 只用来调动作和读库，不观察它：窗口观察的是 `feed`（见 `AgentMailFeed`）。
    let store: StageStore
    @StateObject private var feed: AgentMailFeed

    enum ThreadFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case open = "进行中"
        case resolved = "已完成"
        var id: String { rawValue }
    }

    /// 写信 / 搜索的草稿和顶栏的提示条：引用类型放在 `@State` 里（切到另一屏再回来还在），
    /// 窗口自己不观察它们，只让显示它们的那一个叶子观察。
    @State private var composerDraft = MailComposerDraft()
    @State private var composerBody = MailComposerBody()
    @State private var boardSearch = TaskBoardSearchModel()
    @State private var toast = CollabToast()

    @State private var selectedProjectID: String?
    @State private var selectedThreadID: String?
    @State private var threadFilter: ThreadFilter = .all
    @State private var messages: [MailMessage] = []
    /// `messages` 是哪个主题的。读库是异步的：换了主题之后新邮件还在路上那一拍，右栏继续显示原来那个主题，
    /// 标题和邮件总是成对的（见 `displayedThread`）。
    @State private var messagesThreadID: String?
    /// 右栏显示着的那个主题的概要留一份。换项目的那几毫秒里它已经不在新项目的已加载列表里了，靠这一份右栏不空一拍（见 `displayedThread`）。
    @State private var shownThreadSummary: MailThreadSummary?
    /// 右栏的时序流此刻在不在屏幕上（切到看板、写新主题时它会消失；窗口关掉不算，视图树还在）。
    @State private var isTimelineShown = false
    /// 「查看收件箱」落到一条主题上之后右栏要跟到最新的一封（见 `finishPendingInbox`）。时序流在屏幕上、正显示着这条主题
    /// （内容不会再换）：`followNow` 加一，它马上滚。它这会儿不在屏幕上，或者显示着别的主题：记 `followWhenTimelineAppears`——
    /// 不在屏幕上的话等它出现时补（带着内容建出来的，`onChange` 不会为初值响）；显示着别的主题的话新内容一到自己会跟，并把这笔记账清掉。
    @State private var followNow = 0
    @State private var followWhenTimelineAppears = false
    @State private var isComposingNewThread = false
    /// 读库的世代：结果回来时选中的主题（或者要补取概要的那几条）已经变了就丢弃。
    @State private var messagesGeneration = 0
    @State private var extraSummariesGeneration = 0

    /// 定位请求落到的角色：左栏「协作角色」里高亮它。
    @State private var focusedRole: String?
    /// 等项目切换收尾之后再处理的定位请求（见 `applyFocus`）。
    @State private var pendingFocusAfterProjectSwitch: MailFocusRequest?
    /// 右栏的时序流在这个窗口里出现过了。头一回出现时它自己落位（滚到要高亮的那一封；一打开就在 Raw Logs 上的窗口跟到最下面），
    /// 以后重建时不再滚（见 `AgentMailTimelineView` 的 `onAppear`）。
    @State private var hasShownTimeline = false

    @State private var showNewProjectSheet = false
    @State private var projectPendingDelete: MailProject?

    /// 游标分页加载的更早主题（按项目 ID 存储），与 `project.recentThreads` 去重合并展示。
    @State private var olderThreadsByProject: [String: [MailThreadSummary]] = [:]
    @State private var hasMoreOlderThreadsByProject: [String: Bool] = [:]
    @State private var isLoadingOlderThreads = false

    // 中栏：单封 / 主题双视图、按角色筛选
    /// 左栏点了某个角色：中栏只看与它相关的邮件（角色 + 方向）。nil 是「全部角色」。
    @State private var roleFilter: MailRoleFilter?
    /// 「单封」视图的 `全部 | 未读`。
    @State private var messageUnreadOnly = false
    @State private var messageItems: [MailMessageListItem] = []
    /// 按角色筛选时「主题」视图的列表（不筛选时直接用项目快照里的主题）。每次刷新重取第一页，
    /// 已经翻出来的更早主题并在里面，不会因为来了新邮件就丢。
    @State private var roleFilteredThreads: [MailThreadSummary] = []
    @State private var hasMoreOlderFilteredThreads = false
    @State private var isLoadingMiddleList = false
    /// 中栏查询的世代：结果回来时条件已经变了（切了项目 / 筛选 / 视图）就丢弃。
    @State private var middleListGeneration = 0

    /// 「单封」视图里点开的那一封：右栏滚到它、高亮它。
    @State private var selectedMessageID: String?
    /// 右栏看它所在主题的完整往来，还是只看这一封。
    @State private var detailContext: MailDetailContext = .thread
    /// 点开的邮件所在的主题不在已加载的主题列表里时，单独取出来的概要。
    @State private var extraThreadSummaries: [String: MailThreadSummary] = [:]
    /// 「查看收件箱」之后要做的事：等中栏按新筛选读完，再落到最新的一封未读。
    @State private var pendingInboxRole: String?

    /// 协作台的第一屏是任务看板；Raw Logs 是原来的信箱。看板底部的日志栏、收件箱 / 发信的定位请求会切到 Raw Logs。
    @State private var windowMode: MailWindowMode
    /// 看板里选中的任务和筛选：从 Raw Logs 切回来时还在原处。
    @State private var boardSelectedTaskID: String?
    @State private var boardFilter: TaskBoardFilter = .all
    /// 这个窗口一打开就在 Raw Logs 上。只有这种窗口里右栏头一回出现时要点着邮件「跟到最下面」（见 `AgentMailTimelineView.onAppear`）。
    private let openedOnRawLogs: Bool

    init(store: StageStore, initialMode: MailWindowMode = .board) {
        self.store = store
        _feed = StateObject(wrappedValue: AgentMailFeed(store: store))
        _windowMode = State(initialValue: initialMode)
        openedOnRawLogs = initialMode == .rawLogs
    }

    private var selectedProject: MailProjectSummary? {
        if let id = selectedProjectID,
           let match = feed.projects.first(where: { $0.id == id }) {
            return match
        }
        return feed.projects.first
    }

    private var allLoadedThreads: [MailThreadSummary] {
        guard let project = selectedProject else { return [] }
        let older = olderThreadsByProject[project.id] ?? []
        guard !older.isEmpty else { return project.recentThreads }
        var seen = Set(project.recentThreads.map(\.id))
        var combined = project.recentThreads
        for item in older where !seen.contains(item.id) {
            seen.insert(item.id)
            combined.append(item)
        }
        return combined
    }

    /// 筛选角色时「主题」视图另有自己的列表（存储层按「这个主题里有没有相关邮件」查，不靠最后一封的收件人）。
    private var displayedThreads: [MailThreadSummary] {
        roleFilter == nil ? allLoadedThreads : roleFilteredThreads
    }

    private var hasMoreOlderThreads: Bool {
        guard let project = selectedProject else { return false }
        if roleFilter != nil {
            return hasMoreOlderFilteredThreads
        }
        if let explicit = hasMoreOlderThreadsByProject[project.id] {
            return explicit
        }
        return project.totalThreadCount > allLoadedThreads.count
    }

    private var filteredThreads: [MailThreadSummary] {
        switch threadFilter {
        case .all:
            return displayedThreads
        case .open:
            return displayedThreads.filter { $0.thread.status == .open }
        case .resolved:
            return displayedThreads.filter { $0.thread.status == .resolved }
        }
    }

    private func loadedThread(id: String) -> MailThreadSummary? {
        allLoadedThreads.first { $0.id == id } ?? extraThreadSummaries[id]
    }

    private var selectedThread: MailThreadSummary? {
        if let tid = selectedThreadID {
            return loadedThread(id: tid)
        }
        return filteredThreads.first
    }

    /// 右栏此刻显示的主题：它的邮件读回来之后才换过去，所以标题和下面的邮件永远说的是同一个主题。
    /// 换项目时上一个主题已经不在新项目的已加载列表里：这时用留着的那份概要，右栏不空一拍、时序流不重建——
    /// 空一拍再重建的话，重建出来内容已经到齐，`onChange` 不响，也就不再跟到最下面了（离屏探针抓到过；改动前是跟到最下面的）。
    private var displayedThread: MailThreadSummary? {
        guard let messagesThreadID else { return nil }
        if let loaded = loadedThread(id: messagesThreadID) { return loaded }
        return shownThreadSummary.flatMap { $0.id == messagesThreadID ? $0 : nil }
    }

    /// 右栏此刻显示的邮件：「仅看本封」时只有点开的那一封。
    private var displayedMessages: [MailMessage] {
        guard detailContext == .single, let selectedMessageID else { return messages }
        return messages.filter { $0.messageID == selectedMessageID }
    }

    var body: some View {
        let _ = CollabPerf.note(.windowBody)
        ZStack {
            VisualEffectBackground(material: .underWindowBackground, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                AgentMailTopBar(
                    mcpStatus: feed.mcpStatus,
                    totalUnread: feed.totalUnread,
                    acpSessionCount: feed.acpSessionCount,
                    acpApprovalCount: feed.acpApprovalCount,
                    hasProjects: !feed.projects.isEmpty,
                    toast: toast,
                    mode: $windowMode,
                    search: boardSearch,
                    onRefresh: { refreshAll() },
                    onNewProject: { showNewProjectSheet = true },
                    onReset: { confirmAndResetCollaborationData() },
                    onCopyConfig: { preset in
                        copyConfig(preset)
                    },
                    onCopyOwnerPrompt: {
                        let proj = selectedProject?.project
                        let prompt = store.ownerOrchestratorPrompt(project: proj?.displayName, rootPath: proj?.rootPath)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt, forType: .string)
                        toast.show("已复制 Owner 固定提示词")
                    },
                    onOpenSettings: {
                        store.openAICollaborationSettings()
                    }
                )
                Divider().opacity(0.22)

                if windowMode == .acp {
                    // 整合后的单窗口 ACP 会话视图（左栏项目树 → 多实例，右栏完整 TUI 会话流 + 权限策略 + 模型切换）
                    ACPWorkspaceView(store: store, isEmbeddedInCollabWindow: true)
                } else if feed.projects.isEmpty {
                    AgentMailEmptyStateView(
                        port: feed.mcpPort,
                        status: feed.mcpStatus,
                        onNewProject: { showNewProjectSheet = true },
                        onCopyAntigravity: { copyConfig(.antigravity) },
                        onCopyStdio: { copyConfig(.genericStdio) }
                    )
                } else if windowMode == .board {
                    // 执行驱动的任务看板：信箱与 ACP 实例照常在后台运行，秒切不重建
                    TaskBoardView(
                        store: store,
                        feed: feed,
                        selectedProjectID: $selectedProjectID,
                        search: boardSearch,
                        selectedTaskID: $boardSelectedTaskID,
                        filter: $boardFilter,
                        onOpenRawLogs: { threadID in openRawLogs(threadID: threadID) }
                    )
                } else {
                    mainThreePaneContent
                }
            }
        }
        .frame(minWidth: 880, minHeight: 560)
        .onAppear {
            store.refreshAgentMailSnapshot()
            syncSelectionAndMessages()
            reloadMiddleList()
            if let requestedMode = feed.pendingWindowMode {
                windowMode = requestedMode
                store.pendingMailWindowMode = nil
            }
            // 窗口刚建出来时定位请求可能已经发布：onAppear 与 onChange 两条路总有一条会接住
            if let focus = feed.pendingFocus {
                applyFocus(focus)
            }
            store.setActiveCollabWindowMode(windowMode)
        }
        .onChange(of: windowMode) { _, newMode in
            store.setActiveCollabWindowMode(newMode)
        }
        .onChange(of: feed.pendingWindowMode) { _, requestedMode in
            if let requestedMode {
                windowMode = requestedMode
                store.pendingMailWindowMode = nil
            }
        }
        .onChange(of: feed.pendingFocus) { _, focus in
            if let focus {
                applyFocus(focus)
            }
        }
        .onChange(of: feed.projects) { _, _ in
            syncSelectionAndMessages()
            reloadMiddleList()
        }
        .onChange(of: selectedProjectID) { oldValue, _ in
            selectedThreadID = nil
            selectedMessageID = nil
            isComposingNewThread = false
            if oldValue == nil {
                // 窗口刚打开时选出第一个项目：没有上一个项目留下的状态要清。onAppear 里紧接着处理的定位请求
                // 已经设好了角色筛选（「查看收件箱」），这里再清一次的话，等中栏读回来选中的就是全项目最新的一封、
                // 而不是发给那个角色的
            } else if roleFilter != nil {
                // 角色筛选是按项目的：换了项目就回到「全部角色」（它自己会触发一次中栏重读）
                roleFilter = nil
            } else {
                reloadMiddleList()
            }
            syncSelectionAndMessages()
            prefillDefaultRecipient()
            // 定位请求分两步：切项目的收尾做完，再落到角色上（否则上面会把选中的主题清掉）
            if let pending = pendingFocusAfterProjectSwitch {
                pendingFocusAfterProjectSwitch = nil
                finishFocus(pending)
            }
        }
        .onChange(of: selectedThreadID) { _, _ in
            reloadMessages()
        }
        .onChange(of: roleFilter) { _, _ in
            // 换了筛选的角色或方向，之前翻出来的主题就不属于新条件了
            roleFilteredThreads = []
            hasMoreOlderFilteredThreads = false
            selectedMessageID = nil
            reloadMiddleList()
        }
        .onChange(of: feed.listMode) { _, _ in
            syncSelectionAndMessages()
            reloadMiddleList()
        }
        .onChange(of: messageUnreadOnly) { _, _ in
            reloadMiddleList()
        }
        .sheet(isPresented: $showNewProjectSheet) {
            NewMailProjectSheet(
                onCancel: {
                    showNewProjectSheet = false
                },
                onCreate: { name, rootPath in
                    createProject(name: name, rootPath: rootPath)
                }
            )
        }
        .alert(
            "确认删除项目？",
            isPresented: Binding(
                get: { projectPendingDelete != nil },
                set: { if !$0 { projectPendingDelete = nil } }
            ),
            presenting: projectPendingDelete
        ) { proj in
            Button("取消", role: .cancel) {
                projectPendingDelete = nil
            }
            Button("删除", role: .destructive) {
                deleteProject(proj)
            }
        } message: { proj in
            Text("将永久删除项目「\(proj.displayName)」下的全部角色会话、协作单与时序动态记录，无法撤销。")
        }
    }

    private var mainThreePaneContent: some View {
        HStack(spacing: 0) {
            AgentMailSidebarColumn(
                projects: feed.projects,
                selectedProject: selectedProject,
                focusedRole: focusedRole,
                roleFilter: roleFilter,
                agents: feed.agents,
                appName: { store.mailAppName(forBundleID: $0) },
                // 已经在停靠栏里的应用直接用它的路径取图标，不依赖 LaunchServices 按 Bundle ID 能查到
                appPath: { feed.managedAppPaths[$0] },
                onSelectProject: { projectID in
                    selectedProjectID = projectID
                },
                onRequestDeleteProject: { project in
                    projectPendingDelete = project
                },
                onSelectAllRoles: {
                    setRoleFilter(nil)
                },
                onToggleRoleFilter: { role in
                    // 再点一次同一个角色就取消筛选
                    if roleFilter?.role == role {
                        setRoleFilter(nil)
                    } else {
                        setRoleFilter(MailRoleFilter(role: role, direction: .received))
                    }
                },
                onComposeToRole: { role in
                    startComposing(to: role)
                },
                onShowRoleInbox: { role in
                    showInbox(of: role)
                },
                onActivateRoleApp: { role in
                    if let summary = selectedProject?.roles.first(where: { $0.role == role }) {
                        store.activateApp(forMailRole: summary)
                    }
                },
                onAssignAgent: { role, agentID in
                    assignRole(role, toAgentID: agentID)
                },
                onCopyProjectID: { id in
                    copyToPasteboard(id, toast: "已复制项目 ID：\(id)")
                },
                onCopyProjectPrompt: {
                    let prompt = store.agentOnboardingPrompt(projectID: selectedProject?.id ?? "")
                    if !prompt.isEmpty {
                        copyToPasteboard(prompt, toast: "已复制当前项目的接入提示词")
                    }
                },
                onCopyRolePrompt: { role in
                    let prompt = store.agentOnboardingPrompt(projectID: selectedProject?.id ?? "", role: role)
                    if !prompt.isEmpty {
                        copyToPasteboard(prompt, toast: "已复制 \(role) 的接入提示词")
                    }
                },
                onCopyMCPConfig: { preset in
                    copyConfig(preset)
                },
                onDispatchRole: { role, mode in
                    dispatchRole(role, mode: mode)
                },
                onClearRoleUnread: { role in
                    guard let project = selectedProject else { return }
                    let cleared = (try? store.markAllRoleUnreadDone(projectID: project.id, role: role)) ?? 0
                    if cleared > 0 {
                        toast.show("已清除 \(role) 的 \(cleared) 条待收件动态")
                    }
                },
                ownerCandidates: store.ownerAppCandidates,
                onSelectProjectOwnerApp: { bundleID in
                    guard let project = selectedProject else { return }
                    store.setProjectOwnerApp(projectID: project.id, bundleID: bundleID)
                }
            )
            .frame(width: 236)

            Divider().opacity(0.22)

            AgentMailMiddleColumn(
                viewMode: feed.listModeBinding,
                threadFilter: $threadFilter,
                unreadOnly: $messageUnreadOnly,
                roleFilter: roleFilter,
                onRoleFilterChange: { direction in
                    if let current = roleFilter {
                        setRoleFilter(MailRoleFilter(role: current.role, direction: direction))
                    }
                },
                onClearRoleFilter: {
                    setRoleFilter(nil)
                },
                onNewThread: {
                    startNewThread()
                },
                messageItems: messageItems,
                selectedMessageID: selectedMessageID,
                isMessageListLoading: isLoadingMiddleList,
                onSelectMessage: { item in
                    selectMessage(item)
                },
                onAckMessage: { messageID, status in
                    ackMessage(messageID: messageID, status: status)
                },
                onCopyMessageID: { messageID in
                    copyToPasteboard(messageID, toast: "已复制 message_id")
                },
                threads: filteredThreads,
                selectedThreadID: selectedThread?.id,
                isThreadListLoading: isLoadingMiddleList,
                hasMoreOlderThreads: hasMoreOlderThreads,
                isLoadingOlderThreads: isLoadingOlderThreads,
                onSelectThread: { threadID in
                    isComposingNewThread = false
                    selectedMessageID = nil
                    selectedThreadID = threadID
                },
                onLoadOlderThreads: {
                    loadOlderThreads()
                },
                onToggleResolve: { thread in
                    toggleResolve(thread)
                },
                onMarkAllRead: { threadID in
                    markThreadRead(threadID)
                },
                onCopyThreadID: { threadID in
                    copyToPasteboard(threadID, toast: "已复制协作单 ID")
                },
                onDispatchMessage: { item, mode in
                    dispatchListItem(item, mode: mode)
                }
            )
            .frame(width: 268)

            Divider().opacity(0.22)

            detailPane
        }
    }

    /// 右栏：主题头（点开过单封时多一个 `完整上下文 | 仅看本封` 的切换）、时序流、发信框。
    private var detailPane: some View {
        VStack(spacing: 0) {
            if let activeThread = displayedThread, !isComposingNewThread {
                AgentMailThreadDetailHeader(
                    summary: activeThread,
                    context: $detailContext,
                    showsContextToggle: messages.contains { $0.messageID == selectedMessageID },
                    onToggleResolve: { toggleResolve(activeThread.thread) },
                    onMarkAllRead: { markThreadRead(activeThread.id) },
                    onCopyThreadID: { copyToPasteboard(activeThread.id, toast: "已复制 thread_id") }
                )
                Divider().opacity(0.18)

                AgentMailTimelineView(
                    messages: displayedMessages,
                    threadTitle: activeThread.thread.title,
                    highlightedMessageID: selectedMessageID,
                    scrollTargetMessageID: detailContext == .thread ? selectedMessageID : nil,
                    revealsOnAppear: !hasShownTimeline,
                    followsToBottomOnAppear: openedOnRawLogs,
                    followsWhenAppearing: followWhenTimelineAppears,
                    followNow: followNow,
                    onFollowed: {
                        if followNow != 0 { followNow = 0 }
                        if followWhenTimelineAppears { followWhenTimelineAppears = false }
                    },
                    onAppeared: {
                        if !hasShownTimeline { hasShownTimeline = true }
                        if !isTimelineShown { isTimelineShown = true }
                    },
                    onDisappeared: {
                        if isTimelineShown { isTimelineShown = false }
                    },
                    onAck: { messageID, status in
                        ackMessage(messageID: messageID, status: status)
                    },
                    onQuickReply: { role in
                        composerDraft.toRole = role
                        toast.show("已改为交给 \(role)")
                    },
                    onCopyAttachment: { path in
                        copyToPasteboard(path, toast: "已复制路径")
                    },
                    onDispatch: { message, mode in
                        dispatchMessage(message, mode: mode)
                    }
                )
            } else {
                newThreadPlaceholder
            }

            Divider().opacity(0.22)

            AgentMailComposerView(
                draft: composerDraft,
                bodyText: composerBody,
                project: selectedProject,
                activeThread: isComposingNewThread ? nil : selectedThread?.thread,
                isNewThread: $isComposingNewThread,
                onSend: { sendCurrentMail() }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var newThreadPlaceholder: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "envelope.open.badge.clock")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text(isComposingNewThread ? "正在发起协作" : "选择左侧协作单查看完整时序，或在下方发起新协作")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            if let proj = selectedProject {
                Text("当前项目：\(proj.project.displayName)（\(proj.project.id)）")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions

    private func refreshAll() {
        olderThreadsByProject.removeAll()
        hasMoreOlderThreadsByProject.removeAll()
        store.refreshAgentMailSnapshot {
            reloadMessages()
        }
        toast.show("已刷新协作台数据")
    }

    private func loadOlderThreads() {
        guard !isLoadingOlderThreads,
              let project = selectedProject,
              let lastThread = displayedThreads.last?.thread else { return }
        let projectID = project.id
        isLoadingOlderThreads = true
        if let filter = roleFilter {
            // 按角色筛选时列表是另查的，更早的主题接着它往下翻
            store.fetchOlderMailThreads(
                projectID: projectID, before: lastThread, limit: 30, role: filter.role, direction: filter.direction
            ) { older, hasMore in
                isLoadingOlderThreads = false
                guard projectID == selectedProject?.id, roleFilter == filter else { return }
                let knownIDs = Set(roleFilteredThreads.map(\.id))
                let fresh = older.filter { !knownIDs.contains($0.id) }
                roleFilteredThreads.append(contentsOf: fresh)
                hasMoreOlderFilteredThreads = hasMore && !fresh.isEmpty
            }
            return
        }
        store.fetchOlderMailThreads(projectID: projectID, before: lastThread, limit: 30) { older, hasMore in
            isLoadingOlderThreads = false
            var existing = olderThreadsByProject[projectID] ?? []
            let knownIDs = Set(existing.map(\.id)).union(project.recentThreads.map(\.id))
            let fresh = older.filter { !knownIDs.contains($0.id) }
            existing.append(contentsOf: fresh)
            olderThreadsByProject[projectID] = existing
            hasMoreOlderThreadsByProject[projectID] = hasMore && !fresh.isEmpty
        }
    }

    private func syncSelectionAndMessages() {
        if let currentPID = selectedProjectID,
           !feed.projects.contains(where: { $0.id == currentPID }) {
            selectedProjectID = feed.projects.first?.id
        } else if selectedProjectID == nil {
            selectedProjectID = feed.projects.first?.id
        }

        if selectedProject != nil {
            if let currentTID = selectedThreadID {
                // 点开的单封所在的主题可能不在已加载的主题列表里（older），只要单独取到过概要就还算选着
                if loadedThread(id: currentTID) == nil {
                    selectedThreadID = filteredThreads.first?.id
                    selectedMessageID = nil
                }
            } else if !isComposingNewThread {
                selectedThreadID = allLoadedThreads.first?.id
            }
        } else {
            selectedThreadID = nil
            selectedMessageID = nil
        }

        refreshExtraThreadSummaries()

        if composerDraft.toRole.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            prefillDefaultRecipient()
        }
        reloadMessages()
    }

    /// 快照刷新后，补取的那几条主题概要跟着更新（封数、未读数会变）；已经进了已加载列表的就不再单独存。
    private func refreshExtraThreadSummaries() {
        guard let projectID = selectedProject?.id, !extraThreadSummaries.isEmpty else { return }
        extraSummariesGeneration += 1
        let generation = extraSummariesGeneration
        // 已经进了已加载列表的用列表里那一份，不再单独存
        let refreshing = extraThreadSummaries.keys.filter { threadID in !allLoadedThreads.contains { $0.id == threadID } }
        guard !refreshing.isEmpty else { return }
        store.loadMailThreadSummaries(projectID: projectID, threadIDs: refreshing) { summaries in
            guard generation == extraSummariesGeneration else { return }
            // 只换这次去读的那几条：读的这一小会儿里新补进来的（见 `rememberThread`）留着
            var updated = extraThreadSummaries.filter { threadID, _ in !refreshing.contains(threadID) }
            updated.merge(summaries) { _, fresh in fresh }
            if extraThreadSummaries != updated { extraThreadSummaries = updated }
        }
    }

    /// 右栏的邮件放到后台去读（以前在主线程上同步读）。回来的结果和现在一样就不动界面。
    private func reloadMessages() {
        messagesGeneration += 1
        let generation = messagesGeneration
        guard let threadID = selectedThread?.id ?? selectedThreadID else {
            if !messages.isEmpty { messages = [] }
            if messagesThreadID != nil { messagesThreadID = nil }
            return
        }
        CollabPerf.note(.mailReloadMessages)
        store.loadMailMessages(threadID: threadID) { fetched in
            guard generation == messagesGeneration else { return }
            if messages != fetched {
                messages = fetched
                CollabPerf.note(.mailMessagesApplied)
            }
            if messagesThreadID != threadID {
                messagesThreadID = threadID
                if let summary = loadedThread(id: threadID) { shownThreadSummary = summary }
            }
        }
    }

    // MARK: - 中栏：单封 / 主题双视图与角色筛选

    /// 重读中栏的列表。「主题」视图不筛选角色时列表直接来自项目快照，不用查。
    private func reloadMiddleList() {
        guard let projectID = selectedProject?.id else {
            messageItems = []
            roleFilteredThreads = []
            isLoadingMiddleList = false
            return
        }
        middleListGeneration += 1
        let generation = middleListGeneration
        let role = roleFilter?.role
        let direction = roleFilter?.direction ?? .received
        let unreadOnly = messageUnreadOnly

        switch feed.listMode {
        case .messages:
            // 列表里已经有内容时不动「读取中」：它只在列表为空时才有东西可显示，而每动一次整扇窗口都要重算一遍
            if messageItems.isEmpty, !isLoadingMiddleList { isLoadingMiddleList = true }
            store.fetchMailMessageList(projectID: projectID, role: role, direction: direction, unreadOnly: unreadOnly) { items in
                guard generation == middleListGeneration, projectID == selectedProject?.id else { return }
                // 读回来的和现在一样就不动界面：每赋一次值整扇窗口都要重算
                if messageItems != items {
                    messageItems = items
                    CollabPerf.note(.mailItemsApplied)
                }
                if isLoadingMiddleList { isLoadingMiddleList = false }
                finishPendingInbox(items: items, threads: nil)
            }
        case .threads:
            guard let role else {
                if isLoadingMiddleList { isLoadingMiddleList = false }
                finishPendingInbox(items: nil, threads: filteredThreads)
                return
            }
            if filteredThreads.isEmpty, !isLoadingMiddleList { isLoadingMiddleList = true }
            store.fetchFilteredMailThreads(projectID: projectID, role: role, direction: direction) { fresh in
                guard generation == middleListGeneration, projectID == selectedProject?.id else { return }
                mergeFilteredThreads(fresh)
                if isLoadingMiddleList { isLoadingMiddleList = false }
                finishPendingInbox(items: nil, threads: filteredThreads)
            }
        }
    }

    /// 把新取到的第一页与已经翻出来的更早主题合并。顺序跟存储层一致：更新时间新的在前。
    private func mergeFilteredThreads(_ fresh: [MailThreadSummary]) {
        var seen = Set(fresh.map(\.id))
        var combined = fresh
        for item in roleFilteredThreads where !seen.contains(item.id) {
            seen.insert(item.id)
            combined.append(item)
        }
        combined.sort { lhs, rhs in
            let left = lhs.thread
            let right = rhs.thread
            if left.updatedAt != right.updatedAt { return left.updatedAt > right.updatedAt }
            if left.createdAt != right.createdAt { return left.createdAt > right.createdAt }
            return left.threadID > right.threadID
        }
        if roleFilteredThreads != combined {
            roleFilteredThreads = combined
            CollabPerf.note(.mailItemsApplied)
        }
    }

    /// 改角色筛选。值没变时（比如对同一个角色再点一次「查看收件箱」）`onChange` 不会响，得自己重读一遍。
    private func setRoleFilter(_ filter: MailRoleFilter?) {
        if roleFilter == filter {
            reloadMiddleList()
        } else {
            roleFilter = filter
        }
    }

    private func assignRole(_ role: String, toAgentID agentID: String?) {
        guard let project = selectedProject else { return }
        do {
            try store.assignRoleAgent(projectID: project.id, role: role, agentID: agentID)
            if let agentID {
                let name = feed.agents.first(where: { $0.agentID == agentID })?.displayName ?? agentID
                toast.show("已为 \(role) 分配物理 Agent：\(name)")
            } else {
                toast.show("已取消 \(role) 的 Agent 分配")
            }
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    /// 「查看收件箱」的收尾：中栏按「发给这个角色」读完之后，落到最新的一封未读（没有未读就是最新的一封 / 一条主题）。
    private func finishPendingInbox(items: [MailMessageListItem]?, threads: [MailThreadSummary]?) {
        guard let role = pendingInboxRole else { return }
        pendingInboxRole = nil
        switch feed.listMode {
        case .messages:
            guard let items else { return }
            if let item = items.first(where: { $0.status == .unread }) ?? items.first {
                selectMessage(item)
            } else {
                toast.show("没有交给 \(role) 的协作")
            }
        case .threads:
            guard let threads else { return }
            if let thread = threads.first(where: { $0.unreadCount > 0 }) ?? threads.first {
                isComposingNewThread = false
                selectedMessageID = nil
                selectedThreadID = thread.id
                // 右栏跟到这条主题的最新一封。时序流在屏幕上、正显示着这条主题（内容不会再换）：让它现在就滚；
                // 它这会儿不在屏幕上（刚读到邮件、还没画出来，或者刚才在看板 / 写新主题），或者显示着别的主题：等它出现时补，
                // 或者等新内容到了自己跟——见那两个状态的说明。
                if isTimelineShown, displayedThread?.id == thread.id {
                    followNow += 1
                } else {
                    followWhenTimelineAppears = true
                }
                toast.show("已定位到交给 \(role) 的协作")
            } else {
                toast.show("没有交给 \(role) 的协作")
            }
        }
    }

    /// 点开「单封」列表里的一封：右栏切到它所在的主题、滚到这封并高亮；回复框的收件人默认设成它的发件人
    /// （发件人正好是自己填的那个角色时，设成这封的收件人）。
    private func selectMessage(_ item: MailMessageListItem) {
        selectedMessageID = item.messageID
        isComposingNewThread = false
        composerDraft.toRole = (item.fromRole == composerDraft.fromRole) ? item.toRole : item.fromRole
        if loadedThread(id: item.threadID) != nil {
            selectedThreadID = item.threadID
            return
        }
        // 这封邮件所在的主题不在已加载的主题列表里：先把它的概要读回来给右栏的标题用，再选中它
        // （概要还没到就选中，这一拍里它会被人当成「已经不在了」而落回第一条）。读的这一小会儿里又点开了别的，这次就不算。
        store.loadMailThreadSummaries(projectID: item.projectID, threadIDs: [item.threadID]) { summaries in
            guard selectedMessageID == item.messageID else { return }
            if let summary = summaries[item.threadID] {
                extraThreadSummaries[item.threadID] = summary
            }
            selectedThreadID = item.threadID
        }
    }

    private func startNewThread() {
        isComposingNewThread = true
        composerDraft.subject = ""
        composerDraft.errorMessage = nil
        prefillDefaultRecipient()
    }

    // MARK: - 定位（来自停靠栏应用图标 / 速览浮层 / 左栏右键菜单）

    /// 处理发来的定位请求：选中项目并落到那个角色上。
    private func applyFocus(_ focus: MailFocusRequest) {
        // 已处理，清掉：免得以后某次 onAppear 又用一遍
        store.requestMailFocus(nil)
        guard feed.projects.contains(where: { $0.id == focus.projectID }) else { return }
        if selectedProjectID != focus.projectID {
            // 切项目会触发 onChange(of: selectedProjectID)，它会把选中的主题清空：等它收尾再落到角色上
            pendingFocusAfterProjectSwitch = focus
            selectedProjectID = focus.projectID
        } else {
            finishFocus(focus)
        }
    }

    private func finishFocus(_ focus: MailFocusRequest) {
        // 收件箱 / 发信都在信箱里；看板是第一屏
        windowMode = focus.intent == .board ? .board : .rawLogs
        switch focus.intent {
        case .compose:
            startComposing(to: focus.role)
        case .inbox:
            showInbox(of: focus.role)
        case .board:
            break
        }
    }

    /// 看板的日志栏 / Intervene 跳过来：切到 Raw Logs，落到这个任务的协作单上（主题不在已加载的列表里就单独取一条概要）。
    private func openRawLogs(threadID: String?) {
        windowMode = .rawLogs
        guard let threadID, let project = selectedProject else { return }
        if loadedThread(id: threadID) != nil {
            revealThread(threadID)
            return
        }
        // 主题不在已加载的列表里：先把概要读回来，再落到它上面
        store.loadMailThreadSummaries(projectID: project.id, threadIDs: [threadID]) { summaries in
            guard project.id == selectedProject?.id else { return }
            if let summary = summaries[threadID] {
                extraThreadSummaries[threadID] = summary
            }
            guard loadedThread(id: threadID) != nil else { return }
            revealThread(threadID)
        }
    }

    private func revealThread(_ threadID: String) {
        // 按角色筛选时这个主题可能不在中栏列表里，选不中
        if roleFilter != nil {
            roleFilter = nil
        } else if feed.listMode == .messages {
            // 「单封」视图：列表里要是有这个主题的邮件，直接落到最新的一封上
            if let item = messageItems.first(where: { $0.threadID == threadID }) {
                selectMessage(item)
                return
            }
        }
        isComposingNewThread = false
        selectedMessageID = nil
        selectedThreadID = threadID
    }

    /// 给某个角色写新主题：收件人预填，左栏里高亮它。
    private func startComposing(to role: String) {
        focusedRole = role
        isComposingNewThread = true
        composerDraft.subject = ""
        composerDraft.errorMessage = nil
        composerDraft.toRole = role
        toast.show("正在向 \(role) 发起协作")
    }

    /// 落到某个角色的收件箱：中栏按「发给这个角色」筛选，读完后选中最新的未读（见 `finishPendingInbox`）。
    private func showInbox(of role: String) {
        focusedRole = role
        threadFilter = .all
        messageUnreadOnly = false
        composerDraft.toRole = role
        pendingInboxRole = role
        setRoleFilter(MailRoleFilter(role: role, direction: .received))
    }

    // MARK: - 去处理

    private func dispatchMessage(_ message: MailMessage, mode: MailDispatchMode) {
        dispatch(
            target: .message(subject: message.subject, threadID: message.threadID, messageID: message.messageID),
            toRole: message.toRole,
            mode: mode
        )
    }

    private func dispatchListItem(_ item: MailMessageListItem, mode: MailDispatchMode) {
        dispatch(
            target: .message(subject: item.subject, threadID: item.threadID, messageID: item.messageID),
            toRole: item.toRole,
            mode: mode
        )
    }

    private func dispatchRole(_ role: String, mode: MailDispatchMode) {
        guard let summary = selectedProject?.roles.first(where: { $0.role == role }) else { return }
        dispatch(target: .roleUnread(unreadCount: summary.unreadCount), toRole: role, mode: mode)
    }

    /// 「去处理」：切到收件角色关联的 App，把处理指令填进输入框。结果用屏幕顶部的提示条告知——
    /// 目标 App 会被切到前台，窗口里自己的提示条这时看不到。
    private func dispatch(target: MailDispatchTarget, toRole: String, mode: MailDispatchMode) {
        guard let project = selectedProject,
              let request = store.makeMailDispatchRequest(projectID: project.id, role: toRole, target: target) else {
            toast.show("项目里没有「\(toRole)」这个角色")
            return
        }
        store.dispatchMail(request, mode: mode)
    }

    private func prefillDefaultRecipient() {
        guard let project = selectedProject else { return }
        if let firstNonOwner = project.roles.first(where: { $0.role != "owner" }) {
            composerDraft.toRole = firstNonOwner.role
        } else if let firstRole = project.roles.first {
            composerDraft.toRole = firstRole.role
        } else {
            composerDraft.toRole = "developer"
        }
    }

    private func sendCurrentMail() {
        composerDraft.errorMessage = nil
        guard let project = selectedProject else {
            composerDraft.errorMessage = "请先创建或选择一个项目"
            return
        }

        let cleanFrom = composerDraft.fromRole.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTo = composerDraft.toRole.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = composerBody.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeThread = isComposingNewThread ? nil : selectedThread?.thread

        let effectiveSubject: String
        if let thread = activeThread {
            let custom = composerDraft.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            effectiveSubject = custom.isEmpty ? "Re: \(thread.title)" : custom
        } else {
            effectiveSubject = composerDraft.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard !cleanFrom.isEmpty else {
            composerDraft.errorMessage = "请填写发起角色（默认 owner）"
            return
        }
        guard !cleanTo.isEmpty else {
            composerDraft.errorMessage = "请填写交给的角色（如 developer / reviewer / self）"
            return
        }
        guard !effectiveSubject.isEmpty else {
            composerDraft.errorMessage = "发起协作请填写标题"
            return
        }
        guard !cleanBody.isEmpty else {
            composerDraft.errorMessage = "请填写内容"
            return
        }

        let files = composerDraft.attachments
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        do {
            let result = try store.sendOwnerMail(
                project: project.project.id,
                fromRole: cleanFrom,
                toRole: cleanTo,
                subject: effectiveSubject,
                body: cleanBody,
                threadID: activeThread?.threadID,
                files: files.isEmpty ? nil : files
            )
            composerBody.text = ""
            composerDraft.subject = ""
            composerDraft.attachments = ""
            isComposingNewThread = false
            // 新发的这一封到了主题最下面：右栏跟过去，不再停在之前点开的那一封上
            selectedMessageID = nil
            selectedThreadID = result.thread.threadID
            reloadMessages()
            store.refreshAgentMailSnapshot {
                selectedThreadID = result.thread.threadID
                reloadMessages()
            }
            toast.show("已发送给 \(result.message.toRole)")
        } catch {
            composerDraft.errorMessage = error.localizedDescription
        }
    }

    private func ackMessage(messageID: String, status: MailMessageStatus) {
        do {
            try store.ackMail(messageID: messageID, status: status)
            reloadMessages()
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    private func toggleResolve(_ thread: MailThread) {
        do {
            let nextResolved = (thread.status == .open)
            try store.resolveMailThread(threadID: thread.threadID, resolved: nextResolved)
            reloadMessages()
            toast.show(nextResolved ? "协作单已标记完成" : "协作单已重新打开")
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    private func markThreadRead(_ threadID: String) {
        do {
            try store.markMailThreadAllRead(threadID: threadID)
            reloadMessages()
            toast.show("协作单里的待处理动态已全部接手")
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    private func createProject(name rawName: String, rootPath: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let created = try store.createMailProject(name: trimmed, rootPath: rootPath)
            let appliedTemplate = try? store.applyRoleTemplate(
                project: created.displayName,
                rootPath: rootPath.isEmpty ? nil : rootPath,
                templateID: "default"
            )
            showNewProjectSheet = false
            store.refreshAgentMailSnapshot {
                selectedProjectID = created.id
                isComposingNewThread = true
            }
            if appliedTemplate != nil {
                toast.show("已创建项目：\(created.displayName)（已自动套用默认角色模板）")
            } else {
                toast.show("已创建项目：\(created.displayName)")
            }
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    private func deleteProject(_ project: MailProject) {
        projectPendingDelete = nil
        do {
            try store.deleteMailProject(projectID: project.id)
            if selectedProjectID == project.id {
                selectedProjectID = feed.projects.first?.id
                selectedThreadID = nil
                selectedMessageID = nil
            }
            reloadMessages()
            toast.show("已删除项目：\(project.displayName)")
        } catch {
            toast.show(error.localizedDescription)
        }
    }

    private func confirmAndResetCollaborationData() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "重置协作台数据？"
        alert.informativeText = "仅清空 StageBar 内的所有项目、虚拟角色、任务、执行历史与协作单数据（保留物理 Agent 池，并自动留存重置前快照），不会删除本地代码目录。\n\n提示：后续如有 Agent 调用 register_session，会自动重新创建对应项目。"
        // 默认按钮放「取消」，防止用户误按回车直接触发清空
        alert.addButton(withTitle: "取消")
        let confirmButton = alert.addButton(withTitle: "确认重置")
        confirmButton.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        store.resetCollaborationData { result in
            switch result {
            case .success(let summary):
                selectedProjectID = nil
                selectedThreadID = nil
                selectedMessageID = nil
                boardSelectedTaskID = nil
                messages = []
                messagesThreadID = nil
                shownThreadSummary = nil
                olderThreadsByProject = [:]
                hasMoreOlderThreadsByProject = [:]
                roleFilter = nil
                roleFilteredThreads = []
                hasMoreOlderFilteredThreads = false
                messageItems = []
                extraThreadSummaries = [:]
                focusedRole = nil
                isComposingNewThread = false
                boardSearch.text = ""
                if let snap = summary.snapshotURL {
                    let displayPath = (snap.path as NSString).abbreviatingWithTildeInPath
                    toast.show("已重置协作台（快照已存至 \(displayPath)）")
                } else {
                    toast.show("已重置协作台（清空 \(summary.deletedProjects) 个项目，保留 \(summary.preservedAgents) 个 Agent）")
                }
            case .failure(let error):
                let msg = (error as? AgentCollaborationError)?.message ?? error.localizedDescription
                toast.show("重置失败：\(msg)")
            }
        }
    }

    private func copyConfig(_ preset: AgentMCPClientPreset) {
        let snippet = store.mcpConfigSnippet(for: preset)
        copyToPasteboard(snippet, toast: "已复制 \(preset.rawValue) MCP 配置")
    }

    private func copyToPasteboard(_ text: String, toast message: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        toast.show(message)
    }

}

// MARK: - Top Header Bar

// 协作台的几块视图（顶栏、左栏、中栏、右栏、卡片、写信框）都比数据、不比回调（写法见各自下面的 `==`）：
// 窗口重算一遍时，数据没变的那一块整块跳过，连排版都不重做。回调每次都是新的闭包，比进去就永远「变了」。
// 回调里用到的都是窗口的状态（`@State` / `@StateObject`，拿到的是同一份存储）和引用，它们变了会体现在数据上。
// 自己带状态的视图（`@State` / `@ObservedObject` / `@Binding`）照旧由那份状态直接驱动，不靠这里的比较。

private struct AgentMailTopBar: View, Equatable {
    /// 状态胶囊和待处理数是值：外面那层只在它们变了的时候才重算到这里。
    let mcpStatus: AgentMCPServerStatus
    let totalUnread: Int
    let acpSessionCount: Int
    let acpApprovalCount: Int
    let hasProjects: Bool
    @ObservedObject var toast: CollabToast
    /// 任务看板 / ACP 会话 / 协作信箱。
    @Binding var mode: MailWindowMode
    /// 搜索框自己观察它，敲字时只有搜索框重算。
    let search: TaskBoardSearchModel
    let onRefresh: () -> Void
    let onNewProject: () -> Void
    let onReset: () -> Void
    let onCopyConfig: (AgentMCPClientPreset) -> Void
    let onCopyOwnerPrompt: () -> Void
    let onOpenSettings: () -> Void

    private var statusColor: Color {
        switch mcpStatus {
        case .running: return Color.statusGreen
        case .starting: return Color.statusOrange
        case .stopped: return .secondary
        case .failed: return Color.statusRed
        }
    }

    private var compactStatusLabel: String {
        switch mcpStatus {
        case .running(let port): return "MCP :\(port)"
        case .starting: return "MCP 启动中"
        case .stopped: return "MCP 已停"
        case .failed: return "MCP 异常"
        }
    }

    var body: some View {
        let _ = CollabPerf.note(.topBarBody)
        HStack(spacing: 8) {
            Spacer().frame(width: 72)

            HStack(spacing: 7) {
                StageBarBrandMark(size: 16)
                Text("协作台")
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)

                compactStatusCapsule
            }

            Spacer(minLength: 8)

            modeToggleButton

            Spacer(minLength: 8)

            if let message = toast.message {
                Text(message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.statusGreen)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.statusGreen.opacity(0.14))
                    .clipShape(Capsule())
                    .lineLimit(1)
                    .transition(.opacity)
            }

            if mode == .board {
                TaskBoardSearchField(search: search)
            }

            Button(action: onNewProject) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 24)
                    .background(Color.primary.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("新建协作项目")

            Button(action: onRefresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 24)
                    .background(Color.primary.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("刷新项目与协作动态")

            Menu {
                Button("复制 Owner 启动提示词", action: onCopyOwnerPrompt)
                Menu("复制客户端 MCP 配置") {
                    ForEach(AgentMCPClientPreset.allCases) { preset in
                        Button("复制 \(preset.rawValue) 配置") {
                            onCopyConfig(preset)
                        }
                    }
                }
                Divider()
                Button("AI 协作与 Agent Pool 设置…", action: onOpenSettings)
                Divider()
                Button("重置协作台数据…", role: .destructive, action: onReset)
                    .disabled(!hasProjects)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 24)
                    .background(Color.primary.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("更多协作台操作（MCP 配置 / Agent Pool 设置 / 重置数据）")
            .padding(.trailing, 12)
        }
        .frame(height: 46)
        .background(Color.contrastInk(0.14))
    }

    static func == (lhs: AgentMailTopBar, rhs: AgentMailTopBar) -> Bool {
        lhs.mcpStatus == rhs.mcpStatus && lhs.totalUnread == rhs.totalUnread
            && lhs.acpSessionCount == rhs.acpSessionCount && lhs.acpApprovalCount == rhs.acpApprovalCount
            && lhs.hasProjects == rhs.hasProjects && lhs.mode == rhs.mode
            && lhs.toast === rhs.toast && lhs.search === rhs.search
    }

    private var compactStatusCapsule: some View {
        HStack(spacing: 4.5) {
            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
            Text(compactStatusLabel)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.06))
        .clipShape(Capsule())
        .help("本地协作台 MCP 服务：\(mcpStatus.shortLabel)")
    }

    /// 统一协作台三视图切换器：任务看板 | ACP 会话（带实时运行中计数与待审批提示） | 协作信箱（带待收件角标）。
    private var modeToggleButton: some View {
        HStack(spacing: 3) {
            topModeTab(.board, title: "任务看板", icon: "square.grid.2x2")
            topModeTab(
                .acp,
                title: acpSessionCount > 0 ? "ACP 会话 · \(acpSessionCount)" : "ACP 会话",
                icon: "terminal.fill",
                badgeText: acpApprovalCount > 0 ? "待审批 \(acpApprovalCount)" : nil,
                badgeColor: Color.statusOrange
            )
            topModeTab(
                .rawLogs,
                title: "协作信箱",
                icon: "tray.full.fill",
                badgeText: totalUnread > 0 ? "\(totalUnread)" : nil,
                badgeColor: Color.statusRed
            )
        }
        .padding(3)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
        )
    }

    private func topModeTab(
        _ target: MailWindowMode,
        title: String,
        icon: String,
        badgeText: String? = nil,
        badgeColor: Color = Color.statusOrange
    ) -> some View {
        let isSelected = mode == target
        return Button {
            mode = target
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                if let badgeText {
                    Text(badgeText)
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.unreadBadgeText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(badgeColor, in: Capsule())
                }
            }
            .foregroundStyle(isSelected ? Color.onAccent : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                isSelected ? Color.accentFill(0.94) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 看板的搜索框。自己观察搜索词：敲字时只有它和中栏的任务列表重算，顶栏的其余部分和右栏都不动。
private struct TaskBoardSearchField: View {
    @ObservedObject var search: TaskBoardSearchModel

    var body: some View {
        let _ = CollabPerf.note(.searchFieldBody)
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
            TextField("搜索任务…", text: $search.text)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
                .frame(width: 132)
                .accessibilityLabel("搜索任务")
            if !search.text.isEmpty {
                Button {
                    search.text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .fixedSize()
    }
}

// MARK: - Left Column: Projects & Registered Roles

private struct AgentMailSidebarColumn: View, Equatable {
    let projects: [MailProjectSummary]
    let selectedProject: MailProjectSummary?
    /// 定位请求落到的角色：在「协作角色」里高亮。
    let focusedRole: String?
    /// 中栏正按哪个角色筛选；nil 是「全部角色」。
    let roleFilter: MailRoleFilter?
    /// 全局物理 Agent 池（统一选型用）。
    let agents: [AgentRecord]
    /// Bundle ID → 应用名；找不到时原样显示 Bundle ID。
    let appName: (String) -> String?
    /// Bundle ID → 受管应用在停靠栏里的路径（取图标用），没有就按 Bundle ID 找。
    let appPath: (String) -> String?
    let onSelectProject: (String) -> Void
    let onRequestDeleteProject: (MailProject) -> Void
    let onSelectAllRoles: () -> Void
    let onToggleRoleFilter: (String) -> Void
    let onComposeToRole: (String) -> Void
    let onShowRoleInbox: (String) -> Void
    let onActivateRoleApp: (String) -> Void
    /// 从统一 Agent Pool 为角色分配或取消物理 Agent（`nil` = 取消分配）。
    let onAssignAgent: (String, String?) -> Void
    let onCopyProjectID: (String) -> Void
    let onCopyProjectPrompt: () -> Void
    let onCopyRolePrompt: (String) -> Void
    let onCopyMCPConfig: (AgentMCPClientPreset) -> Void
    /// 右键「去收件 / 去处理」。
    var onDispatchRole: ((String, MailDispatchMode) -> Void)? = nil
    var onClearRoleUnread: ((String) -> Void)? = nil
    var ownerCandidates: [MailBindingCandidate] = []
    var onSelectProjectOwnerApp: ((String?) -> Void)? = nil

    /// 角色列表内容的高度（由列表内容的 `GeometryReader` 量出来）。
    @State private var roleListContentHeight: CGFloat = 0

    /// 角色列表最多这么高：最上面「全部角色」一行，加上 4 个角色行完整可见，第 5 行露出角色名与活跃状态两行（看得出下面还有）。
    /// 实测「全部角色」23pt、角色行 53pt、行距 5pt：4 个角色行到 255pt，第 5 行从 260pt 开始。
    /// 不取整行的边界，免得下一行只露一条细边。
    private static let roleListMaxHeight: CGFloat = 296

    /// 列表最上面「全部角色」那一行的高度（实测）。只在第一帧还没量到内容高度时用来估列表高度。
    private static let allRolesRowHeight: CGFloat = 23

    /// 列表高度 = 内容高度，封顶 `roleListMaxHeight`。第一帧还没量到内容高度时按行数估一个值，免得从 0 跳一下。
    private func roleListHeight(roleCount: Int) -> CGFloat {
        let measured = roleListContentHeight
        let estimated = Self.allRolesRowHeight + 5 + CGFloat(roleCount) * 53 + CGFloat(max(roleCount - 1, 0)) * 5 + 6
        return min(measured > 0 ? measured : estimated, Self.roleListMaxHeight)
    }

    var body: some View {
        let _ = CollabPerf.note(.sidebarBody)
        VStack(spacing: 0) {
            projectHeader
            projectList
            Divider().opacity(0.20)
            collaborationSection
        }
        .background(Color.contrastInk(0.08))
    }

    // MARK: 项目

    private var projectHeader: some View {
        HStack {
            Text("项目")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Text("\(projects.count)")
                .font(.system(size: 10, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var projectList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 4) {
                ForEach(projects) { item in
                    let isSelected = (item.id == selectedProject?.id)
                    Button {
                        onSelectProject(item.id)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: isSelected ? "folder.fill" : "folder")
                                .font(.system(size: 12))
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(item.project.displayName)
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text("\(item.openThreadCount) 进行中 · \(item.roles.count) 角色")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            if item.unreadCount > 0 {
                                UnreadMailBadge(count: item.unreadCount)
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.03))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(isSelected ? Color.accentColor.opacity(0.45) : .clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("复制项目 ID（\(item.project.id)）") {
                            onCopyProjectID(item.project.id)
                        }
                        Divider()
                        Button("删除项目…", role: .destructive) {
                            onRequestDeleteProject(item.project)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
    }

    // MARK: 协作角色（选中项目后常驻）

    private var collaborationSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("协作角色")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let roles = selectedProject?.roles {
                    Text("\(roles.count)")
                        .font(.system(size: 10, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 9)

            if let project = selectedProject {
                projectFacts(project)
            }

            if let roles = selectedProject?.roles, !roles.isEmpty {
                // 用 VStack 而不是 LazyVStack：惰性容器对还没实例化的行按估计算高度，量出来的列表高度会偏几 pt，
                // 最下面一行就被裁掉一条（实测同一份数据一次 233pt、一次 223pt）。角色最多几十个，用不着惰性。
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 5) {
                        MailAllRolesRow(
                            isSelected: roleFilter == nil,
                            messageCount: selectedProject?.totalMessageCount ?? 0,
                            unreadCount: selectedProject?.unreadCount ?? 0,
                            onSelect: onSelectAllRoles
                        )
                        ForEach(roles) { role in
                            MailRoleRow(
                                role: role,
                                isFocused: role.role == focusedRole,
                                isFiltered: roleFilter?.role == role.role,
                                agents: agents,
                                appName: appName,
                                appPath: appPath,
                                onToggleFilter: { onToggleRoleFilter(role.role) },
                                onCompose: { onComposeToRole(role.role) },
                                onShowInbox: { onShowRoleInbox(role.role) },
                                onActivateApp: { onActivateRoleApp(role.role) },
                                onAssignAgent: { onAssignAgent(role.role, $0) },
                                onCopyPrompt: { onCopyRolePrompt(role.role) },
                                onDispatch: onDispatchRole.map { handle in { mode in handle(role.role, mode) } },
                                onClearUnread: onClearRoleUnread.map { handle in { handle(role.role) } },
                                ownerCandidates: role.role == "owner" ? ownerCandidates : [],
                                onSelectOwnerApp: role.role == "owner" ? onSelectProjectOwnerApp : nil
                            )
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: RoleListHeightKey.self, value: proxy.size.height)
                        }
                    }
                }
                // 高度写死而不是 `maxHeight`：两个 ScrollView 同处一个 VStack 时会把高度对半分，
                // 结果项目列表空着一大块、角色列表却要滚动（实测 291pt / 203pt）
                .frame(height: roleListHeight(roleCount: roles.count))
                .onPreferenceChange(RoleListHeightKey.self) { roleListContentHeight = $0 }
            } else {
                Text("尚无已注册角色，Agent 调用 register_session 后将自动出现在此。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }

            quickEntries
        }
    }

    /// 项目的会话信息：根目录、会话数、未结单主题数。
    private func projectFacts(_ project: MailProjectSummary) -> some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("根目录")
                    .foregroundStyle(.tertiary)
                Text(project.project.rootPath.map(abbreviated) ?? "（未设置）")
                    .font(.system(size: 9, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Text("\(project.roles.reduce(0) { $0 + $1.sessionCount }) 个会话")
                Text("\(project.openThreadCount) 个进行中的协作单")
            }
        }
        .font(.system(size: 9.5))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 7)
    }

    private func abbreviated(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    private var quickEntries: some View {
        HStack(spacing: 12) {
            // macOS 没有 link 样式的 Menu：用无边框按钮样式，标签染成与「复制接入提示词」一样的链接色
            Menu {
                ForEach(AgentMCPClientPreset.allCases) { preset in
                    Button(preset.rawValue) {
                        onCopyMCPConfig(preset)
                    }
                }
            } label: {
                Text("复制 MCP 配置")
                    .foregroundStyle(Color.accentColor)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .fixedSize()
            Button("复制接入提示词", action: onCopyProjectPrompt)
            .buttonStyle(.link)
            .fixedSize()
            Spacer(minLength: 0)
        }
        .font(.system(size: 10))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    static func == (lhs: AgentMailSidebarColumn, rhs: AgentMailSidebarColumn) -> Bool {
        lhs.projects == rhs.projects && lhs.selectedProject == rhs.selectedProject && lhs.focusedRole == rhs.focusedRole
            && lhs.roleFilter == rhs.roleFilter && lhs.agents == rhs.agents
    }
}

/// 角色列表内容的高度：向上传给左栏，由它决定列表（封顶前）该多高。
private struct RoleListHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// 「协作角色」区里的一行：角色 · Agent、活跃状态与心跳、关联的 App、未读数。
/// 上面两行点一下是「按这个角色筛选中栏」（再点一次取消）；最下面一行是「关联到 App」的菜单。
/// 这两处各自是独立的控件，不把菜单套进按钮里，点击命中才不会叠在一起。
private struct MailRoleRow: View, Equatable {
    let role: MailRoleSummary
    let isFocused: Bool
    /// 中栏正按这个角色筛选。
    let isFiltered: Bool
    let agents: [AgentRecord]
    let appName: (String) -> String?
    let appPath: (String) -> String?
    let onToggleFilter: () -> Void
    let onCompose: () -> Void
    let onShowInbox: () -> Void
    let onActivateApp: () -> Void
    let onAssignAgent: (String?) -> Void
    let onCopyPrompt: () -> Void
    var onDispatch: ((MailDispatchMode) -> Void)? = nil
    var onClearUnread: (() -> Void)? = nil
    var ownerCandidates: [MailBindingCandidate] = []
    var onSelectOwnerApp: ((String?) -> Void)? = nil

    private var isOwnerRole: Bool { role.role == "owner" }

    private var isHighlighted: Bool {
        isFocused || isFiltered
    }

    var body: some View {
        let _ = CollabPerf.note(.roleRowBody)
        VStack(alignment: .leading, spacing: 2) {
            Button(action: onToggleFilter) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(role.isRecentlyActive ? Color.statusGreen : Color.secondary.opacity(0.45))
                            .frame(width: 6, height: 6)
                        Text(role.role)
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let agent = role.latestAgentName {
                            Text("· \(agent)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 2)
                        Text("\(role.sessionCount) 会话")
                            .font(.system(size: 9, design: .rounded))
                            .foregroundStyle(.secondary)
                        if role.unreadCount > 0 {
                            UnreadMailBadge(count: role.unreadCount)
                        }
                    }
                    Text(role.activityLine)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.top, 6)
                .padding(.bottom, 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点击只看与 \(role.role) 相关的协作，再点一次恢复全部；右键可收件、发起协作或切换分配")

            if isOwnerRole {
                OwnerAppRoleControl(
                    ownerBundleID: role.bundleID,
                    candidates: ownerCandidates,
                    appName: appName,
                    appPath: appPath,
                    onSelectOwnerApp: { onSelectOwnerApp?($0) }
                )
                .padding(.horizontal, 7)
                .padding(.bottom, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                AgentPoolRoleControl(
                    role: role,
                    agents: agents,
                    appPath: appPath,
                    onAssignAgent: onAssignAgent
                )
                .padding(.horizontal, 7)
                .padding(.bottom, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHighlighted ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isHighlighted ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
        )
        .contextMenu {
            Button(
                isFiltered ? "不再按 \(role.role) 筛选" : "只看与 \(role.role) 相关的协作",
                action: onToggleFilter
            )
            Divider()
            Button("向 \(role.role) 发起协作…", action: onCompose)
            Button("查看交给 \(role.role) 的协作", action: onShowInbox)
            if isOwnerRole, role.bundleID != nil {
                Button("切到指挥端（Owner App）", action: onActivateApp)
            }
            Divider()
            if isOwnerRole {
                Menu("指定该项目的指挥端（Owner App）") {
                    OwnerAppMenuItems(
                        selectedBundleID: role.bundleID,
                        candidates: ownerCandidates,
                        onSelect: { onSelectOwnerApp?($0) }
                    )
                }
            } else {
                Menu("分配 ACP Agent") {
                    AgentPoolMenuItems(selectedAgentID: role.agentID, agents: agents, onSelect: onAssignAgent)
                }
            }
            Divider()
            Button("复制 \(role.role) 的接入提示词", action: onCopyPrompt)
            if role.unreadCount > 0 {
                Divider()
                if let onDispatch {
                    Menu(isOwnerRole ? "去收件（\(role.unreadCount) 条待收件）" : "发入 ACP 会话（\(role.unreadCount) 条）") {
                        MailDispatchMenuItems(isOwner: isOwnerRole, onDispatch: onDispatch)
                    }
                }
                if let onClearUnread {
                    Button("清除 \(role.unreadCount) 条待处理未读", action: onClearUnread)
                }
            }
        }
    }

    /// `appName` / `appPath` 传进来的是「这一行要显示的值」而不是动作（图标和名字按这个角色自己的 Bundle ID 取），
    /// 所以各取一次来比。
    static func == (lhs: MailRoleRow, rhs: MailRoleRow) -> Bool {
        guard lhs.role == rhs.role, lhs.isFocused == rhs.isFocused, lhs.isFiltered == rhs.isFiltered,
              lhs.agents == rhs.agents else { return false }
        let bundleID = lhs.role.bundleID ?? ""
        return lhs.appName(bundleID) == rhs.appName(bundleID) && lhs.appPath(bundleID) == rhs.appPath(bundleID)
    }
}

// MARK: - Middle Column: Threads List

struct AgentMailThreadListColumn: View {
    let threads: [MailThreadSummary]
    let selectedThreadID: String?
    /// 正在按角色筛选重读（只在列表为空时显示，免得刷新一下就闪成空状态）。
    let isLoading: Bool
    let hasMoreOlderThreads: Bool
    let isLoadingOlderThreads: Bool
    let onSelectThread: (String) -> Void
    let onNewThread: () -> Void
    let onLoadOlderThreads: () -> Void
    let onToggleResolve: (MailThread) -> Void
    let onMarkAllRead: (String) -> Void
    let onCopyThreadID: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if threads.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在读取协作单…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "tray")
                            .font(.system(size: 24, weight: .light))
                            .foregroundStyle(.secondary)
                        Text("当前筛选下暂无协作单")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Button("发起协作", action: onNewThread)
                            .controlSize(.small)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 6) {
                        ForEach(threads) { item in
                            AgentMailThreadRow(
                                item: item,
                                isSelected: item.id == selectedThreadID,
                                onSelect: { onSelectThread(item.id) },
                                onToggleResolve: { onToggleResolve(item.thread) },
                                onMarkAllRead: { onMarkAllRead(item.id) },
                                onCopyThreadID: { onCopyThreadID(item.id) }
                            )
                        }
                        if hasMoreOlderThreads {
                            Button(action: onLoadOlderThreads) {
                                HStack(spacing: 6) {
                                    if isLoadingOlderThreads {
                                        ProgressView()
                                            .controlSize(.mini)
                                    }
                                    Text(isLoadingOlderThreads ? "正在加载…" : "加载更早的协作单")
                                        .font(.system(size: 11, weight: .medium))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(isLoadingOlderThreads)
                        }
                    }
                    .padding(8)
                }
            }
        }
    }
}

private struct AgentMailThreadRow: View, Equatable {
    let item: MailThreadSummary
    let isSelected: Bool
    let onSelect: () -> Void
    let onToggleResolve: () -> Void
    let onMarkAllRead: () -> Void
    let onCopyThreadID: () -> Void

    var body: some View {
        let _ = CollabPerf.note(.threadRowBody)
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.thread.title)
                        .font(.system(size: 12.5, weight: item.unreadCount > 0 ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    Spacer(minLength: 4)

                    if item.unreadCount > 0 {
                        Text("\(item.unreadCount)")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.onAccent)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1)
                            .background(Color.accentFill(0.92))
                            .clipShape(Capsule())
                    }
                }

                if let preview = item.lastMessagePreview, !preview.isEmpty {
                    Text(preview)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                HStack(spacing: 5) {
                    Text(item.thread.status.label)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(item.thread.status == .open ? Color.statusGreen : .secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            (item.thread.status == .open ? Color.statusGreen : Color.primary).opacity(0.12)
                        )
                        .clipShape(Capsule())

                    if let from = item.lastFromRole, let to = item.lastToRole {
                        Text(from == to ? "\(from) (备忘)" : "\(from) → \(to)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Text("\(item.messageCount)条 · \(AgentMailNormalizer.formatRelativeTime(ms: item.lastMessageAt))")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(9)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 0.9)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(item.thread.status == .open ? "标记为已完成" : "重新打开", action: onToggleResolve)
            if item.unreadCount > 0 {
                Button("全部接手", action: onMarkAllRead)
            }
            Divider()
            Button("复制 thread_id", action: onCopyThreadID)
        }
    }

    static func == (lhs: AgentMailThreadRow, rhs: AgentMailThreadRow) -> Bool {
        lhs.item == rhs.item && lhs.isSelected == rhs.isSelected
    }
}

// MARK: - Right Column: Thread Header & Chronological Timeline

private struct AgentMailThreadDetailHeader: View, Equatable {
    let summary: MailThreadSummary
    /// 右栏看主题的完整往来，还是只看「单封」列表里点开的那一封。
    @Binding var context: MailDetailContext
    /// 点开过一封、且它就在这个主题里时才有这个切换。
    let showsContextToggle: Bool
    let onToggleResolve: () -> Void
    let onMarkAllRead: () -> Void
    let onCopyThreadID: () -> Void

    var body: some View {
        // 两行：标题与操作按钮一行，主题信息一行。上下文切换跟在主题信息这一行的右端——
        // 和标题挤同一行的话，窗口窄下来标题会被截得只剩几个字、主题信息折成竖排（离屏截图里看到的）
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                title
                Spacer(minLength: 8)
                actions
            }
            if showsContextToggle {
                // 窗口窄、一行放不下时，切换单独占一行
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        facts
                        Spacer(minLength: 8)
                        contextToggle
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        facts
                        contextToggle
                    }
                }
            } else {
                facts
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.contrastInk(0.08))
    }

    private var title: some View {
        HStack(spacing: 6) {
            Text(summary.thread.title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)

            Text(summary.thread.status.label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(summary.thread.status == .open ? Color.statusGreen : .secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background((summary.thread.status == .open ? Color.statusGreen : Color.primary).opacity(0.13))
                .clipShape(Capsule())
        }
    }

    private var facts: some View {
        HStack(spacing: 6) {
            Text("创建者：\(summary.thread.createdByRole)")
            Text("·")
            Text("\(summary.messageCount) 条动态")
            Text("·")
            Button {
                onCopyThreadID()
            } label: {
                Text("ID: \(String(summary.thread.threadID.prefix(8)))…")
                    .font(.system(size: 10.5, design: .monospaced))
            }
            .buttonStyle(.plain)
            .help("点击复制完整 thread_id：\(summary.thread.threadID)")
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var contextToggle: some View {
        Picker("", selection: $context) {
            Text("完整上下文 (\(summary.messageCount) 条)").tag(MailDetailContext.thread)
            Text("仅看这条").tag(MailDetailContext.single)
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
        .labelsHidden()
        .fixedSize()
        .help("在「动态」列表里点开了一条：可以带着它所在协作单的完整往来看，也可以只看这一条")
    }

    @ViewBuilder
    private var actions: some View {
        if summary.unreadCount > 0 {
            Button("全部接手", action: onMarkAllRead)
                .controlSize(.small)
        }
        Button(summary.thread.status == .open ? "完成" : "重新打开", action: onToggleResolve)
            .controlSize(.small)
    }

    static func == (lhs: AgentMailThreadDetailHeader, rhs: AgentMailThreadDetailHeader) -> Bool {
        lhs.summary == rhs.summary && lhs.context == rhs.context && lhs.showsContextToggle == rhs.showsContextToggle
    }
}

private struct AgentMailTimelineView: View, Equatable {
    let messages: [MailMessage]
    let threadTitle: String
    /// 「单封」列表里点开的那一封：卡片换成强调色边框与浅强调底色。
    let highlightedMessageID: String?
    /// 要滚到哪一封。nil（直接选的主题、或「仅看本封」）时保持原来的行为：新邮件来了跟到最下面。
    let scrollTargetMessageID: String?
    /// 这个窗口里头一回出现时要自己落位：内容可能已经到齐（邮件是后台读回来的，`displayedThread` 等它到了才让这一栏出现），
    /// `onChange` 不会为初值响（见 `onAppear`）。
    let revealsOnAppear: Bool
    /// 头一回出现、又没有要滚去的那一封时跟到最下面。只有一打开就在 Raw Logs 上的窗口才这样：别的建法（真实 App 只有一种，
    /// 开在看板上）切过来时邮件早就读好了，原来就是停在顶上；一打开就在 Raw Logs 上的窗口，邮件原来是「后到」的，跟到了最下面。
    let followsToBottomOnAppear: Bool
    /// 出现的时候（不管是不是头一回）要跟到最下面——「查看收件箱」落到了一条主题上、而时序流此刻才建出来的话（见窗口的 `followWhenTimelineAppears`）。
    let followsWhenAppearing: Bool
    /// 窗口要它现在就跟到最下面（时序流正显示着那条主题）：每请求一次加一，归零表示没有请求（见 `onChange`）。
    let followNow: Int
    /// 跟过了：窗口把那笔「等它出现时补」清掉（新邮件到了照常跟过之后也清，免得留到以后）。
    let onFollowed: () -> Void
    /// 出现过了。窗口记着，以后从看板切回来重建时不再一出来就滚。
    let onAppeared: () -> Void
    /// 消失了（切到看板、写新主题）。
    let onDisappeared: () -> Void
    let onAck: (String, MailMessageStatus) -> Void
    let onQuickReply: (String) -> Void
    let onCopyAttachment: (String) -> Void
    /// 卡片上的「去处理」。
    var onDispatch: ((MailMessage, MailDispatchMode) -> Void)? = nil

    /// 滚过去之后等布局稳定再校正一次的延迟（秒）。
    private static let scrollCorrectionDelay: TimeInterval = 0.18

    private var cards: some View {
        ForEach(messages) { msg in
            AgentMailMessageCard(
                message: msg,
                showSubject: msg.subject != threadTitle && msg.subject != "Re: \(threadTitle)",
                isHighlighted: msg.messageID == highlightedMessageID,
                onAck: { status in onAck(msg.messageID, status) },
                onQuickReply: { onQuickReply(msg.fromRole) },
                onCopyAttachment: onCopyAttachment,
                onDispatch: onDispatch.map { handle in { mode in handle(msg, mode) } }
            )
            .id(msg.id)
        }
    }

    var body: some View {
        let _ = CollabPerf.note(.timelineBody)
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                // 一律懒加载。30 封以内原来用普通的 VStack（每张卡片都有确定的位置，`scrollTo` 一次落准），但它是整体重排的：
                // 每来一封新邮件、窗口里任何一处尺寸一变，所有卡片都跟着重新量一遍——离屏实测（同一个二进制上开关对照，4 批）
                // 24 封时每来一封，主线程要用掉 108–133 ms（最长一次被占住 61–161 ms），换成懒加载是 84 ms（43 ms）。
                // 落不准靠 `scrollTo` 里补的第二次校正。
                LazyVStack(alignment: .leading, spacing: 10) {
                    cards
                }
                .padding(14)
            }
            .onChange(of: [messages.first?.id, messages.last?.id]) { old, new in
                onFollowed()
                if let target = scrollTargetMessageID {
                    scrollTo(target, with: proxy)
                } else if let lastID = new.last ?? nil {
                    // 整条主题换了（点开另一条、换了项目）：直接落到最新一封，不带动画。带动画滚过去的话，懒加载的时序流会把
                    // 路上经过的卡片一张张排版——离屏对照（同一个二进制、只差这一处，慢的时段）切项目 222 → 124 ms、
                    // 切协作单 147 → 89 ms。只是来了新邮件（头一封没变）照旧带动画：那一下只多排新来的那一张。
                    scrollTo(lastID, anchor: .bottom, animated: old.first == new.first, with: proxy)
                }
            }
            .onChange(of: scrollTargetMessageID) { _, target in
                if let target {
                    scrollTo(target, with: proxy)
                }
            }
            .onChange(of: followNow) { _, request in
                // 「查看收件箱」落到的正是显示着的这条主题：内容不会换，`onChange` 不会响，现在就跟到最新的一封
                guard request > 0, scrollTargetMessageID == nil, let lastID = messages.last?.id else { return }
                scrollTo(lastID, anchor: .bottom, animated: false, with: proxy)
                onFollowed()
            }
            .onAppear {
                // 邮件是后台读回来的，这一栏出现的时候内容可能已经到齐，`onChange` 不会为初值响，该落位的要在这里落：
                // · 带着定位请求新开窗口时（从停靠栏图标 / 速览浮层点进来），要滚去的那一封已经定好了——不滚一次就一直停在最上面（离屏回归抓到过）；
                // · 没有要滚去的那一封时要跟到最下面的两种：这个窗口一打开就在 Raw Logs 上（头一回出现；邮件原来是「后到」的，跟到了最下面），
                //   或者窗口记着「查看收件箱」落到了一条主题上（出现的时候补，不管是不是头一回；记着的那一笔在这里清掉）。
                // 目标那一封只管这个窗口里头一回出现：以后从看板切回来时会重建，那时候照旧停在顶上。
                if let target = scrollTargetMessageID {
                    if revealsOnAppear { scrollTo(target, animated: false, with: proxy) }
                } else if let lastID = messages.last?.id, followsWhenAppearing || (revealsOnAppear && followsToBottomOnAppear) {
                    scrollTo(lastID, anchor: .bottom, animated: false, with: proxy)
                }
                if followsWhenAppearing { onFollowed() }
                onAppeared()
            }
            .onDisappear { onDisappeared() }
        }
    }

    /// 滚到指定的那一封。带动画时先滚一次；懒加载的卡片这一拍可能还没排好位（换主题与新选中的那封是同一拍发生的、
    /// 新来的那一封还没实例化），所以稍后再无动画校正一次。默认落在视野中间，上下文都看得见；新邮件跟到最下面。
    /// 不带动画（刚出现就要落到某一封）时下一拍先落一次，别让人先看见顶上再跳下去。
    private func scrollTo(_ messageID: String, anchor: UnitPoint = .center, animated: Bool = true, with proxy: ScrollViewProxy) {
        if animated {
            withAnimation(.easeOut(duration: 0.16)) {
                proxy.scrollTo(messageID, anchor: anchor)
            }
        } else {
            proxy.scrollTo(messageID, anchor: anchor)
            DispatchQueue.main.async {
                proxy.scrollTo(messageID, anchor: anchor)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scrollCorrectionDelay) {
            proxy.scrollTo(messageID, anchor: anchor)
        }
    }

    /// 比数据、不比回调；`revealsOnAppear` / `followsToBottomOnAppear` / `followsWhenAppearing` 不比（它们只在出现的那一刻起作用，
    /// 那一刻这个视图一定是新建的）。`followNow` 要比：时序流已经在屏幕上的时候，请求得传进去。
    static func == (lhs: AgentMailTimelineView, rhs: AgentMailTimelineView) -> Bool {
        lhs.messages == rhs.messages && lhs.threadTitle == rhs.threadTitle
            && lhs.highlightedMessageID == rhs.highlightedMessageID && lhs.scrollTargetMessageID == rhs.scrollTargetMessageID
            && lhs.followNow == rhs.followNow
    }
}

private struct AgentMailMessageCard: View, Equatable {
    let message: MailMessage
    let showSubject: Bool
    /// 「单封」列表里点开的那一封：强调色边框 + 浅强调底色。
    var isHighlighted = false
    let onAck: (MailMessageStatus) -> Void
    let onQuickReply: () -> Void
    let onCopyAttachment: (String) -> Void
    /// 「去处理」：让收件角色的 Agent 去处理这一封。
    var onDispatch: ((MailDispatchMode) -> Void)? = nil

    private var isSelfMemo: Bool {
        message.fromRole == message.toRole
    }

    private var isFromOwner: Bool {
        message.fromRole == "owner"
    }

    private var statusColor: Color {
        switch message.status {
        case .unread: return Color.statusOrange
        case .read: return .secondary
        case .done: return Color.statusGreen
        }
    }

    /// 点开的那一封用强调色；其余沿用未读（橙色）/ 已读的配色。
    private var cardFill: Color {
        if isHighlighted { return Color.accentColor.opacity(0.10) }
        return message.status == .unread ? Color.statusOrange.opacity(0.06) : Color.primary.opacity(0.045)
    }

    private var cardBorder: Color {
        if isHighlighted { return Color.accentColor.opacity(0.85) }
        return message.status == .unread ? Color.statusOrange.opacity(0.35) : Color.primary.opacity(0.09)
    }

    var body: some View {
        let _ = CollabPerf.note(.cardBody)
        VStack(alignment: .leading, spacing: 8) {
            // Role route + time + status
            HStack(spacing: 6) {
                Text(message.fromRole)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isFromOwner ? Color.onAccent : Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(isFromOwner ? Color.accentFill(0.92) : Color.accentColor.opacity(0.14))
                    .clipShape(Capsule())

                Image(systemName: isSelfMemo ? "arrow.uturn.left" : "arrow.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                Text(isSelfMemo ? "self（自发备忘）" : message.toRole)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(Capsule())

                Spacer(minLength: 6)

                Text(AgentMailNormalizer.formatClockTime(ms: message.createdAt))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)

                Text(message.status.label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(statusColor.opacity(0.14))
                    .clipShape(Capsule())
            }

            if showSubject {
                Text(message.subject)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            MailBodyText(text: message.body)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if !message.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        // 同一个路径可能被引用两次，不能拿它当身份
                        ForEach(Array(message.attachments.enumerated()), id: \.offset) { _, file in
                            Button {
                                onCopyAttachment(file)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "paperclip")
                                        .font(.system(size: 9.5))
                                    Text(file)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.primary.opacity(0.07))
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            .buttonStyle(.plain)
                            .help("点击复制引用路径：\(file)")
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                if let readAt = message.readAt {
                    Text("接手 \(AgentMailNormalizer.formatClockTime(ms: readAt))")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                }
                if let doneAt = message.doneAt {
                    Text("完成 \(AgentMailNormalizer.formatClockTime(ms: doneAt))")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Color.statusGreen)
                }

                Spacer()

                // 发给 owner 的是给人看的，没有可去的 Agent
                if message.toRole != "owner", let onDispatch {
                    MailDispatchButton(targetName: message.toRole, showsTitle: true, onDispatch: onDispatch)
                }

                Button("回复 \(message.fromRole)") {
                    onQuickReply()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.accentColor)

                if message.status == .unread {
                    Button("接手") {
                        onAck(.read)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                }

                if message.status != .done {
                    Button("完成") {
                        onAck(.done)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.statusGreen)
                }
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: isHighlighted ? 1.6 : 0.9)
        )
    }

    static func == (lhs: AgentMailMessageCard, rhs: AgentMailMessageCard) -> Bool {
        lhs.message == rhs.message && lhs.showSubject == rhs.showSubject && lhs.isHighlighted == rhs.isHighlighted
    }
}

// MARK: - Message Body

/// 邮件正文：按行内 Markdown 渲染（加粗、斜体、行内代码、删除线、链接），换行与空白原样保留。
struct MailBodyText: View {
    let text: String

    var body: some View {
        Text(MailMarkdown.rendered(text))
            .environment(\.openURL, OpenURLAction { url in
                MailMarkdown.allowsLink(url) ? .systemAction : .discarded
            })
    }
}

/// 正文 → 富文本。写信的是 Agent 和开发者，正文里满是 `__init__.py`、`C:\Users\…`、`2*3*4`、`Array<T>` 这类写法，
/// 原样交给 Markdown 解析器会被悄悄改写（实测：`__init__` 当成加粗吞掉下划线、`\.` 当成转义吞掉反斜杠、`2*3*4` 当成斜体吞掉星号）。
/// 所以解析前先处理一遍：行内代码与带协议头的 URL 原样跳过，其余部分把会吞字符的写法转义掉，再让解析器只认行内样式。
enum MailMarkdown {
    /// 超过这个长度就不解析了：正文上限有 26 万字符，逐封解析会拖慢主线程。
    static let limit = 32_768

    static func rendered(_ text: String) -> AttributedString {
        CollabPerf.time(.markdownRender) { parse(text) }
    }

    private static func parse(_ text: String) -> AttributedString {
        guard !text.isEmpty, text.count <= limit else { return AttributedString(text) }
        // 只认行内样式并保留空白：按块解析会把换行吃掉，段落会连成一团
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var parsed = try? AttributedString(markdown: neutralized(text), options: options) else {
            return AttributedString(text)
        }
        // 不放行的链接（file://、自定义 scheme）去掉链接样式：点了没反应的东西不该看起来能点
        var blockedLinks: [Range<AttributedString.Index>] = []
        for run in parsed.runs {
            if let link = run.link, !allowsLink(link) {
                blockedLinks.append(run.range)
            }
        }
        for range in blockedLinks {
            parsed[range].link = nil
        }
        return parsed
    }

    /// 邮件内容来自 Agent：只放行网页链接，file:// 和自定义 scheme 一律不打开。
    static func allowsLink(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        return scheme == "http" || scheme == "https"
    }

    // MARK: 解析前的保护（按 UTF-8 字节处理；会插入或改写的只有 ASCII 字符）

    private static let backslash = UInt8(ascii: "\\")
    private static let backtick = UInt8(ascii: "`")
    private static let underscore = UInt8(ascii: "_")
    private static let slash = UInt8(ascii: "/")
    private static let whitespace: Set<UInt8> = [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20]
    private static let urlPrefixes: [[UInt8]] = [Array("https://".utf8), Array("http://".utf8), Array("www.".utf8)]

    /// ASCII 字母与数字。只用于「夹在字母数字之间的星号」这一条：中文没有词的边界，把中文也算进来会误伤「，*强调*」这种常见写法。
    private static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }
    /// 标识符里能出现的字符：字母、数字、下划线，以及一切非 ASCII 字节（中文等）。
    private static func isIdentifierChar(_ byte: UInt8) -> Bool {
        isLetterOrDigit(byte) || byte == underscore || byte >= 0x80
    }
    /// 变量名 / 函数名的首尾字符。中文与全角标点不算：它们紧跟在 `__init__` 前后时（中文不加空格）这也是一个完整的标识符。
    private static func isASCIINameChar(_ byte: UInt8) -> Bool {
        isLetterOrDigit(byte) || byte == underscore
    }
    private static func byteBefore(_ bytes: [UInt8], _ index: Int) -> UInt8 {
        index > 0 ? bytes[index - 1] : 0
    }
    private static func byteAfter(_ bytes: [UInt8], _ index: Int) -> UInt8 {
        index + 1 < bytes.count ? bytes[index + 1] : 0
    }

    static func neutralized(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + bytes.count / 8)
        // 普通文本从 plainStart 起；遇到代码段或 URL 段就先把前面这段转义输出，再把这一段原样照抄
        var plainStart = 0
        func flushPlain(upTo end: Int) {
            guard end > plainStart else { return }
            out.append(contentsOf: escaped(Array(bytes[plainStart..<end])))
            plainStart = end
        }
        var index = 0
        while index < bytes.count {
            if bytes[index] == backtick {
                // 行内代码（一或两个反引号）：从这一串（长度 N）到下一串长度正好也是 N 的反引号为止，中间是代码。
                // 围栏代码块（三个及以上）：到下一串不短于它的反引号为止。行内解析不认「块」，交给解析器会把语言标签
                // 和第一行代码粘成一段、换行压成空格，所以整块原样显示。
                var runEnd = index
                while runEnd < bytes.count, bytes[runEnd] == backtick { runEnd += 1 }
                let runLength = runEnd - index
                var closeEnd = -1
                var cursor = runEnd
                while cursor < bytes.count {
                    guard bytes[cursor] == backtick else { cursor += 1; continue }
                    var end = cursor
                    while end < bytes.count, bytes[end] == backtick { end += 1 }
                    let foundLength = end - cursor
                    if runLength >= 3 ? foundLength >= runLength : foundLength == runLength {
                        closeEnd = end
                        break
                    }
                    cursor = end
                }
                if closeEnd > 0 {
                    flushPlain(upTo: index)
                    if runLength >= 3 {
                        // 整块按普通文本转义（连反引号一起）：围栏按原样显示，里面的内容也不会被当成 Markdown
                        out.append(contentsOf: escaped(Array(bytes[index..<closeEnd])))
                    } else {
                        out.append(contentsOf: bytes[index..<closeEnd])
                    }
                    plainStart = closeEnd
                    index = closeEnd
                } else {
                    index = runEnd   // 没有配对的反引号：这一串当普通文本
                }
                continue
            }
            if let prefixLength = urlPrefixLength(bytes, at: index) {
                // URL 到下一个 ASCII 空白或非 ASCII 字节（例如紧跟在链接后面的中文全角标点）为止原样保留：
                // 避免中文不加空格时把后面的普通文本也卷进 URL 段，导致后文的 __init__.py 等失去保护
                flushPlain(upTo: index)
                var end = index + prefixLength
                while end < bytes.count, !whitespace.contains(bytes[end]), bytes[end] < 0x80 { end += 1 }
                out.append(contentsOf: bytes[index..<end])
                plainStart = end
                index = end
                continue
            }
            index += 1
        }
        flushPlain(upTo: bytes.count)
        return String(decoding: out, as: UTF8.self)
    }

    private static func urlPrefixLength(_ bytes: [UInt8], at index: Int) -> Int? {
        for prefix in urlPrefixes {
            guard index + prefix.count <= bytes.count else { continue }
            if bytes[index..<(index + prefix.count)].elementsEqual(prefix) {
                return prefix.count
            }
        }
        return nil
    }

    private static func escaped(_ plain: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(plain.count + plain.count / 8)
        var index = 0
        while index < plain.count {
            let byte = plain[index]
            switch byte {
            case backslash, backtick, UInt8(ascii: "<"):
                // 反斜杠、反引号与尖括号一律按字面处理：C:\Users\…、正则 \d+、围栏代码块、Array<T>、<br> 都不该被解析器动
                out.append(backslash)
                out.append(byte)
                index += 1
            case UInt8(ascii: "*") where isStarToProtect(plain, index):
                out.append(backslash)
                out.append(byte)
                index += 1
            case underscore:
                let dunderEnd = self.dunderEnd(plain, at: index)
                if dunderEnd > 0 {
                    // __init__、__main__ 这类前后成对的双下划线标识符：按规范是加粗，四个下划线都会被吞掉
                    out.append(contentsOf: [backslash, byte, backslash, byte])
                    out.append(contentsOf: plain[(index + 2)..<(dunderEnd - 2)])
                    out.append(contentsOf: [backslash, byte, backslash, byte])
                    index = dunderEnd
                } else {
                    out.append(byte)
                    index += 1
                }
            case UInt8(ascii: "&") where isEntityReference(plain, at: index):
                // &amp;、&#39; 会被解码成字符；写信的人几乎不会真的用它，按字面处理
                out.append(backslash)
                out.append(byte)
                index += 1
            default:
                out.append(byte)
                index += 1
            }
        }
        return out
    }

    private static func isStarToProtect(_ plain: [UInt8], _ index: Int) -> Bool {
        let before = byteBefore(plain, index), after = byteAfter(plain, index)
        // 夹在 ASCII 字母数字之间的单个星号：2*3*4、a*b*c、n*log n
        if isLetterOrDigit(before), isLetterOrDigit(after) { return true }
        // 紧贴斜杠的星号是路径通配符：Sources/**/*.swift、/usr/local/*
        return before == slash || after == slash
    }

    /// `index` 处若是 `__名字__` 的开头，返回整个标识符的结束位置，否则返回 -1。名字里不能有空白。
    private static func dunderEnd(_ plain: [UInt8], at index: Int) -> Int {
        guard index + 1 < plain.count, plain[index + 1] == underscore else { return -1 }
        if isASCIINameChar(byteBefore(plain, index)) { return -1 }
        var cursor = index + 2
        var hasName = false
        while cursor < plain.count {
            let current = plain[cursor], following = byteAfter(plain, cursor)
            let isNameChar = current != underscore && isIdentifierChar(current)
            // 名字中间允许单个下划线：__a_b__
            let isInnerUnderscore = current == underscore && following != underscore && isIdentifierChar(following)
            if isNameChar || isInnerUnderscore {
                hasName = true
                cursor += 1
            } else {
                break
            }
        }
        guard hasName, cursor + 1 < plain.count,
              plain[cursor] == underscore, plain[cursor + 1] == underscore else { return -1 }
        let end = cursor + 2
        // 结尾的双下划线后面不能再跟变量名字符，否则这不是一对首尾
        return isASCIINameChar(byteAfter(plain, cursor + 1)) ? -1 : end
    }

    private static func isEntityReference(_ plain: [UInt8], at index: Int) -> Bool {
        var cursor = index + 1
        if cursor < plain.count, plain[cursor] == UInt8(ascii: "#") { cursor += 1 }
        let nameStart = cursor
        while cursor < plain.count, isLetterOrDigit(plain[cursor]) { cursor += 1 }
        return cursor > nameStart && cursor < plain.count && plain[cursor] == UInt8(ascii: ";")
    }
}

// MARK: - Bottom Human Composer

private struct AgentMailComposerView: View, Equatable {
    /// 写信框自己观察草稿：在这里的输入框里敲字时只有写信框重算，上面的时序流和左右两栏都不动。
    /// 正文另有自己的对象（见 `ComposerBodyEditor`）。
    @ObservedObject var draft: MailComposerDraft
    let bodyText: MailComposerBody
    let project: MailProjectSummary?
    let activeThread: MailThread?
    @Binding var isNewThread: Bool
    let onSend: () -> Void

    var body: some View {
        let _ = CollabPerf.note(.composerBody)
        composerBody
    }

    private var availableRoles: [String] {
        var set = Set<String>(["planner", "developer", "reviewer", "owner", "self"])
        if let roles = project?.roles {
            for r in roles { set.insert(r.role) }
        }
        return set.sorted()
    }

    private var composerBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let thread = activeThread {
                    Label("回复协作单：\(thread.title)", systemImage: "arrowshape.turn.up.left.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                    Spacer()
                    Button("改为新协作单") {
                        isNewThread = true
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                } else {
                    Label("发起协作", systemImage: "square.and.pencil")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Spacer()
                }
            }

            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Text("发起")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("owner", text: $draft.fromRole)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        // 最小窗口宽度下这一行放不下，被压缩的会是「发起」「交给」两个标签（压成竖排两行）；
                        // 所以让两个输入框在放不下时先收窄，平时还是这个宽度。
                        .frame(minWidth: 64, idealWidth: 96, maxWidth: 96)
                }

                Image(systemName: "arrow.right")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)

                HStack(spacing: 4) {
                    Text("交给")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField("developer", text: $draft.toRole)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(minWidth: 72, idealWidth: 118, maxWidth: 118)

                    Menu {
                        ForEach(availableRoles, id: \.self) { role in
                            Button(role) { draft.toRole = role }
                        }
                    } label: {
                        Image(systemName: "chevron.down.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                if activeThread == nil {
                    TextField("标题（必填）", text: $draft.subject)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                }

                Spacer(minLength: 4)

                Button {
                    draft.showsAttachments.toggle()
                } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 12))
                        .foregroundStyle(draft.showsAttachments || !draft.attachments.isEmpty ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help("附加文件路径或 commit 引用")
            }

            if draft.showsAttachments {
                TextField("关联文件或 commit 引用（多个用逗号分隔，例如 Sources/Foo.swift, abc1234）", text: $draft.attachments)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
            }

            HStack(alignment: .bottom, spacing: 8) {
                ComposerBodyEditor(bodyText: bodyText)

                Button(action: onSend) {
                    HStack(spacing: 4) {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 11))
                        Text("发送")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(Color.onAccent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentFill(0.92))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
            }

            if let errorMessage = draft.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.statusRed)
            }
        }
        .padding(12)
        .background(Color.contrastInk(0.12))
    }

    /// 项目只用到「可以交给哪些角色」，比这一份就够了：项目里别的变了（未读数、最近活跃）不用重排写信框。
    static func == (lhs: AgentMailComposerView, rhs: AgentMailComposerView) -> Bool {
        lhs.activeThread == rhs.activeThread && lhs.isNewThread == rhs.isNewThread
            && lhs.availableRoles == rhs.availableRoles && lhs.draft === rhs.draft && lhs.bodyText === rhs.bodyText
    }
}

/// 写信框的正文输入框和它的占位文字。自己观察正文：敲字时只有它重算，
/// 上面「发起 / 交给 / 标题」那一行不用跟着重新排版。
private struct ComposerBodyEditor: View {
    @ObservedObject var bodyText: MailComposerBody

    var body: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $bodyText.text)
                .font(.system(size: 12.5))
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(height: 68)
                .background(Color.primary.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8)
                )

            if bodyText.text.isEmpty {
                Text("输入给目标 Agent 角色的指令或协作消息（支持 Markdown，⌘↩ 发送）…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary.opacity(0.75))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 10)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Empty State & New Project Sheet

private struct AgentMailEmptyStateView: View {
    let port: Int
    let status: AgentMCPServerStatus
    let onNewProject: () -> Void
    let onCopyAntigravity: () -> Void
    let onCopyStdio: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "tray.2.fill")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Color.accentColor.opacity(0.85))
            Text("还没有协作项目")
                .font(.system(size: 16, weight: .semibold))
            Text("让任意支持 MCP 的 Coding Agent（Antigravity / ZCode / Gemini / MiniMax Code）连接到本地协作台，调用 register_session(project, role) 后会自动创建项目；或者手动新建一个项目先以 owner 身份发指令。")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)

            HStack(spacing: 8) {
                Button("新建协作项目", action: onNewProject)
                    .buttonStyle(.borderedProminent)
                Button("复制 Antigravity MCP 配置", action: onCopyAntigravity)
                Button("复制 Stdio 桥接配置", action: onCopyStdio)
            }

            Text("本地 MCP 端点：http://127.0.0.1:\(port)/mcp（\(status.shortLabel)）")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct NewMailProjectSheet: View {
    /// 名字和路径是这张表自己的状态：以前放在窗口级，在这里每敲一个字整扇窗口都要重算。
    @State private var name = ""
    @State private var rootPath = ""
    let onCancel: () -> Void
    /// 参数是去掉首尾空白之后的名字和原样填的路径。
    let onCreate: (String, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建协作项目")
                .font(.system(size: 15, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                Text("项目名称（自动规范化为唯一 project_id）")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                TextField("例如：StageBar", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("工作区路径（可选）")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("例如：/Users/.../StageBar", text: $rootPath)
                        .textFieldStyle(.roundedBorder)
                    Button("选择…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            rootPath = url.path
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("创建") {
                    onCreate(name, rootPath)
                }
                .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}
