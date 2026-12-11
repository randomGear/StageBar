import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - 客户端画像

/// 客户端的窗口和项目是什么关系。
enum AgentWindowModel: String, Sendable, Equatable {
    /// 一个项目一个窗口，窗口标题 / 文档里带项目名（Cursor、VS Code、Antigravity）。
    case multiWindowPerProject
    /// 一个窗口里开着多个项目，输入框属于当前选中的会话（ZCode）。
    case singleWindowMultiProject
    /// 一个窗口里是多个历史对话，窗口标题不带项目名（Gemini / Antigravity、Claude、ChatGPT）。
    case singleWindowMultiChat
    /// 终端：窗口标题里带当前目录。
    case terminal
}

/// 客户端类别：决定怎么确认输入框、默认要不要自动提交。
enum AgentAppCategory: String, Sendable, Equatable {
    /// 多窗口的 IDE：窗口里有代码编辑器，必须找到明确的聊天输入框才敢往里贴。
    case ideMultiWindow
    /// 单窗口的 IDE（ZCode）：同上，另外要先确认当前会话属于目标项目。
    case ideSingleWindow
    /// 单窗口多对话的桌面端。
    case singleWindowMultiChat
    /// 终端。
    case terminal
    /// 没有内置画像的 App。
    case generic
}

/// 「提交」按哪个键。
enum AgentSubmitKey: String, Codable, Sendable, CaseIterable, Equatable {
    case `return` = "return"
    case commandReturn = "commandReturn"

    var label: String {
        switch self {
        case .return: return "回车"
        case .commandReturn: return "⌘回车"
        }
    }
}

/// 快捷键组合（供新建对话等 GUI 适配动作使用）。
struct AgentKeyChord: Equatable, Sendable {
    let virtualKey: CGKeyCode
    let flags: CGEventFlags
    let label: String

    /// ⌘N（Gemini / Claude / ChatGPT / ZCode 新建对话）。
    static let commandN = AgentKeyChord(virtualKey: 0x2D, flags: .maskCommand, label: "⌘N")
    /// ⇧⌘L（Cursor / Antigravity / MiniMax Code 新建/打开 AI 对话）。
    static let shiftCommandL = AgentKeyChord(virtualKey: 0x25, flags: [.maskCommand, .maskShift], label: "⇧⌘L")
}

/// 一个客户端的画像：窗口模型、类别、默认提交键、要不要先打开无障碍树。
struct AgentAppProfile: Sendable, Equatable {
    let bundleID: String
    let displayName: String
    let category: AgentAppCategory
    let windowModel: AgentWindowModel
    let defaultSubmitKey: AgentSubmitKey
    /// Electron / Chromium：要先设 AXManualAccessibility 才读得到内部的树和焦点。
    let needsManualAccessibility: Bool
    /// 这台机器上探测过的结构；没探测过的按保守规则走。
    let verifiedLocally: Bool
    /// 是否支持通过 `open -a <App> <root_path>` 打开指定项目目录（IDE / 终端支持，纯对话 App 不支持）。
    var supportsOpenProjectDirectory: Bool = false
    /// 派发前尝试新建对话的快捷键；nil 表示不触发新建对话（保留原有安全护栏）。
    var newSessionShortcut: AgentKeyChord? = nil
}

// MARK: - 适配器

/// 按客户端类别决定「去处理」的几条规则。规则本身是纯函数，方便离线验证。
struct AgentAppAdapter: Equatable, Sendable {
    let profile: AgentAppProfile

    static func forBundleID(_ bundleID: String) -> AgentAppAdapter {
        AgentAppAdapter(profile: AgentAppAdapterRegistry.profile(forBundleID: bundleID))
    }

    /// 必须先在窗口里找到「明确的聊天输入框」，并且焦点就在它上面才贴字。
    /// 多窗口 IDE（窗口里有代码编辑器）和单窗口 IDE 都要；其余只要求焦点在一个可编辑的文本框里。
    var requiresLocatedChatInput: Bool {
        profile.category == .ideMultiWindow || profile.category == .ideSingleWindow
    }

    /// 默认允不允许自动提交。没有内置画像的 App 默认只填入，由用户自己按回车。
    var autoSubmitAllowed: Bool {
        profile.category != .generic
    }

    /// 贴字之前要不要确认「当前开着的是目标项目」。
    /// 单窗口里装着多个项目 / 多个对话的 App，不确认就会贴进别的项目、别的对话。
    var requiresProjectContext: Bool {
        profile.windowModel == .singleWindowMultiProject || profile.windowModel == .singleWindowMultiChat
    }

    /// 找不到匹配项目窗口时，是否支持通过打开目录拉起项目窗口。
    var supportsOpenProjectDirectory: Bool {
        profile.supportsOpenProjectDirectory
    }

    /// 客户端适配的新建对话快捷键（nil = 不触发）。
    var newSessionShortcut: AgentKeyChord? {
        profile.newSessionShortcut
    }
}

enum AgentAppAdapterRegistry {
    static let profiles: [AgentAppProfile] = [
        // 2026-12-08 / 09 在本机探测过：单窗口，顶栏有「项目 · 分支」，输入框是窗口下部唯一的 AXTextArea
        // （没有描述和标题，占位文字随状态变）。
        AgentAppProfile(bundleID: "dev.zcode.app", displayName: "ZCode", category: .ideSingleWindow,
                        windowModel: .singleWindowMultiProject, defaultSubmitKey: .return,
                        needsManualAccessibility: true, verifiedLocally: true,
                        supportsOpenProjectDirectory: true, newSessionShortcut: .commandN),
        // 2026-12-08 在本机探测过：/Applications/Gemini.app 就是 Antigravity——单窗口多对话，
        // 面包屑是「项目 / 对话标题」，输入框是描述为「Message input」的 AXComboBox。
        AgentAppProfile(bundleID: "com.google.GeminiMacOS", displayName: "Gemini / Antigravity", category: .singleWindowMultiChat,
                        windowModel: .singleWindowMultiChat, defaultSubmitKey: .return,
                        needsManualAccessibility: false, verifiedLocally: true,
                        supportsOpenProjectDirectory: false, newSessionShortcut: .commandN),
        // 以下几类本机没法探测（没装 / 没开窗口 / 不在前台时读不到树），按设计单的分类和保守规则走。
        AgentAppProfile(bundleID: "com.google.antigravity", displayName: "Antigravity", category: .ideMultiWindow,
                        windowModel: .multiWindowPerProject, defaultSubmitKey: .return,
                        needsManualAccessibility: true, verifiedLocally: false,
                        supportsOpenProjectDirectory: true, newSessionShortcut: .shiftCommandL),
        AgentAppProfile(bundleID: "com.todesktop.230313mzl4w4u92", displayName: "Cursor", category: .ideMultiWindow,
                        windowModel: .multiWindowPerProject, defaultSubmitKey: .return,
                        needsManualAccessibility: true, verifiedLocally: false,
                        supportsOpenProjectDirectory: true, newSessionShortcut: .shiftCommandL),
        AgentAppProfile(bundleID: "com.microsoft.VSCode", displayName: "Visual Studio Code", category: .ideMultiWindow,
                        windowModel: .multiWindowPerProject, defaultSubmitKey: .return,
                        needsManualAccessibility: true, verifiedLocally: false,
                        supportsOpenProjectDirectory: true, newSessionShortcut: nil),
        AgentAppProfile(bundleID: "com.minimax.agent.cn", displayName: "MiniMax Code", category: .ideMultiWindow,
                        windowModel: .multiWindowPerProject, defaultSubmitKey: .return,
                        needsManualAccessibility: true, verifiedLocally: false,
                        supportsOpenProjectDirectory: true, newSessionShortcut: .shiftCommandL),
        AgentAppProfile(bundleID: "com.minimax.agent", displayName: "MiniMax Code", category: .ideMultiWindow,
                        windowModel: .multiWindowPerProject, defaultSubmitKey: .return,
                        needsManualAccessibility: true, verifiedLocally: false,
                        supportsOpenProjectDirectory: true, newSessionShortcut: .shiftCommandL),
        AgentAppProfile(bundleID: "com.anthropic.claudefordesktop", displayName: "Claude", category: .singleWindowMultiChat,
                        windowModel: .singleWindowMultiChat, defaultSubmitKey: .return,
                        needsManualAccessibility: false, verifiedLocally: false,
                        supportsOpenProjectDirectory: false, newSessionShortcut: .commandN),
        AgentAppProfile(bundleID: "com.openai.chat", displayName: "ChatGPT", category: .singleWindowMultiChat,
                        windowModel: .singleWindowMultiChat, defaultSubmitKey: .return,
                        needsManualAccessibility: false, verifiedLocally: false,
                        supportsOpenProjectDirectory: false, newSessionShortcut: .commandN),
        AgentAppProfile(bundleID: "com.apple.Terminal", displayName: "终端", category: .terminal,
                        windowModel: .terminal, defaultSubmitKey: .return,
                        needsManualAccessibility: false, verifiedLocally: false,
                        supportsOpenProjectDirectory: true, newSessionShortcut: nil),
        AgentAppProfile(bundleID: "com.googlecode.iterm2", displayName: "iTerm2", category: .terminal,
                        windowModel: .terminal, defaultSubmitKey: .return,
                        needsManualAccessibility: false, verifiedLocally: false,
                        supportsOpenProjectDirectory: true, newSessionShortcut: nil),
        AgentAppProfile(bundleID: "dev.warp.Warp-Stable", displayName: "Warp", category: .terminal,
                        windowModel: .terminal, defaultSubmitKey: .return,
                        needsManualAccessibility: false, verifiedLocally: false,
                        supportsOpenProjectDirectory: true, newSessionShortcut: nil),
        AgentAppProfile(bundleID: "com.mitchellh.ghostty", displayName: "Ghostty", category: .terminal,
                        windowModel: .terminal, defaultSubmitKey: .return,
                        needsManualAccessibility: false, verifiedLocally: false,
                        supportsOpenProjectDirectory: true, newSessionShortcut: nil),
    ]

    /// 认不出的 App 走通用兜底：按窗口标题匹配，焦点在可编辑的文本框里才贴，默认不自动提交。
    static func profile(forBundleID bundleID: String) -> AgentAppProfile {
        if let known = profiles.first(where: { $0.bundleID == bundleID }) {
            return known
        }
        return AgentAppProfile(bundleID: bundleID, displayName: fallbackDisplayName(forBundleID: bundleID), category: .generic,
                               windowModel: .multiWindowPerProject, defaultSubmitKey: .return,
                               needsManualAccessibility: false, verifiedLocally: false)
    }

    /// 没有内置画像的 App 叫什么：运行中的名字 > 已安装的 App 名 > bundle_id。
    static func fallbackDisplayName(forBundleID bundleID: String) -> String {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName, !running.isEmpty {
            return running
        }
        // 没装的时候路径是空的，不能拿它转 URL：空路径的 URL 指向的是进程的当前目录，名字会变成目录名（或「/」）
        let path = bundlePath(forBundleID: bundleID)
        if !path.isEmpty, let installed = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent.nonEmpty {
            return installed
        }
        return bundleID
    }

    static func bundlePath(forBundleID bundleID: String) -> String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.path ?? ""
    }

    /// 设置页里列出、可以单独改提交键的 App：内置画像里有名字的。
    static var configurableBundleIDs: [String] {
        profiles.map(\.bundleID)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - 窗口匹配（纯函数）

/// 一个窗口的只读快照。`frame` 是屏幕坐标、左上角为原点。
struct AgentWindowInfo: Equatable, Sendable {
    var title: String = ""
    /// `AXDocument`：文件 / 目录的 URL。
    var document: String = ""
    /// `AXURL`。
    var url: String = ""
    var subrole: String = ""
    var frame: CGRect = .zero
    var isMinimized: Bool = false
    var isMain: Bool = false
}

enum AgentWindowMatch: Equatable, Sendable {
    case unique(index: Int)
    case ambiguous([Int])
    case none
}

/// 在关联 App 的窗口里找出「目标项目的窗口」：指定的关键字 > 文档路径 > 标题里的项目名。
/// 结果分三档：唯一命中 / 命中多个（交给用户选）/ 没命中（不贴字）。
enum AgentWindowMatcher {
    /// 太泛、拿去匹配会误命中的目录名和词。
    static let genericWords: Set<String> = [
        "main", "master", "src", "app", "apps", "code", "dev", "develop", "development", "project", "projects",
        "work", "workspace", "home", "user", "users", "tmp", "var", "opt", "documents", "desktop", "downloads",
        "applications", "repos", "repo", "git", "sites", "data", "build", "dist", "lib", "bin", "www", "test", "tests",
    ]

    /// 自动匹配用的关键词，先后即优先级：项目显示名、项目 ID、根路径末级目录、倒数第二级目录。
    static func keywords(projectDisplayName: String, projectID: String, rootPath: String?) -> [String] {
        var words = [projectDisplayName, projectID]
        if let rootPath, !rootPath.isEmpty {
            let components = rootPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if let last = components.last { words.append(last) }
            if components.count >= 2 { words.append(components[components.count - 2]) }
        }
        var seen = Set<String>()
        return words.filter { word in
            let lower = word.lowercased()
            guard lower.count >= 3, !genericWords.contains(lower), !seen.contains(lower) else { return false }
            seen.insert(lower)
            return true
        }
    }

    /// URL / 路径统一成 `/a/b/c` 的样子：去掉 `file://`、还原百分号编码、去掉末尾的斜杠。
    static func normalizedPath(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        if let range = value.range(of: "://") {
            value = String(value[range.upperBound...])
            // file://host/a/b → /a/b
            if !value.hasPrefix("/") {
                if let slash = value.firstIndex(of: "/") {
                    value = String(value[slash...])
                } else {
                    return ""
                }
            }
        }
        value = value.removingPercentEncoding ?? value
        while value.count > 1 && value.hasSuffix("/") { value.removeLast() }
        return value
    }

    static func match(windows: [AgentWindowInfo], keywords: [String], rootPath: String?, hint: String) -> AgentWindowMatch {
        // 太小的多半是浮层、面板这类辅助窗口，不参与匹配
        let real = windows.indices.filter { index in
            let frame = windows[index].frame
            return frame == .zero || (frame.width >= 200 && frame.height >= 160)
        }
        let cleanHint = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanHint.isEmpty {
            // 用户指定了关键字就只认它：一个都没对上说明那个窗口没开（或标题变了），不退回自动匹配
            let hits = real.filter { index in
                let window = windows[index]
                return contains(window.title, cleanHint) || contains(window.document, cleanHint) || contains(window.url, cleanHint)
            }
            return resolve(hits)
        }
        if let rootPath, !rootPath.isEmpty {
            let root = normalizedPath(rootPath)
            if !root.isEmpty {
                let byDocument = real.filter { index in
                    [windows[index].document, windows[index].url].contains { text in
                        let path = normalizedPath(text)
                        return !path.isEmpty && (path == root || path.hasPrefix(root + "/"))
                    }
                }
                if !byDocument.isEmpty { return resolve(byDocument) }
            }
        }
        // 只认整词，不退回「包含」：项目 Stage 会「包含」在 StageBar 的窗口标题里，
        // 那是像但不是的窗口——宁可降级也不往里贴（真是同一个项目的，用「指定匹配窗口」钉住）。
        for keyword in keywords {
            let hits = real.filter { containsToken(windows[$0].title, keyword) }
            if !hits.isEmpty { return resolve(hits) }
        }
        return .none
    }

    private static func resolve(_ indices: [Int]) -> AgentWindowMatch {
        switch indices.count {
        case 0: return .none
        case 1: return .unique(index: indices[0])
        default: return .ambiguous(indices.sorted())
        }
    }

    /// 用户点了一个窗口之后，从它的标题里取一段稳定的文字当关键字。
    /// 标题里带项目名的就用项目名；「文件 — 项目 — App」这种三段以上的取中间最长的一段（文件名和 App 名都不合适）；
    /// 其余只能用整个标题。
    static func suggestedHint(fromWindowTitle title: String, keywords: [String], appName: String) -> String {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let keyword = keywords.first(where: { contains(clean, $0) }) { return keyword }
        // 只按长横线和竖线切，不按连字符切：项目名里可能带连字符（agent-mail）
        let segments = clean
            .components(separatedBy: CharacterSet(charactersIn: "—–|"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if segments.count >= 3 {
            let middles = segments.dropFirst().dropLast().filter { $0.caseInsensitiveCompare(appName) != .orderedSame }
            if let longest = middles.max(by: { $0.count < $1.count }) { return longest }
        }
        return clean
    }

    static func contains(_ text: String, _ needle: String) -> Bool {
        text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// 整词命中：关键词前后的字符都不是字母或数字（`StageBar` 能对上「StageBar · main」，对不上「StageBarX」；
/// 汉字不算词字符，「邮局」能对上「邮局重构」）。
    static func containsToken(_ text: String, _ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        var searchRange = text.startIndex..<text.endIndex
        while let found = text.range(of: token, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange) {
            let before = found.lowerBound > text.startIndex ? text[text.index(before: found.lowerBound)] : nil
            let after = found.upperBound < text.endIndex ? text[found.upperBound] : nil
            if before?.isWordCharacter != true, after?.isWordCharacter != true {
                return true
            }
            searchRange = found.upperBound..<text.endIndex
        }
        return false
    }
}

private extension Character {
    /// 拉丁字母或数字——用来判断整词边界。汉字之间没有词界，不算。
    var isWordCharacter: Bool {
        if isNumber { return true }
        guard isLetter else { return false }
        return !unicodeScalars.contains { $0.properties.isIdeographic }
    }
}

// MARK: - 当前开着的是哪个项目（纯函数）

/// 单窗口里装着多个项目 / 多个对话的 App，贴字之前要先确认「现在开着的就是目标项目」。
enum AgentProjectContext: Equatable, Sendable {
    case confirmed
    case mismatch(currentProject: String?)
    case unknown
}

enum AgentProjectContextResolver {
    /// 「项目 · 分支」形式的项目标识（ZCode 顶栏的弹出按钮）里取出项目名；不是这个形式时返回 nil。
    static func projectName(fromIndicator text: String) -> String? {
        let parts = text
            .components(separatedBy: "·")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // 分支名里也可能带点：只认「正好两段」的
        guard parts.count == 2, parts[0].count <= 120 else { return nil }
        return parts[0]
    }

    /// `contextTexts` 是窗口顶栏一带的文字。只要有一处整词对上目标项目的名字就算确认；
    /// 一处都没对上、但读到了「项目 · 分支」的标识，就报当前是哪个项目；连标识都没读到报 `.unknown`。
    static func resolve(keywords: [String], contextTexts: [String]) -> AgentProjectContext {
        for keyword in keywords {
            if contextTexts.contains(where: { AgentWindowMatcher.containsToken($0, keyword) }) {
                return .confirmed
            }
        }
        let current = contextTexts.lazy.compactMap { projectName(fromIndicator: $0) }.first
        return current.map { .mismatch(currentProject: $0) } ?? .unknown
    }
}

// MARK: - 聊天输入框的识别（纯函数）

/// 一个可编辑文本框的只读快照。
struct AgentInputCandidate: Equatable, Sendable {
    var role: String = ""
    var subrole: String = ""
    var description: String = ""
    var title: String = ""
    var placeholder: String = ""
    var identifier: String = ""
    var frame: CGRect = .zero
    var isFocused: Bool = false
    var isEnabled: Bool = true
    /// 从近到远的祖先，每项是「角色 描述」。
    var ancestry: [String] = []
    /// 输入框里现有的文字（只对焦点元素读，最多 400 字）：贴字之前要确认它是空的，贴完要确认指令进去了。
    var value: String = ""

    /// 是不是可以往里贴字的文本框。
    var isEditableText: Bool {
        guard ["AXTextArea", "AXTextField", "AXComboBox"].contains(role) else { return false }
        if subrole == "AXSecureTextField" || isEnabled == false { return false }
        // 太小的不是给人输入用的（ZCode 里有个 9×16 的「Terminal input」）
        if frame != .zero && (frame.width < 60 || frame.height < 16) { return false }
        return true
    }

    /// 「还是不是刚才那个输入框」：贴进文字之后输入框可能变高、占位文字会消失，
    /// 所以只比角色、标题、描述，和左右居中的位置 / 上下范围（大部分还重叠）。
    func matches(_ other: AgentInputCandidate) -> Bool {
        guard role == other.role, title == other.title, description == other.description else { return false }
        // 读不到位置的元素只能靠上面几项
        if frame == .zero || other.frame == .zero { return true }
        guard abs(frame.midX - other.frame.midX) <= 8 else { return false }
        let overlap = min(frame.maxY, other.frame.maxY) - max(frame.minY, other.frame.minY)
        return overlap >= 8
    }
}

enum AgentInputVerdict: Equatable, Sendable {
    /// 明确的聊天输入框，分数越高越确定。
    case chat(score: Int)
    case editor
    case other
}

enum AgentInputClassifier {
    /// 占位文字 / 描述 / 标题 / 标识里出现这些词，说明是聊天输入框。
    static let chatKeywords = [
        "message", "chat", "prompt", "ask", "input", "输入", "发送", "消息", "指令", "提问", "问题", "对话", "reply", "回复",
        // ZCode 的输入框没有描述和标题，占位文字随状态变：「继续输入以排队后续修改」「提出后续修改要求」
        "继续输入", "排队", "后续修改",
    ]
    /// 自己或祖先带这些词的文本框是代码编辑器，绝不往里贴。
    static let codeEditorMarkers = [
        "editor", "monaco", "codemirror", "code mirror", "view lines", "source code", "代码编辑",
    ]
    /// IDE 里内嵌的终端也算「不该贴的地方」（IDE 类 App 要先找到明确的聊天输入框）。
    static let terminalMarkers = ["xterm", "terminal", "终端"]
    /// 「明确」的门槛。
    static let confidenceThreshold = 3

    static func hasChatKeyword(_ candidate: AgentInputCandidate) -> Bool {
        let haystack = [candidate.placeholder, candidate.description, candidate.title, candidate.identifier]
            .joined(separator: " ")
            .lowercased()
        return chatKeywords.contains { haystack.contains($0) }
    }

    /// 代码编辑器，或者 IDE 里内嵌的终端。
    static func looksLikeEditor(_ candidate: AgentInputCandidate) -> Bool {
        looksLikeAny(candidate, markers: codeEditorMarkers + terminalMarkers)
    }

    static func looksLikeCodeEditor(_ candidate: AgentInputCandidate) -> Bool {
        looksLikeAny(candidate, markers: codeEditorMarkers)
    }

    private static func looksLikeAny(_ candidate: AgentInputCandidate, markers: [String]) -> Bool {
        let haystack = ([candidate.description, candidate.identifier, candidate.subrole] + candidate.ancestry)
            .joined(separator: " ")
            .lowercased()
        return markers.contains { haystack.contains($0) }
    }

    /// 焦点在这个元素上时能不能贴字：得是可编辑的文本框，而且不是代码编辑器。
    /// 终端类 App 里的文本区自己就带「terminal / xterm」字样——那就是它的输入区，不算编辑器。
    static func acceptsFocus(_ candidate: AgentInputCandidate, category: AgentAppCategory) -> Bool {
        guard candidate.isEditableText else { return false }
        if category == .terminal { return !looksLikeCodeEditor(candidate) }
        return !looksLikeEditor(candidate)
    }

    static func score(_ candidate: AgentInputCandidate, windowFrame: CGRect?, editableCount: Int) -> Int {
        guard candidate.isEditableText else { return Int.min }
        var score = 0
        if hasChatKeyword(candidate) { score += 3 }
        if let windowFrame = windowFrame, windowFrame.height > 0, candidate.frame != .zero {
            // 聊天输入框通常在窗口下半部、和内容区差不多宽
            if candidate.frame.midY >= windowFrame.minY + windowFrame.height * 0.55 { score += 2 }
            if candidate.frame.width >= windowFrame.width * 0.4 { score += 1 }
        }
        if editableCount == 1 { score += 1 }
        if looksLikeEditor(candidate) { score -= 4 }
        return score
    }

    static func verdict(_ candidate: AgentInputCandidate, windowFrame: CGRect?, editableCount: Int) -> AgentInputVerdict {
        if looksLikeEditor(candidate) { return .editor }
        let value = score(candidate, windowFrame: windowFrame, editableCount: editableCount)
        return value >= confidenceThreshold ? .chat(score: value) : .other
    }

    /// 在窗口里挑出「明确的聊天输入框」：分数最高、过了门槛的那个。`requireKeyword` = 还必须带聊天关键词
    /// （没探测过的 IDE：光靠位置不能算明确）。挑不出来返回 nil，这时不贴字。
    static func pickChat(
        from candidates: [AgentInputCandidate], windowFrame: CGRect?, requireKeyword: Bool
    ) -> (index: Int, score: Int)? {
        let editable = candidates.filter(\.isEditableText)
        var best: (index: Int, score: Int)?
        for (index, candidate) in candidates.enumerated() where candidate.isEditableText {
            if requireKeyword, !hasChatKeyword(candidate) { continue }
            if looksLikeEditor(candidate) { continue }
            let value = score(candidate, windowFrame: windowFrame, editableCount: editable.count)
            guard value >= confidenceThreshold else { continue }
            if best == nil || value > best!.score {
                best = (index, value)
            }
        }
        return best
    }
}

// MARK: - AX 读取

/// 一个窗口里读到的东西：顶栏一带的文字（判断当前项目用）和候选输入框。
struct AgentWindowInspection: Equatable, Sendable {
    var contextTexts: [String] = []
    var inputs: [AgentInputCandidate] = []
    var frame: CGRect = .zero
    var visitedNodes: Int = 0
}

/// AX 调用都放在这里：在后台队列上跑，每次调用都设超时，卡死的应用只会让这一次「去处理」变慢。
/// 对外只传纯值（快照 + 下标），AXUIElement 不离开这个队列。
final class AgentAXReader: MailDispatchAXReading, @unchecked Sendable {
    static let shared = AgentAXReader()

    private let queue = DispatchQueue(label: "stagebar.agent-ax", qos: .userInitiated)
    private let walkTimeout: TimeInterval = 2.2
    private let elementTimeout: Float = 0.18
    private let windowTimeout: Float = 0.6
    /// 最近一次遍历窗口时，各个候选输入框对应的 AX 元素：聚焦时直接用，不必再遍历一遍。只在 `queue` 上读写。
    private var inputRefs: (key: String, at: Date, refs: [AXUIElement])?
    /// 遍历过程中收集候选输入框的元素。只在 `queue` 上读写。
    private var collectedInputRefs: [AXUIElement] = []

    private func run<T>(_ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: body())
            }
        }
    }

    // MARK: 基础读取

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func text(_ element: AXUIElement, _ name: String) -> String {
        guard let value = attribute(element, name) else { return "" }
        if let string = value as? String { return string }
        // WebView 里的富文本输入框，值是带属性的字符串
        guard CFGetTypeID(value) == CFAttributedStringGetTypeID() else { return "" }
        return unsafeBitCast(value, to: NSAttributedString.self).string
    }

    private func bool(_ element: AXUIElement, _ name: String) -> Bool? {
        attribute(element, name) as? Bool
    }

    private func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private func frame(_ element: AXUIElement) -> CGRect {
        var frame = CGRect.zero
        if let value = attribute(element, kAXPositionAttribute), CFGetTypeID(value) == AXValueGetTypeID() {
            _ = AXValueGetValue(value as! AXValue, .cgPoint, &frame.origin)
        }
        if let value = attribute(element, kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID() {
            _ = AXValueGetValue(value as! AXValue, .cgSize, &frame.size)
        }
        return frame
    }

    private func appElement(pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, windowTimeout)
        return app
    }

    /// 应用现在的窗口。实测（macOS 26，Antigravity 在后台时）`AXWindows` 是空数组，
    /// `AXMainWindow` / `AXFocusedWindow` 却读得到那扇窗口——所以列表为空时退回这两个。
    private func windowElements(pid: pid_t) -> [AXUIElement] {
        let app = appElement(pid: pid)
        var windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if windows.isEmpty {
            for name in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
                guard let window = child(app, name), !windows.contains(where: { CFEqual($0, window) }) else { continue }
                windows.append(window)
            }
        }
        return windows
    }

    private func primaryApp(bundleID: String) -> NSRunningApplication? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        return apps.first(where: { $0.activationPolicy == .regular }) ?? apps.first
    }

    private func snapshot(_ element: AXUIElement) -> AgentInputCandidate {
        AXUIElementSetMessagingTimeout(element, elementTimeout)
        var candidate = AgentInputCandidate()
        candidate.role = text(element, kAXRoleAttribute)
        candidate.subrole = text(element, kAXSubroleAttribute)
        candidate.description = text(element, kAXDescriptionAttribute)
        candidate.title = text(element, kAXTitleAttribute)
        candidate.placeholder = text(element, kAXPlaceholderValueAttribute)
        candidate.identifier = text(element, kAXIdentifierAttribute)
        candidate.frame = frame(element)
        candidate.isFocused = bool(element, kAXFocusedAttribute) ?? false
        candidate.isEnabled = bool(element, kAXEnabledAttribute) ?? true
        candidate.ancestry = ancestry(of: element)
        return candidate
    }

    /// 焦点元素的快照：连里面的文字一起读（最多 400 字）。
    private func focusedSnapshot(_ element: AXUIElement) -> AgentInputCandidate {
        var candidate = snapshot(element)
        candidate.value = String(text(element, kAXValueAttribute).prefix(400))
        return candidate
    }

    /// 从近到远的祖先（「角色 子角色 描述 标识」），最多 16 层、到窗口为止。
    private func ancestry(of element: AXUIElement) -> [String] {
        var chain: [String] = []
        var current = child(element, kAXParentAttribute)
        var steps = 0
        while let node = current, steps < 16 {
            AXUIElementSetMessagingTimeout(node, elementTimeout)
            let role = text(node, kAXRoleAttribute)
            if role == kAXWindowRole { break }
            let pieces = [role, text(node, kAXSubroleAttribute), text(node, kAXDescriptionAttribute), text(node, kAXIdentifierAttribute)]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            chain.append(String(pieces.prefix(140)))
            current = child(node, kAXParentAttribute)
            steps += 1
        }
        return chain
    }

    /// 打开 Electron / Chromium 的无障碍树。不是这类 App 时什么也不做；已经开着时再设一次也没有副作用。
    @discardableResult
    private func enableTree(for profile: AgentAppProfile, app: AXUIElement) -> AXError {
        guard profile.needsManualAccessibility else { return .success }
        return AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    // MARK: 同步实现（只在 queue 上调用）

    private func windowInfosSync(pid: pid_t, profile: AgentAppProfile) -> [AgentWindowInfo] {
        enableTree(for: profile, app: appElement(pid: pid))
        return windowElements(pid: pid).map { window in
            AXUIElementSetMessagingTimeout(window, windowTimeout)
            var info = AgentWindowInfo()
            info.title = text(window, kAXTitleAttribute)
            info.document = text(window, kAXDocumentAttribute)
            info.url = text(window, kAXURLAttribute)
            info.subrole = text(window, kAXSubroleAttribute)
            info.frame = frame(window)
            info.isMinimized = bool(window, kAXMinimizedAttribute) ?? false
            info.isMain = bool(window, kAXMainAttribute) ?? false
            return info
        }
    }

    private func raiseWindowSync(pid: pid_t, index: Int) -> Bool {
        let windows = windowElements(pid: pid)
        guard windows.indices.contains(index) else { return false }
        let window = windows[index]
        AXUIElementSetMessagingTimeout(window, windowTimeout)
        if bool(window, kAXMinimizedAttribute) == true {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElement(pid: pid), kAXFocusedWindowAttribute as CFString, window)
        return true
    }

    private func walkSync(pid: pid_t, index: Int) -> AgentWindowInspection {
        var inspection = AgentWindowInspection()
        collectedInputRefs = []
        let windows = windowElements(pid: pid)
        guard windows.indices.contains(index) else { return inspection }
        let window = windows[index]
        AXUIElementSetMessagingTimeout(window, windowTimeout)
        let windowFrame = frame(window)
        inspection.frame = windowFrame
        // 顶栏一带：窗口顶部以下 80pt（ZCode 的「项目 · 分支」在 51pt，Antigravity 的面包屑在 67pt）
        let bandBottom = windowFrame.minY + 80
        let deadline = Date().addingTimeInterval(walkTimeout)
        var pending: [(AXUIElement, Int)] = [(window, 0)]
        var head = 0
        var contextTexts: [String] = []
        var seenContexts = Set<String>()

        while head < pending.count, inspection.visitedNodes < 2600, Date() < deadline {
            let (node, depth) = pending[head]
            head += 1
            inspection.visitedNodes += 1
            AXUIElementSetMessagingTimeout(node, elementTimeout)
            let role = text(node, kAXRoleAttribute)
            if role == "AXWebArea" {
                // Antigravity 的网页区描述是「对话标题 - 项目名 - …」，也算当前项目的线索
                let description = text(node, kAXDescriptionAttribute)
                if !description.isEmpty {
                    contextTexts.append(description)
                    seenContexts.insert(description.lowercased())
                }
            }
            if ["AXTextArea", "AXTextField", "AXComboBox"].contains(role) {
                let candidate = snapshot(node)
                if candidate.isEditableText {
                    inspection.inputs.append(candidate)
                    collectedInputRefs.append(node)
                }
            }
            if contextTexts.count < 48,
               ["AXPopUpButton", "AXStaticText", "AXButton", "AXRadioButton", "AXTab", "AXTabGroup"].contains(role) {
                let nodeFrame = frame(node)
                if nodeFrame.minY >= windowFrame.minY - 2, nodeFrame.minY <= bandBottom {
                    // 值只在静态文本上读：别往报告里带用户输入的内容
                    var pieces = [text(node, kAXDescriptionAttribute), text(node, kAXTitleAttribute)]
                    if role == "AXStaticText" { pieces.append(text(node, kAXValueAttribute)) }
                    for piece in pieces where !piece.isEmpty && piece.count <= 120 {
                        if seenContexts.insert(piece.lowercased()).inserted { contextTexts.append(piece) }
                    }
                }
            }
            guard depth < 60 else { continue }
            for sub in children(node) {
                pending.append((sub, depth + 1))
            }
        }
        inspection.contextTexts = contextTexts
        return inspection
    }

    private func inspectWindowSync(pid: pid_t, index: Int, profile: AgentAppProfile) -> AgentWindowInspection {
        enableTree(for: profile, app: appElement(pid: pid))
        var inspection = walkSync(pid: pid, index: index)
        // Electron 的无障碍树是异步长出来的：刚打开时只有十来个节点（实测 MiniMax 首次只读到 12 个）。
        // 一个输入框都没读到就等一等再读，最多再读三次。
        var attempts = 0
        while inspection.inputs.isEmpty, attempts < 3 {
            Thread.sleep(forTimeInterval: 0.4)
            inspection = walkSync(pid: pid, index: index)
            attempts += 1
        }
        inputRefs = ("\(pid):\(index)", Date(), collectedInputRefs)
        return inspection
    }

    private func focusedSync(pid: pid_t) -> AgentInputCandidate? {
        if let focused = child(appElement(pid: pid), kAXFocusedUIElementAttribute) {
            return focusedSnapshot(focused)
        }
        // 应用里读不到时退回系统级的那一个，但必须是目标应用的元素
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, elementTimeout)
        guard let focused = child(systemWide, kAXFocusedUIElementAttribute) else { return nil }
        var owner: pid_t = 0
        AXUIElementGetPid(focused, &owner)
        return owner == pid ? focusedSnapshot(focused) : nil
    }

    private func focusInputSync(pid: pid_t, windowIndex: Int, candidateIndex: Int, candidate: AgentInputCandidate) -> Bool {
        guard let cached = inputRefs, cached.key == "\(pid):\(windowIndex)",
              cached.refs.indices.contains(candidateIndex), Date().timeIntervalSince(cached.at) < 30 else { return false }
        let element = cached.refs[candidateIndex]
        AXUIElementSetMessagingTimeout(element, elementTimeout)
        guard AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { return false }
        let deadline = Date().addingTimeInterval(0.45)
        repeat {
            if let focused = child(appElement(pid: pid), kAXFocusedUIElementAttribute) {
                AXUIElementSetMessagingTimeout(focused, elementTimeout)
                if snapshot(focused).matches(candidate) { return true }
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        return false
    }

    // MARK: 对外接口（异步）

    func windowInfos(pid: pid_t, profile: AgentAppProfile) async -> [AgentWindowInfo] {
        await run { [self] in windowInfosSync(pid: pid, profile: profile) }
    }

    /// 把窗口拉到最前：取消最小化、置顶、设为主窗口和键盘焦点所在窗口。
    func raiseWindow(pid: pid_t, index: Int) async -> Bool {
        await run { [self] in raiseWindowSync(pid: pid, index: index) }
    }

    func inspectWindow(pid: pid_t, index: Int, profile: AgentAppProfile) async -> AgentWindowInspection {
        await run { [self] in inspectWindowSync(pid: pid, index: index, profile: profile) }
    }

    /// 应用里当前的焦点元素。按应用读（系统级的那一个对 Electron 和原生应用都可能读不到）。
    func focusedElement(pid: pid_t) async -> AgentInputCandidate? {
        await run { [self] in focusedSync(pid: pid) }
    }

    /// 把焦点放到刚才遍历时找到的某个输入框上，并确认焦点确实过去了。
    func focusInput(pid: pid_t, windowIndex: Int, candidateIndex: Int, candidate: AgentInputCandidate) async -> Bool {
        await run { [self] in focusInputSync(pid: pid, windowIndex: windowIndex, candidateIndex: candidateIndex, candidate: candidate) }
    }

    /// 关联 App 现在开着的窗口标题（「指定匹配窗口」的菜单用）。
    func windowTitles(bundleID: String) async -> [String] {
        await run { [self] in
            guard let app = primaryApp(bundleID: bundleID) else { return [] }
            return windowElements(pid: app.processIdentifier).map { window in
                AXUIElementSetMessagingTimeout(window, 0.3)
                return text(window, kAXTitleAttribute)
            }
        }
    }

    /// 诊断报告：窗口、无障碍树规模、焦点元素、候选输入框、顶栏文字。只读，不发按键。
    func diagnostics(bundleID: String) async -> String {
        await run { [self] in
            let profile = AgentAppAdapterRegistry.profile(forBundleID: bundleID)
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            var lines: [String] = []
            lines.append("StageBar AX 诊断 · \(bundleID)（\(profile.displayName)）· \(formatter.string(from: Date()))")
            lines.append("画像：\(profile.category.rawValue) / \(profile.windowModel.rawValue)\(profile.verifiedLocally ? "（本机探测过）" : "（未探测）")")
            lines.append("辅助功能权限：\(AXIsProcessTrusted() ? "已授权" : "未授权")")
            guard let app = primaryApp(bundleID: bundleID) else {
                lines.append("应用没有在运行")
                return lines.joined(separator: "\n")
            }
            let pid = app.processIdentifier
            let isFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            lines.append("进程：pid \(pid)，\(app.localizedName ?? "?")，\(isFrontmost ? "在前台" : "不在前台")")
            let manual = enableTree(for: profile, app: appElement(pid: pid))
            if profile.needsManualAccessibility {
                lines.append("打开无障碍树（AXManualAccessibility）：\(manual == .success ? "成功" : "失败（\(manual.rawValue)）")")
            }
            let windows = windowInfosSync(pid: pid, profile: profile)
            lines.append("窗口 \(windows.count) 个：")
            for (index, window) in windows.enumerated() {
                let document = window.document.isEmpty ? "无" : "「\(window.document.prefix(160))」"
                lines.append("  [\(index)] subrole=\(window.subrole) 标题=「\(window.title.prefix(120))」 文档=\(document) 主窗口=\(window.isMain) 最小化=\(window.isMinimized) 位置=\(Int(window.frame.minX)),\(Int(window.frame.minY)) 大小=\(Int(window.frame.width))×\(Int(window.frame.height))")
            }
            if let index = windows.firstIndex(where: \.isMain) ?? windows.indices.first {
                let inspection = inspectWindowSync(pid: pid, index: index, profile: profile)
                lines.append("主窗口的树：遍历 \(inspection.visitedNodes) 个节点；候选输入框 \(inspection.inputs.count) 个：")
                for (position, input) in inspection.inputs.enumerated() {
                    let verdict = AgentInputClassifier.verdict(input, windowFrame: inspection.frame, editableCount: inspection.inputs.count)
                    lines.append("  [\(position)] \(Self.verdictLabel(verdict)) role=\(input.role) subrole=\(input.subrole) 描述=「\(input.description.prefix(60))」 标题=「\(input.title.prefix(60))」 占位=「\(input.placeholder.prefix(80))」 标识=「\(input.identifier.prefix(60))」 焦点=\(input.isFocused) 可用=\(input.isEnabled) 位置=\(Int(input.frame.minX)),\(Int(input.frame.minY)) 大小=\(Int(input.frame.width))×\(Int(input.frame.height))")
                    lines.append("       祖先：\(input.ancestry.prefix(8).joined(separator: " ← ").prefix(240))")
                }
                lines.append("顶栏文字（判断当前项目用，最多 24 条）：")
                for piece in inspection.contextTexts.prefix(24) {
                    lines.append("  「\(piece.prefix(80))」")
                }
            }
            if let focused = focusedSync(pid: pid) {
                lines.append("应用内的焦点元素：role=\(focused.role) subrole=\(focused.subrole) 描述=「\(focused.description.prefix(60))」 占位=「\(focused.placeholder.prefix(60))」 位置=\(Int(focused.frame.minX)),\(Int(focused.frame.minY)) 大小=\(Int(focused.frame.width))×\(Int(focused.frame.height))")
                lines.append("       祖先：\(focused.ancestry.prefix(8).joined(separator: " ← ").prefix(240))")
            } else {
                lines.append("应用内的焦点元素：读不到（不在前台、或无障碍树还没打开时常见）")
            }
            return lines.joined(separator: "\n")
        }
    }

    // MARK: 桌面感知（/desktop-mcp 的 desktop_observe）

    /// 窗口里前 `limit` 个可交互控件的摘要。只读：不发任何动作、不抢前台、不改焦点。
    /// 每个属性读取都设了超时、都跑在这个类的后台队列上；遍历和筛选规则（密码框怎么跳过、哪些角色算控件）
    /// 在 `DesktopAXSummaryWalk` 里，和 AX 调用解耦，可以离线验证。
    func interactiveElements(
        pid: pid_t, windowFrame: CGRect, windowTitle: String, limit: Int
    ) async -> DesktopSemanticSummary {
        await run { [self] in
            interactiveElementsSync(pid: pid, windowFrame: windowFrame, windowTitle: windowTitle, limit: limit)
        }
    }

    private static let summaryWalkTimeout: TimeInterval = 3

    private func interactiveElementsSync(
        pid: pid_t, windowFrame: CGRect, windowTitle: String, limit: Int
    ) -> DesktopSemanticSummary {
        let app = appElement(pid: pid)
        // Electron / Chromium（Qt 也是）默认不建无障碍树，要显式打开。派发链路只对画像里
        // needsManualAccessibility 的 App 设；这里只有 pid、拿不到画像，所以对每个 App 都设一次。
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let windows = windowElements(pid: pid)
        var match = "frame"
        var index = windows.firstIndex { Self.framesMatch(frame($0), windowFrame) }
        if index == nil, !windowTitle.isEmpty {
            match = "title"
            index = windows.firstIndex { text($0, kAXTitleAttribute) == windowTitle }
        }
        // 对不上就是没有：宁可返回空摘要，也不拿别的窗口的控件冒充（调用方要的是这一扇窗口）
        guard let index else { return DesktopSemanticSummary(elements: []) }
        var summary = DesktopAXSummaryWalk.summary(
            of: windows[index],
            limit: max(limit, 1),
            deadline: Date().addingTimeInterval(Self.summaryWalkTimeout),
            access: desktopAXAccess
        )
        summary.windowMatch = match
        return summary
    }

    private static func framesMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 1 && abs(lhs.minY - rhs.minY) <= 1
            && abs(lhs.width - rhs.width) <= 1 && abs(lhs.height - rhs.height) <= 1
    }

    /// `DesktopAXSummaryWalk` 要的属性读取：每次调用前都给这个元素设好消息超时。
    private var desktopAXAccess: DesktopAXAccess<AXUIElement> {
        func timed(_ element: AXUIElement) -> AXUIElement {
            AXUIElementSetMessagingTimeout(element, elementTimeout)
            return element
        }
        return DesktopAXAccess(
            role: { [self] in text(timed($0), kAXRoleAttribute) },
            subrole: { [self] in text(timed($0), kAXSubroleAttribute) },
            title: { [self] in text(timed($0), kAXTitleAttribute) },
            description: { [self] in text(timed($0), kAXDescriptionAttribute) },
            placeholder: { [self] in text(timed($0), kAXPlaceholderValueAttribute) },
            identifier: { [self] in text(timed($0), kAXIdentifierAttribute) },
            // 复选框、弹出按钮的值是数字 / 布尔，`text` 只认字符串，`plainText` 补上
            value: { [self] in plainText(timed($0), kAXValueAttribute) },
            isEnabled: { [self] in bool(timed($0), kAXEnabledAttribute) },
            isFocused: { [self] in bool(timed($0), kAXFocusedAttribute) },
            // 动作列表不是属性：按属性读「AXActionNames」在真机上只会得到「属性不支持」，永远是空数组
            actionNames: { [self] in actionNames(timed($0)) },
            frame: { [self] in frame(timed($0)) },
            children: { [self] in children(timed($0)) }
        )
    }

    /// 元素支持的动作（AXPress、AXShowMenu…）。要用的公开接口是 `AXUIElementCopyActionNames`。
    private func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    private func plainText(_ element: AXUIElement, _ name: String) -> String {
        let string = text(element, name)
        if !string.isEmpty { return string }
        guard let number = attribute(element, name) as? NSNumber else { return "" }
        return number.stringValue
    }

    private static func verdictLabel(_ verdict: AgentInputVerdict) -> String {
        switch verdict {
        case .chat(let score): return "聊天输入框（\(score) 分）"
        case .editor: return "代码编辑器 / 终端（不贴）"
        case .other: return "一般文本框"
        }
    }
}
