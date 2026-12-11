import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 定位请求

/// 打开协作台窗口时的定位请求：选中项目，并落到某个角色上。
struct MailFocusRequest: Equatable {
    enum Intent: Equatable {
        /// 收件箱：选中这个角色最近参与的主题（优先有未读、收件人是它的）。
        case inbox
        /// 发信：开始写新主题，收件人预填这个角色。
        case compose
        /// 任务看板：打开这个项目的看板（`role` 不用，留空）。
        case board
    }

    /// 每次请求都是新的：同一个定位连点两次也要各触发一次 `.onChange`。
    let id = UUID()
    let projectID: String
    let role: String
    let intent: Intent
}

// MARK: - 角色文案

extension MailRoleSummary {
    /// 活跃状态 + 最近一次心跳。没注册过会话、只收发过邮件的角色写「最近收发」。
    @MainActor var activityLine: String {
        var parts: [String] = []
        if lastSeenAt > 0 {
            let heartbeat = AgentMailNormalizer.formatRelativeTime(ms: lastSeenAt)
            if sessionCount == 0 {
                parts.append("未注册会话 · 最近收发 \(heartbeat)")
            } else {
                switch status {
                case .active:
                    parts.append(isRecentlyActive ? "活跃 · \(heartbeat)" : "最近活跃 · \(heartbeat)")
                case .idle:
                    parts.append("空闲 · 最近 \(heartbeat)")
                case .closed:
                    parts.append("已关闭")
                }
            }
        } else {
            parts.append("尚未注册会话")
        }
        return parts.joined(separator: " · ")
    }

    /// 关联 App 的状态文案：`已关联 ZCode` / `自动关联 Gemini` / `未绑定应用`。应用名取不到时退回 Bundle ID。
    @MainActor func bindingLine(appName: (String) -> String?) -> String {
        guard let bundleID else { return MailRoleBindingSource.none.label }
        return "\(bindingSource.label) \(appName(bundleID) ?? bundleID)"
    }
}

// MARK: - 邮局按钮的「开关」判定（纯函数，便于离线验证）

enum AgentOverviewToggle {
    /// 邮局按钮的动作要等松开才触发，而「点击外部」监听在按下时就已经把浮层收起。
    /// 判断随后到来的这一次动作是不是把它收起的那次点击：时间（`sameClickWindow` 内）和鼠标位置
    /// （`sameClickDistance` 内）都对得上才算。只看时间的话，先点了停靠栏里别的按钮、紧接着点邮局按钮的
    /// 那一下会被误当成「收起」吞掉。
    static let sameClickWindow: TimeInterval = 0.35
    static let sameClickDistance: CGFloat = 10

    static func isSameClick(dismissedAt: Date?, dismissedAtPoint: NSPoint, now: Date, mouse: NSPoint) -> Bool {
        guard let dismissedAt else { return false }
        guard now.timeIntervalSince(dismissedAt) < sameClickWindow else { return false }
        return hypot(mouse.x - dismissedAtPoint.x, mouse.y - dismissedAtPoint.y) < sameClickDistance
    }
}

// MARK: - 尺寸与定位（视图与 AppDelegate 共用，保证面板尺寸与内容严格一致）

enum AgentOverviewMetrics {
    /// 行尾有「去处理」「发起」「交给它的」三个按钮。336 的时候带角标的角色行文字格只剩 101pt，
    /// 第二行放不下「活跃 · 自动关联 Gemini」（103pt），状态词整个被挤掉。
    static let width: CGFloat = 352
    /// 顶栏两行：标题 + 项目切换 + 「打开完整邮局」；本地 MCP 服务状态。
    static let headerHeight: CGFloat = 66
    /// 顶栏下面的一行：进行中的任务数 + 熔断提示，点开这个项目的任务看板。没有项目时留白占位，高度不变。
    static let taskRowHeight: CGFloat = 30
    static let rowHeight: CGFloat = 54
    static let rowSpacing: CGFloat = 4
    static let listInset: CGFloat = 8
    static let emptyHeight: CGFloat = 92
    static let maxHeight: CGFloat = 520
    /// 与停靠栏的间距、与屏幕可见区域边缘的最小间距。
    static let gap: CGFloat = 4
    static let screenInset: CGFloat = 4

    /// 角色列表区的高度：超出 `maxHeight` 的部分在列表内滚动。
    static func listHeight(roleCount: Int) -> CGFloat {
        if roleCount <= 0 { return emptyHeight }
        let rows = CGFloat(roleCount)
        let needed = listInset * 2 + rows * rowHeight + (rows - 1) * rowSpacing
        return min(needed, maxHeight - headerHeight - taskRowHeight)
    }

    static func height(roleCount: Int) -> CGFloat {
        headerHeight + taskRowHeight + listHeight(roleCount: roleCount)
    }

    /// 面板位置（纯函数，便于离线验证）：贴着停靠栏、挨着点击处（邮局按钮所在），整体夹在 `visible` 内。
    static func frame(dock: DockPosition, hudFrame: NSRect, anchor: NSPoint, visible: NSRect, size: NSSize) -> NSRect {
        var origin: NSPoint
        switch dock {
        case .left:
            origin = NSPoint(x: hudFrame.maxX + gap, y: anchor.y - size.height / 2)
        case .right:
            origin = NSPoint(x: hudFrame.minX - gap - size.width, y: anchor.y - size.height / 2)
        case .top:
            // 邮局按钮在横条靠右的一端：面板右缘对到点击处再偏右一点，整块面板往左边展开
            origin = NSPoint(x: anchor.x - size.width + 14, y: hudFrame.minY - gap - size.height)
        case .bottom:
            origin = NSPoint(x: anchor.x - size.width + 14, y: hudFrame.maxY + gap)
        case .popover:
            // 菜单栏弹窗没有「贴边」可言：停靠栏下方放得下就放下方，否则放上方；右缘与停靠栏对齐
            let fitsBelow = hudFrame.minY - gap - size.height >= visible.minY + screenInset
            origin = NSPoint(
                x: hudFrame.maxX - size.width,
                y: fitsBelow ? hudFrame.minY - gap - size.height : hudFrame.maxY + gap
            )
        }

        let minX = visible.minX + screenInset
        let minY = visible.minY + screenInset
        return NSRect(
            x: min(max(origin.x, minX), max(minX, visible.maxX - size.width - screenInset)),
            y: min(max(origin.y, minY), max(minY, visible.maxY - size.height - screenInset)),
            width: size.width,
            height: size.height
        )
    }
}

// MARK: - 速览浮层内容

/// 「AI 协作」速览浮层的内容：项目切换、本地 MCP 服务状态、当前项目已注册的角色。
/// 面板本身（位置 / 收起 / Esc）由 AppDelegate 负责，外观与 HUDPanel 一致。
struct AgentCollaborationOverviewView: View {
    @ObservedObject var store: StageStore
    let onClose: () -> Void
    /// 打开完整邮局；带定位请求时选中项目并落到某个角色上。
    let onOpenMailWindow: (MailFocusRequest?) -> Void

    var body: some View {
        let project = store.agentOverviewProject
        VStack(spacing: 0) {
            header(project: project)
            Divider().opacity(0.22)
            if let project {
                taskRow(project)
            } else {
                // 没有项目时这一行留白：面板高度是 AppDelegate 按固定的几段算的，不能少一段
                Spacer().frame(height: AgentOverviewMetrics.taskRowHeight)
            }
            if let project {
                roleList(project)
            } else {
                emptyState
            }
        }
        .frame(width: AgentOverviewMetrics.width)
        .frame(height: AgentOverviewMetrics.height(roleCount: project?.roles.count ?? 0))
        .background(VisualEffectBackground(material: .hudWindow, lightMaterial: .menu, blendingMode: .behindWindow))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
    }

    // MARK: 顶栏

    private func header(project: MailProjectSummary?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "person.2")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("AI 协作")
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize()
                projectPicker(project: project)
                Spacer(minLength: 6)
                Button("打开协作台") {
                    onOpenMailWindow(nil)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            serverStatus
        }
        .padding(.horizontal, 12)
        .frame(height: AgentOverviewMetrics.headerHeight)
    }

    @ViewBuilder
    private func projectPicker(project: MailProjectSummary?) -> some View {
        Menu {
            ForEach(store.mailProjects) { item in
                Button {
                    store.agentOverviewProjectID = item.id
                } label: {
                    HStack(spacing: 5) {
                        Text(item.project.displayName)
                        if item.unreadCount > 0 {
                            Text("\(item.unreadCount) 条待处理")
                        }
                        if item.id == project?.id {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            // 无边框菜单会把 label 拍平成原生按钮的「图片 + 标题」：HStack 里的字号、颜色不生效，
            // 内边距和背景更是贴不住按钮。所以整行做成一个 Text（同 MailRoleFilterChip），胶囊挂在菜单外面。
            pickerLabel(project: project)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(Color.accentColor.opacity(0.14), in: Capsule())
        // 项目名再长也不能把「打开完整协作台」挤出面板
        .frame(maxWidth: 150)
    }

    private func pickerLabel(project: MailProjectSummary?) -> Text {
        var text = Text(project?.project.displayName ?? "选择项目")
        if store.mailProjects.count > 1 {
            text = text + Text(" ") + Text(Image(systemName: "chevron.down"))
                .font(.system(size: 7.5, weight: .bold))
        }
        return text
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Color.accentColor)
    }

    private var serverStatus: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(serverStatusColor)
                .frame(width: 6, height: 6)
            Text(serverStatusText)
                .font(.system(size: 10, design: .monospaced).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("本地 MCP 服务：\(store.agentMCPStatus.shortLabel)")
    }

    /// 浮层里只写状态和端口：`shortLabel` 带整个 URL（`http://127.0.0.1:<端口>/mcp`），在 336pt 宽的顶栏里挤不下。
    private var serverStatusText: String {
        switch store.agentMCPStatus {
        case .running(let port):
            return "本地 MCP · 运行中 · 端口 \(port)"
        case .stopped, .starting, .failed:
            return "本地 MCP · \(store.agentMCPStatus.shortLabel)"
        }
    }

    private var serverStatusColor: Color {
        switch store.agentMCPStatus {
        case .running: return Color.statusGreen
        case .starting: return Color.statusOrange
        case .stopped: return .secondary
        case .failed: return Color.statusRed
        }
    }

    // MARK: 任务概况

    /// 顶栏下面的一行：进行中的任务数和熔断提示。点一下打开这个项目的任务看板。
    private func taskRow(_ project: MailProjectSummary) -> some View {
        let broken = project.circuitBrokenTasksCount
        return Button {
            onOpenMailWindow(MailFocusRequest(projectID: project.id, role: "", intent: .board))
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("任务")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("\(project.openTasksCount) 个进行中")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if broken > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text("\(broken) 个熔断待人工")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.statusRed)
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: AgentOverviewMetrics.taskRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("打开任务看板：执行图、任务树和每个任务的活动流")
        .accessibilityLabel("任务：\(project.openTasksCount) 个进行中\(broken > 0 ? "，\(broken) 个熔断待人工" : "")，点开任务看板")
    }

    // MARK: 角色列表

    private func roleList(_ project: MailProjectSummary) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: AgentOverviewMetrics.rowSpacing) {
                ForEach(project.roles) { role in
                    AgentOverviewRoleRow(
                        role: role,
                        // 已经在停靠栏里的应用直接用它的路径取图标，不依赖 LaunchServices 按 Bundle ID 能查到
                        appPath: store.managedApps.first { $0.bundleIdentifier == role.bundleID }?.appPath,
                        appName: { store.mailAppName(forBundleID: $0) },
                        bindingCandidates: store.mailBindingCandidates,
                        onActivate: {
                            // 已绑定 App 的角色：切到它在关联 App 里的项目窗口（按项目挑窗口、拉到最前，和「去处理」同一套匹配）；
                            // 没绑定的退而打开它的收件箱
                            if role.bundleID != nil {
                                store.switchToMailRole(role, projectID: project.id)
                                onClose()
                            } else {
                                onOpenMailWindow(MailFocusRequest(
                                    projectID: project.id, role: role.role, intent: .inbox
                                ))
                            }
                        },
                        onCompose: {
                            onOpenMailWindow(MailFocusRequest(
                                projectID: project.id, role: role.role, intent: .compose
                            ))
                        },
                        onInbox: {
                            onOpenMailWindow(MailFocusRequest(
                                projectID: project.id, role: role.role, intent: .inbox
                            ))
                        },
                        onBind: { bundleID in
                            do {
                                try store.setMailRoleBinding(projectID: project.id, role: role.role, bundleID: bundleID)
                            } catch {
                                // 浮层里没有 toast：失败时只响一声，界面保持原样
                                NSSound.beep()
                            }
                        },
                        onDispatch: { mode in
                            guard let request = store.makeMailDispatchRequest(
                                projectID: project.id, role: role.role, target: .roleUnread(unreadCount: role.unreadCount)
                            ) else { return }
                            // 目标 App 会被切到前台，浮层先收起（免得盖在它上面）
                            if mode != .copyOnly { onClose() }
                            store.dispatchMail(request, mode: mode)
                        },
                        onDiagnose: {
                            Task { @MainActor in
                                await store.diagnoseMailRoleApp(projectID: project.id, role: role.role)
                            }
                        }
                    )
                }
            }
            .padding(AgentOverviewMetrics.listInset)
        }
        .frame(height: AgentOverviewMetrics.listHeight(roleCount: project.roles.count))
    }

    private var emptyState: some View {
        VStack(spacing: 5) {
            Image(systemName: "tray")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(.secondary)
            Text("还没有已注册的项目与角色")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text("Agent 调用 stagebar-mail 的 register_session 后会出现在这里")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .frame(height: AgentOverviewMetrics.emptyHeight)
    }
}

// MARK: - 角色行

/// 速览浮层里的一行：关联 App 的图标、`角色 · Agent`、活跃状态与最近心跳、关联的是哪个 App、未读数，以及「去处理」「发起」「交给它的」。
private struct AgentOverviewRoleRow: View {
    let role: MailRoleSummary
    var appPath: String?
    /// Bundle ID → 应用名；找不到时原样显示 Bundle ID。
    let appName: (String) -> String?
    let bindingCandidates: [MailBindingCandidate]
    let onActivate: () -> Void
    let onCompose: () -> Void
    let onInbox: () -> Void
    /// `nil` 恢复自动，`""` 取消关联，其余为改绑到这个 Bundle ID（见 `AgentMailStore.setRoleBinding`）。
    let onBind: (String?) -> Void
    /// 「去处理」这个角色的全部待处理。
    var onDispatch: ((MailDispatchMode) -> Void)? = nil
    var onDiagnose: (() -> Void)? = nil

    @State private var isHovered = false

    /// 第二行前半：活跃状态与最近心跳。浮层只有 336pt 宽，没注册过会话的角色把「未注册会话」省掉
    /// （灰点已经说明了这一点），给后面的「已关联 X」留位置。
    private var activityText: String {
        if role.sessionCount == 0, role.lastSeenAt > 0 {
            return "最近收发 \(AgentMailNormalizer.formatRelativeTime(ms: role.lastSeenAt))"
        }
        return role.activityLine
    }

    private var nameText: some View {
        Text(role.role)
            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(.primary)
            .lineLimit(1)
    }

    @ViewBuilder
    private var agentText: some View {
        if let agent = role.latestAgentName {
            Text("· \(agent)")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// 第二行后半：关联的是哪个 App。
    private var bindingText: String {
        role.bindingLine(appName: appName)
    }

    private var detailLine: String {
        "\(activityText) · \(bindingText)"
    }

    /// 活跃时间的短形式：只留状态、去掉时间。
    private var shortActivityText: String {
        if role.sessionCount == 0, role.lastSeenAt > 0 { return "最近收发" }
        return role.activityLine.components(separatedBy: " · ").first ?? role.activityLine
    }

    private func detailLine(_ activity: String) -> some View {
        HStack(spacing: 4) {
            Text(activity)
                .lineLimit(1)
                .fixedSize()
            Text("·")
                .fixedSize()
            Text(bindingText)
                .lineLimit(1)
                .fixedSize()
        }
    }

    /// 第二行：活跃状态在前，关联的 App 在后。关联的是哪个 App 必须完整（「去处理」就切到它那儿）。
    /// 带角标和「去处理」的行里文字格只有 117pt 上下，完整的一行（149pt）放不下：先去掉时间，
    /// 再放不下就只留关联的 App——不能让活跃时间被挤成一个孤零零的「…」。
    private var detail: some View {
        ViewThatFits(in: .horizontal) {
            detailLine(activityText)
            detailLine(shortActivityText)
            Text(bindingText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.system(size: 9.5))
        .foregroundStyle(.secondary)
    }

    var body: some View {
        HStack(spacing: 8) {
            // 左半边（图标、角色、活跃状态、未读数）整体是一个按钮；右侧「去处理」「发起」「交给它的」各自独立。
            // 不在外层再挂点击手势：手势套着按钮时，点击命中和无障碍焦点会叠在一起
            Button(action: onActivate) {
                HStack(spacing: 8) {
                    MailAppIcon(bundleID: role.bundleID, appPath: appPath)

                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(role.isRecentlyActive ? Color.statusGreen : Color.secondary.opacity(0.45))
                                .frame(width: 6, height: 6)
                            // 角色名必须完整。行尾多了「去处理」、按钮又变长之后这一格只剩 100pt 出头：
                            // 两个一起放得下就都放，放不下先去掉后面的「· Agent」，不能把角色名截成「plann…」
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 4) {
                                    nameText
                                    agentText
                                }
                                nameText
                            }
                        }

                        detail
                    }

                    Spacer(minLength: 4)

                    if role.unreadCount > 0 {
                        UnreadMailBadge(count: role.unreadCount)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(role.role)，\(detailLine)")

            // 有待处理才出现「去处理」（纸飞机）：地方紧，只放图标
            if role.unreadCount > 0, let onDispatch {
                MailDispatchButton(targetName: role.role, onDispatch: onDispatch)
            }

            AgentOverviewRoleRow.actionButton("发起", action: onCompose)
            AgentOverviewRoleRow.actionButton("交给它的", action: onInbox)
        }
        .padding(.horizontal, 8)
        .frame(height: AgentOverviewMetrics.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.10) : Color.primary.opacity(0.045))
        )
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("向 \(role.role) 发起协作…", action: onCompose)
            Button("查看交给 \(role.role) 的协作", action: onInbox)
            if role.bundleID != nil {
                Button("切到关联的 App", action: onActivate)
            }
            if role.unreadCount > 0, let onDispatch {
                Divider()
                Menu("去处理 \(role.unreadCount) 条待处理动态") {
                    MailDispatchMenuItems(onDispatch: onDispatch)
                }
            }
            Divider()
            Menu("关联到 App") {
                MailRoleBindingMenuItems(role: role, candidates: bindingCandidates, onBind: onBind)
            }
            if role.bundleID != nil, let onDiagnose {
                Button("探测关联 App 的窗口元素（复制诊断）", action: onDiagnose)
            }
        }
    }

    private static func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(Color.primary.opacity(0.08), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
