import AppKit
import SwiftUI

// MARK: - 定位请求

/// 打开协作台窗口时的定位请求：选中项目，并落到某个角色或看板上。
struct MailFocusRequest: Equatable {
    enum Intent: Equatable {
        case inbox
        case compose
        case board
    }

    let id = UUID()
    let projectID: String
    let role: String
    let intent: Intent
}

// MARK: - 角色文案

extension MailRoleSummary {
    @MainActor var activityLine: String {
        if lastSeenAt > 0 {
            let heartbeat = AgentMailNormalizer.formatRelativeTime(ms: lastSeenAt)
            if sessionCount == 0 {
                return "最近动态 \(heartbeat)"
            }
            switch status {
            case .active:
                return isRecentlyActive ? "活跃 · \(heartbeat)" : "最近活跃 · \(heartbeat)"
            case .idle:
                return "空闲 · 最近 \(heartbeat)"
            case .closed:
                return "已关闭"
            }
        }
        return "空闲待命"
    }

    @MainActor func bindingLine(appName: (String) -> String?) -> String {
        if role == "owner" {
            if let bundleID, !bundleID.isEmpty {
                return "指挥端 · \(appName(bundleID) ?? bundleID)"
            }
            return "指挥端 · 自动识别"
        }
        guard let agentID else { return "未分配 ACP Agent" }
        let name = agentDisplayName ?? agentID
        return "ACP · \(name)\(agentVerified ? " ✓" : "")"
    }
}

// MARK: - 邮局按钮的「开关」判定（纯函数，便于离线验证）

enum AgentOverviewToggle {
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
    static let width: CGFloat = 356
    static let headerHeight: CGFloat = 66
    static let taskRowHeight: CGFloat = 30
    static let rowHeight: CGFloat = 54
    static let rowSpacing: CGFloat = 4
    static let listInset: CGFloat = 8
    static let emptyHeight: CGFloat = 92
    static let maxHeight: CGFloat = 520
    static let gap: CGFloat = 4
    static let screenInset: CGFloat = 4

    static func listHeight(roleCount: Int) -> CGFloat {
        if roleCount <= 0 { return emptyHeight }
        let rows = CGFloat(roleCount)
        let needed = listInset * 2 + rows * rowHeight + (rows - 1) * rowSpacing
        return min(needed, maxHeight - headerHeight - taskRowHeight)
    }

    static func height(roleCount: Int) -> CGFloat {
        headerHeight + taskRowHeight + listHeight(roleCount: roleCount)
    }

    static func frame(dock: DockPosition, hudFrame: NSRect, anchor: NSPoint, visible: NSRect, size: NSSize) -> NSRect {
        var origin: NSPoint
        switch dock {
        case .left:
            origin = NSPoint(x: hudFrame.maxX + gap, y: anchor.y - size.height / 2)
        case .right:
            origin = NSPoint(x: hudFrame.minX - gap - size.width, y: anchor.y - size.height / 2)
        case .top:
            origin = NSPoint(x: anchor.x - size.width + 14, y: hudFrame.minY - gap - size.height)
        case .bottom:
            origin = NSPoint(x: anchor.x - size.width + 14, y: hudFrame.maxY + gap)
        case .popover:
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

struct AgentCollaborationOverviewView: View {
    @ObservedObject var store: StageStore
    let onClose: () -> Void
    let onOpenMailWindow: (MailFocusRequest?) -> Void

    /// `owner` 永远排在第一行（作为人类收件总入口），其余执行角色按名称稳定排序。
    private func orderedRoles(for project: MailProjectSummary) -> [MailRoleSummary] {
        project.roles.sorted { lhs, rhs in
            let lOwner = (lhs.role == "owner")
            let rOwner = (rhs.role == "owner")
            if lOwner != rOwner { return lOwner }
            return lhs.role < rhs.role
        }
    }

    var body: some View {
        let project = store.agentOverviewProject
        let roles = project.map(orderedRoles(for:)) ?? []
        VStack(spacing: 0) {
            header(project: project)
            Divider().opacity(0.22)
            if let project {
                taskRow(project)
            } else {
                Spacer().frame(height: AgentOverviewMetrics.taskRowHeight)
            }
            if let project {
                roleList(project, roles: roles)
            } else {
                emptyState
            }
        }
        .frame(width: AgentOverviewMetrics.width)
        .frame(height: AgentOverviewMetrics.height(roleCount: roles.count))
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
                        if item.ownerUnreadCount > 0 {
                            Text("\(item.ownerUnreadCount) 条待收件")
                        }
                        if item.id == project?.id {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            pickerLabel(project: project)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(Color.accentColor.opacity(0.14), in: Capsule())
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
            if store.acpApprovalCount > 0 {
                Spacer(minLength: 4)
                Button {
                    onClose()
                    store.openCollabACPView()
                } label: {
                    Text("待审批 \(store.acpApprovalCount)")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.unreadBadgeText)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(Color.statusOrange, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("本地 MCP 服务：\(store.agentMCPStatus.shortLabel)")
    }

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
    }

    // MARK: 角色列表

    private func roleList(_ project: MailProjectSummary, roles: [MailRoleSummary]) -> some View {
        let _ = store.acpOverviewTick
        return ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: AgentOverviewMetrics.rowSpacing) {
                ForEach(roles) { role in
                    let isOwner = (role.role == "owner")
                    let ownerBID = project.project.ownerBundleID
                    let effectiveBundleID = isOwner ? (ownerBID.isEmpty ? nil : ownerBID) : nil
                    let runtime = isOwner ? (state: ACPAgentRunState.disconnected, sessionID: nil, memoryText: nil) : store.acpRoleRuntimeInfo(projectID: project.id, role: role.role)

                    AgentOverviewRoleRow(
                        role: role,
                        isOwner: isOwner,
                        ownerBundleID: effectiveBundleID,
                        appPath: effectiveBundleID.flatMap { bid in
                            store.managedApps.first { $0.bundleIdentifier == bid }?.appPath
                        },
                        appName: { store.mailAppName(forBundleID: $0) },
                        acpRuntimeState: runtime.state,
                        acpMemoryText: runtime.memoryText,
                        agents: store.agentPoolRecords,
                        ownerCandidates: store.ownerAppCandidates,
                        onActivate: {
                            if isOwner {
                                if let bid = effectiveBundleID, !bid.isEmpty {
                                    store.switchToOwnerApp(projectID: project.id)
                                    onClose()
                                } else {
                                    onOpenMailWindow(MailFocusRequest(projectID: project.id, role: "owner", intent: .inbox))
                                }
                            } else {
                                // ACP 执行角色：直接打开协作台的 ACP 会话页签（已有实例直达，未启动则按角色启动）
                                onClose()
                                if let sid = runtime.sessionID {
                                    store.openCollabACPView(sessionID: sid)
                                } else if role.agentID != nil {
                                    _ = try? store.startProjectRoles(StartProjectRolesRequest(
                                        project: project.id,
                                        roles: [role.role],
                                        openWorkspace: true
                                    ))
                                } else {
                                    onOpenMailWindow(MailFocusRequest(projectID: project.id, role: role.role, intent: .inbox))
                                }
                            }
                        },
                        onInbox: {
                            onOpenMailWindow(MailFocusRequest(projectID: project.id, role: role.role, intent: .inbox))
                        },
                        onAssignAgent: { agentID in
                            do {
                                try store.assignRoleAgent(projectID: project.id, role: role.role, agentID: agentID)
                            } catch {
                                NSSound.beep()
                            }
                        },
                        onSelectOwnerApp: { bundleID in
                            store.setProjectOwnerApp(projectID: project.id, bundleID: bundleID)
                        },
                        onDispatch: { mode in
                            guard let request = store.makeMailDispatchRequest(
                                projectID: project.id, role: role.role, target: .roleUnread(unreadCount: role.unreadCount)
                            ) else { return }
                            if mode != .copyOnly { onClose() }
                            store.dispatchMail(request, mode: mode)
                        },
                        onClearUnread: {
                            _ = try? store.markAllRoleUnreadDone(projectID: project.id, role: role.role)
                        }
                    )
                }
            }
            .padding(AgentOverviewMetrics.listInset)
        }
        .frame(height: AgentOverviewMetrics.listHeight(roleCount: roles.count))
    }

    private var emptyState: some View {
        VStack(spacing: 5) {
            Image(systemName: "tray")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(.secondary)
            Text("还没有已注册的项目与角色")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text("在任意桌面 AI 软件里说「启动 StageBar 模式」即可自动初始化")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .frame(height: AgentOverviewMetrics.emptyHeight)
    }
}

// MARK: - 角色行（Owner 收件行 vs ACP 四态执行角色行）

private struct AgentOverviewRoleRow: View {
    let role: MailRoleSummary
    let isOwner: Bool
    let ownerBundleID: String?
    var appPath: String?
    let appName: (String) -> String?
    let acpRuntimeState: ACPAgentRunState
    let acpMemoryText: String?
    let agents: [AgentRecord]
    let ownerCandidates: [MailBindingCandidate]
    let onActivate: () -> Void
    let onInbox: () -> Void
    let onAssignAgent: (String?) -> Void
    let onSelectOwnerApp: (String?) -> Void
    let onDispatch: (MailDispatchMode) -> Void
    let onClearUnread: () -> Void

    @State private var isHovered = false

    private var statusDotColor: Color {
        if isOwner {
            return (ownerBundleID != nil) ? Color.statusGreen : Color.secondary.opacity(0.45)
        }
        switch acpRuntimeState {
        case .disconnected:
            return Color.secondary.opacity(0.45)
        case .ready:
            return acpMemoryText != nil ? Color.statusGreen : Color.secondary.opacity(0.45)
        case .connecting, .thinking:
            return Color.accentColor
        case .needsApproval:
            return Color.statusOrange
        case .error:
            return Color.statusRed
        }
    }

    private var subtitleLine: String {
        if isOwner {
            if let bid = ownerBundleID, !bid.isEmpty {
                let label = appName(bid) ?? bid
                return role.unreadCount > 0 ? "指挥端 · \(label) · \(role.unreadCount) 条待收件" : "指挥端 · \(label)"
            }
            return "指挥端 · 说「启动 StageBar 模式」自动识别"
        }
        let binding = role.bindingLine(appName: appName)
        let stateText: String = {
            switch acpRuntimeState {
            case .disconnected:
                return "空闲"
            case .ready:
                if let mem = acpMemoryText { return "空闲 · \(mem)" }
                return "空闲"
            case .connecting, .thinking:
                if let mem = acpMemoryText { return "运行中 · \(mem)" }
                return "运行中"
            case .needsApproval:
                return "待审批"
            case .error:
                return "异常"
            }
        }()
        return "\(stateText) · \(binding)"
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onActivate) {
                HStack(spacing: 8) {
                    if isOwner {
                        MailAppIcon(bundleID: ownerBundleID, appPath: appPath)
                    } else {
                        Image(systemName: "terminal")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(acpRuntimeState == .needsApproval ? Color.statusOrange : Color.accentColor)
                            .frame(width: 24, height: 24)
                            .background(
                                (acpRuntimeState == .needsApproval ? Color.statusOrange : Color.accentColor).opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                    }

                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(statusDotColor)
                                .frame(width: 6, height: 6)
                            Text(role.role)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if isOwner, let bid = ownerBundleID, let resolved = appName(bid) {
                                Text("· \(resolved)")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        Text(subtitleLine)
                            .font(.system(size: 9.5))
                            .foregroundStyle(acpRuntimeState == .needsApproval ? Color.statusOrange : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 4)

                    if isOwner, role.unreadCount > 0 {
                        UnreadMailBadge(count: role.unreadCount)
                    } else if !isOwner, acpRuntimeState == .needsApproval {
                        Text("待审批")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.unreadBadgeText)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.statusOrange, in: Capsule())
                    } else if !isOwner, case .error = acpRuntimeState {
                        Text("异常")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.unreadBadgeText)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.statusRed, in: Capsule())
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isOwner {
                if role.unreadCount > 0 {
                    MailDispatchButton(
                        targetName: "owner",
                        showsTitle: true,
                        customTitle: "去收件",
                        onDispatch: onDispatch
                    )
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                } else {
                    pillButton("日志", action: onInbox)
                }
            } else {
                pillButton(acpRuntimeState == .needsApproval ? "去审批" : "会话", action: onActivate)
                pillButton("日志", action: onInbox)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: AgentOverviewMetrics.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.10) : Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    (!isOwner && acpRuntimeState == .needsApproval) ? Color.statusOrange.opacity(0.6) : Color.clear,
                    lineWidth: 1
                )
        )
        .onHover { isHovered = $0 }
        .contextMenu {
            if isOwner {
                if role.unreadCount > 0 {
                    Menu("去收件（\(role.unreadCount) 条待收件）") {
                        MailDispatchMenuItems(isOwner: true, onDispatch: onDispatch)
                    }
                    Button("全部标为已读（消红点）", action: onClearUnread)
                    Divider()
                }
                if ownerBundleID != nil {
                    Button("切到指挥端（Owner App）", action: onActivate)
                }
                Button("查看 Owner 收件日志", action: onInbox)
                Divider()
                Menu("指定该项目的指挥端（Owner App）") {
                    OwnerAppMenuItems(
                        selectedBundleID: ownerBundleID,
                        candidates: ownerCandidates,
                        onSelect: onSelectOwnerApp
                    )
                }
            } else {
                Button("打开 \(role.role) 的 ACP 会话", action: onActivate)
                Button("查看 \(role.role) 的协作日志", action: onInbox)
                if role.unreadCount > 0 {
                    Divider()
                    Button("清除 \(role.unreadCount) 条旧未读", action: onClearUnread)
                }
                Divider()
                Menu("分配 ACP Agent") {
                    AgentPoolMenuItems(selectedAgentID: role.agentID, agents: agents, onSelect: onAssignAgent)
                }
            }
        }
    }

    private func pillButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6.5)
                .padding(.vertical, 2.5)
                .background(Color.primary.opacity(0.08), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
