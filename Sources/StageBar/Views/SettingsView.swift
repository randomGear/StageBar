import AppKit
import SwiftUI

/// 标准 `⌘,` 偏好设置窗口：通用 / 快捷键 / 工作区 / ACP 代理。
struct SettingsView: View {
    @ObservedObject var store: StageStore
    @ObservedObject var updateChecker: UpdateChecker

    var body: some View {
        TabView {
            GeneralSettingsTab(store: store, updateChecker: updateChecker)
                .tabItem { Label("通用", systemImage: "gearshape") }
            HotKeySettingsTab(store: store)
                .tabItem { Label("快捷键", systemImage: "keyboard") }
            WorkspaceSettingsTab(store: store)
                .tabItem { Label("工作区", systemImage: "rectangle.inset.filled") }
            ACPSettingsTab(store: store)
                .tabItem { Label("ACP 代理", systemImage: "sparkles") }
        }
        .frame(width: 560, height: 520)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 用户从「系统设置」授权回来时立即刷新辅助功能与屏幕录制状态
            store.refreshAccessibilityPermission()
            store.refreshScreenCapturePermission()
        }
    }
}

// MARK: - 通用

private struct GeneralSettingsTab: View {
    @ObservedObject var store: StageStore
    @ObservedObject var updateChecker: UpdateChecker
    @State private var didCopyUpgradeCommand = false

    private var appearance: Binding<AppAppearanceMode> {
        Binding(get: { store.appearanceMode }, set: { store.setAppearanceMode($0) })
    }

    private var menuBarDisplayMode: Binding<MenuBarDisplayMode> {
        Binding(get: { store.menuBarDisplayMode }, set: { store.setMenuBarDisplayMode($0) })
    }

    /// 登记可能被系统拒绝（未放入「应用程序」、ad-hoc 签名等），失败后开关回滚到系统的真实状态。
    private var launchAtLogin: Binding<Bool> {
        Binding(
            get: { store.launchAtLogin == .enabled || store.launchAtLogin == .requiresApproval },
            set: { store.setLaunchAtLogin($0) }
        )
    }

    var body: some View {
        ScrollViewReader { proxy in
            versionForm
                // 打开偏好设置时更新已在进行 / 已出错：首次布局就停在底部，把「版本」区块露出来。
                // 不能靠 onAppear 里延后 scrollTo：那一刻布局还没稳定，实测只滚到一半
                .defaultScrollAnchor(Self.phaseToRevealOnAppear(for: updateChecker.state) != nil ? .bottom : .top)
                .onChange(of: Self.revealedPhase(for: updateChecker.state)) { _, phase in
                    // 视图可见期间阶段一变（开始下载、校验、安装、出错），把窗口最底部的「版本」区块滚进视野
                    guard phase != nil else { return }
                    proxy.scrollTo(Self.versionSectionID, anchor: .bottom)
                }
        }
    }

    /// `scrollTo` 的目标必须是 `Section` 上的 `.id`：挂在会展开成多行的容器上不生效（实测滚动偏移始终为 0）。
    private static let versionSectionID = "versionSection"

    /// 视图可见期间，进入这些阶段需要把「版本」区块滚进视野。
    private static func revealedPhase(for state: UpdateCheckState) -> UpdateCheckPhase? {
        switch UpdateCheckPhase(state) {
        case .available, .downloading, .verifying, .installing, .failed:
            return UpdateCheckPhase(state)
        case .idle, .checking, .upToDate:
            return nil
        }
    }

    /// 打开偏好设置时就处于这些阶段（更新进行中 / 出错）才直接滚到底部。
    private static func phaseToRevealOnAppear(for state: UpdateCheckState) -> UpdateCheckPhase? {
        switch UpdateCheckPhase(state) {
        case .downloading, .verifying, .installing, .failed:
            return UpdateCheckPhase(state)
        case .idle, .checking, .upToDate, .available:
            return nil
        }
    }

    private var versionForm: some View {
        Form {
            Section("启动") {
                Toggle("开机自动启动", isOn: launchAtLogin)
                    .disabled(store.launchAtLogin == .unavailable)
                loginItemStatus
            }
            Section("外观") {
                Picker("外观模式", selection: appearance) {
                    ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
            }
            Section("菜单栏") {
                Picker("显示样式", selection: menuBarDisplayMode) {
                    ForEach(MenuBarDisplayMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                Text("选「仅图标」并隐藏停靠栏后，后台监控轮询会从每 2 秒降到每 10 秒以省电。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("版本") {
                LabeledContent("当前版本") {
                    Text(Self.appVersionLabel)
                }
                updateStatus
            }
            .id(Self.versionSectionID)
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var updateStatus: some View {
        switch updateChecker.state {
        case .idle:
            updateStatusRow(hint: "尚未检查更新", button: "检查更新…")
        case .checking:
            UpdatePhaseView(message: "正在检查…")
        case .upToDate:
            updateStatusRow(hint: "已是最新版本", button: "再次检查…")
        case .available(let info):
            if info.canAutoUpdate {
                AutoUpdateOfferView(
                    info: info,
                    didCopyUpgradeCommand: didCopyUpgradeCommand,
                    onUpdate: { updateChecker.startAutoUpdate() },
                    onOpenReleasePage: { updateChecker.openReleasePage() },
                    onCopyCommand: copyUpgradeCommand
                )
            } else {
                ManualUpdateOfferView(
                    info: info,
                    didCopyUpgradeCommand: didCopyUpgradeCommand,
                    onOpenReleasePage: { updateChecker.openReleasePage() },
                    onCopyCommand: copyUpgradeCommand
                )
            }
        case .downloading(let info, let progress):
            UpdateDownloadProgressView(
                info: info,
                progress: progress,
                onCancel: { updateChecker.cancelUpdate() }
            )
        case .verifying:
            UpdatePhaseView(message: "正在校验安装包与签名…")
        case .installing:
            UpdatePhaseView(message: "正在安装并重启 StageBar…")
        case .failed(let message):
            UpdateFailureView(
                message: message,
                onRetry: { updateChecker.retry() },
                onOpenReleasePage: { updateChecker.openReleasePage() }
            )
        }
    }

    private func copyUpgradeCommand() {
        updateChecker.copyUpgradeCommand()
        didCopyUpgradeCommand = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            didCopyUpgradeCommand = false
        }
    }

    private func updateStatusRow(hint: String, button: String) -> some View {
        HStack {
            Text(hint)
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button(button) {
                updateChecker.checkManually()
            }
        }
    }

    @ViewBuilder
    private var loginItemStatus: some View {
        if let message = store.launchAtLoginMessage {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(Color.statusRed)
        } else if store.launchAtLogin == .disabled && !LoginItemController.isInstalledInApplications {
            Text("需将 StageBar.app 放入「应用程序」文件夹后才能开启。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        switch store.launchAtLogin {
        case .enabled:
            Label("已开启：登录 macOS 后自动启动 StageBar", systemImage: "checkmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .requiresApproval:
            Label("已登记，等待你在「系统设置 › 登录项」中批准", systemImage: "clock")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("打开登录项设置…") {
                LoginItemController.openSystemSettings()
            }
        case .unavailable:
            Label("系统找不到可登记的应用信息", systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .disabled:
            EmptyView()
        }
    }

    private static var appVersionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "-"
        let build = info?["CFBundleVersion"] as? String ?? "-"
        return "v\(version)（Build \(build)）"
    }
}

// MARK: - 快捷键

private struct HotKeySettingsTab: View {
    @ObservedObject var store: StageStore

    private var scheme: Binding<HotKeyModifierScheme> {
        Binding(get: { store.hotKeyScheme }, set: { store.setHotKeyScheme($0) })
    }

    private var toggleEnabled: Binding<Bool> {
        Binding(get: { store.toggleHotKeyEnabled }, set: { store.setToggleHotKeyEnabled($0) })
    }

    private var slotSummary: String {
        guard let first = store.hotKeyScheme.slotBadge(1), let last = store.hotKeyScheme.slotBadge(9) else {
            return "已关闭"
        }
        return "\(first) ~ \(last)"
    }

    var body: some View {
        Form {
            Section("全局切换修饰键") {
                Picker("修饰键", selection: scheme) {
                    ForEach(HotKeyModifierScheme.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                LabeledContent("应用槽位快捷键") {
                    Text(slotSummary)
                        .font(.callout.monospaced())
                }
            }
            Section("呼出 / 隐藏停靠栏") {
                Toggle(isOn: toggleEnabled) {
                    Text(toggleTitle)
                }
                .disabled(store.hotKeyScheme == .disabled)
            }
            Section("冲突说明") {
                if let conflict = store.hotKeyConflictMessage {
                    Label(conflict, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(Color.statusRed)
                }
                // 注意：不要写成「⌃1~9」「⌘⇧1~9」——在 macOS 的中英混排里，紧跟其后的波浪号会被渲染成贯穿整行的长横线。
                Text("macOS 允许多个应用注册相同的全局快捷键且不会报错，所以撞车时不会有任何提示：按键会被多个应用同时响应，或被先响应的应用拦截。若切换后行为异常，请换一组修饰键。Control+1~9 常与编辑器的「切换标签页」冲突，Command+Shift+1~9 常与浏览器的面板快捷键冲突。修改后立即生效，无需重启。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("极少数情况下系统会直接拒绝注册，被拒绝的快捷键会列在这里。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var toggleTitle: String {
        if let badge = store.hotKeyScheme.toggleBadge {
            return "启用「\(badge)」呼出 / 隐藏快捷键"
        }
        return "呼出 / 隐藏快捷键（已随全局快捷键关闭）"
    }
}

// MARK: - 工作区

private struct WorkspaceSettingsTab: View {
    @ObservedObject var store: StageStore

    private var dockPosition: Binding<DockPosition> {
        Binding(get: { store.dockPosition }, set: { store.setDockPosition($0) })
    }

    private var sameSpaceMode: Binding<Bool> {
        Binding(
            get: { store.sameSpaceMode },
            set: { if $0 != store.sameSpaceMode { store.toggleSameSpaceMode() } }
        )
    }

    private var focusMode: Binding<Bool> {
        Binding(
            get: { store.focusMode },
            set: { if $0 != store.focusMode { store.toggleFocusMode() } }
        )
    }

    private var showRunningDrawerEntry: Binding<Bool> {
        Binding(
            get: { store.showRunningDrawerEntry },
            set: { store.setShowRunningDrawerEntry($0) }
        )
    }

    private var switchTransitionStyle: Binding<SwitchTransitionStyle> {
        Binding(get: { store.switchTransitionStyle }, set: { store.setSwitchTransitionStyle($0) })
    }

    private var transitionShowAppIcon: Binding<Bool> {
        Binding(get: { store.transitionShowAppIcon }, set: { store.setTransitionShowAppIcon($0) })
    }

    var body: some View {
        Form {
            Section("停靠") {
                Picker("停靠位置", selection: dockPosition) {
                    ForEach(DockPosition.allCases, id: \.self) { position in
                        Label(position.rawValue, systemImage: position.symbolName).tag(position)
                    }
                }
            }
            Section("窗口行为") {
                Toggle("自动避让剩余工作区", isOn: sameSpaceMode)
                Toggle("单页专注模式", isOn: focusMode)
                Text("专注模式：切换到某个应用时，自动隐藏列表里的其它受管应用。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("全桌面运行中") {
                Toggle("显示全桌面运行中「发现」入口", isOn: showRunningDrawerEntry)
                LabeledContent("已忽略的应用") {
                    HStack(spacing: 8) {
                        Text("\(store.ignoredRunningAppIDs.count) 个")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Button("清空已忽略应用") {
                            store.clearIgnoredRunningApps()
                        }
                        .disabled(store.ignoredRunningAppIDs.isEmpty)
                    }
                }
                Text("入口位于停靠栏末端：点击后横向展开所有桌面上正在运行、但尚未加入主列表的应用，可一键接管；被忽略的应用不再出现在抽屉里。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("切换过场动画") {
                Picker("过场效果", selection: switchTransitionStyle) {
                    ForEach(SwitchTransitionStyle.allCases, id: \.self) { style in
                        Text(style.label).tag(style)
                    }
                }
                if store.switchTransitionStyle == .frostedPulse {
                    Toggle("过渡时显示目标应用图标", isOn: transitionShowAppIcon)
                    Text("切换应用的瞬间，在剩余工作区上闪过一层半透明毛玻璃，约 0.2 秒后自动消失；不需要任何权限。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if store.switchTransitionStyle == .snapshotCrossfade {
                    LabeledContent("屏幕录制权限") {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(store.hasScreenCapturePermission ? Color.statusGreen : Color.statusOrange)
                                .frame(width: 7, height: 7)
                            Text(store.hasScreenCapturePermission ? "已授权" : "未授权")
                        }
                    }
                    Button("打开系统设置…") {
                        store.requestScreenCapturePermission()
                    }
                    Text("未授权时自动改用轻量毛玻璃，不会弹出授权请求。授权后：切换的瞬间先截取当前工作区的一张画面盖住切换过程，约 0.2 秒内淡出。截图只在本机内存中使用，随即释放，不写入磁盘、也不上传；StageBar 不会在启动时自行申请这项权限。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Section("辅助功能权限") {
                LabeledContent("状态") {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(store.hasAccessibilityPermission ? Color.statusGreen : Color.statusOrange)
                            .frame(width: 7, height: 7)
                        Text(store.hasAccessibilityPermission ? "已授权" : "未授权")
                    }
                }
                Button("打开系统设置…") {
                    store.requestAccessibility()
                }
                Text("仅用于把窗口贴合到 StageBar 以外的区域、以及退出系统全屏；不读取键盘内容，也不上传任何数据。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - ACP 代理

private struct ACPSettingsTab: View {
    @ObservedObject var store: StageStore

    private var directoryPath: String {
        let path = store.acpDefaultDirectory.isEmpty ? store.resolvedACPWorkingDirectory : store.acpDefaultDirectory
        return path.hasPrefix(NSHomeDirectory()) ? "~" + path.dropFirst(NSHomeDirectory().count) : path
    }

    var body: some View {
        Form {
            Section("已扫描到的 ACP CLI") {
                if store.acpSessions.isEmpty {
                    Text("未检测到本机 ACP Agent CLI（支持 claude-code-acp、opencode、gemini、codex-acp、goose、kimi）")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(store.acpSessions) { session in
                    ACPAgentSettingsRow(session: session)
                }
                Button("重新扫描") {
                    store.rescanACPAgents()
                }
            }
            Section("默认项目目录") {
                LabeledContent("路径") {
                    Text(directoryPath)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack {
                    Button("选择…") {
                        pickDirectory()
                    }
                    Button("恢复默认") {
                        store.setACPDefaultDirectory("")
                    }
                    .disabled(store.acpDefaultDirectory.isEmpty)
                }
                Text("新建立的 ACP 会话以该目录作为工作目录；已连接的会话不受影响。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择 ACP 默认项目目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: store.resolvedACPWorkingDirectory)
        if panel.runModal() == .OK, let url = panel.url {
            store.setACPDefaultDirectory(url.path)
        }
    }
}

private struct ACPAgentSettingsRow: View {
    @ObservedObject var session: ACPSessionController

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                Text(session.agent.badgeText)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Text(session.agent.commandPath)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        } label: {
            Text(session.agent.displayName)
        }
    }
}
