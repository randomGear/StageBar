import AppKit
import Combine
import SwiftUI

// MARK: - 提示条

/// 「去处理」的结果提示：屏幕顶部居中的一条小气泡，几秒后淡出。不抢焦点、不接鼠标。
struct MailDispatchToastView: View {
    let text: String
    let isError: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "paperplane.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isError ? Color.statusOrange : Color.accentColor)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 440, alignment: .leading)
        .background(
            // 自适应系统材质：浅色外观下为浅色气泡，深色外观下为深色气泡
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

    func show(_ text: String, isError: Bool) {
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
        let size = NSSize(width: min(452, max(150, fitting.width)), height: max(40, fitting.height))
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

        // 鼠标所在那一块屏幕的顶部居中
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        let visible = screen.visibleFrame
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 12)
        p.setFrame(NSRect(x: origin.x.rounded(), y: origin.y.rounded(), width: size.width, height: size.height), display: false)

        hideTask?.cancel()
        // 直接显示，不做淡入：窗口 alphaValue 的 animator() 动画在系统高负载时可能整段不推进（见 AGENTS.md），
        // 停在半途就是一条看不见的提示。退场照旧淡出，淡不出也在 0.4 秒后收走。
        p.alphaValue = 1
        p.orderFrontRegardless()

        // 文字长的多停一会儿
        let duration: TimeInterval = text.count > 40 ? 6.5 : 4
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

// MARK: - 「去处理」的菜单项

/// 三种动作，右键菜单里用。
struct MailDispatchMenuItems: View {
    let onDispatch: (MailDispatchMode) -> Void

    var body: some View {
        Button(MailDispatchMode.fillAndSubmit.label) { onDispatch(.fillAndSubmit) }
        Button(MailDispatchMode.fillOnly.label) { onDispatch(.fillOnly) }
        Button(MailDispatchMode.copyOnly.label) { onDispatch(.copyOnly) }
    }
}

/// 「去处理」的按钮：左键 = 填入并发送，右键 = 另外两种动作。
/// `showsTitle` = 带文字（邮件卡片里），否则只有图标（速览浮层的角色行里地方紧）。
struct MailDispatchButton: View {
    /// 提示文字里的对象，比如「glm」。
    let targetName: String
    var showsTitle = false
    let onDispatch: (MailDispatchMode) -> Void

    var body: some View {
        Button {
            onDispatch(.fillAndSubmit)
        } label: {
            Group {
                if showsTitle {
                    HStack(spacing: 4) {
                        Image(systemName: "paperplane.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("去处理")
                    }
                } else {
                    Image(systemName: "paperplane.fill")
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
        .help("去处理：切到 \(targetName) 关联的 App，把处理指令填进输入框并发送。右键可以只填入、或只复制指令")
        .accessibilityLabel("去处理（\(targetName)）")
        .contextMenu {
            MailDispatchMenuItems(onDispatch: onDispatch)
        }
    }
}

// MARK: - 设置页的「一键处理」

/// 偏好设置「AI 协作」页里「去处理」的三项设置。
struct MailDispatchSettingsSection: View {
    @ObservedObject var store: StageStore

    /// 已经被某个角色关联上的 App（去重、按名字排序）。提交键只对这些 App 有意义。
    private var boundApps: [(bundleID: String, name: String)] {
        var seen = Set<String>()
        var result: [(String, String)] = []
        for project in store.mailProjects {
            for role in project.roles {
                guard let bundleID = role.bundleID, seen.insert(bundleID).inserted else { continue }
                result.append((bundleID, store.mailAppName(forBundleID: bundleID) ?? bundleID))
            }
        }
        return result.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    var body: some View {
        Section {
            Toggle("填入后自动回车发送", isOn: Binding(
                get: { store.agentMailAutoSubmit },
                set: { store.setAgentMailAutoSubmit($0) }
            ))
            Toggle("单窗口多对话的 App：看不出当前对话属于哪个项目时，也直接填入", isOn: Binding(
                get: { store.agentMailSingleWindowDirectFill },
                set: { store.setAgentMailSingleWindowDirectFill($0) }
            ))

            let apps = boundApps
            if !apps.isEmpty {
                // 记住的那个 App 已经没有角色关联了（比如刚解除绑定）就退回列表里的第一个，不让选中的是个看不见的 App
                let selected = apps.contains { $0.bundleID == store.mailDispatchSubmitKeyApp }
                    ? store.mailDispatchSubmitKeyApp ?? apps[0].bundleID
                    : apps[0].bundleID
                LabeledContent("按 App 改提交键") {
                    HStack(spacing: 8) {
                        Picker("", selection: Binding(
                            get: { selected },
                            set: { store.mailDispatchSubmitKeyApp = $0 }
                        )) {
                            ForEach(apps, id: \.bundleID) { app in
                                Text(app.name).tag(app.bundleID)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 150)

                        Picker("", selection: Binding(
                            get: { store.agentMailSubmitKeyOverrides[selected] ?? .return },
                            set: { store.setAgentMailSubmitKey($0, forBundleID: selected) }
                        )) {
                            ForEach(AgentSubmitKey.allCases, id: \.self) { key in
                                Text(key.label).tag(key)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
        } header: {
            Text("一键处理")
        } footer: {
            Text("在待处理的动态或角色上点「去处理」：切到对方角色关联的 App，把处理指令填进聊天输入框，再按回车发送。切不过去、找不到明确的输入框、或当前开着的是别的项目时不会乱贴，指令留在剪贴板里，粘贴（⌘V）即可。点了「去处理」不会替对方改成「进行中」，仍由对方 Agent 查收后确认。")
        }
        .onAppear {
            if store.mailDispatchSubmitKeyApp == nil {
                store.mailDispatchSubmitKeyApp = boundApps.first?.bundleID
            }
        }
    }
}
