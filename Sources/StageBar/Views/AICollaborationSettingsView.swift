import AppKit
import SwiftUI

/// 偏好设置「AI 协作」页：把本地共享邮局（MCP）、桌面端 AI 工具（Hook / AX + MCP）与内置 ACP 工具收拢到同一套视图。
struct AICollaborationSettingsTab: View {
    @ObservedObject var store: StageStore

    @State private var toolFilter: ToolFilter = .all
    @State private var pendingAction: PendingToolAction?
    @State private var showAdvanced = false
    @State private var portText = ""
    @State private var selectedPreset: AgentMCPClientPreset = .antigravity
    @State private var toastMessage: String?

    enum ToolFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case desktop = "桌面应用"
        case acp = "ACP 直连"
        var id: String { rawValue }
    }

    enum PendingToolAction: Identifiable {
        case enableAll(SupportedAgentKind)
        case disableAll(SupportedAgentKind)
        case enableHook(SupportedAgentKind)
        case disableHook(SupportedAgentKind)
        case enableMCP(SupportedAgentKind)
        case disableMCP(SupportedAgentKind)

        var id: String {
            switch self {
            case .enableAll(let k): return "enableAll-\(k.rawValue)"
            case .disableAll(let k): return "disableAll-\(k.rawValue)"
            case .enableHook(let k): return "enableHook-\(k.rawValue)"
            case .disableHook(let k): return "disableHook-\(k.rawValue)"
            case .enableMCP(let k): return "enableMCP-\(k.rawValue)"
            case .disableMCP(let k): return "disableMCP-\(k.rawValue)"
            }
        }

        var kind: SupportedAgentKind {
            switch self {
            case .enableAll(let k), .disableAll(let k),
                 .enableHook(let k), .disableHook(let k),
                 .enableMCP(let k), .disableMCP(let k):
                return k
            }
        }

        var isDestructive: Bool {
            switch self {
            case .disableAll, .disableHook, .disableMCP: return true
            case .enableAll, .enableHook, .enableMCP: return false
            }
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
            MailDispatchSettingsSection(store: store)
            toolsSection
            advancedSection
        }
        .formStyle(.grouped)
        .onAppear {
            portText = "\(store.agentMCPPort)"
            store.refreshAgentApps()
            store.refreshAgentHookStates()
            store.refreshAgentMCPConfigStates()
        }
        .onChange(of: store.agentMCPPort) { _, newPort in
            portText = "\(newPort)"
        }
        .alert(
            pendingAction.map(Self.alertTitle) ?? "",
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { pendingAction = nil } }
            ),
            presenting: pendingAction
        ) { action in
            Button(Self.alertConfirmButton(action), role: action.isDestructive ? .destructive : nil) {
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

    // MARK: - Section 1: Local Mail Hub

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

    // MARK: - Section 2: Unified AI Tools (Desktop GUI + ACP Direct)

    private var toolsSection: some View {
        Section {
            if toolFilter != .acp {
                ForEach(SupportedAgentKind.allCases) { kind in
                    DesktopAIToolRow(
                        store: store,
                        kind: kind,
                        onAction: { pendingAction = $0 },
                        onToggleAX: { enabled in
                            store.setGeminiAXObservingEnabled(enabled)
                            flash(enabled ? "已开启 Gemini 窗口状态探测" : "已关闭 Gemini 窗口状态探测")
                        },
                        onCopyHook: {
                            if store.copyAgentHookConfig(for: kind) {
                                flash("已复制 \(kind.displayName) Hook 配置")
                            }
                        },
                        onCopyMCP: {
                            copyToPasteboard(store.mcpConfigSnippet(for: kind), hint: "已复制 \(kind.displayName) MCP 配置")
                        },
                        onInfo: { text in
                            flash(text)
                        }
                    )
                }
            }

            if toolFilter != .desktop {
                if store.acpSessions.isEmpty {
                    HStack {
                        Text("未检测到本机 ACP CLI（支持 agy、claude-code-acp、opencode、gemini、codex-acp、goose、kimi）")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("重新扫描") {
                            store.rescanACPAgents()
                            flash("已重新扫描本机 ACP CLI")
                        }
                        .controlSize(.small)
                    }
                } else {
                    ForEach(store.acpSessions) { session in
                        ACPAIToolRow(
                            session: session,
                            hubEnabled: store.agentMCPEnabled,
                            mcpInjectEnabled: store.isACPMailInjectionEnabled(for: session.id),
                            onToggleMCP: { next in
                                store.setACPMailInjectionEnabled(next, for: session.id)
                                flash(next
                                    ? "\(session.agent.displayName)：下次新建 ACP 会话自动携带本地协作台"
                                    : "\(session.agent.displayName)：已关闭自动携带本地协作台")
                            },
                            onOpenWorkspace: {
                                store.selectACPSession(session.id)
                            },
                            onCopyPath: {
                                copyToPasteboard(session.agent.commandPath, hint: "已复制 CLI 路径")
                            },
                            onInfo: { text in
                                flash(text)
                            }
                        )
                    }
                }
            }
        } header: {
            HStack(spacing: 8) {
                Text("本机 AI 工具")
                Spacer()
                Picker("", selection: $toolFilter) {
                    ForEach(ToolFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 196)

                Button {
                    store.refreshAgentApps()
                    store.refreshAgentHookStates()
                    store.refreshAgentMCPConfigStates()
                    store.rescanACPAgents()
                    flash("已刷新全部 AI 工具状态")
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("重新扫描桌面应用与 ACP CLI")
            }
        } footer: {
            Text("桌面应用通过安全合并配置（或只读窗口探测）接入，修改前自动备份为 .stagebar.bak；ACP CLI 通过协议直连，原生推送状态并在新建会话时动态注入协作台，不改任何磁盘配置文件。")
        }
    }

    // MARK: - Section 3: Collapsible Advanced & Manual Setup

    private var advancedSection: some View {
        Section {
            DisclosureGroup("高级设置与手动配置（端口 · 停靠栏 ACP 入口 · 其他客户端 JSON · 路径）", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 12) {
                    // 1. Port & Server Controls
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

                    // 2. ACP Dock Entry & Default Directory
                    Toggle("在停靠栏显示 ACP 工作台入口", isOn: showACPEntryBinding)
                    Text("关闭后将从停靠栏隐藏 ACP 槽位，第 1 组快捷键会自动让给列表里的第 1 个常用应用；仍可从菜单栏右键打开。")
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

                    Divider().opacity(0.25)

                    // 3. Manual MCP JSON for other clients (Cursor, MiniMax, generic)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("手动复制 MCP 配置")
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

                    // 4. Local File Paths & Security Note
                    VStack(alignment: .leading, spacing: 4) {
                        fileRow("SQLite 数据库", path: store.agentMailDatabasePath)
                        fileRow("MCP 桥接脚本", path: AgentMCPServer.defaultBridgeScriptURL.path)
                        fileRow("Hook 上报脚本", path: AgentHookInstaller.scriptURL(stageBarDirectory: AgentHookInstaller.defaultStageBarDirectory()).path)
                    }

                    Text("MCP 服务严格仅绑定本机回环 127.0.0.1，并拒绝来自网页的 Origin 与伪造 Host；请不要把该端口转发给其他机器。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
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

    private func execute(_ action: PendingToolAction) {
        Task {
            switch action {
            case .enableAll(let kind):
                await store.enableUnifiedIntegration(for: kind)
            case .disableAll(let kind):
                await store.disableUnifiedIntegration(for: kind)
            case .enableHook(let kind):
                await store.enableAgentSignals(for: kind)
            case .disableHook(let kind):
                await store.disableAgentSignals(for: kind)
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

    // MARK: - Confirmation Alert Copy

    private static func alertTitle(_ action: PendingToolAction) -> String {
        switch action {
        case .enableAll(let k): return "一键接入 \(k.displayName)？"
        case .disableAll(let k): return "移除 \(k.displayName) 的全部接入？"
        case .enableHook(let k): return "在 \(k.displayName) 中启用状态灯 Hook？"
        case .disableHook(let k): return "移除 \(k.displayName) 的状态灯 Hook？"
        case .enableMCP(let k): return "在 \(k.displayName) 中接入本地协作台 MCP？"
        case .disableMCP(let k): return "移除 \(k.displayName) 的本地协作台 MCP？"
        }
    }

    private static func alertConfirmButton(_ action: PendingToolAction) -> String {
        switch action {
        case .enableAll: return "一键接入"
        case .disableAll: return "移除接入"
        case .enableHook, .enableMCP: return "写入配置"
        case .disableHook, .disableMCP: return "移除"
        }
    }

    private static func alertMessage(_ action: PendingToolAction, isRunning: Bool, port: Int) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let hookPath = AgentHookInstaller.configURL(for: action.kind, homeDirectory: home).path
            .replacingOccurrences(of: NSHomeDirectory(), with: "~")
        let mcpPath = AgentMCPConfigInstaller.configURL(for: action.kind, homeDirectory: home)?.path
            .replacingOccurrences(of: NSHomeDirectory(), with: "~")

        switch action {
        case .enableAll(let kind):
            var lines: [String] = []
            if kind.supportsAXObserving {
                var target = "开启 Gemini 只读窗口状态探测"
                if let mcpPath { target += "，并写入 \(mcpPath)（接入 http://127.0.0.1:\(port)/mcp）" }
                lines.append(target + "。")
            } else {
                var files = [hookPath]
                if let mcpPath, mcpPath != hookPath { files.append(mcpPath) }
                lines.append("将修改：\(files.joined(separator: "、"))")
                lines.append(AgentMCPConfigInstaller.supportsAutoInstall(for: kind)
                    ? "同时合并写入状态灯 Hook 与本地协作台 MCP（http://127.0.0.1:\(port)/mcp）。"
                    : "合并写入状态灯 Hook（该工具的 MCP 需在应用内手动添加）。")
            }
            lines.append("只追加 StageBar 条目，你原有的配置保持不变；首次修改前自动备份为 .stagebar.bak。")
            if kind == .minimaxCode, isRunning {
                lines.append("MiniMax Code 正在运行：启用后需要重启一次生效。")
            }
            return lines.joined(separator: "\n\n")

        case .disableAll(let kind):
            return "将无痕移除 StageBar 为 \(kind.displayName) 写入的状态灯与协作台 MCP 条目，并收回 StageBar 自建的空容器；你自己的 Hook 与其他 MCP Server 保持不变。"

        case .enableHook(let kind):
            var lines = [
                "将修改：\(hookPath)",
                "只追加 StageBar 状态上报条目（不读取对话内容），首次修改前自动备份为 \(hookPath).stagebar.bak。"
            ]
            if kind == .minimaxCode, isRunning {
                lines.append("MiniMax Code 正在运行：启用后需要重启一次生效。")
            }
            return lines.joined(separator: "\n\n")

        case .disableHook:
            return "只移除 StageBar 写入的事件上报条目，并收回它自建的空容器与开关；你自己的 Hook 与其他配置保持不变。"

        case .enableMCP(let kind):
            var lines = [
                "将修改：\(mcpPath ?? "")",
                "仅在其中合并写入 stagebar-mail（http://127.0.0.1:\(port)/mcp），不覆盖你已有的其他 MCP Server；首次修改前自动备份为 .stagebar.bak。"
            ]
            if kind == .minimaxCode, isRunning {
                lines.append("MiniMax Code 正在运行：写入后可在应用内刷新 MCP 列表或重启一次生效。")
            }
            return lines.joined(separator: "\n\n")

        case .disableMCP:
            return "仅移除 stagebar-mail 条目并收回 StageBar 自建的空容器；你配置的其他 MCP Server 保持不变。"
        }
    }
}

// MARK: - Desktop GUI Tool Row

private struct DesktopAIToolRow: View {
    @ObservedObject var store: StageStore
    let kind: SupportedAgentKind
    let onAction: (AICollaborationSettingsTab.PendingToolAction) -> Void
    let onToggleAX: (Bool) -> Void
    let onCopyHook: () -> Void
    let onCopyMCP: () -> Void
    let onInfo: (String) -> Void

    private var isInstalledApp: Bool { store.agentAppURLs[kind] != nil }
    private var isRunning: Bool { store.isAgentAppRunning(kind) }
    private var hookState: AgentHookSetupState {
        store.agentHookStates[kind] ?? AgentHookSetupState(configFileURL: nil)
    }
    private var mcpState: AgentMCPConfigInstaller.SetupState {
        store.agentMCPConfigStates[kind] ?? AgentMCPConfigInstaller.SetupState(
            configFileURL: nil,
            supportsAutoInstall: AgentMCPConfigInstaller.supportsAutoInstall(for: kind)
        )
    }

    private var signalActive: Bool {
        kind.supportsAXObserving ? store.isGeminiAXObservingEnabled : hookState.isInstalled
    }

    private var mcpActive: Bool {
        mcpState.supportsAutoInstall && mcpState.isInstalled
    }

    private var isFullyConnected: Bool {
        mcpState.supportsAutoInstall ? (signalActive && mcpActive) : signalActive
    }

    private var canAutoInstall: Bool {
        guard !store.isAgentHookBusy else { return false }
        if !kind.supportsAXObserving {
            guard isInstalledApp, hookState.readError == nil, !hookState.isExplicitlyDisabled else { return false }
        }
        if mcpState.supportsAutoInstall, mcpState.readError != nil {
            return false
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(kind.displayName)
                            .font(.body.weight(.medium))
                        ToolSourceTag(text: "桌面应用", isDirect: false)
                        if isRunning {
                            Text("运行中")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.statusGreen.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color.statusGreen)
                        } else if !isInstalledApp {
                            Text("未检测到")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    TimelineView(.periodic(from: .now, by: 2)) { _ in
                        Text(store.agentSignalStatusText(for: kind, now: Date()))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                // Status Signal Pill
                CapabilityPillButton(
                    title: kind.supportsAXObserving ? "窗口探测" : "状态灯",
                    isEnabled: signalActive,
                    isDisabled: store.isAgentHookBusy || (!kind.supportsAXObserving && !isInstalledApp && !hookState.isInstalled),
                    action: {
                        if kind.supportsAXObserving {
                            onToggleAX(!store.isGeminiAXObservingEnabled)
                        } else if hookState.isInstalled {
                            onAction(.disableHook(kind))
                        } else {
                            onAction(.enableHook(kind))
                        }
                    }
                )

                // MCP Mail Pill
                if mcpState.supportsAutoInstall {
                    CapabilityPillButton(
                        title: "协作台 MCP",
                        isEnabled: mcpActive && store.agentMCPEnabled,
                        isDisabled: store.isAgentHookBusy || mcpState.readError != nil,
                        action: {
                            if mcpState.isInstalled {
                                onAction(.disableMCP(kind))
                            } else {
                                onAction(.enableMCP(kind))
                            }
                        }
                    )
                } else {
                    Button("复制 MCP") {
                        onCopyMCP()
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.7))
                    .help("该工具需在应用内手动添加 MCP，点击复制配置片段")
                }

                // Unified Primary Button
                if isFullyConnected {
                    Button("移除") {
                        onAction(.disableAll(kind))
                    }
                    .controlSize(.small)
                    .disabled(store.isAgentHookBusy)
                } else {
                    Button("一键接入") {
                        onAction(.enableAll(kind))
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canAutoInstall)
                }

                moreMenu
            }

            if kind.supportsAXObserving, store.isGeminiAXObservingEnabled, !store.hasAccessibilityPermission {
                HStack(spacing: 8) {
                    Text("窗口状态探测需要「辅助功能」权限。")
                        .font(.caption)
                        .foregroundStyle(Color.statusOrange)
                    Spacer()
                    Button("前往系统设置") {
                        store.requestAccessibility()
                    }
                    .controlSize(.mini)
                }
            }

            if let readErr = mcpState.readError {
                Text("MCP 配置文件异常：\(readErr)")
                    .font(.caption)
                    .foregroundStyle(Color.statusRed)
            }

            if let notice = store.agentSignalNotices[kind] {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var moreMenu: some View {
        Menu {
            Button("测试状态灯") {
                store.runAgentSignalTest(for: kind)
            }
            Divider()
            if kind.isHookOptional {
                if hookState.isInstalled {
                    Button("移除可选 Antigravity Hook…") {
                        onAction(.disableHook(kind))
                    }
                } else {
                    Button("写入可选 Antigravity Hook…") {
                        onAction(.enableHook(kind))
                    }
                    .disabled(store.isAgentHookBusy || hookState.readError != nil || hookState.isExplicitlyDisabled)
                }
            }
            Button("复制 Hook 配置", action: onCopyHook)
            Button("复制 MCP 配置", action: onCopyMCP)
            if let hookURL = hookState.configFileURL {
                Button("在访达中显示 Hook 配置") {
                    NSWorkspace.shared.activateFileViewerSelecting([hookURL])
                }
            }
            if let mcpURL = mcpState.configFileURL, mcpURL != hookState.configFileURL,
               FileManager.default.fileExists(atPath: mcpURL.path) {
                Button("在访达中显示 MCP 配置") {
                    NSWorkspace.shared.activateFileViewerSelecting([mcpURL])
                }
            }
            Divider()
            Button("查看机制与局限说明") {
                onInfo(Self.limitationNote(for: kind))
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private static func limitationNote(for kind: SupportedAgentKind) -> String {
        switch kind {
        case .zcode:
            return "ZCode：Hook 与 MCP 同写 ~/.zcode/cli/config.json，改前备份 .stagebar.bak，卸载可无痕收回。"
        case .minimaxCode:
            return "MiniMax Code：Hook 写 ~/.minimax/hooks.json，协作台写 ~/.minimax/mcp.json（0600 权限）；改前均备份 .stagebar.bak，运行中需重启一次或刷新生效。"
        case .gemini:
            return "Gemini / Antigravity：窗口状态走只读 AX 探测（需辅助功能）；协作台写 ~/.gemini/config/mcp_config.json。"
        }
    }
}

// MARK: - ACP Direct Tool Row

private struct ACPAIToolRow: View {
    @ObservedObject var session: ACPSessionController
    let hubEnabled: Bool
    let mcpInjectEnabled: Bool
    let onToggleMCP: (Bool) -> Void
    let onOpenWorkspace: () -> Void
    let onCopyPath: () -> Void
    let onInfo: (String) -> Void

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(session.agent.displayName)
                        .font(.body.weight(.medium))
                    ToolSourceTag(text: "ACP 直连", isDirect: true)
                    Text(session.agent.badgeText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                }
                Text(session.agent.commandPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            CapabilityPillButton(
                title: "协议状态",
                isEnabled: true,
                isDisabled: false,
                action: {
                    onInfo("\(session.agent.displayName) 为 ACP 协议直连，原生实时推送状态，无需写入 Hook。")
                }
            )

            CapabilityPillButton(
                title: "协作台 MCP",
                isEnabled: hubEnabled && mcpInjectEnabled,
                isDisabled: !hubEnabled,
                action: {
                    onToggleMCP(!mcpInjectEnabled)
                }
            )

            Button(mcpInjectEnabled ? "关闭协作台" : "开启协作台") {
                onToggleMCP(!mcpInjectEnabled)
            }
            .controlSize(.small)
            .disabled(!hubEnabled)

            Menu {
                Button("在 ACP 工作台打开", action: onOpenWorkspace)
                Button("复制可执行路径", action: onCopyPath)
                Divider()
                Button("查看机制与局限说明") {
                    onInfo("ACP 直连：新建会话时通过 session/new 动态传入 stagebar-mail MCP，不改外部磁盘文件；仅在 StageBar 内置 ACP 窗口内生效。")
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
}

// MARK: - Shared Compact Badges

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
