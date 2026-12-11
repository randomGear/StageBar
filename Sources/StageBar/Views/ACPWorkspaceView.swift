import AppKit
import SwiftUI

struct ACPWorkspaceView: View {
    @ObservedObject var store: StageStore
    @State private var inputText: String = ""

    var body: some View {
        ZStack {
            VisualEffectBackground(material: .underWindowBackground, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topTabHeader
                Divider().opacity(0.22)

                if let active = store.activeACPSession {
                    ACPActiveSessionPane(session: active, inputText: $inputText)
                } else {
                    noAgentPlaceholder
                }
            }
        }
    }

    // MARK: - Top Tab Header

    private var topTabHeader: some View {
        HStack(spacing: 10) {
            // Reserve room for native traffic lights
            Spacer().frame(width: 66)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.acpSessions) { session in
                        ACPTabButton(
                            session: session,
                            isSelected: store.activeACPSessionID == session.id,
                            onSelect: { store.selectACPSession(session.id) }
                        )
                    }
                }
            }

            Spacer(minLength: 8)

            if let active = store.activeACPSession {
                sessionControlsBar(for: active)
            }

            Button {
                store.rescanACPAgents()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 24)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("重新扫描本机 ACP Agent CLI")
            .padding(.trailing, 12)
        }
        .frame(height: 44)
        .background(Color.contrastInk(0.18))
    }

    @ViewBuilder
    private func sessionControlsBar(for session: ACPSessionController) -> some View {
        HStack(spacing: 6) {
            Button {
                pickWorkingDirectory(for: session)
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
            .help("切换工作目录：\(session.workingDirectory)")

            if session.childPID != nil {
                Text("\(session.formattedMemory) · \(session.formattedCPU)")
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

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
            .help("新建 ACP 会话")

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
            .help("重连 ACP 进程")
        }
    }

    private var noAgentPlaceholder: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary)
            Text("未检测到本机 ACP Agent CLI")
                .font(.system(size: 15, weight: .semibold))
            Text("支持自动探测 agy、claude-code-acp、opencode、gemini、codex-acp、goose、kimi 等命令行代理。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
            Button("重新扫描本机 ACP 工具") {
                store.rescanACPAgents()
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pickWorkingDirectory(for session: ACPSessionController) {
        let panel = NSOpenPanel()
        panel.title = "选择 ACP Agent 工作目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: session.workingDirectory)
        if panel.runModal() == .OK, let url = panel.url {
            session.connect(cwd: url.path)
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

// MARK: - Agent Tab Button

private struct ACPTabButton: View {
    @ObservedObject var session: ACPSessionController
    let isSelected: Bool
    let onSelect: () -> Void

    /// 固定状态语义色，不跟随强调色（否则石墨强调色会与「未连接」灰色混淆）。
    private var stateDotColor: Color {
        switch session.runState {
        case .disconnected: return .gray.opacity(0.55)
        case .connecting: return .yellow
        case .ready: return Color.statusGreen
        case .thinking: return .blue
        case .needsApproval: return Color.statusOrange
        case .error: return Color.statusRed
        }
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 6) {
                Circle()
                    .fill(stateDotColor)
                    .frame(width: 7, height: 7)

                Text(session.agent.displayName)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)

                if session.runState == .needsApproval {
                    Text("待审批")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.unreadBadgeText)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.statusOrange)
                        .clipShape(Capsule())
                } else {
                    Text(session.agent.badgeText)
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(session.agent.isVerified ? Color.statusGreen : Color.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(session.agent.isVerified ? Color.statusGreen.opacity(0.16) : Color.primary.opacity(0.08))
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(isSelected ? Color.primary.opacity(0.12) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Active Session Pane

private struct ACPActiveSessionPane: View {
    @ObservedObject var session: ACPSessionController
    @Binding var inputText: String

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

            if session.runState == .disconnected {
                Button("立即连接 ACP 会话") {
                    session.connect()
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
            } else if session.runState == .connecting {
                ProgressView("正在执行 ACP initialize 握手...")
                    .controlSize(.small)
                    .padding(.top, 4)
            } else {
                Text("ACP 会话已就绪，直接在下方输入指令即可与该 Agent 交互")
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
            TextField("通过 ACP 向 \(session.agent.displayName) 发消息...", text: $inputText)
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
                        .background(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.accentColor.opacity(0.35) : Color.accentColor)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color.contrastInk(0.15))
    }

    private func submitPrompt() {
        let text = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        inputText = ""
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
