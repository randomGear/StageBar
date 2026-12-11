import AppKit
import ApplicationServices
import Combine
import Foundation

// MARK: - 请求与指令

/// 「去处理」的对象：一封协作单，或一个角色的全部待处理。
enum MailDispatchTarget: Equatable, Sendable {
    case message(subject: String, threadID: String, messageID: String)
    case roleUnread(unreadCount: Int)
}

struct MailDispatchRequest: Equatable, Sendable {
    let projectID: String
    let projectDisplayName: String
    let rootPath: String?
    /// 去处理的那个 Agent（协作单的收件角色）。
    let toRole: String
    let target: MailDispatchTarget
    /// 收件角色最终关联的 App；nil = 还没关联。
    let bundleID: String?
    /// 「指定匹配窗口」的关键字；空串 = 按项目名自动匹配。
    let windowTitleHint: String

    /// 发给目标 Agent 的目标项目名，提示文字里用。
    var projectName: String { projectDisplayName.isEmpty ? projectID : projectDisplayName }
}

/// 三种动作：填入并发送 / 只填入不回车 / 只把指令复制到剪贴板。
enum MailDispatchMode: String, Sendable, Equatable, CaseIterable {
    case fillAndSubmit
    case fillOnly
    case copyOnly

    var label: String {
        switch self {
        case .fillAndSubmit: return "去处理（填入并发送）"
        case .fillOnly: return "仅填入不回车"
        case .copyOnly: return "仅复制指令"
        }
    }
}

enum MailDispatchInstruction {
    /// 发给目标 Agent 的指令。只有一行：多行的话有些客户端在换行处就提交了。
    static func text(for request: MailDispatchRequest) -> String {
        let project = singleLine(request.projectName)
        let role = singleLine(request.toRole)
        switch request.target {
        case .message(let subject, let threadID, let messageID):
            return "请处理 stagebar-mail 中「\(project)」项目交给「\(role)」的协作单"
                + "（标题：\(singleLine(subject))，thread_id：\(singleLine(threadID))，message_id：\(singleLine(messageID))）。"
        case .roleUnread(let count):
            return "请处理 stagebar-mail 中「\(project)」项目交给「\(role)」的 \(count) 条待处理动态，并逐一处理。"
        }
    }

    /// 空白（包括换行）压成一个空格。
    static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    /// Phase 3：给 GUI Agent 派发任务时的单行首轮指令（避免客户端把换行当成提前提交）。
    /// 必须包含 `stagebar-mail`（供粘贴回读校验），并明确要求完成后调用 `update_task` 与 `ack_mail`。
    static func taskText(prepared: PreparedTaskDispatch) -> String {
        let project = singleLine(prepared.project.displayName)
        let projectID = singleLine(prepared.project.id)
        let role = singleLine(prepared.dispatch.role)
        let rootPath = singleLine(prepared.dispatch.cwd)
        let taskID = singleLine(prepared.task.taskID)
        let title = singleLine(prepared.task.title)
        let stage = singleLine(prepared.task.stage)
        let version = prepared.task.version
        var parts: [String] = [
            "请处理 stagebar-mail 中「\(project)」（project_id：\(projectID)，root_path：\(rootPath)）交给「\(role)」的任务：",
            "「\(title)」（task_id：\(taskID)，stage：\(stage)，version：\(version)"
        ]
        if let threadID = prepared.task.threadID, !threadID.isEmpty {
            parts[1] += "，thread_id：\(singleLine(threadID))"
        }
        parts[1] += "）。"
        if !prepared.dispatch.instruction.isEmpty {
            parts.append("补充指令：\(singleLine(prepared.dispatch.instruction))。")
        }
        parts.append("请先调 register_session 与 query_tasks 获取上下文，严格在项目目录内完成后务必调用 update_task 回写任务状态并对协作单调 ack_mail(status: \"done\")。")
        return parts.joined(separator: " ")
    }
}

// MARK: - 结果

/// 没能自动完成的原因。每一种都保证「指令已经在剪贴板里」，用户随时可以自己 ⌘V。
enum MailDispatchDegradeReason: Equatable, Sendable {
    case accessibilityDenied
    case appNotRunning(appName: String)
    case unboundRole
    case windowNotMatched(hint: String?)
    case windowChooserCancelled
    case activationTimedOut(appName: String)
    case projectMismatch(currentProject: String?)
    case projectContextUnknown
    case singleWindowNotConfirmed
    case inputNotFound
    case inputNotEmpty
    case focusNotOnInput
    case focusLost
    case pasteNotLanded
    case keyEventFailed
}

enum MailDispatchOutcome: Equatable, Sendable {
    case submitted(appName: String)
    case filled(appName: String)
    case copiedOnly
    case degraded(MailDispatchDegradeReason)
    case ignoredByDebounce

    var isDegraded: Bool {
        if case .degraded = self { return true }
        return false
    }
}

/// 「指定匹配窗口」这类辅助动作的结果，调用方据此提示。
enum MailDispatchResult<Value: Equatable & Sendable>: Equatable, Sendable {
    case success(Value)
    case failure(String)
    case cancelled
}

/// 提示文字（纯函数，离线验证用）。
enum MailDispatchMessages {
    static func toast(for outcome: MailDispatchOutcome, request: MailDispatchRequest) -> String {
        let project = request.projectName
        let role = request.toRole
        switch outcome {
        case .submitted(let app):
            return "已交给 \(role)：指令填进了 \(app) 的输入框并发送"
        case .filled(let app):
            return "指令已填进 \(app) 的输入框，没有按回车"
        case .copiedOnly:
            return "处理指令已复制，粘贴（⌘V）给 \(role) 即可"
        case .ignoredByDebounce:
            return "刚刚已经派发过一次，等两秒再试"
        case .degraded(let reason):
            switch reason {
            case .accessibilityDenied:
                return "自动填入需要辅助功能权限；指令已复制，授权后再点一次"
            case .appNotRunning(let app):
                return "正在启动 \(app)，指令已复制，就绪后粘贴（⌘V）发送"
            case .unboundRole:
                return "「\(role)」还没有关联 App，指令已复制；先在角色行点「未绑定应用 · 关联…」"
            case .windowNotMatched(.some(let hint)):
                return "\(role) 的关联 App 里没有标题含「\(hint)」的窗口，指令已复制；打开那个窗口后 ⌘V"
            case .windowNotMatched(.none):
                return "没找到「\(project)」对应的窗口，指令已复制；切到对应窗口 / 会话后 ⌘V"
            case .windowChooserCancelled:
                return "已取消，指令留在剪贴板里"
            case .activationTimedOut(let app):
                return "\(app) 没有切到前台，指令已复制"
            case .projectMismatch(.some(let current)):
                return "当前打开的是「\(current)」，不是「\(project)」；指令已复制，切到 \(role) 在「\(project)」的会话后 ⌘V"
            case .projectMismatch(.none):
                return "看不出当前打开的是哪个项目，不敢直接贴；确认是「\(project)」的会话后 ⌘V（指令已复制）"
            case .projectContextUnknown, .singleWindowNotConfirmed:
                return "请先确认当前对话属于「\(project)」，再 ⌘V（指令已复制）"
            case .inputNotFound:
                return "没找到明确的聊天输入框，指令已复制；点一下输入框后 ⌘V"
            case .inputNotEmpty:
                return "输入框里已经有内容，没有自动粘贴；指令已复制"
            case .focusNotOnInput:
                return "焦点不在输入框上，没有自动粘贴；指令已复制"
            case .focusLost:
                return "焦点变了，没有继续操作；指令已复制"
            case .pasteNotLanded:
                return "指令没有贴进输入框，没有回车；指令仍在剪贴板里"
            case .keyEventFailed:
                return "按键没有发出去；指令已复制"
            }
        }
    }
}

// MARK: - 系统接口

struct MailDispatchRunningApp: Equatable, Sendable {
    let pid: pid_t
    let name: String
}

protocol MailDispatchAXReading: Sendable {
    func windowInfos(pid: pid_t, profile: AgentAppProfile) async -> [AgentWindowInfo]
    func raiseWindow(pid: pid_t, index: Int) async -> Bool
    func inspectWindow(pid: pid_t, index: Int, profile: AgentAppProfile) async -> AgentWindowInspection
    func focusedElement(pid: pid_t) async -> AgentInputCandidate?
    func focusInput(pid: pid_t, windowIndex: Int, candidateIndex: Int, candidate: AgentInputCandidate) async -> Bool
}

/// 要用户做选择的地方：命中多个窗口时选窗口；角色没关联 App 时选一个 App。都返回 nil 表示取消。
protocol MailDispatchPrompting: Sendable {
    func chooseWindow(titles: [String]) async -> Int?
    func chooseBinding(role: String, candidates: [MailBindingCandidate]) async -> String?
}

/// 剪贴板里原有内容的快照。
final class MailDispatchClipboardSnapshot: @unchecked Sendable {
    let items: [[NSPasteboard.PasteboardType: Data]]
    let changeCount: Int

    init(items: [[NSPasteboard.PasteboardType: Data]], changeCount: Int) {
        self.items = items
        self.changeCount = changeCount
    }
}

protocol MailDispatchClipboardAccess: Sendable {
    func snapshot() -> MailDispatchClipboardSnapshot?
    /// 写入指令，返回写入后的 changeCount。
    @discardableResult func setString(_ text: String) -> Int
    /// 剪贴板在 `writtenChangeCount` 之后没有被别人改过才还原。返回有没有还原。
    @discardableResult func restore(_ snapshot: MailDispatchClipboardSnapshot?, writtenChangeCount: Int) -> Bool
}

/// 真的剪贴板。`pasteboard` 默认是系统的那一块；离线验证时换成一块独立命名的，不碰用户的剪贴板。
final class SystemMailDispatchClipboard: MailDispatchClipboardAccess, @unchecked Sendable {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func snapshot() -> MailDispatchClipboardSnapshot? {
        var copied: [[NSPasteboard.PasteboardType: Data]] = []
        for item in pasteboard.pasteboardItems ?? [] {
            var types: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    types[type] = data
                }
            }
            copied.append(types)
        }
        return MailDispatchClipboardSnapshot(items: copied, changeCount: pasteboard.changeCount)
    }

    func setString(_ text: String) -> Int {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return pasteboard.changeCount
    }

    func restore(_ snapshot: MailDispatchClipboardSnapshot?, writtenChangeCount: Int) -> Bool {
        guard let snapshot else { return false }
        // 用户（或别的 App）在这期间复制过别的东西：保留人家的
        guard pasteboard.changeCount == writtenChangeCount else { return false }
        pasteboard.clearContents()
        let items = snapshot.items.map { source in
            let item = NSPasteboardItem()
            for (type, data) in source { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
        return true
    }
}

/// 模拟按键：⌘V 和回车。要有辅助功能权限。
enum MailDispatchKeySender {
    private static func post(virtualKey: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    static func paste() -> Bool {
        post(virtualKey: 0x09, flags: .maskCommand)
    }

    static func submit(_ key: AgentSubmitKey) -> Bool {
        post(virtualKey: 0x24, flags: key == .commandReturn ? .maskCommand : [])
    }

    static func sendChord(_ chord: AgentKeyChord) -> Bool {
        post(virtualKey: chord.virtualKey, flags: chord.flags)
    }
}

/// 全局前台焦点与系统剪贴板的串行互斥租约。
/// 手动点击「去处理」与 MCP `GUIDispatcher` 共享同一把锁，保证同一时刻最多只有一个 GUI 投递操作前台窗口与剪贴板。
@MainActor
final class MailDispatchFocusLease {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isHeld: Bool { isLocked }

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }
}

/// 「去处理」要碰到的系统接口。默认是真的；离线验证时整套换成假的。
struct MailDispatchEnvironment: Sendable {
    var isAccessibilityTrusted: @MainActor @Sendable () -> Bool
    var promptAccessibility: @MainActor @Sendable () -> Void
    var runningApp: @MainActor @Sendable (String) -> MailDispatchRunningApp?
    /// 拉起没在运行的 App。
    var launchApp: @MainActor @Sendable (String) -> Void
    var frontmostBundleID: @MainActor @Sendable () -> String?
    /// 把应用拉到前台，等它成为前台应用或超时。
    var activate: @MainActor @Sendable (pid_t) async -> Bool
    var ax: any MailDispatchAXReading
    var prompt: any MailDispatchPrompting
    var clipboard: any MailDispatchClipboardAccess
    var pasteKey: @MainActor @Sendable () -> Bool
    var submitKey: @MainActor @Sendable (AgentSubmitKey) -> Bool
    var sleep: @Sendable (TimeInterval) async -> Void
    var now: @Sendable () -> Date
    /// 可以关联的 App，以及把角色绑到某个 App（角色没关联时让用户选完直接接着走）。
    var bindingCandidates: @MainActor @Sendable () -> [MailBindingCandidate]
    var bindRole: @MainActor @Sendable (_ projectID: String, _ role: String, _ bundleID: String) throws -> Void
    /// 提示条。
    var presentToast: @MainActor @Sendable (_ text: String, _ isError: Bool) -> Void
    /// Phase 3：用指定 App 打开项目目录（等价于 `open -a <App> <root_path>`）。返回是否成功发起打开。
    var openProjectDirectory: @MainActor @Sendable (_ bundleID: String, _ directoryPath: String) -> Bool
    /// Phase 3：发送快捷键组合（用于新建对话 `new_session`）。
    var sendKeyChord: @MainActor @Sendable (AgentKeyChord) -> Bool

    init(
        isAccessibilityTrusted: @escaping @MainActor @Sendable () -> Bool,
        promptAccessibility: @escaping @MainActor @Sendable () -> Void,
        runningApp: @escaping @MainActor @Sendable (String) -> MailDispatchRunningApp?,
        launchApp: @escaping @MainActor @Sendable (String) -> Void,
        frontmostBundleID: @escaping @MainActor @Sendable () -> String?,
        activate: @escaping @MainActor @Sendable (pid_t) async -> Bool,
        ax: any MailDispatchAXReading,
        prompt: any MailDispatchPrompting,
        clipboard: any MailDispatchClipboardAccess,
        pasteKey: @escaping @MainActor @Sendable () -> Bool,
        submitKey: @escaping @MainActor @Sendable (AgentSubmitKey) -> Bool,
        sleep: @escaping @Sendable (TimeInterval) async -> Void,
        now: @escaping @Sendable () -> Date,
        bindingCandidates: @escaping @MainActor @Sendable () -> [MailBindingCandidate],
        bindRole: @escaping @MainActor @Sendable (_ projectID: String, _ role: String, _ bundleID: String) throws -> Void,
        presentToast: @escaping @MainActor @Sendable (_ text: String, _ isError: Bool) -> Void,
        openProjectDirectory: @escaping @MainActor @Sendable (_ bundleID: String, _ directoryPath: String) -> Bool = { bundleID, directoryPath in
            Self.defaultOpenProjectDirectory(bundleID: bundleID, directoryPath: directoryPath)
        },
        sendKeyChord: @escaping @MainActor @Sendable (AgentKeyChord) -> Bool = { MailDispatchKeySender.sendChord($0) }
    ) {
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.promptAccessibility = promptAccessibility
        self.runningApp = runningApp
        self.launchApp = launchApp
        self.frontmostBundleID = frontmostBundleID
        self.activate = activate
        self.ax = ax
        self.prompt = prompt
        self.clipboard = clipboard
        self.pasteKey = pasteKey
        self.submitKey = submitKey
        self.sleep = sleep
        self.now = now
        self.bindingCandidates = bindingCandidates
        self.bindRole = bindRole
        self.presentToast = presentToast
        self.openProjectDirectory = openProjectDirectory
        self.sendKeyChord = sendKeyChord
    }

    @MainActor
    static func defaultOpenProjectDirectory(bundleID: String, directoryPath: String) -> Bool {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
        let dirURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([dirURL], withApplicationAt: appURL, configuration: config)
        return true
    }

    @MainActor
    static func live() -> MailDispatchEnvironment {
        MailDispatchEnvironment(
            isAccessibilityTrusted: { AXIsProcessTrusted() },
            promptAccessibility: { WindowController.requestAccessibilityPermission() },
            runningApp: { bundleID in
                let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                guard let app = apps.first(where: { $0.activationPolicy == .regular }) ?? apps.first else { return nil }
                return MailDispatchRunningApp(pid: app.processIdentifier, name: app.localizedName ?? bundleID)
            },
            launchApp: { bundleID in
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            },
            frontmostBundleID: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            activate: { pid in await MailDispatchActivation.bringToFront(pid: pid) },
            ax: AgentAXReader.shared,
            prompt: MailDispatchMenuPrompt(),
            clipboard: SystemMailDispatchClipboard(),
            pasteKey: { MailDispatchKeySender.paste() },
            submitKey: { MailDispatchKeySender.submit($0) },
            sleep: { seconds in
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            },
            now: { Date() },
            bindingCandidates: { [] },
            bindRole: { _, _, _ in },
            presentToast: { text, isError in MailDispatchToastController.shared.show(text, isError: isError) },
            openProjectDirectory: { bundleID, directoryPath in
                Self.defaultOpenProjectDirectory(bundleID: bundleID, directoryPath: directoryPath)
            },
            sendKeyChord: { MailDispatchKeySender.sendChord($0) }
        )
    }
}

/// 把目标应用拉到前台。
enum MailDispatchActivation {
    /// 等它成为前台应用的上限。
    static let timeout: TimeInterval = 2.5

    @MainActor
    static func bringToFront(pid: pid_t) async -> Bool {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
        guard let app = NSRunningApplication(processIdentifier: pid), let url = app.bundleURL else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        // 和点击停靠栏图标一样走 openApplication：.accessory 应用直接调 activate() 常被系统忽略
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
                        continuation.resume(returning: true)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return false
            }
            _ = await group.next() ?? false
            group.cancelAll()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return true }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        return false
    }
}

/// 用菜单让用户选：在鼠标位置弹出。
@MainActor
final class MailDispatchMenuPrompt: MailDispatchPrompting, @unchecked Sendable {
    private var picked: Int?

    func chooseWindow(titles: [String]) async -> Int? {
        let items = titles.map { title in
            Item(label: title.isEmpty ? "（无标题的窗口）" : title)
        }
        return await popUp(header: "多个窗口都像是目标项目的，用哪一个？", items: items)
    }

    func chooseBinding(role: String, candidates: [MailBindingCandidate]) async -> String? {
        guard !candidates.isEmpty else { return nil }
        let items = candidates.map { Item(label: $0.name) }
        guard let index = await popUp(header: "「\(role)」还没有关联 App，选一个：", items: items) else { return nil }
        return candidates.indices.contains(index) ? candidates[index].bundleID : nil
    }

    /// 「指定匹配窗口」：从关联 App 现在开着的窗口里点一个。返回选中的窗口标题。
    func chooseWindowTitle(from titles: [String]) async -> String? {
        guard let index = await popUp(header: "哪个窗口是这个项目的？", items: titles.map { Item(label: $0) }) else { return nil }
        return titles.indices.contains(index) ? titles[index] : nil
    }

    private struct Item {
        let label: String
    }

    private func popUp(header: String, items: [Item]) async -> Int? {
        picked = nil
        let menu = NSMenu()
        let headerItem = NSMenuItem(title: header, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(.separator())
        for (index, item) in items.enumerated() {
            let menuItem = NSMenuItem(title: item.label, action: #selector(choose(_:)), keyEquivalent: "")
            menuItem.target = self
            menuItem.tag = index
            menu.addItem(menuItem)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "取消（指令留在剪贴板里）", action: #selector(cancel), keyEquivalent: ""))
        let mouse = NSEvent.mouseLocation
        menu.popUp(positioning: nil, at: NSPoint(x: mouse.x, y: mouse.y - 6), in: nil)
        return picked
    }

    @objc private func choose(_ sender: NSMenuItem) {
        picked = sender.tag
    }

    @objc private func cancel() {
        picked = nil
    }
}

// MARK: - 派发服务

/// Phase 3：自动 GUI 派发选项。
struct AutomatedGUIDispatchOptions: Equatable, Sendable {
    var newSession: Bool = true
    var autoOpenProject: Bool = true
    var windowReadyTimeout: TimeInterval = 12
    var pollInterval: TimeInterval = 0.25
    var newSessionSettleDelay: TimeInterval = 0.25
}

/// Phase 3：一次自动 GUI 派发投递的结果报告。
struct AutomatedGUIDispatchReport: Equatable, Sendable {
    let outcome: MailDispatchOutcome
    let openedProject: Bool
    let triggeredNewSession: Bool
    let appName: String
    let bundleID: String
}

/// 「去处理」：切到收件角色关联的 App，把处理指令填进聊天输入框，按设置决定要不要回车。
/// 任何一步拿不准都停下来：指令已经在剪贴板里，提示用户自己粘贴。绝不代签已读。
@MainActor
final class AgentMailDispatchService: ObservableObject {
    /// 两次派发之间的最小间隔。
    static let debounceInterval: TimeInterval = 2
    /// 粘贴之后、回车之前留给客户端处理粘贴事件的时间。
    static let pasteSettleDelay: TimeInterval = 0.15
    /// 按键之后等多久再还原剪贴板。
    static let clipboardRestoreDelay: TimeInterval = 0.5

    @Published private(set) var isDispatching = false
    @Published private(set) var lastOutcome: MailDispatchOutcome?
    @Published private(set) var isRunningDiagnostics = false

    var environment: MailDispatchEnvironment
    /// 与 `GUIDispatcher` 共享的前台焦点 / 剪贴板串行租约。
    let focusLease: MailDispatchFocusLease
    /// 填入之后自动回车（设置项，默认开）。
    var autoSubmitEnabled = true
    /// 按 App 覆盖的提交键。
    var submitKeyOverrides: [String: AgentSubmitKey] = [:]
    /// 单窗口多对话的 App 里看不出当前对话属于哪个项目时，照样直接填入（设置项，默认关）。
    var singleWindowDirectFill = false

    private var lastStartedAt: Date?

    init(environment: MailDispatchEnvironment? = nil, focusLease: MailDispatchFocusLease? = nil) {
        self.environment = environment ?? .live()
        self.focusLease = focusLease ?? MailDispatchFocusLease()
    }

    func dispatch(_ request: MailDispatchRequest, mode: MailDispatchMode) async -> MailDispatchOutcome {
        let started = environment.now()
        // 防连点：正在派发、或者两秒内刚派发过，都不再发第二次
        let tooSoon = lastStartedAt.map { started.timeIntervalSince($0) < Self.debounceInterval } ?? false
        guard !isDispatching, !tooSoon else {
            return finish(.ignoredByDebounce, request: request)
        }
        lastStartedAt = started
        isDispatching = true
        await focusLease.acquire()
        defer {
            focusLease.release()
            isDispatching = false
        }

        let instruction = MailDispatchInstruction.text(for: request)
        if mode == .copyOnly {
            environment.clipboard.setString(instruction)
            return finish(.copiedOnly, request: request)
        }

        // 从这里开始，后面每一条路都保证「指令已经在剪贴板里」
        let snapshot = environment.clipboard.snapshot()
        let writtenChangeCount = environment.clipboard.setString(instruction)

        guard environment.isAccessibilityTrusted() else {
            environment.promptAccessibility()
            return finish(.degraded(.accessibilityDenied), request: request)
        }

        var bundleID = request.bundleID
        if bundleID == nil {
            // 没关联：让用户选一个 App，选完直接接着走
            let candidates = environment.bindingCandidates()
            guard !candidates.isEmpty,
                  let chosen = await environment.prompt.chooseBinding(role: request.toRole, candidates: candidates) else {
                return finish(.degraded(.unboundRole), request: request)
            }
            do {
                try environment.bindRole(request.projectID, request.toRole, chosen)
            } catch {
                return finish(.degraded(.unboundRole), request: request)
            }
            bundleID = chosen
        }
        guard let bundleID else {
            return finish(.degraded(.unboundRole), request: request)
        }

        let adapter = AgentAppAdapter.forBundleID(bundleID)
        let appName = adapter.profile.displayName
        guard let app = environment.runningApp(bundleID) else {
            environment.launchApp(bundleID)
            return finish(.degraded(.appNotRunning(appName: appName)), request: request)
        }
        let keywords = AgentWindowMatcher.keywords(
            projectDisplayName: request.projectDisplayName, projectID: request.projectID, rootPath: request.rootPath
        )

        // 一个项目一个窗口的 IDE、终端按项目挑窗口（见 picksWindowByProject）；
        // 用户指定了窗口关键字时，单窗口的 App 也要对得上（比如钉住某个对话的标题）
        let picksByWindow = Self.picksWindowByProject(adapter.profile)
        let cleanHint = request.windowTitleHint.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. 按项目挑窗口
        var windows = await environment.ax.windowInfos(pid: app.pid, profile: adapter.profile)
        if windows.isEmpty {
            // 一个窗口都读不到（App 被隐藏了、无障碍树还没打开）：先切到前台再读一次
            _ = await environment.activate(app.pid)
            windows = await environment.ax.windowInfos(pid: app.pid, profile: adapter.profile)
        }
        var targetIndex: Int?
        var targetInfo: AgentWindowInfo?
        // 指定的窗口关键字对上了：单窗口的 App 不必再判断当前项目
        var hintMatched = false
        switch await pickProjectWindow(windows: windows, request: request, keywords: keywords, picksByWindow: picksByWindow, hint: cleanHint) {
        case .windowByHint(let index):
            targetIndex = index
            hintMatched = true
        case .window(let index):
            targetIndex = index
        case .any:
            break
        case .none:
            // 宁可降级，不盲发：只切过去，指令留在剪贴板里
            _ = await environment.activate(app.pid)
            return finish(.degraded(.windowNotMatched(hint: cleanHint.isEmpty ? nil : cleanHint)), request: request)
        case .cancelled:
            return finish(.degraded(.windowChooserCancelled), request: request)
        }
        if let targetIndex {
            targetInfo = windows[targetIndex]
            _ = await environment.ax.raiseWindow(pid: app.pid, index: targetIndex)
        }

        // 2. 切到前台
        guard await environment.activate(app.pid) else {
            return finish(.degraded(.activationTimedOut(appName: appName)), request: request)
        }

        // 3. 在目标窗口里找聊天输入框
        windows = await environment.ax.windowInfos(pid: app.pid, profile: adapter.profile)
        let index: Int
        if let targetInfo {
            // 拉到最前之后窗口顺序会变：按标题、文档、位置把刚才那一个认回来，旧下标这时候可能已经是别的窗口
            guard let found = Self.relocate(targetInfo, in: windows) else {
                return finish(.degraded(.windowNotMatched(hint: cleanHint.isEmpty ? nil : cleanHint)), request: request)
            }
            index = found
        } else if let main = windows.firstIndex(where: \.isMain) ?? windows.indices.first {
            index = main
        } else {
            return finish(.degraded(.windowNotMatched(hint: nil)), request: request)
        }
        let inspection = await environment.ax.inspectWindow(pid: app.pid, index: index, profile: adapter.profile)

        // 3a. 一个窗口里装着多个项目 / 多个对话的 App：先确认当前开着的就是目标项目
        if adapter.requiresProjectContext, !hintMatched {
            switch AgentProjectContextResolver.resolve(keywords: keywords, contextTexts: inspection.contextTexts) {
            case .confirmed:
                break
            case .mismatch(let current):
                return finish(.degraded(.projectMismatch(currentProject: current)), request: request)
            case .unknown:
                let isMultiChat = adapter.profile.windowModel == .singleWindowMultiChat
                if isMultiChat, singleWindowDirectFill { break }
                return finish(.degraded(isMultiChat ? .singleWindowNotConfirmed : .projectContextUnknown), request: request)
            }
        }

        // 3b. 确认输入框。IDE 必须找到「明确的聊天输入框」并把焦点放上去（窗口里有代码编辑器）；
        //     其余 App 能找到聊天输入框就先把焦点放过去，找不到只要求焦点正好在一个可编辑的文本框上。
        var chosen: AgentInputCandidate?
        if adapter.requiresLocatedChatInput {
            // 没在本机探测过的 IDE 必须带聊天关键词（光靠位置不能算明确）；探测过的按位置和结构就能认出来
            guard let pick = AgentInputClassifier.pickChat(
                from: inspection.inputs, windowFrame: inspection.frame, requireKeyword: !adapter.profile.verifiedLocally
            ),
                    inspection.inputs.indices.contains(pick.index) else {
                return finish(.degraded(.inputNotFound), request: request)
            }
            chosen = inspection.inputs[pick.index]
            guard await environment.ax.focusInput(
                pid: app.pid, windowIndex: index, candidateIndex: pick.index, candidate: chosen!
            ) else {
                return finish(.degraded(.focusNotOnInput), request: request)
            }
        } else if adapter.profile.category != .terminal,
                  let pick = AgentInputClassifier.pickChat(from: inspection.inputs, windowFrame: inspection.frame, requireKeyword: false),
                  inspection.inputs.indices.contains(pick.index),
                  await environment.ax.focusInput(
                    pid: app.pid, windowIndex: index, candidateIndex: pick.index, candidate: inspection.inputs[pick.index]
                  ) {
            chosen = inspection.inputs[pick.index]
        }
        guard environment.frontmostBundleID() == bundleID,
              let focused = await environment.ax.focusedElement(pid: app.pid),
              AgentInputClassifier.acceptsFocus(focused, category: adapter.profile.category),
              chosen?.matches(focused) ?? true else {
            return finish(.degraded(chosen == nil ? .focusNotOnInput : .focusLost), request: request)
        }
        // 输入框里已经有别人写的东西：贴上去再回车会把它一起发出去。
        // （终端的 value 是整屏文字，不能拿来判断输入行是不是空的。）
        if adapter.profile.category != .terminal {
            guard focused.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return finish(.degraded(.inputNotEmpty), request: request)
            }
        }

        // 4. 粘贴
        guard environment.pasteKey() else {
            return finish(.degraded(.keyEventFailed), request: request)
        }
        await environment.sleep(Self.pasteSettleDelay)

        let wantsSubmit = mode == .fillAndSubmit && autoSubmitEnabled && adapter.autoSubmitAllowed
        if wantsSubmit {
            // 回车之前再确认一次：前台还是它、焦点还在那个输入框上、指令确实贴进去了
            guard environment.frontmostBundleID() == bundleID,
                  let again = await environment.ax.focusedElement(pid: app.pid),
                  AgentInputClassifier.acceptsFocus(again, category: adapter.profile.category),
                  chosen?.matches(again) ?? true else {
                return finish(.degraded(.focusLost), request: request)
            }
            guard again.value.contains("stagebar-mail") else {
                return finish(.degraded(.pasteNotLanded), request: request)
            }
            guard environment.submitKey(submitKeyOverrides[bundleID] ?? adapter.profile.defaultSubmitKey) else {
                return finish(.degraded(.keyEventFailed), request: request)
            }
        }

        await environment.sleep(Self.clipboardRestoreDelay)
        environment.clipboard.restore(snapshot, writtenChangeCount: writtenChangeCount)
        return finish(wantsSubmit ? .submitted(appName: appName) : .filled(appName: appName), request: request)
    }

    /// Phase 3：供 `GUIDispatcher` 在持有独占焦点/剪贴板租约期间调用的自动化 GUI 投递。
    /// 与手动「去处理」相比：
    /// 1. 不触发交互式菜单弹窗（`chooseBinding` / `chooseWindow`），也不受 2 秒防连点限制；
    /// 2. 找不到匹配 `root_path` 的窗口且 `options.autoOpenProject == true` 时，自动调用 `openProjectDirectory` 并轮询等待就绪；
    /// 3. `options.newSession == true` 且适配器定义了 `newSessionShortcut` 时，先触发新建对话再重新探测输入框；
    /// 4. 沿用严格的防误贴源码守卫，投递并还原剪贴板后立即返回以释放独占租约。
    func dispatchAutomated(
        request: MailDispatchRequest,
        instructionText: String,
        options: AutomatedGUIDispatchOptions
    ) async -> AutomatedGUIDispatchReport {
        guard let bundleID = request.bundleID, !bundleID.isEmpty else {
            return AutomatedGUIDispatchReport(
                outcome: .degraded(.unboundRole), openedProject: false,
                triggeredNewSession: false, appName: "", bundleID: ""
            )
        }
        let adapter = AgentAppAdapter.forBundleID(bundleID)
        let appName = adapter.profile.displayName

        func report(_ outcome: MailDispatchOutcome, opened: Bool, newSession: Bool) -> AutomatedGUIDispatchReport {
            AutomatedGUIDispatchReport(
                outcome: outcome, openedProject: opened,
                triggeredNewSession: newSession, appName: appName, bundleID: bundleID
            )
        }

        guard environment.isAccessibilityTrusted() else {
            return report(.degraded(.accessibilityDenied), opened: false, newSession: false)
        }

        let keywords = AgentWindowMatcher.keywords(
            projectDisplayName: request.projectDisplayName, projectID: request.projectID, rootPath: request.rootPath
        )
        let picksByWindow = Self.picksWindowByProject(adapter.profile)
        let cleanHint = request.windowTitleHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let rootPath = request.rootPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // 1. 查找已运行的 App 与匹配窗口；找不到时在允许范围内自动打开项目目录并轮询就绪
        var app = environment.runningApp(bundleID)
        var windows: [AgentWindowInfo] = []
        var openedProject = false

        func matchWindow(in list: [AgentWindowInfo]) -> (index: Int?, hintMatched: Bool, matched: Bool) {
            if picksByWindow {
                switch AgentWindowMatcher.match(windows: list, keywords: keywords, rootPath: request.rootPath, hint: request.windowTitleHint) {
                case .unique(let idx):
                    return (idx, false, true)
                case .ambiguous(let indices):
                    // 自动化模式不弹交互菜单，优先取主窗口或第一个命中窗口
                    let picked = indices.first(where: { list.indices.contains($0) && list[$0].isMain }) ?? indices.first
                    return (picked, false, picked != nil)
                case .none:
                    return (nil, false, false)
                }
            }
            if !cleanHint.isEmpty {
                if let idx = list.firstIndex(where: { AgentWindowMatcher.contains($0.title, cleanHint) }) {
                    return (idx, true, true)
                }
                return (nil, false, false)
            }
            return (list.firstIndex(where: \.isMain) ?? list.indices.first, false, !list.isEmpty)
        }

        if let running = app {
            windows = await environment.ax.windowInfos(pid: running.pid, profile: adapter.profile)
            if windows.isEmpty {
                _ = await environment.activate(running.pid)
                windows = await environment.ax.windowInfos(pid: running.pid, profile: adapter.profile)
            }
        }

        var initialMatch = matchWindow(in: windows)
        let needsOpenProject = (app == nil || !initialMatch.matched)
        if needsOpenProject {
            if options.autoOpenProject && adapter.supportsOpenProjectDirectory && !rootPath.isEmpty {
                if environment.openProjectDirectory(bundleID, rootPath) {
                    openedProject = true
                }
            } else if app == nil {
                environment.launchApp(bundleID)
            }

            if openedProject || app == nil {
                let deadline = environment.now().addingTimeInterval(max(0.5, options.windowReadyTimeout))
                let poll = max(0.05, options.pollInterval)
                while environment.now() < deadline {
                    if Task.isCancelled {
                        return report(.degraded(.windowChooserCancelled), opened: openedProject, newSession: false)
                    }
                    if let currentApp = environment.runningApp(bundleID) {
                        app = currentApp
                        let polled = await environment.ax.windowInfos(pid: currentApp.pid, profile: adapter.profile)
                        let candidate = matchWindow(in: polled)
                        if candidate.matched {
                            windows = polled
                            initialMatch = candidate
                            break
                        }
                    }
                    await environment.sleep(poll)
                }
            }
        }

        guard let runningApp = app else {
            return report(.degraded(.appNotRunning(appName: appName)), opened: openedProject, newSession: false)
        }
        guard initialMatch.matched else {
            return report(
                .degraded(.windowNotMatched(hint: cleanHint.isEmpty ? nil : cleanHint)),
                opened: openedProject, newSession: false
            )
        }

        // 2. 拉起匹配窗口并激活前台
        let targetInfo: AgentWindowInfo? = initialMatch.index.flatMap { windows.indices.contains($0) ? windows[$0] : nil }
        if let idx = initialMatch.index {
            _ = await environment.ax.raiseWindow(pid: runningApp.pid, index: idx)
        }
        guard await environment.activate(runningApp.pid) else {
            return report(.degraded(.activationTimedOut(appName: appName)), opened: openedProject, newSession: false)
        }

        windows = await environment.ax.windowInfos(pid: runningApp.pid, profile: adapter.profile)
        let windowIndex: Int
        if let targetInfo, let relocated = Self.relocate(targetInfo, in: windows) {
            windowIndex = relocated
        } else {
            let reMatch = matchWindow(in: windows)
            guard let fallbackIdx = reMatch.index else {
                return report(
                    .degraded(.windowNotMatched(hint: cleanHint.isEmpty ? nil : cleanHint)),
                    opened: openedProject, newSession: false
                )
            }
            windowIndex = fallbackIdx
        }

        var inspection = await environment.ax.inspectWindow(pid: runningApp.pid, index: windowIndex, profile: adapter.profile)

        // 3. 新建对话（new_session）：在项目窗口就绪后、定位输入框粘贴之前触发
        var triggeredNewSession = false
        if options.newSession, let chord = adapter.newSessionShortcut {
            // 若是单窗口多项目 IDE（如 ZCode），先确认当前工作区属于目标项目再发新建对话
            let canTrigger: Bool
            if adapter.profile.windowModel == .singleWindowMultiProject, !initialMatch.hintMatched {
                let ctx = AgentProjectContextResolver.resolve(keywords: keywords, contextTexts: inspection.contextTexts)
                canTrigger = (ctx == .confirmed) || openedProject
            } else {
                canTrigger = true
            }
            if canTrigger {
                // IDE 里若已经定位到聊天输入框，先聚焦再发快捷键，减少误触发编辑器操作
                if adapter.requiresLocatedChatInput,
                   let pick = AgentInputClassifier.pickChat(
                    from: inspection.inputs, windowFrame: inspection.frame, requireKeyword: !adapter.profile.verifiedLocally
                   ),
                   inspection.inputs.indices.contains(pick.index) {
                    _ = await environment.ax.focusInput(
                        pid: runningApp.pid, windowIndex: windowIndex,
                        candidateIndex: pick.index, candidate: inspection.inputs[pick.index]
                    )
                }
                if environment.frontmostBundleID() == bundleID, environment.sendKeyChord(chord) {
                    triggeredNewSession = true
                    await environment.sleep(max(0.05, options.newSessionSettleDelay))
                    inspection = await environment.ax.inspectWindow(pid: runningApp.pid, index: windowIndex, profile: adapter.profile)
                }
            }
        }

        // 4. 项目上下文防串台校验
        // 单窗口多对话 App（Gemini / Claude / ChatGPT）刚成功触发 new_session 时是全新的空白对话，标题不含项目名，允许直接进入空输入框检查
        let skipContextBecauseFreshChat = triggeredNewSession && adapter.profile.windowModel == .singleWindowMultiChat
        if adapter.requiresProjectContext, !initialMatch.hintMatched, !skipContextBecauseFreshChat {
            switch AgentProjectContextResolver.resolve(keywords: keywords, contextTexts: inspection.contextTexts) {
            case .confirmed:
                break
            case .mismatch(let current):
                return report(.degraded(.projectMismatch(currentProject: current)), opened: openedProject, newSession: triggeredNewSession)
            case .unknown:
                let isMultiChat = adapter.profile.windowModel == .singleWindowMultiChat
                if isMultiChat, singleWindowDirectFill { break }
                if adapter.profile.windowModel == .singleWindowMultiProject && openedProject { break }
                return report(
                    .degraded(isMultiChat ? .singleWindowNotConfirmed : .projectContextUnknown),
                    opened: openedProject, newSession: triggeredNewSession
                )
            }
        }

        // 5. 严格输入框定位与防误贴代码编辑器守卫
        var chosen: AgentInputCandidate?
        if adapter.requiresLocatedChatInput {
            guard let pick = AgentInputClassifier.pickChat(
                from: inspection.inputs, windowFrame: inspection.frame, requireKeyword: !adapter.profile.verifiedLocally
            ), inspection.inputs.indices.contains(pick.index) else {
                return report(.degraded(.inputNotFound), opened: openedProject, newSession: triggeredNewSession)
            }
            chosen = inspection.inputs[pick.index]
            guard await environment.ax.focusInput(
                pid: runningApp.pid, windowIndex: windowIndex, candidateIndex: pick.index, candidate: chosen!
            ) else {
                return report(.degraded(.focusNotOnInput), opened: openedProject, newSession: triggeredNewSession)
            }
        } else if adapter.profile.category != .terminal,
                  let pick = AgentInputClassifier.pickChat(from: inspection.inputs, windowFrame: inspection.frame, requireKeyword: false),
                  inspection.inputs.indices.contains(pick.index),
                  await environment.ax.focusInput(
                    pid: runningApp.pid, windowIndex: windowIndex, candidateIndex: pick.index, candidate: inspection.inputs[pick.index]
                  ) {
            chosen = inspection.inputs[pick.index]
        }

        guard environment.frontmostBundleID() == bundleID,
              let focused = await environment.ax.focusedElement(pid: runningApp.pid),
              AgentInputClassifier.acceptsFocus(focused, category: adapter.profile.category),
              chosen?.matches(focused) ?? true else {
            return report(.degraded(chosen == nil ? .focusNotOnInput : .focusLost), opened: openedProject, newSession: triggeredNewSession)
        }
        if adapter.profile.category != .terminal {
            guard focused.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return report(.degraded(.inputNotEmpty), opened: openedProject, newSession: triggeredNewSession)
            }
        }

        // 6. 写入剪贴板 → 粘贴 → 校验落字 → 提交 → 还原剪贴板
        let snapshot = environment.clipboard.snapshot()
        let writtenChangeCount = environment.clipboard.setString(instructionText)

        guard environment.pasteKey() else {
            _ = environment.clipboard.restore(snapshot, writtenChangeCount: writtenChangeCount)
            return report(.degraded(.keyEventFailed), opened: openedProject, newSession: triggeredNewSession)
        }
        await environment.sleep(Self.pasteSettleDelay)

        let wantsSubmit = autoSubmitEnabled && adapter.autoSubmitAllowed
        if wantsSubmit {
            guard environment.frontmostBundleID() == bundleID,
                  let again = await environment.ax.focusedElement(pid: runningApp.pid),
                  AgentInputClassifier.acceptsFocus(again, category: adapter.profile.category),
                  chosen?.matches(again) ?? true else {
                _ = environment.clipboard.restore(snapshot, writtenChangeCount: writtenChangeCount)
                return report(.degraded(.focusLost), opened: openedProject, newSession: triggeredNewSession)
            }
            guard again.value.contains("stagebar-mail") else {
                _ = environment.clipboard.restore(snapshot, writtenChangeCount: writtenChangeCount)
                return report(.degraded(.pasteNotLanded), opened: openedProject, newSession: triggeredNewSession)
            }
            guard environment.submitKey(submitKeyOverrides[bundleID] ?? adapter.profile.defaultSubmitKey) else {
                _ = environment.clipboard.restore(snapshot, writtenChangeCount: writtenChangeCount)
                return report(.degraded(.keyEventFailed), opened: openedProject, newSession: triggeredNewSession)
            }
        }

        await environment.sleep(Self.clipboardRestoreDelay)
        _ = environment.clipboard.restore(snapshot, writtenChangeCount: writtenChangeCount)
        return report(wantsSubmit ? .submitted(appName: appName) : .filled(appName: appName),
                      opened: openedProject, newSession: triggeredNewSession)
    }

    // MARK: 点角色行「切过去」

    /// 点角色行的第一步：按项目挑窗口并把那一扇拉到最前，和「去处理」用的是同一套匹配（对上了好几扇也一样让用户选）。
    /// 切 App 本身不在这里做：调用方走自己的切换链路（过场、同桌面避让）。
    /// - `.success(true)`：已经把项目窗口拉到最前。
    /// - `.success(false)`：没有可挑的窗口，直接切 App 就行（单窗口的 App 没指定关键字 / 这个项目没有开着的窗口 /
    ///   App 没在运行 / 没有辅助功能权限 / 读不到窗口），不需要提示什么。
    /// - `.cancelled`：用户在选择窗口的菜单里取消了，调用方不要切。
    func raiseProjectWindow(_ request: MailDispatchRequest) async -> MailDispatchResult<Bool> {
        let hint = request.windowTitleHint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bundleID = request.bundleID else { return .success(false) }
        let adapter = AgentAppAdapter.forBundleID(bundleID)
        let picksByWindow = Self.picksWindowByProject(adapter.profile)
        // 单窗口的 App 又没指定关键字：不挑窗口，也就不去读无障碍树
        guard picksByWindow || !hint.isEmpty else { return .success(false) }
        // 正在「去处理」时不插手：那边的流程马上就会切过去
        guard !isDispatching, environment.isAccessibilityTrusted(),
              let app = environment.runningApp(bundleID) else { return .success(false) }
        let keywords = AgentWindowMatcher.keywords(
            projectDisplayName: request.projectDisplayName, projectID: request.projectID, rootPath: request.rootPath
        )
        let windows = await environment.ax.windowInfos(pid: app.pid, profile: adapter.profile)
        // 一个窗口都读不到时 pickProjectWindow 自然给 .none，不用另外判空
        switch await pickProjectWindow(windows: windows, request: request, keywords: keywords, picksByWindow: picksByWindow, hint: hint) {
        case .window(let index), .windowByHint(let index):
            _ = await environment.ax.raiseWindow(pid: app.pid, index: index)
            return .success(true)
        case .any, .none:
            return .success(false)
        case .cancelled:
            return .cancelled
        }
    }

    // MARK: 按项目挑窗口（「去处理」与「切过去」共用）

    /// 按项目挑窗口的结果。
    private enum ProjectWindowPick {
        /// 挑中了这一扇。
        case window(index: Int)
        /// 单窗口的 App 按指定的窗口关键字对上了：算「当前开着的就是这一处」。
        case windowByHint(index: Int)
        /// 不按窗口挑（单窗口的 App 又没指定关键字）：用主窗口。
        case any
        /// 这个 App 按项目分窗口，可是没对上的。
        case none
        /// 对上了好几扇，用户在选择菜单里取消了。
        case cancelled
    }

    /// 一个项目一个窗口的 IDE、终端按项目挑窗口；单窗口的 App 不按标题挑。
    static func picksWindowByProject(_ profile: AgentAppProfile) -> Bool {
        profile.windowModel == .multiWindowPerProject || profile.windowModel == .terminal
    }

    /// 按项目在窗口列表里挑出目标窗口。只做选择（最多弹一次选择菜单），不拉窗口、不切 App。
    private func pickProjectWindow(windows: [AgentWindowInfo], request: MailDispatchRequest, keywords: [String],
                                   picksByWindow: Bool, hint: String) async -> ProjectWindowPick {
        if picksByWindow {
            switch AgentWindowMatcher.match(windows: windows, keywords: keywords, rootPath: request.rootPath, hint: request.windowTitleHint) {
            case .unique(let index):
                return .window(index: index)
            case .ambiguous(let indices):
                let titles = indices.map { index in
                    windows.indices.contains(index) && !windows[index].title.isEmpty ? windows[index].title : "（无标题的窗口）"
                }
                guard let choice = await environment.prompt.chooseWindow(titles: titles),
                      indices.indices.contains(choice) else {
                    return .cancelled
                }
                return .window(index: indices[choice])
            case .none:
                return .none
            }
        }
        if !hint.isEmpty {
            if let index = windows.firstIndex(where: { AgentWindowMatcher.contains($0.title, hint) }) {
                return .windowByHint(index: index)
            }
            return .none
        }
        return .any
    }

    /// 拉到最前、切到前台之后窗口顺序会变：按标题、文档、位置把刚才选中的那一个认回来。认不回来返回 nil。
    static func relocate(_ target: AgentWindowInfo, in windows: [AgentWindowInfo]) -> Int? {
        if let exact = windows.firstIndex(of: target) { return exact }
        // 标题可能因为「● 未保存」这类标记变了一个字符：文档路径和位置都对得上的才算
        let candidates = windows.indices.filter { index in
            let window = windows[index]
            let sameDocument = !target.document.isEmpty && window.document == target.document
            let samePlace = target.frame != .zero && window.frame == target.frame
            let sameTitle = !target.title.isEmpty && window.title == target.title
            return sameDocument ? (samePlace || sameTitle) : (sameTitle && samePlace)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// 诊断报告（「探测窗口元素」）：只读，放到剪贴板里。
    func diagnostics(bundleID: String) async -> String? {
        guard !isRunningDiagnostics else { return nil }
        isRunningDiagnostics = true
        defer { isRunningDiagnostics = false }
        guard let text = await (environment.ax as? AgentAXReader)?.diagnostics(bundleID: bundleID) else { return nil }
        return text
    }

    private func finish(_ outcome: MailDispatchOutcome, request: MailDispatchRequest) -> MailDispatchOutcome {
        lastOutcome = outcome
        let message = MailDispatchMessages.toast(for: outcome, request: request)
        switch outcome {
        case .submitted, .filled, .copiedOnly:
            environment.presentToast(message, false)
        case .ignoredByDebounce:
            break
        case .degraded:
            environment.presentToast(message, true)
        }
        return outcome
    }
}
