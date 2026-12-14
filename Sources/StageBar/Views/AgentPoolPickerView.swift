import AppKit
import SwiftUI

// MARK: - 统一 Agent Pool 选型菜单、项目角色编辑器与连通性自检详情弹窗
//
// 严格使用 Theme.swift 语义色，不在视图里写死系统裸色。

/// 从全局纯 ACP `agents` 池为执行角色选择物理 ACP Agent 的菜单内容。
struct AgentPoolMenuItems: View {
    let selectedAgentID: String?
    let agents: [AgentRecord]
    let onSelect: (String?) -> Void

    private var acpAgents: [AgentRecord] {
        agents.filter { $0.channelType == .acp && !$0.archived }
    }

    var body: some View {
        if !acpAgents.isEmpty {
            ForEach(acpAgents) { agent in
                agentButton(agent)
            }
        } else {
            Text("ACP Agent Pool 为空，请先在偏好设置「AI 协作」中扫描添加")
                .disabled(true)
        }
        if selectedAgentID != nil {
            Divider()
            Button("取消分配（保持未分配）") {
                onSelect(nil)
            }
        }
    }

    private func agentButton(_ agent: AgentRecord) -> some View {
        let isCurrent = (selectedAgentID == agent.agentID)
        let verifiedMark = agent.isConnectivityVerified ? " ✓" : ""
        let modelSuffix = agent.modelID.isEmpty ? "" : " · \(agent.modelID)"
        let title = "\(isCurrent ? "✓ " : "")\(agent.displayName)\(verifiedMark)\(modelSuffix)"
        return Button {
            onSelect(agent.agentID)
        } label: {
            Text(title)
        }
    }
}

/// 为某个项目指定/切换指挥端（`Owner App`）桌面软件的菜单内容（支持多项目各自对应不同桌面软件）。
struct OwnerAppMenuItems: View {
    let selectedBundleID: String?
    let candidates: [MailBindingCandidate]
    let onSelect: (String?) -> Void

    var body: some View {
        if candidates.isEmpty {
            Text("未检测到桌面应用（调用 start_stagebar_mode 时会自动识别）")
                .disabled(true)
        } else {
            ForEach(candidates) { app in
                let isCurrent = (selectedBundleID == app.bundleID)
                Button("\(isCurrent ? "✓ " : "")\(app.name)") {
                    onSelect(app.bundleID)
                }
            }
        }
        if let selectedBundleID, !selectedBundleID.isEmpty {
            Divider()
            Button("恢复自动识别（清除固定绑定）") {
                onSelect("")
            }
        }
    }
}

/// 指挥角色（`owner`）行底部的桌面应用指示与切换控件。
struct OwnerAppRoleControl: View {
    let ownerBundleID: String?
    let candidates: [MailBindingCandidate]
    let appName: (String) -> String?
    let appPath: (String) -> String?
    let onSelectOwnerApp: (String?) -> Void

    @State private var isHovered = false

    var body: some View {
        Menu {
            OwnerAppMenuItems(
                selectedBundleID: ownerBundleID,
                candidates: candidates,
                onSelect: onSelectOwnerApp
            )
        } label: {
            labelText
                .font(.system(size: 9))
                .foregroundStyle((ownerBundleID == nil || ownerBundleID?.isEmpty == true) && isHovered ? Color.accentColor : Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .onHover { isHovered = $0 }
        .help("该项目当前的指挥端桌面应用（调用 start_stagebar_mode 时自动识别，也可点击手动指定）")
    }

    private var labelText: Text {
        if let bid = ownerBundleID, !bid.isEmpty {
            let name = appName(bid) ?? bid
            let icon = MailAppIcon.inlineIcon(bundleID: bid, appPath: appPath(bid), edge: 11)
            return Text("\(Image(nsImage: icon)) 指挥端 · \(name)")
        }
        return Text("\(Image(systemName: "sparkles")) 指挥端 · 自动识别（点击可指定）")
    }
}

/// 统一的角色物理 Agent 选型控件（替代早期「未绑定应用 · 关联…」二段壳子）。
struct AgentPoolRoleControl: View {
    let role: MailRoleSummary
    let agents: [AgentRecord]
    let appPath: (String) -> String?
    let onAssignAgent: (String?) -> Void

    @State private var isHovered = false

    var body: some View {
        Menu {
            AgentPoolMenuItems(
                selectedAgentID: role.agentID,
                agents: agents,
                onSelect: onAssignAgent
            )
        } label: {
            labelText
                .font(.system(size: 9))
                .foregroundStyle(role.agentID == nil && isHovered ? Color.accentColor : Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .onHover { isHovered = $0 }
        .help(helpText)
    }

    private var labelText: Text {
        if let agentID = role.agentID {
            let name = role.agentDisplayName ?? agentID
            let check = role.agentVerified ? " ✓" : ""
            return Text("\(Image(systemName: "terminal")) ACP · \(name)\(check)")
        }
        return Text("\(Image(systemName: "person.badge.plus")) 未分配 ACP Agent · 选择…")
    }

    private var helpText: String {
        if let agentID = role.agentID {
            return "已分配 ACP Agent：\(role.agentDisplayName ?? agentID)（\(agentID)）。点击切换或取消分配"
        }
        return "从全局 ACP Agent Pool 为该执行角色分配物理执行者"
    }
}

/// 任务看板项目角色管理弹窗：一步创建或编辑角色（角色名、职责、权限、Agent Pool 选型、互斥角色）。
struct ProjectRoleEditorPopover: View {
    let projectID: String
    let projectName: String
    let agents: [AgentRecord]
    let existingRoles: [ProjectRoleRecord]
    let onSave: (ProjectRoleInput) throws -> Void
    let onClose: () -> Void

    @State private var selectedRoleName: String = ""
    @State private var roleNameInput: String = ""
    @State private var responsibility: String = ""
    @State private var permissionMode: RolePermissionMode = .readWrite
    @State private var selectedAgentID: String? = nil
    @State private var exclusiveWith: Set<String> = []
    @State private var errorMessage: String? = nil
    @State private var isCreatingNew: Bool = true

    private var otherRoleNames: [String] {
        let current = roleNameInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return existingRoles.map(\.role).filter { $0 != current }.sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("项目角色配置 · \(projectName)")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("新建角色") {
                    startNewRole()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
            }

            if !existingRoles.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(existingRoles) { role in
                            let selected = !isCreatingNew && selectedRoleName == role.role
                            Button {
                                loadRole(role)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(role.role)
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    if role.agentID != nil {
                                        Circle()
                                            .fill(Color.statusGreen)
                                            .frame(width: 5, height: 5)
                                    }
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .foregroundStyle(selected ? Color.onAccent : .primary)
                                .background(
                                    selected ? Color.accentFill(0.9) : Color.primary.opacity(0.08),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Divider().opacity(0.25)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("角色名")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 54, alignment: .trailing)
                    TextField("如 developer / reviewer", text: $roleNameInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .disabled(!isCreatingNew)
                }

                HStack(spacing: 8) {
                    Text("执行代理")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 54, alignment: .trailing)
                    Menu {
                        AgentPoolMenuItems(
                            selectedAgentID: selectedAgentID,
                            agents: agents,
                            onSelect: { selectedAgentID = $0 }
                        )
                    } label: {
                        HStack {
                            Text(selectedAgentTitle)
                                .font(.system(size: 11))
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .menuStyle(.borderlessButton)
                }

                HStack(spacing: 8) {
                    Text("权限模式")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 54, alignment: .trailing)
                    Picker("", selection: $permissionMode) {
                        Text("唯一写权限").tag(RolePermissionMode.writeExclusive)
                        Text("读写").tag(RolePermissionMode.readWrite)
                        Text("只读").tag(RolePermissionMode.readOnly)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                }

                HStack(alignment: .top, spacing: 8) {
                    Text("职责说明")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 54, alignment: .trailing)
                        .padding(.top, 3)
                    TextField("可选，描述该角色负责的范围", text: $responsibility)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                }

                if !otherRoleNames.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Text("互斥角色")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 54, alignment: .trailing)
                            .padding(.top, 2)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(otherRoleNames, id: \.self) { other in
                                    let on = exclusiveWith.contains(other)
                                    Button {
                                        if on { exclusiveWith.remove(other) } else { exclusiveWith.insert(other) }
                                    } label: {
                                        Text(other)
                                            .font(.system(size: 10, design: .monospaced))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .foregroundStyle(on ? Color.onAccent : .secondary)
                                            .background(on ? Color.statusOrange : Color.primary.opacity(0.08), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.statusRed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消", action: onClose)
                    .controlSize(.small)
                Button(isCreatingNew ? "创建并保存" : "保存修改") {
                    saveCurrent()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(roleNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            if let first = existingRoles.first {
                loadRole(first)
            } else {
                startNewRole()
            }
        }
    }

    private var selectedAgentTitle: String {
        guard let id = selectedAgentID else { return "未分配（从 Agent Pool 选择）" }
        if let agent = agents.first(where: { $0.agentID == id }) {
            let check = agent.isConnectivityVerified ? " ✓" : ""
            return "[\(agent.channelType.rawValue.uppercased())] \(agent.displayName)\(check)"
        }
        return id
    }

    private func startNewRole() {
        isCreatingNew = true
        selectedRoleName = ""
        roleNameInput = ""
        responsibility = ""
        permissionMode = .readWrite
        selectedAgentID = nil
        exclusiveWith = []
        errorMessage = nil
    }

    private func loadRole(_ role: ProjectRoleRecord) {
        isCreatingNew = false
        selectedRoleName = role.role
        roleNameInput = role.role
        responsibility = role.responsibility
        permissionMode = role.permissionMode
        selectedAgentID = role.agentID
        exclusiveWith = Set(role.exclusiveWith)
        errorMessage = nil
    }

    private func saveCurrent() {
        errorMessage = nil
        let trimmed = roleNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "请输入角色名"
            return
        }
        let input = ProjectRoleInput(
            role: trimmed,
            responsibility: responsibility,
            permissionMode: permissionMode,
            agentID: selectedAgentID,
            agentIDProvided: true,
            exclusiveWith: Array(exclusiveWith).sorted(),
            windowTitleHint: nil
        )
        do {
            try onSave(input)
            onClose()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// 点击 Agent Pool 某一行查看完整连通性自检报告与能力标签的弹窗。
struct AgentVerificationPopover: View {
    let agent: AgentRecord
    let report: AgentConnectivityReport?
    let isVerifying: Bool
    let onVerify: () -> Void
    var onEdit: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: agent.channelType == .gui ? "macwindow" : "terminal")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(agent.displayName)
                        .font(.system(size: 12, weight: .semibold))
                    Text("\(agent.channelType.rawValue.uppercased()) · \(agent.agentID)")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if let onEdit {
                    Button("编辑", action: onEdit)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Button(action: onVerify) {
                    if isVerifying {
                        ProgressView().controlSize(.mini)
                    } else {
                        Label("重新自检", systemImage: "checkmark.shield")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isVerifying)
            }

            if !agent.verificationSummary.isEmpty {
                Text(agent.verificationSummary)
                    .font(.system(size: 10.5))
                    .foregroundStyle(agent.isConnectivityVerified ? Color.statusGreen : Color.statusOrange)
            } else {
                Text("尚未执行连通性自检，点击「重新自检」获取能力清单")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            if let report, !report.checks.isEmpty {
                Divider().opacity(0.22)
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(report.checks) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: iconName(for: item.outcome))
                                .font(.system(size: 10))
                                .foregroundStyle(iconColor(for: item.outcome))
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.label)
                                    .font(.system(size: 10.5, weight: .medium))
                                Text(item.detail)
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }

            if !agent.capabilities.isEmpty {
                Divider().opacity(0.22)
                VStack(alignment: .leading, spacing: 4) {
                    Text("已记录能力标签")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(agent.capabilities.joined(separator: "  ·  "))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .frame(width: 320)
    }

    private func iconName(for outcome: AgentCheckItem.Outcome) -> String {
        switch outcome {
        case .passed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .skipped: return "minus.circle"
        }
    }

    private func iconColor(for outcome: AgentCheckItem.Outcome) -> Color {
        switch outcome {
        case .passed: return Color.statusGreen
        case .failed: return Color.statusRed
        case .skipped: return .secondary
        }
    }
}
