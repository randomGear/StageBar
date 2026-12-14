import Combine
import SwiftUI

// MARK: - 协作台窗口观察的对象

// `StageStore` 里大部分状态和协作台无关，却每 2 秒跳一次（受管应用的内存 / CPU、窗口所在桌面、Agent 信号）。
// 窗口根上要是写 `@ObservedObject var store: StageStore`，每次心跳都会让整棵视图树重算、整窗重画
// （离屏实测：Raw Logs 一次心跳约 42 ms 主线程——重算 26–28 ms 加重画 16 ms，每 2 秒卡一下；看板约 4.6 ms，
// 重算一遍但画出来一样、不重画）。所以窗口只观察 `AgentMailFeed`：它盯着 `StageStore` 里协作用得上的那几样，
// 变了才转发，别的心跳传不进视图树。

/// 协作台用得上的那几样 `StageStore` 状态。
///
/// 盯的办法是订阅这几个属性各自的发布器：`@Published` 的 `$属性` 在赋值的那一刻同步发出、带着新值，拿来和上次发的比，
/// 变了才转发。不经过主队列跳一拍——离屏实测，没有前台窗口的进程往主队列丢的块会被系统合并定时器，晚几百毫秒才执行；
/// 订阅发布器则是同步的，和以前直接观察 `StageStore` 一样及时。
@MainActor
final class AgentMailFeed: ObservableObject {
    private unowned let store: StageStore
    private var subscriptions = Set<AnyCancellable>()

    @Published private(set) var projects: [MailProjectSummary] = []
    /// 来自停靠栏图标 / 速览浮层的定位请求。
    @Published private(set) var pendingFocus: MailFocusRequest?
    @Published private(set) var listMode: MailListViewMode
    @Published private(set) var mcpPort: Int
    @Published private(set) var mcpStatus: AgentMCPServerStatus
    @Published private(set) var totalUnread: Int
    /// 受管应用的 Bundle ID → 路径（左栏取图标用）。
    @Published private(set) var managedAppPaths: [String: String]
    /// 邮局里有人写过一次就加一（见 `StageStore.mailStoreDidChange`）：任务看板跟着重读。
    @Published private(set) var collaborationTick: UInt64
    /// 全局物理 Agent 池（非归档，供统一角色选型用）。
    @Published private(set) var agents: [AgentRecord] = []
    /// 全局物理 Agent 池（含已归档，供 Agent Pool 管理弹窗用）。
    @Published private(set) var allAgents: [AgentRecord] = []
    /// 正在执行连通性自检的 `agent_id` 集合。
    @Published private(set) var verifyingAgentIDs: Set<String> = []
    /// 最近一次连通性自检分项明细报告。
    @Published private(set) var verificationReports: [String: AgentConnectivityReport] = [:]
    /// 外部切视图请求（如 `⌥1` / `start_project_roles` 直达 `.acp`）。
    @Published private(set) var pendingWindowMode: MailWindowMode? = nil
    /// 协作台顶栏「ACP 会话」徽章计数（实例总数与待审批数）。
    @Published private(set) var acpSessionCount: Int = 0
    @Published private(set) var acpApprovalCount: Int = 0

    init(store: StageStore) {
        self.store = store
        listMode = store.mailListViewMode
        mcpPort = store.agentMCPPort
        mcpStatus = store.agentMCPStatus
        totalUnread = store.totalUnreadMailCount
        managedAppPaths = Self.paths(of: store.managedApps)
        collaborationTick = store.agentCollaborationTick
        agents = store.agentPoolRecords
        allAgents = store.allAgentPoolRecords
        verifyingAgentIDs = store.verifyingAgentIDs
        verificationReports = store.agentVerificationReports
        pendingWindowMode = store.pendingMailWindowMode
        acpSessionCount = store.runningSidebarACPSessions.count
        acpApprovalCount = store.acpApprovalCount

        // 订阅一开始会把现在的值各发一遍，所以放在属性都有了初值之后（值一样，不会再发出去）
        store.$mailProjects.sink { [weak self] projects in self?.replace(\.projects, with: projects) }
            .store(in: &subscriptions)
        store.$pendingMailFocus.sink { [weak self] focus in self?.replace(\.pendingFocus, with: focus) }
            .store(in: &subscriptions)
        store.$mailListViewMode.sink { [weak self] mode in self?.replace(\.listMode, with: mode) }
            .store(in: &subscriptions)
        store.$agentMCPPort.sink { [weak self] port in self?.replace(\.mcpPort, with: port) }
            .store(in: &subscriptions)
        store.$agentMCPStatus.sink { [weak self] status in self?.replace(\.mcpStatus, with: status) }
            .store(in: &subscriptions)
        store.$totalUnreadMailCount.sink { [weak self] count in self?.replace(\.totalUnread, with: count) }
            .store(in: &subscriptions)
        store.$managedApps.sink { [weak self] apps in self?.replace(\.managedAppPaths, with: Self.paths(of: apps)) }
            .store(in: &subscriptions)
        store.$agentCollaborationTick.sink { [weak self] tick in self?.replace(\.collaborationTick, with: tick) }
            .store(in: &subscriptions)
        store.$agentPoolRecords.sink { [weak self] pool in self?.replace(\.agents, with: pool) }
            .store(in: &subscriptions)
        store.$allAgentPoolRecords.sink { [weak self] pool in self?.replace(\.allAgents, with: pool) }
            .store(in: &subscriptions)
        store.$verifyingAgentIDs.sink { [weak self] ids in self?.replace(\.verifyingAgentIDs, with: ids) }
            .store(in: &subscriptions)
        store.$agentVerificationReports.sink { [weak self] reports in self?.replace(\.verificationReports, with: reports) }
            .store(in: &subscriptions)
        store.$pendingMailWindowMode.sink { [weak self] mode in self?.replace(\.pendingWindowMode, with: mode) }
            .store(in: &subscriptions)
        store.$acpSessions.sink { [weak self] _ in
            guard let self else { return }
            self.replace(\.acpSessionCount, with: self.store.runningSidebarACPSessions.count)
            self.replace(\.acpApprovalCount, with: self.store.acpApprovalCount)
        }.store(in: &subscriptions)
        store.$acpOverviewTick.sink { [weak self] _ in
            guard let self else { return }
            self.replace(\.acpSessionCount, with: self.store.runningSidebarACPSessions.count)
            self.replace(\.acpApprovalCount, with: self.store.acpApprovalCount)
        }.store(in: &subscriptions)
    }

    /// 中栏「单封 | 主题」的切换：照旧写回 `StageStore`（由它记住），发布器会把新值带回来。
    var listModeBinding: Binding<MailListViewMode> {
        Binding(get: { self.listMode }, set: { self.store.mailListViewMode = $0 })
    }

    private static func paths(of apps: [ManagedApp]) -> [String: String] {
        var paths: [String: String] = [:]
        for app in apps where paths[app.bundleIdentifier] == nil {
            paths[app.bundleIdentifier] = app.appPath
        }
        return paths
    }

    /// 值没变就不发。
    private func replace<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<AgentMailFeed, Value>, with value: Value) {
        guard self[keyPath: keyPath] != value else { return }
        CollabPerf.note(.feedPublish)
        self[keyPath: keyPath] = value
    }
}

// MARK: - 只让一个叶子重算的草稿

// 下面三个是引用类型，窗口用 `@State` 存着它们（切到另一屏再回来草稿还在），但窗口自己不观察它们：
// 谁显示谁观察。以前写信的几个输入和看板搜索词是窗口级的 `@State`，每敲一个字整扇窗口都要重算 + 重画。
// 这一条量出来只省 1–2 ms（离屏实测：写信框每敲一次 19.2 → 17.7 ms，看板搜索框 10.2–10.9 → 8.1–8.5 ms）——
// 敲一个字贵在后面那次整窗重排，不贵在 `body`；这么改是因为结构上本来就该谁显示谁观察。

/// 写信框的草稿：头一行的几个输入框和报错。
final class MailComposerDraft: ObservableObject {
    @Published var fromRole = "owner"
    @Published var toRole = ""
    @Published var subject = ""
    @Published var attachments = ""
    @Published var showsAttachments = false
    /// 发不出去的原因，显示在写信框下面。
    @Published var errorMessage: String?
}

/// 写信框的正文。单独一个对象：正文是最常打字的地方，只让正文那个输入框自己观察它。
/// 放在草稿里的话每敲一个字整个写信框都要重排（头一行有四个输入框）。单独拿出来省了多少没有单独量过
/// （上面的 1–2 ms 是这一组改动的合计）。
final class MailComposerBody: ObservableObject {
    @Published var text = ""
}

/// 看板搜索框里的字。
final class TaskBoardSearchModel: ObservableObject {
    @Published var text = ""
}

/// 顶栏的提示条：显示 2.2 秒后自己收起。
final class CollabToast: ObservableObject {
    @Published private(set) var message: String?

    func show(_ text: String) {
        message = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
            guard let self, self.message == text else { return }
            self.message = nil
        }
    }
}
