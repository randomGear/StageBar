import AppKit
import SwiftUI

/// 偏好设置「AI 协作」页：
/// 1. 本地共享协作台（MCP 服务状态）与 🔔 新收件 / 待审批提示音；
/// 2. 指挥端（Owner）MCP 一键接入（桌面软件仅作为人类指挥坐席，不进执行池、不注入外部 Hook）；
/// 3. 执行端 ACP Agent Pool（纯 ACP CLI 扫描添加、连通性测试、默认模型配置、归档与移除）。
struct AICollaborationSettingsTab: View {
    @ObservedObject var store: StageStore

    @State private var toolFilter: ToolFilter = .active
    @State private var pendingAction: PendingMCPAction?
    @State private var showAdvanced = false
    @State private var portText = ""
    @State private var selectedPreset: AgentMCPClientPreset = .antigravity
    @State private var toastMessage: String?
    @State private var editorMode: AgentEditorMode?
    @State private var showAddCatalogSheet = false
    @State private var pendingRemoveAgent: AgentRecord?
    @State private var poolActionError: String?
    @State private var expandedTestResultIDs: Set<String> = []

    enum ToolFilter: String, CaseIterable, Identifiable {
        case active = "生效中"
        case archived = "已归档"
        var id: String { rawValue }
    }

    enum PendingMCPAction: Identifiable {
        case enableMCP(SupportedAgentKind)
        case disableMCP(SupportedAgentKind)

        var id: String {
            switch self {
            case .enableMCP(let k): return "enableMCP-\(k.rawValue)"
            case .disableMCP(let k): return "disableMCP-\(k.rawValue)"
            }
        }

        var kind: SupportedAgentKind {
            switch self {
            case .enableMCP(let k), .disableMCP(let k): return k
            }
        }

        var isDestructive: Bool {
            if case .disableMCP = self { return true }
            return false
        }
    }

    private var isShowingError: Binding<Bool> {
        Binding(
            get: { store.agentSignalError != nil },
            set: { if !$0 { store.clearAgentSignalError() } }
        )
    }

    private var mcpEnabledBinding: Binding<Bool> {
        Binding(
            get: { store.agentMCPEnabled },
            set: { store.setAgentMCPEnabled($0) }
        )
    }

    private var showACPEntryBinding: Binding<Bool> {
        Binding(
            get: { store.showACPEntry },
            set: { store.setShowACPEntry($0) }
        )
    }

    private var statusColor: Color {
        switch store.agentMCPStatus {
        case .running: return Color.statusGreen
        case .starting: return Color.statusOrange
        case .stopped: return .secondary
        case .failed: return Color.statusRed
        }
    }

    private var parsedPort: Int? {
        guard let value = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              value >= 1024 && value <= 65535 else {
            return nil
        }
        return value
    }

    var body: some View {
        Form {
            hubSection
            ownerClientMCPSection
            acpPoolSection
            advancedSection
        }
        .formStyle(.grouped)
        .sheet(item: $editorMode) { mode in
            AgentEditorSheet(
                store: store,
                mode: mode,
                onClose: { editorMode = nil }
            )
        }
        .sheet(isPresented: $showAddCatalogSheet) {
            AddAgentCatalogSheet(
                store: store,
                onClose: { showAddCatalogSheet = false }
            )
        }
        .onAppear {
            portText = "\(store.agentMCPPort)"
            store.rescanLocalCatalog()
            store.refreshAgentApps()
            store.refreshAgentMCPConfigStates()
        }
        .onChange(of: store.agentMCPPort) { _, newPort in
            portText = "\(newPort)"
        }
        .alert(
            "将此 ACP Agent 移出 Pool？",
            isPresented: Binding(
                get: { pendingRemoveAgent != nil },
                set: { if !$0 { pendingRemoveAgent = nil } }
            ),
            presenting: pendingRemoveAgent
        ) { agent in
            Button("移出 Pool", role: .destructive) {
                pendingRemoveAgent = nil
                removeFromPool(agent)
            }
            Button("取消", role: .cancel) {}
        } message: { agent in
            Text("将把「\(agent.displayName)」从你的 ACP Agent Pool 中移出（不会卸载本机软件，之后可随时通过「+ 添加」重新加入）。")
        }
        .alert(
            "无法移出 Pool",
            isPresented: Binding(
                get: { poolActionError != nil },
                set: { if !$0 { poolActionError = nil } }
            )
        ) {
            Button("好") {}
        } message: {
            Text(poolActionError ?? "")
        }
        .alert(
            pendingAction.map(Self.alertTitle) ?? "",
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { pendingAction = nil } }
            ),
            presenting: pendingAction
        ) { action in
            Button(action.isDestructive ? "移除" : "写入配置", role: action.isDestructive ? .destructive : nil) {
                pendingAction = nil
                execute(action)
            }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(Self.alertMessage(action, isRunning: store.isAgentAppRunning(action.kind), port: store.agentMCPPort))
        }
        .alert("操作没有完成", isPresented: isShowingError) {
            Button("好") {}
        } message: {
            Text(store.agentSignalError ?? "")
        }
    }

    // MARK: - Section 1: 本地协作台与提示音

    private var hubSection: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 2) {
                    Text("本地共享协作台（MCP）")
                        .font(.body.weight(.medium))
                    Text(compactServerStatus)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                Button(store.totalUnreadMailCount > 0 ? "打开协作台（\(store.totalUnreadMailCount)）" : "打开协作台") {
                    store.openAgentMailWindow()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)

                Toggle("", isOn: mcpEnabledBinding)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            HStack(spacing: 10) {
                Toggle("Owner 新收件与 ACP 待审批提示音", isOn: $store.collaborationSoundEnabled)
                Spacer()
                Button("试听收件音") {
                    NSSound(named: "Glass")?.play()
                }
                .controlSize(.mini)
                .disabled(!store.collaborationSoundEnabled)
                Button("试听审批音") {
                    NSSound(named: "Ping")?.play()
                }
                .controlSize(.mini)
                .disabled(!store.collaborationSoundEnabled)
            }

            if case .failed(let reason) = store.agentMCPStatus {
                HStack(spacing: 8) {
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(Color.statusRed)
                    Spacer()
                    Button("重试") {
                        store.restartAgentMCPServer()
                    }
                    .controlSize(.small)
                }
            }

            if let toastMessage {
                Label(toastMessage, systemImage: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(Color.statusGreen)
            }
        }
    }

    private var compactServerStatus: String {
        switch store.agentMCPStatus {
        case .running(let port): return "运行中 · 127.0.0.1:\(port)/mcp"
        case .starting: return "正在启动…"
        case .stopped: return "已停止"
        case .failed: return "启动失败"
        }
    }

    // MARK: - Section 2: 指挥端（Owner）MCP 一键接入

    private var installedOwnerClients: [SupportedAgentKind] {
        SupportedAgentKind.allCases.filter { store.agentAppURLs[$0] != nil }
    }

    private var ownerClientMCPSection: some View {
        Section {
            if installedOwnerClients.isEmpty {
                Text("未检测到常见桌面客户端，可在下方「高级设置」复制通用 MCP JSON 到任意支持 MCP 的软件中使用。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(installedOwnerClients) { kind in
                    ownerClientRow(kind)
                }
            }
        } header: {
            Text("指挥端（Owner）MCP 一键接入")
        } footer: {
            Text("你在哪个桌面软件里指挥项目（说「启动 StageBar 模式」），StageBar 就会按 TCP 连接自动识别它为该项目的 Owner App，并在有新收件或异常熔断时只点亮该软件图标右上角的红点（支持多个软件同时指挥不同项目）。")
        }
    }

    private func ownerClientRow(_ kind: SupportedAgentKind) -> some View {
        let state = store.agentMCPConfigStates[kind] ?? AgentMCPConfigInstaller.SetupState(
            configFileURL: nil,
            supportsAutoInstall: AgentMCPConfigInstaller.supportsAutoInstall(for: kind)
        )
        let running = store.isAgentAppRunning(kind)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(kind.displayName)
                            .font(.body.weight(.medium))
                        if running {
                            Text("运行中")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Color.statusGreen)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.statusGreen.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(state.configFileURL.map { abbreviatedPath($0.path) } ?? state.statusLabel)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                CapabilityPillButton(
                    title: "协作台 MCP",
                    isEnabled: state.isInstalled,
                    isDisabled: store.isAgentHookBusy,
                    action: {
                        pendingAction = state.isInstalled ? .disableMCP(kind) : .enableMCP(kind)
                    }
                )

                if state.isInstalled {
                    Button("移除") {
                        pendingAction = .disableMCP(kind)
                    }
                    .controlSize(.small)
                    .disabled(store.isAgentHookBusy)
                } else {
                    Button("一键接入") {
                        pendingAction = .enableMCP(kind)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isAgentHookBusy)
                }

                Button {
                    copyToPasteboard(store.mcpConfigSnippet(for: kind), hint: "已复制 \(kind.displayName) MCP 配置")
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("复制 \(kind.displayName) 的 MCP 配置 JSON")
            }

            if let notice = store.agentSignalNotices[kind] {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Section 3: 执行端 ACP Agent Pool（纯 ACP CLI）

    private var activeACPPoolRecords: [AgentRecord] {
        store.agentPoolRecords
            .filter { $0.channelType == .acp }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var archivedAgents: [AgentRecord] {
        store.allAgentPoolRecords.filter { $0.archived && $0.channelType == .acp }
    }

    private func removeFromPool(_ agent: AgentRecord) {
        do {
            try store.removeAgentFromPool(agentID: agent.agentID)
            expandedTestResultIDs.remove(agent.agentID)
            flash("已将「\(agent.displayName)」移出 ACP Agent Pool")
        } catch {
            poolActionError = error.localizedDescription
        }
    }

    private func runConnectivityTest(for agentID: String) {
        expandedTestResultIDs.insert(agentID)
        store.verifyAgent(id: agentID)
    }

    private var acpPermissionSubtitle: String {
        switch store.defaultACPPermissionPolicy {
        case .autoAll:
            return "全局默认已开启跳过所有权限；下方单个 Agent 也可独立覆盖为「安全放行」或「人工审批」。"
        case .autoSafe:
            return "全局默认安全放行（工作区与 /tmp 免审）；下方任意单个 Agent 可独立设为「跳过所有权限」。"
        case .askHuman:
            return "全局默认逐次人工审批；下方任意单个 Agent 可独立设为「跳过所有权限」或「安全放行」。"
        }
    }

    private var acpPoolSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Label("全局默认 ACP 权限策略", systemImage: store.defaultACPPermissionPolicy == .autoAll ? "bolt.shield.fill" : "checkmark.shield")
                        .font(.body.weight(.medium))
                        .foregroundStyle(store.defaultACPPermissionPolicy == .autoAll ? Color.statusOrange : .primary)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { store.defaultACPPermissionPolicy },
                        set: { store.setDefaultACPPermissionPolicy($0) }
                    )) {
                        Text("工作区安全放行（默认）").tag(HeadlessPermissionPolicy.autoSafe)
                        Text("跳过所有权限（全自动放行）").tag(HeadlessPermissionPolicy.autoAll)
                        Text("每次人工审批").tag(HeadlessPermissionPolicy.askHuman)
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 196)
                }
                Text(acpPermissionSubtitle)
                    .font(.caption)
                    .foregroundStyle(store.defaultACPPermissionPolicy == .autoAll ? Color.statusOrange : .secondary)
            }
            .padding(.vertical, 2)

            if toolFilter == .archived {
                if archivedAgents.isEmpty {
                    Text("没有已归档的 ACP Agent。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(archivedAgents) { agent in
                        ArchivedAIToolRow(
                            agent: agent,
                            onRestore: {
                                do {
                                    try store.setAgentArchived(agentID: agent.agentID, archived: false)
                                    flash("已恢复启用「\(agent.displayName)」")
                                } catch {
                                    poolActionError = error.localizedDescription
                                }
                            },
                            onEdit: { editorMode = .edit(agentID: agent.agentID) },
                            onRemove: { pendingRemoveAgent = agent }
                        )
                    }
                }
            } else if activeACPPoolRecords.isEmpty {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ACP Agent Pool 还没有成员")
                            .font(.callout.weight(.medium))
                        Text("点击右侧「扫描并添加」，从本机已安装的 ACP CLI 工具中挑选加入。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button {
                        showAddCatalogSheet = true
                    } label: {
                        Label("扫描并添加", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(activeACPPoolRecords) { record in
                    poolRow(for: record)
                }
            }
        } header: {
            HStack(spacing: 6) {
                Text("执行端 ACP Agent Pool")
                Spacer()
                Picker("", selection: $toolFilter) {
                    ForEach(ToolFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 124)

                Button {
                    store.rescanAndSyncAgentPool()
                    flash("已刷新 ACP Agent Pool 与本机扫描目录")
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("刷新当前 Pool 成员运行态并重扫本机 ACP CLI")

                Button {
                    for record in activeACPPoolRecords {
                        expandedTestResultIDs.insert(record.agentID)
                    }
                    store.verifyAllAgents()
                    flash("正在对全部 ACP Agent 执行协议握手测试…")
                } label: {
                    if !store.verifyingAgentIDs.isEmpty {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "checkmark.shield")
                    }
                }
                .buttonStyle(.borderless)
                .disabled(!store.verifyingAgentIDs.isEmpty || activeACPPoolRecords.isEmpty)
                .help("对 Pool 内全部 ACP 工具执行 JSON-RPC initialize 协议握手测试")

                Button {
                    showAddCatalogSheet = true
                } label: {
                    Label("添加", systemImage: "plus")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .help("从本机扫描目录挑选加入，或自定义添加 ACP CLI")
            }
        } footer: {
            Text("所有项目执行角色（如 developer / reviewer）统一从这里选用纯 ACP 协议实例，后台多会话并发且绝不抢占你的鼠标焦点与剪贴板；闲置 5 分钟自动休眠释放内存，来活自动唤醒。")
        }
    }

    @ViewBuilder
    private func poolRow(for record: AgentRecord) -> some View {
        let isVerifying = store.verifyingAgentIDs.contains(record.agentID)
        let report = store.agentVerificationReports[record.agentID]
        let isExpanded = expandedTestResultIDs.contains(record.agentID)
        let prefKey = store.acpMCPPreferenceKey(forPoolAgentID: record.agentID)
        let liveCount = store.acpSessions.filter { $0.poolAgentID == record.agentID && $0.childPID != nil }.count

        VStack(alignment: .leading, spacing: 6) {
            ACPAIToolRow(
                record: record,
                globalDefaultPolicy: store.defaultACPPermissionPolicy,
                liveInstanceCount: liveCount,
                isVerifying: isVerifying,
                hubEnabled: store.agentMCPEnabled,
                mcpInjectEnabled: store.isACPMailInjectionEnabled(for: prefKey),
                onSelectPermissionPolicy: { overridePolicy in
                    do {
                        _ = try store.setAgentPermissionPolicy(agentID: record.agentID, policyOverride: overridePolicy)
                        let label: String
                        switch overridePolicy {
                        case nil: label = "跟随全局默认策略"
                        case .autoAll: label = "跳过所有权限（全自动放行）"
                        case .autoSafe: label = "工作区安全放行"
                        case .askHuman: label = "每次人工审批"
                        }
                        flash("\(record.displayName)：权限已设为「\(label)」")
                    } catch {
                        poolActionError = error.localizedDescription
                    }
                },
                onVerify: { runConnectivityTest(for: record.agentID) },
                onEditPool: { editorMode = .edit(agentID: record.agentID) },
                onRemoveFromPool: { pendingRemoveAgent = record },
                onToggleMCP: { next in
                    store.setACPMailInjectionEnabled(next, for: prefKey)
                    flash(next
                        ? "\(record.displayName)：下次新建 ACP 会话自动携带本地协作台"
                        : "\(record.displayName)：已关闭自动携带本地协作台")
                },
                onOpenWorkspace: {
                    store.openACPWorkspace(forPoolAgent: record)
                },
                onCopyPath: {
                    let spec = HeadlessCommandResolver.resolve(agent: record)
                    let args = spec?.arguments ?? record.commandArgs
                    let full = args.isEmpty
                        ? record.commandPath
                        : ([record.commandPath] + args).joined(separator: " ")
                    copyToPasteboard(full, hint: "已复制 CLI 启动命令")
                },
                onInfo: { text in
                    flash(text)
                }
            )

            if isExpanded {
                AgentConnectivityResultCard(
                    isVerifying: isVerifying,
                    report: report,
                    fallbackSummary: record.verificationSummary,
                    onRetest: { runConnectivityTest(for: record.agentID) },
                    onDismiss: { expandedTestResultIDs.remove(record.agentID) }
                )
            }
        }
    }

    // MARK: - Section 4: 高级设置

    private var advancedSection: some View {
        Section {
            DisclosureGroup("高级设置与手动配置（端口 · 停靠栏 ACP 入口 · 默认权限 · 其他客户端 JSON）", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent("MCP 监听端口") {
                        HStack(spacing: 6) {
                            TextField("18421", text: $portText)
                                .textFieldStyle(.roundedBorder)
                                .font(.callout.monospacedDigit())
                                .frame(width: 78)
                            Button("应用") {
                                if let port = parsedPort {
                                    store.setAgentMCPPort(port)
                                    flash("已切换到端口 \(port)，正在同步已接入客户端")
                                }
                            }
                            .controlSize(.small)
                            .disabled(parsedPort == nil || parsedPort == store.agentMCPPort)

                            if store.agentMCPPort != AgentMCPServer.defaultPort {
                                Button("默认") {
                                    portText = "\(AgentMCPServer.defaultPort)"
                                    store.setAgentMCPPort(AgentMCPServer.defaultPort)
                                    flash("已恢复默认端口 \(AgentMCPServer.defaultPort)")
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    if parsedPort == nil && !portText.isEmpty {
                        Text("端口号需为 1024 ~ 65535 之间的整数。")
                            .font(.caption)
                            .foregroundStyle(Color.statusRed)
                    }

                    HStack(spacing: 8) {
                        Button("复制端点 URL") {
                            copyToPasteboard(AgentMCPServer.endpointURL(port: store.agentMCPPort), hint: "已复制端点 URL")
                        }
                        .controlSize(.small)
                        if store.agentMCPEnabled {
                            Button("重启 MCP 服务") {
                                store.restartAgentMCPServer()
                                flash("正在重启 MCP 服务…")
                            }
                            .controlSize(.small)
                        }
                    }

                    Divider().opacity(0.25)

                    Toggle("在停靠栏显示 ACP 工作台入口", isOn: showACPEntryBinding)
                    Text("关闭后将从停靠栏隐藏 ACP 槽位，第 1 组快捷键会自动让给列表里的第 1 个常用应用；待审批提醒仍会在停靠栏「AI 协作」按钮上亮起。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    LabeledContent("ACP 默认目录") {
                        HStack(spacing: 6) {
                            Text(abbreviatedPath(store.acpDefaultDirectory.isEmpty ? store.resolvedACPWorkingDirectory : store.acpDefaultDirectory))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button("选择…") {
                                pickACPDirectory()
                            }
                            .controlSize(.small)
                            if !store.acpDefaultDirectory.isEmpty {
                                Button("默认") {
                                    store.setACPDefaultDirectory("")
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    LabeledContent("新建 ACP 会话默认权限") {
                        Picker("", selection: Binding(
                            get: { store.defaultACPPermissionPolicy },
                            set: { store.setDefaultACPPermissionPolicy($0) }
                        )) {
                            Text("逐次审批（默认）").tag(HeadlessPermissionPolicy.askHuman)
                            Text("工作区安全放行").tag(HeadlessPermissionPolicy.autoSafe)
                            Text("全部自动放行（YOLO）").tag(HeadlessPermissionPolicy.autoAll)
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 170)
                    }

                    Divider().opacity(0.25)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("手动复制通用 MCP 配置（Cursor / Claude Desktop 等）")
                                .font(.callout.weight(.medium))
                            Spacer()
                            Picker("", selection: $selectedPreset) {
                                ForEach(AgentMCPClientPreset.allCases) { preset in
                                    Text(preset.rawValue).tag(preset)
                                }
                            }
                            .labelsHidden()
                            .controlSize(.small)
                            .frame(width: 145)
                        }

                        Text(selectedPreset.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(store.mcpConfigSnippet(for: selectedPreset))
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .background(Color.primary.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8)
                        )

                        HStack(spacing: 8) {
                            Button("复制 \(selectedPreset.rawValue) 配置") {
                                copyToPasteboard(store.mcpConfigSnippet(for: selectedPreset), hint: "已复制 \(selectedPreset.rawValue) 配置")
                            }
                            .controlSize(.small)
                            Button("复制 Stdio 桥接路径") {
                                copyToPasteboard(AgentMCPServer.defaultBridgeScriptURL.path, hint: "已复制桥接脚本路径")
                            }
                            .controlSize(.small)
                        }
                    }

                    Divider().opacity(0.25)

                    VStack(alignment: .leading, spacing: 4) {
                        fileRow("SQLite 数据库", path: store.agentMailDatabasePath)
                        fileRow("MCP 桥接脚本", path: AgentMCPServer.defaultBridgeScriptURL.path)
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    private func fileRow(_ label: String, path: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(abbreviatedPath(path))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    // MARK: - Actions & Helpers

    private func execute(_ action: PendingMCPAction) {
        Task {
            switch action {
            case .enableMCP(let kind):
                await store.enableAgentMCP(for: kind)
            case .disableMCP(let kind):
                await store.disableAgentMCP(for: kind)
            }
        }
    }

    private func pickACPDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择 ACP 默认项目目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: store.resolvedACPWorkingDirectory)
        if panel.runModal() == .OK, let url = panel.url {
            store.setACPDefaultDirectory(url.path)
            flash("已更新 ACP 默认项目目录")
        }
    }

    private func copyToPasteboard(_ text: String, hint: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flash(hint)
    }

    private func flash(_ text: String) {
        toastMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            if toastMessage == text {
                toastMessage = nil
            }
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }

    private static func alertTitle(_ action: PendingMCPAction) -> String {
        switch action {
        case .enableMCP(let k): return "在 \(k.displayName) 中接入本地协作台 MCP？"
        case .disableMCP(let k): return "移除 \(k.displayName) 的本地协作台 MCP？"
        }
    }

    private static func alertMessage(_ action: PendingMCPAction, isRunning: Bool, port: Int) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let mcpPath = AgentMCPConfigInstaller.configURL(for: action.kind, homeDirectory: home)?.path
            .replacingOccurrences(of: NSHomeDirectory(), with: "~") ?? ""
        switch action {
        case .enableMCP(let kind):
            var lines = [
                "将合并写入：\(mcpPath)（接入 http://127.0.0.1:\(port)/mcp）",
                "只维护 stagebar-mail 条目，你原有的其他 MCP Server 保持不变；首次修改前自动备份为 .stagebar.bak。"
            ]
            if kind == .minimaxCode, isRunning {
                lines.append("MiniMax Code 正在运行：写入后请刷新其 MCP 列表或重启一次生效。")
            }
            return lines.joined(separator: "\n\n")
        case .disableMCP(let kind):
            return "将无痕移除 StageBar 为 \(kind.displayName) 写入的 stagebar-mail MCP 条目，你原有的其他 MCP Server 保持不变。"
        }
    }
}

// MARK: - ACP Direct Tool Row

private struct ACPAIToolRow: View {
    let record: AgentRecord
    let globalDefaultPolicy: HeadlessPermissionPolicy
    let liveInstanceCount: Int
    let isVerifying: Bool
    let hubEnabled: Bool
    let mcpInjectEnabled: Bool
    let onSelectPermissionPolicy: (HeadlessPermissionPolicy?) -> Void
    let onVerify: (() -> Void)?
    let onEditPool: (() -> Void)?
    let onRemoveFromPool: (() -> Void)?
    let onToggleMCP: (Bool) -> Void
    let onOpenWorkspace: () -> Void
    let onCopyPath: () -> Void
    let onInfo: (String) -> Void

    private var commandLineSubtitle: String {
        let spec = HeadlessCommandResolver.resolve(agent: record)
        let args = spec?.arguments ?? record.commandArgs
        if args.isEmpty { return record.commandPath }
        return ([record.commandPath] + args).joined(separator: " ")
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(record.displayName)
                        .font(.body.weight(.medium))
                    ToolSourceTag(text: "ACP 直连", isDirect: true)
                    if isVerifying {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                    } else if record.isConnectivityVerified {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.statusGreen)
                            .help(record.verificationSummary.isEmpty ? "已通过连通性自检" : record.verificationSummary)
                    }
                    if !record.modelID.isEmpty {
                        Text(record.modelID)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    if liveInstanceCount > 0 {
                        Text("\(liveInstanceCount) 个热进程")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.statusGreen)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.statusGreen.opacity(0.14), in: Capsule())
                    }
                }
                Text(commandLineSubtitle)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            perAgentPermissionMenu

            CapabilityPillButton(
                title: "协作台 MCP",
                isEnabled: hubEnabled && mcpInjectEnabled,
                isDisabled: !hubEnabled,
                action: {
                    onToggleMCP(!mcpInjectEnabled)
                }
            )

            if let onVerify {
                Button(action: onVerify) {
                    if isVerifying {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("测试")
                    }
                }
                .controlSize(.small)
                .disabled(isVerifying)
                .help("运行 ACP 连通性测试（可执行文件 + JSON-RPC initialize 握手）")
            }

            if let onEditPool {
                Button("模型 / 属性", action: onEditPool)
                    .controlSize(.small)
            }

            Menu {
                if let onEditPool {
                    Button("编辑 Agent 属性（默认模型 / 参数 / 标签）…", action: onEditPool)
                }
                if let onVerify {
                    Button("立即自检连通性", action: onVerify)
                }
                Divider()
                Button("在 ACP 会话页新建/打开实例", action: onOpenWorkspace)
                Button("复制启动命令", action: onCopyPath)
                if let onRemoveFromPool {
                    Divider()
                    Button("移出 Agent Pool…", role: .destructive, action: onRemoveFromPool)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .padding(.vertical, 2)
    }

    private var globalPolicyShortName: String {
        switch globalDefaultPolicy {
        case .autoAll: return "免审批"
        case .autoSafe: return "安全放行"
        case .askHuman: return "人工审批"
        }
    }

    private var permissionPillText: String {
        switch record.permissionPolicyOverride {
        case nil: return "权限·全局"
        case .autoAll: return "⚡ 免审批"
        case .autoSafe: return "安全放行"
        case .askHuman: return "人工审批"
        }
    }

    private var permissionPillTint: Color {
        switch record.permissionPolicyOverride {
        case nil: return .secondary
        case .autoAll: return Color.statusOrange
        case .autoSafe: return Color.statusGreen
        case .askHuman: return .primary
        }
    }

    private var perAgentPermissionMenu: some View {
        Menu {
            Button {
                onSelectPermissionPolicy(nil)
            } label: {
                if record.permissionPolicyOverride == nil {
                    Text("✓ 跟随全局策略（当前：\(globalPolicyShortName)）")
                } else {
                    Text("跟随全局策略（当前：\(globalPolicyShortName)）")
                }
            }
            Divider()
            Button {
                onSelectPermissionPolicy(.autoAll)
            } label: {
                Text(record.permissionPolicyOverride == .autoAll ? "✓ 跳过所有权限（仅此 Agent 全放行）" : "跳过所有权限（仅此 Agent 全放行）")
            }
            Button {
                onSelectPermissionPolicy(.autoSafe)
            } label: {
                Text(record.permissionPolicyOverride == .autoSafe ? "✓ 工作区安全放行" : "工作区安全放行")
            }
            Button {
                onSelectPermissionPolicy(.askHuman)
            } label: {
                Text(record.permissionPolicyOverride == .askHuman ? "✓ 每次人工审批" : "每次人工审批")
            }
        } label: {
            Text(permissionPillText)
                .font(.caption.weight(.medium))
                .foregroundStyle(permissionPillTint)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            Capsule().fill(
                record.permissionPolicyOverride == .autoAll
                    ? Color.statusOrange.opacity(0.14)
                    : Color.primary.opacity(0.07)
            )
        )
        .overlay(
            Capsule().strokeBorder(
                record.permissionPolicyOverride == .autoAll
                    ? Color.statusOrange.opacity(0.35)
                    : Color.primary.opacity(0.12),
                lineWidth: 0.8
            )
        )
        .help("单独设置「\(record.displayName)」的 ACP 权限审批策略（不影响其他 Agent）")
    }
}

private struct ArchivedAIToolRow: View {
    let agent: AgentRecord
    let onRestore: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(agent.displayName)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.secondary)
                    ToolSourceTag(text: "ACP", isDirect: true)
                    Text("已归档")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(agent.agentID)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button("恢复启用", action: onRestore)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            Button("编辑", action: onEdit)
                .controlSize(.small)
            Button("移出", role: .destructive, action: onRemove)
                .controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Inline Connectivity Test Result Card

private struct AgentConnectivityResultCard: View {
    let isVerifying: Bool
    let report: AgentConnectivityReport?
    let fallbackSummary: String
    let onRetest: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if isVerifying {
                    ProgressView().controlSize(.mini)
                    Text("正在测试连通性…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                } else if let report {
                    Image(systemName: report.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(report.reachable ? Color.statusGreen : Color.statusRed)
                    Text(report.summary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(report.reachable ? Color.statusGreen : Color.statusRed)
                        .lineLimit(2)
                } else if !fallbackSummary.isEmpty {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(fallbackSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("等待测试结果…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                if !isVerifying {
                    Button("重测", action: onRetest)
                        .buttonStyle(.borderless)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("收起测试结果")
            }

            if let report, !report.checks.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(report.checks) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: iconName(item.outcome))
                                .font(.system(size: 10))
                                .foregroundStyle(iconColor(item.outcome))
                                .padding(.top, 1)
                            Text(item.label)
                                .font(.caption2.weight(.medium))
                                .frame(minWidth: 78, alignment: .leading)
                            Text(item.detail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
        )
    }

    private func iconName(_ outcome: AgentCheckItem.Outcome) -> String {
        switch outcome {
        case .passed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .skipped: return "minus.circle"
        }
    }

    private func iconColor(_ outcome: AgentCheckItem.Outcome) -> Color {
        switch outcome {
        case .passed: return Color.statusGreen
        case .failed: return Color.statusRed
        case .skipped: return .secondary
        }
    }
}

private struct ToolSourceTag: View {
    let text: String
    let isDirect: Bool

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(isDirect ? Color.accentColor : .secondary)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1)
            .background(
                (isDirect ? Color.accentColor : Color.primary).opacity(0.10),
                in: Capsule()
            )
    }
}

private struct CapabilityPillButton: View {
    let title: String
    let isEnabled: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(title)
                Text(isEnabled ? "✓" : "○")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(isEnabled ? Color.statusGreen : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                (isEnabled ? Color.statusGreen : Color.primary).opacity(isEnabled ? 0.12 : 0.05),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    (isEnabled ? Color.statusGreen : Color.primary).opacity(isEnabled ? 0.45 : 0.14),
                    lineWidth: 0.7
                )
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1.0)
    }
}
