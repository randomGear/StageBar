import AppKit
import SwiftUI

// MARK: - 协作收件 / ACP 投递请求与指令（零无障碍窗口探测）

enum MailDispatchTarget: Equatable, Sendable {
    case message(subject: String, threadID: String, messageID: String)
    case roleUnread(unreadCount: Int)
}

struct MailDispatchRequest: Equatable, Sendable {
    let projectID: String
    let projectDisplayName: String
    let rootPath: String?
    let toRole: String
    let target: MailDispatchTarget
    /// 当 `toRole == "owner"` 时，指向该项目识别/绑定的 Owner 桌面软件 Bundle ID。
    let ownerBundleID: String
    /// 当 `toRole != "owner"` 时，指向该执行角色绑定的 ACP Agent ID。
    let agentID: String?

    var projectName: String { projectDisplayName.isEmpty ? projectID : projectDisplayName }
    var isOwnerRole: Bool { toRole.lowercased() == "owner" }
}

enum MailDispatchMode: String, Sendable, Equatable, CaseIterable {
    case fillAndSubmit
    case fillOnly
    case copyOnly

    func label(isOwner: Bool) -> String {
        if isOwner {
            switch self {
            case .fillAndSubmit, .fillOnly:
                return "去收件（切回 Owner App 并复制指令）"
            case .copyOnly:
                return "仅复制收件指令"
            }
        }
        switch self {
        case .fillAndSubmit: return "发入 ACP 会话并执行"
        case .fillOnly: return "仅填入 ACP 会话输入框"
        case .copyOnly: return "仅复制指令"
        }
    }
}

enum MailDispatchInstruction {
    static func text(for request: MailDispatchRequest) -> String {
        let project = singleLine(request.projectName)
        let role = singleLine(request.toRole)
        if request.isOwnerRole {
            switch request.target {
            case .message(let subject, let threadID, let messageID):
                return "请查收 stagebar-mail 中「\(project)」项目的 owner 收件箱（标题：\(singleLine(subject))，thread_id：\(singleLine(threadID))，message_id：\(singleLine(messageID))），向我汇报进展或推进下一步。"
            case .roleUnread(let count):
                return "请查收 stagebar-mail 中「\(project)」项目的 owner 收件箱（共 \(max(1, count)) 条待收件动态）与任务看板状态，向我汇报进展或推进下一步。"
            }
        }
        switch request.target {
        case .message(let subject, let threadID, let messageID):
            return "请处理 stagebar-mail 中「\(project)」项目交给「\(role)」的协作单（标题：\(singleLine(subject))，thread_id：\(singleLine(threadID))，message_id：\(singleLine(messageID))）。"
        case .roleUnread(let count):
            return "请处理 stagebar-mail 中「\(project)」项目交给「\(role)」的 \(max(1, count)) 条待处理动态，并逐一处理。"
        }
    }

    static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}

// MARK: - 顶部轻量提示气泡（不抢焦点、不接鼠标）

struct MailDispatchToastView: View {
    let text: String
    let isError: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isError ? Color.statusOrange : Color.accentColor)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 460, alignment: .leading)
        .background(
            VisualEffectBackground(material: .popover, blendingMode: .behindWindow)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8)
        )
        .shadow(color: Color.shadowInk(0.42), radius: 10, x: 0, y: 4)
        .padding(4)
    }
}

@MainActor
final class MailDispatchToastController {
    static let shared = MailDispatchToastController()

    private var panel: NSPanel?
    private var hosting: NSHostingView<MailDispatchToastView>?
    private var hideTask: Task<Void, Never>?

    private init() {}

    func show(_ text: String, isError: Bool = false) {
        let view = MailDispatchToastView(text: text, isError: isError)
        let hosting: NSHostingView<MailDispatchToastView>
        if let existing = self.hosting {
            existing.rootView = view
            hosting = existing
        } else {
            hosting = NSHostingView(rootView: view)
            self.hosting = hosting
        }

        let fitting = hosting.fittingSize
        let size = NSSize(width: min(472, max(160, fitting.width)), height: max(40, fitting.height))
        hosting.frame = NSRect(origin: .zero, size: size)

        let p: NSPanel
        if let existing = panel {
            p = existing
        } else {
            p = NSPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.isReleasedWhenClosed = false
            p.contentView = hosting
            panel = p
        }

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 12)
        p.setFrame(NSRect(x: origin.x.rounded(), y: origin.y.rounded(), width: size.width, height: size.height), display: false)

        hideTask?.cancel()
        p.alphaValue = 1
        p.orderFrontRegardless()

        let duration: TimeInterval = text.count > 40 ? 6.0 : 3.8
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            self?.panel?.animator().alphaValue = 0
            try? await Task.sleep(for: .seconds(0.4))
            if !Task.isCancelled {
                self?.panel?.orderOut(nil)
            }
        }
    }
}

// MARK: - 「去收件 / 发入 ACP」菜单项与按钮

struct MailDispatchMenuItems: View {
    var isOwner: Bool = false
    let onDispatch: (MailDispatchMode) -> Void

    var body: some View {
        if isOwner {
            Button(MailDispatchMode.fillAndSubmit.label(isOwner: true)) { onDispatch(.fillAndSubmit) }
            Button(MailDispatchMode.copyOnly.label(isOwner: true)) { onDispatch(.copyOnly) }
        } else {
            Button(MailDispatchMode.fillAndSubmit.label(isOwner: false)) { onDispatch(.fillAndSubmit) }
            Button(MailDispatchMode.fillOnly.label(isOwner: false)) { onDispatch(.fillOnly) }
            Button(MailDispatchMode.copyOnly.label(isOwner: false)) { onDispatch(.copyOnly) }
        }
    }
}

struct MailDispatchButton: View {
    let targetName: String
    var showsTitle = false
    var customTitle: String? = nil
    let onDispatch: (MailDispatchMode) -> Void

    private var isOwner: Bool { targetName.lowercased() == "owner" }
    private var resolvedTitle: String { customTitle ?? (isOwner ? "去收件" : "去处理") }

    var body: some View {
        Button {
            onDispatch(.fillAndSubmit)
        } label: {
            Group {
                if showsTitle {
                    HStack(spacing: 4) {
                        Image(systemName: isOwner ? "tray.and.arrow.down.fill" : "paperplane.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(resolvedTitle)
                    }
                } else {
                    Image(systemName: isOwner ? "tray.and.arrow.down.fill" : "paperplane.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(Color.accentColor)
        .help(isOwner
            ? "去收件：切回该项目对应的 Owner 桌面软件并自动复制收件指令（⌘V 回车即可）"
            : "发入 ACP 会话：直接在「\(targetName)」的 ACP 会话中发送处理指令")
        .accessibilityLabel("\(resolvedTitle)（\(targetName)）")
        .contextMenu {
            MailDispatchMenuItems(isOwner: isOwner, onDispatch: onDispatch)
        }
    }
}
