import AppKit
import SwiftUI

struct ACPWorkspaceView: View {
    @ObservedObject var store: StageStore
    var isEmbeddedInCollabWindow: Bool = false
    @State private var collapsedProjectIDs: Set<String> = []

    private var adHocSessions: [ACPSessionController] {
        store.acpSessions.filter { $0.projectID == nil }
    }

    var body: some View {
        ZStack {
            VisualEffectBackground(material: .underWindowBackground, blendingMode: .behindWindow)
                .ignoresSafeArea()

            HStack(spacing: 0) {
                projectSidebar
                    .frame(width: 248)

                Divider().opacity(0.22)

                VStack(spacing: 0) {
                    if let active = store.activeACPSession {
                        activeInstanceHeader(for: active)
                        Divider().opacity(0.22)
                        ACPActiveSessionPane(session: active)
                    } else {
                        emptyWorkspaceHeader
                        Divider().opacity(0.22)
                        emptyWorkspacePlaceholder
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Left Sidebar: 项目层级 → ACP 实例树

    private var projectSidebar: some View {
        VStack(spacing: 0) {
            // 独立窗口时顶部留出原生红绿灯空间；嵌入统一协作台时顶栏已在外层
            HStack(spacing: 6) {
                if !isEmbeddedInCollabWindow {
                    Spacer().frame(width: 66)
                } else {
                    Spacer().frame(width: 10)
                }
                Text("项目 ACP 实例")
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 4)
                if !store.acpSessions.isEmpty {
                    Text(store.acpCompactMemory)
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                Button {
                    store.openAICollaborationSettings()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("在「AI 协作」中管理 Agent Pool 模板")
            }
            .padding(.trailing, 10)
            .frame(height: isEmbeddedInCollabWindow ? 38 : 44)
            .background(isEmbeddedInCollabWindow ? Color.primary.opacity(0.03) : Color.contrastInk(0.16))

            Divider().opacity(0.20)

            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if store.mailProjects.isEmpty && adHocSessions.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("尚未创建协作项目")
                                .font(.system(size: 11.5, weight: .medium))
                            Text("可在协作台新建项目，或点底部「选目录新建独立会话」直接按目录启动 ACP 实例。")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                    }

                    ForEach(store.mailProjects) { project in
                        projectGroupSection(project)
                    }

                    if !adHocSessions.isEmpty {
                        adHocGroupSection
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }

            Divider().opacity(0.20)

            // 底部：自由目录新建独立实例
            HStack(spacing: 6) {
                Menu {
                    if store.availableACPPoolTemplates.isEmpty {
                        Button("前往「AI 协作」添加 ACP Agent…") {
                            store.openAICollaborationSettings()
                        }
                    } else {
                        ForEach(store.availableACPPoolTemplates) { template in
                            Button("选择目录启动 \(template.displayName)…") {
                                pickDirectoryAndCreateAdHocSession(template: template)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 11))
                        Text("选目录新建独立会话")
                            .font(.system(size: 11, weight: .medium))
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                }
                .menuStyle(.borderlessButton)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(Color.contrastInk(0.08))
    }

    @ViewBuilder
    private func projectGroupSection(_ summary: MailProjectSummary) -> some View {
        let isCollapsed = collapsedProjectIDs.contains(summary.id)
        let instances = store.acpSessions.filter { $0.projectID == summary.id }
        let roles = store.fetchProjectRoles(projectID: summary.id)
        let acpRoles = roles.filter { role in
            guard let aid = role.agentID else { return false }
            return store.availableACPPoolTemplates.contains(where: { $0.agentID == aid })
        }
        let projectName = summary.project.displayName
        let projectRoot = summary.project.rootPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Button {
                    if isCollapsed {
                        collapsedProjectIDs.remove(summary.id)
                    } else {
                        collapsedProjectIDs.insert(summary.id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 11)
                        Image(systemName: "folder.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.accentColor)
                        Text(projectName)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        if !instances.isEmpty {
                            Text("\(instances.count)")
                                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Menu {
                    if !acpRoles.isEmpty {
                        Section("按项目角色启动") {
                            ForEach(acpRoles) { role in
                                let agentName = store.availableACPPoolTemplates.first(where: { $0.agentID == role.agentID })?.displayName ?? ""
                                Button("\(role.role) · \(agentName)") {
                                    _ = store.launchACPRoleSession(project: summary, role: role, forceNew: false)
                                }
                            }
                        }
                    }

                    if !store.availableACPPoolTemplates.isEmpty {
                        Section("从 Agent Pool 新建独立实例（可多开）") {
                            ForEach(store.availableACPPoolTemplates) { template in
                                Button("新建 \(template.displayName) 实例") {
                                    let cwd = projectRoot.isEmpty ? store.resolvedACPWorkingDirectory : projectRoot
                                    _ = store.createProjectACPSession(
                                        projectID: summary.id,
                                        projectName: projectName,
                                        workingDirectory: cwd,
                                        agentRecord: template,
                                        roleName: nil,
                                        autoConnect: true
                                    )
                                }
                            }
                        }
                    } else {
                        Button("前往「AI 协作」添加 ACP Agent…") {
                            store.openAICollaborationSettings()
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("在「\(projectName)」下新建或启动 ACP 实例（支持同类多开）")
            }
            .padding(.horizontal, 4)

            if !isCollapsed {
                if instances.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("暂无运行中的 ACP 实例")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 16)

                        if !acpRoles.isEmpty {
                            HStack(spacing: 5) {
                                ForEach(acpRoles.prefix(3)) { role in
                                    Button {
                                        _ = store.launchACPRoleSession(project: summary, role: role, forceNew: false)
                                    } label: {
                                        HStack(spacing: 3) {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 8))
                                            Text(role.role)
                                                .font(.system(size: 10, weight: .medium))
                                        }
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                    .help("启动「\(projectName)」的 \(role.role) ACP 实例")
                                }
                            }
                            .padding(.leading, 16)
                        }
                    }
                    .padding(.vertical, 2)
                } else {
                    VStack(spacing: 4) {
                        ForEach(instances) { session in
                            ACPProjectInstanceRow(
                                session: session,
                                isSelected: store.activeACPSessionID == session.id,
                                onSelect: { store.selectACPSession(session.id) },
                                onClose: { store.closeACPSession(session.id) }
                            )
                        }
                    }
                    .padding(.leading, 8)
                }
            }
        }
    }

    private var adHocGroupSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "terminal")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Text("独立目录会话")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("\(adHocSessions.count)")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08), in: Capsule())
                Spacer()
            }
            .padding(.horizontal, 4)

            VStack(spacing: 4) {
                ForEach(adHocSessions) { session in
                    ACPProjectInstanceRow(
                        session: session,
                        isSelected: store.activeACPSessionID == session.id,
                        onSelect: { store.selectACPSession(session.id) },
                        onClose: { store.closeACPSession(session.id) }
                    )
                }
            }
            .padding(.leading, 8)
        }
    }

    // MARK: - Right Header (Active Instance Breadcrumb & Controls)

    private var emptyWorkspaceHeader: some View {
        HStack(spacing: 8) {
            Text("项目 ACP 会话工作台")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(height: isEmbeddedInCollabWindow ? 38 : 44)
        .background(isEmbeddedInCollabWindow ? Color.primary.opacity(0.03) : Color.contrastInk(0.18))
    }

    private func activeInstanceHeader(for session: ACPSessionController) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                if let projectName = session.projectDisplayName, !projectName.isEmpty {
                    Text(projectName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }

                if let role = session.roleName, !role.isEmpty {
                    Text(role)
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }

                Text(session.instanceTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)

                Text(session.isDispatchedSession ? "调度" : session.agent.badgeText)
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(session.isDispatchedSession ? Color.accentColor : Color.statusGreen)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        (session.isDispatchedSession ? Color.accentColor : Color.statusGreen).opacity(0.14),
                        in: Capsule()
                    )
            }

            Spacer(minLength: 8)

            sessionControlsBar(for: session)
        }
        .padding(.horizontal, 14)
        .frame(height: isEmbeddedInCollabWindow ? 38 : 44)
        .background(isEmbeddedInCollabWindow ? Color.primary.opacity(0.03) : Color.contrastInk(0.18))
    }

    @ViewBuilder
    private func sessionControlsBar(for session: ACPSessionController) -> some View {
        HStack(spacing: 6) {
            if !session.isDispatchedSession {
                Menu {
                    Button {
                        session.setPermissionPolicy(.askHuman)
                    } label: {
                        HStack {
                            if session.permissionPolicy == .askHuman { Image(systemName: "checkmark") }
                            Text("逐次审批（默认，最安全）")
                        }
                    }
                    Button {
                        session.setPermissionPolicy(.autoSafe)
                    } label: {
                        HStack {
                            if session.permissionPolicy == .autoSafe { Image(systemName: "checkmark") }
                            Text("工作区安全放行（目录内常规操作免审批）")
                        }
                    }
                    Divider()
                    Button {
                        session.setPermissionPolicy(.autoAll)
                    } label: {
                        HStack {
                            if session.permissionPolicy == .autoAll { Image(systemName: "checkmark") }
                            Text("全部自动放行（跳过所有审批）")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: permissionIcon(session.permissionPolicy))
                            .font(.system(size: 10))
                            .foregroundStyle(permissionColor(session.permissionPolicy))
                        Text(permissionLabel(session.permissionPolicy))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(session.permissionPolicy == .autoAll ? Color.statusOrange : .primary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        session.permissionPolicy == .autoAll
                            ? Color.statusOrange.opacity(0.14)
                            : Color.primary.opacity(0.08)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("实时切换当前会话的权限审批策略（免重启立即生效）")
            }

            if !session.isDispatchedSession, (!session.availableModels.isEmpty || session.currentModelDisplayName != nil) {
                Menu {
                    if session.availableModels.isEmpty {
                        Text("会话连接就绪后自动加载模型列表")
                    } else {
                        ForEach(session.availableModels) { option in
                            Button {
                                session.setModel(option.id)
                            } label: {
                                HStack {
                                    if session.currentModelID == option.id {
                                        Image(systemName: "checkmark")
                                    }
                                    Text(option.description.isEmpty ? option.name : "\(option.name) · \(option.description)")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if session.isSwitchingModel {
                            ProgressView().controlSize(.mini).scaleEffect(0.75)
                        } else {
                            Image(systemName: "cpu")
                                .font(.system(size: 10))
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(session.currentModelDisplayName ?? "模型")
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(session.availableModels.isEmpty || session.isSwitchingModel)
                .help("切换当前 ACP 实例使用的模型（仅影响此会话）")
            }

            Button {
                if session.projectID == nil && !session.isDispatchedSession {
                    pickWorkingDirectory(for: session)
                } else {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: session.workingDirectory)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                    Text(shortPath(session.workingDirectory))
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help(session.projectID == nil ? "切换工作目录：\(session.workingDirectory)" : "项目工作目录（点击在访达中打开）：\(session.workingDirectory)")

            if session.childPID != nil {
                Text("\(session.formattedMemory) · \(session.formattedCPU)")
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            if !session.isDispatchedSession {
                Button {
                    session.startNewSession()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 24)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("在当前实例中重置新对话（session/new）")

                Button {
                    session.connect()
                } label: {
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 24)
                        .background(Color.primary.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("重连该 ACP 实例进程")
            }

            Button {
                store.closeACPSession(session.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 24)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("关闭该实例并回收其子进程")
        }
    }

    // MARK: - Empty Workspace Placeholder

    private var emptyWorkspacePlaceholder: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
            Text("按项目启动你的 ACP 会话实例")
                .font(.system(size: 15, weight: .semibold))
            Text("每个 ACP 实例归属于具体项目（对应 TUI Agent 的单个独立会话），同一项目可按需多开多个同类实例并行工作，关闭即释放子进程。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            if store.availableACPPoolTemplates.isEmpty {
                Button("前往「AI 协作」添加 ACP Agent") {
                    store.openAICollaborationSettings()
                }
                .buttonStyle(.borderedProminent)
            } else if let firstProject = store.mailProjects.first {
                let firstName = firstProject.project.displayName
                let firstRoot = firstProject.project.rootPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let roles = store.fetchProjectRoles(projectID: firstProject.id).filter { role in
                    guard let aid = role.agentID else { return false }
                    return store.availableACPPoolTemplates.contains(where: { $0.agentID == aid })
                }
                if !roles.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(roles) { role in
                            let agentName = store.availableACPPoolTemplates.first(where: { $0.agentID == role.agentID })?.displayName ?? ""
                            Button {
                                _ = store.launchACPRoleSession(project: firstProject, role: role, forceNew: false)
                            } label: {
                                Label("启动 \(firstName) · \(role.role)（\(agentName)）", systemImage: "play.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                        }
                    }
                    .padding(.top, 4)
                } else {
                    HStack(spacing: 8) {
                        ForEach(store.availableACPPoolTemplates.prefix(3)) { template in
                            Button("在 \(firstName) 启动 \(template.displayName)") {
                                let cwd = firstRoot.isEmpty ? store.resolvedACPWorkingDirectory : firstRoot
                                _ = store.createProjectACPSession(
                                    projectID: firstProject.id,
                                    projectName: firstName,
                                    workingDirectory: cwd,
                                    agentRecord: template
                                )
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(.top, 4)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - Directory Pickers & Helpers

    private func pickWorkingDirectory(for session: ACPSessionController) {
        let panel = NSOpenPanel()
        panel.title = "选择 ACP 实例工作目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: session.workingDirectory)
        if panel.runModal() == .OK, let url = panel.url {
            session.connect(cwd: url.path)
        }
    }

    private func pickDirectoryAndCreateAdHocSession(template: AgentRecord) {
        let panel = NSOpenPanel()
        panel.title = "为 \(template.displayName) 选择工作目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: store.resolvedACPWorkingDirectory)
        guard panel.runModal() == .OK, let url = panel.url else { return }

        // 如果选中的目录正好命中某个已登记项目，则自动归入该项目下
        let matched = store.mailProjects.first(where: { summary in
            guard let root = summary.project.rootPath, !root.isEmpty else { return false }
            return root == url.path
        })
        _ = store.createProjectACPSession(
            projectID: matched?.id,
            projectName: matched?.project.displayName ?? url.lastPathComponent,
            workingDirectory: url.path,
            agentRecord: template,
            roleName: nil,
            autoConnect: true
        )
    }

    private func permissionLabel(_ policy: HeadlessPermissionPolicy) -> String {
        switch policy {
        case .askHuman: return "逐次审批"
        case .autoSafe: return "安全放行"
        case .autoAll: return "全放行"
        }
    }

    private func permissionIcon(_ policy: HeadlessPermissionPolicy) -> String {
        switch policy {
        case .askHuman: return "hand.raised.fill"
        case .autoSafe: return "checkmark.shield.fill"
        case .autoAll: return "bolt.shield.fill"
        }
    }

    private func permissionColor(_ policy: HeadlessPermissionPolicy) -> Color {
        switch policy {
        case .askHuman: return .secondary
        case .autoSafe: return Color.statusGreen
        case .autoAll: return Color.statusOrange
        }
    }

    private func shortPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        let display = path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
        let components = display.split(separator: "/")
        if components.count > 2 {
            return ".../" + components.suffix(2).joined(separator: "/")
        }
        return display
    }
}

// MARK: - Project Tree Instance Row

private struct ACPProjectInstanceRow: View {
    @ObservedObject var session: ACPSessionController
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovering = false

    private var stateDotColor: Color {
        switch session.runState {
        case .disconnected:
            return Color.secondary.opacity(0.45)
        case .ready:
            return session.childPID != nil ? Color.statusGreen : Color.secondary.opacity(0.45)
        case .connecting, .thinking:
            return Color.accentColor
        case .needsApproval:
            return Color.statusOrange
        case .error:
            return Color.statusRed
        }
    }

    private var statusSummaryText: String {
        let modelTag = session.currentModelDisplayName.map { "\($0) · " } ?? ""
        switch session.runState {
        case .disconnected:
            return "\(modelTag)空闲"
        case .ready:
            return session.childPID != nil ? "\(modelTag)空闲 · \(session.formattedMemory)" : "\(modelTag)空闲"
        case .connecting:
            return "\(modelTag)运行中 · 启动进程…"
        case .thinking:
            return session.childPID != nil ? "\(modelTag)运行中 · \(session.formattedMemory)" : "\(modelTag)运行中…"
        case .needsApproval:
            return "\(modelTag)待审批"
        case .error(let msg):
            return "异常：\(msg)"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onSelect) {
                HStack(alignment: .center, spacing: 7) {
                    Circle()
                        .fill(stateDotColor)
                        .frame(width: 7, height: 7)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(session.instanceTitle)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .primary : .secondary)
                                .lineLimit(1)

                            if session.runState == .needsApproval {
                                Text("待审批")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.unreadBadgeText)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(Color.statusOrange, in: Capsule())
                            } else if let role = session.roleName, !role.isEmpty {
                                Text(session.isDispatchedSession ? "调度·\(role)" : role)
                                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .lineLimit(1)
                            }
                        }

                        Text(statusSummaryText)
                            .font(.system(size: 10))
                            .foregroundStyle(isErrorState ? Color.statusRed : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovering || isSelected {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help("关闭此 ACP 实例并回收进程")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isSelected ? Color.primary.opacity(0.11) : (isHovering ? Color.primary.opacity(0.05) : Color.clear))
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
        )
        .onHover { hovering in
            isHovering = hovering
        }
        .help(session.dispatchedTaskTitle.map { "后台派发任务：\($0)" } ?? "\(session.instanceTitle) · \(session.workingDirectory)")
    }

    private var isErrorState: Bool {
        if case .error = session.runState { return true }
        return false
    }
}

// MARK: - Active Session Pane

private struct ACPActiveSessionPane: View {
    @ObservedObject var session: ACPSessionController

    var body: some View {
        VStack(spacing: 0) {
            if case .error(let errText) = session.runState {
                errorBanner(errText)
            }

            if session.messages.isEmpty {
                emptyConversationView
            } else {
                conversationScrollView
            }

            if let perm = session.pendingPermission {
                permissionCard(perm)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
            }

            Divider().opacity(0.20)
            composerBar
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.statusRed)
            Text(message)
                .font(.system(size: 11.5))
                .lineLimit(2)
            Spacer()
            Button("重试连接") {
                session.connect()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.statusRed.opacity(0.14))
    }

    private var emptyConversationView: some View {
        VStack(spacing: 12) {
            Spacer()

            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.accentColor.opacity(0.16))
                    .frame(width: 52, height: 52)
                Image(systemName: session.agent.symbolName)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

            Text(session.agent.displayName)
                .font(.system(size: 18, weight: .semibold))

            HStack(spacing: 8) {
                Text(session.agent.badgeText)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.statusGreen)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.statusGreen.opacity(0.16))
                    .clipShape(Capsule())

                if !session.agent.versionText.isEmpty {
                    Text("v\(session.agent.versionText)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Text("状态：\(session.runState.label)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Text(session.agent.commandPath)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)

            if session.runState == .connecting {
                ProgressView("正在唤醒 ACP 进程…")
                    .controlSize(.small)
                    .padding(.top, 4)
            } else {
                Text("当前处于空闲待命，直接在下方输入指令或通过 MCP 派单即可自动唤醒执行")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var conversationScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(session.messages) { msg in
                        ACPMessageBubble(message: msg, agentSymbol: session.agent.symbolName)
                            .id(msg.id)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
            }
            .onChange(of: session.messages.count) { _, _ in
                if let last = session.messages.last {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func permissionCard(_ perm: ACPPermissionRequest) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(Color.statusOrange)
                Text("Permission Required (ACP) · \(perm.title)")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
            }

            if !perm.detail.isEmpty {
                Text(perm.detail)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.9))
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.contrastInk(0.35))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
            }

            HStack(spacing: 8) {
                Spacer()
                ForEach(perm.options) { opt in
                    let isAllow = opt.kind.contains("allow") || opt.optionId.lowercased().contains("allow")
                    let isOnce = opt.kind == "allow_once" || (isAllow && opt.optionId.lowercased().contains("once"))
                    Button(opt.name) {
                        session.respondToPermission(opt)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isOnce ? Color.onAccent : Color.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        isOnce
                            ? Color.accentColor
                            : (isAllow ? Color.primary.opacity(0.14) : Color.statusRed.opacity(0.22))
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }
            }
        }
        .padding(14)
        .background(Color.statusOrange.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.statusOrange.opacity(0.75), Color.accentColor.opacity(0.65)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.2
                )
        )
    }

    private var composerBar: some View {
        HStack(spacing: 10) {
            TextField("通过 ACP 向 \(session.agent.displayName) 发消息...", text: $session.inputText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8)
                )
                .onSubmit {
                    submitPrompt()
                }

            if session.runState == .thinking || session.runState == .needsApproval {
                Button {
                    session.cancelCurrentTurn()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.unreadBadgeText)
                        .frame(width: 34, height: 34)
                        .background(Color.statusRed.opacity(0.85))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("停止当前回合 (session/cancel)")
            } else {
                Button {
                    submitPrompt()
                } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.onAccent)
                        .frame(width: 34, height: 34)
                        .background(session.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.accentColor.opacity(0.35) : Color.accentColor)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(session.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color.contrastInk(0.15))
    }

    private func submitPrompt() {
        let text = session.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        session.inputText = ""
        session.sendPrompt(text)
    }
}

// MARK: - Message Bubble

private struct ACPMessageBubble: View {
    let message: ACPChatMessage
    let agentSymbol: String
    @State private var showThought = false

    var body: some View {
        if message.isUser {
            HStack {
                Spacer(minLength: 60)
                Text(message.text)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.onAccent)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.accentFill(0.75))
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: agentSymbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 26, height: 26)
                    .background(Color.accentColor.opacity(0.16))
                    .clipShape(Circle())
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 8) {
                    if !message.thought.isEmpty {
                        DisclosureGroup(isExpanded: $showThought) {
                            Text(message.thought)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .padding(.top, 4)
                        } label: {
                            Text("思考过程")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    ForEach(message.toolCalls) { tool in
                        toolCallRow(tool)
                    }

                    if !message.text.isEmpty {
                        Text(message.text)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if message.toolCalls.isEmpty && message.thought.isEmpty {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("等待 Agent 响应...")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func toolCallRow(_ tool: ACPToolCallEntry) -> some View {
        HStack(spacing: 8) {
            if tool.status == "completed" {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.statusGreen)
            } else if tool.status == "failed" {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.statusRed)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(tool.title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                if !tool.detail.isEmpty {
                    Text(tool.detail)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
        )
    }
}
