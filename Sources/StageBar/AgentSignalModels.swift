import AppKit
import Foundation

// MARK: - 工作状态

/// GUI Agent（ZCode / MiniMax Code / Gemini）当前的工作状态。
enum AgentWorkState: String, Codable, Equatable, CaseIterable {
    /// 空闲：没有进行中的回合，也不等用户确认。
    case idle
    /// 工作中：模型在生成，或正在执行工具。
    case working
    /// 等待确认：Agent 停下来等用户审批 / 回答。
    case waiting
    /// 刚完成：从「工作中 / 等待确认」回到「空闲」后的短暂高亮，随后自动回落 `idle`。
    case justFinished

    /// 多会话聚合优先级：`waiting > working > justFinished > idle`。
    var aggregatePriority: Int {
        switch self {
        case .waiting: return 3
        case .working: return 2
        case .justFinished: return 1
        case .idle: return 0
        }
    }

    /// Hook / AX 能直接给出的原始状态；`justFinished` 是聚合器派生的，不算原始状态。
    var isRaw: Bool {
        self == .idle || self == .working || self == .waiting
    }

    var label: String {
        switch self {
        case .idle: return "空闲"
        case .working: return "工作中"
        case .waiting: return "等待确认"
        case .justFinished: return "刚刚完成"
        }
    }
}

/// 信号的来源。
enum AgentSignalSource: String, Codable, Equatable {
    /// Agent 的生命周期 Hook 写入的上报文件。
    case hook
    /// 辅助功能只读探测（目前只有 Gemini）。
    case ax
    /// 设置页「测试状态灯」的模拟信号。
    case test
}

/// 某个应用某一刻的聚合状态。
struct AgentSignalSnapshot: Equatable {
    let bundleID: String
    let state: AgentWorkState
    /// 补充说明，例如 `PreToolUse: bash`。
    let detail: String?
    let updatedAt: Date
    let source: AgentSignalSource

    /// `idle` 不显示任何指示，保持侧边栏干净。
    var isActive: Bool {
        state != .idle
    }

    /// 悬浮气泡里的一行说明，例如「工作中 · PreToolUse: bash」「等待确认」「刚刚完成」。
    var tooltipLine: String {
        guard let detail, !detail.isEmpty else { return state.label }
        return "\(state.label) · \(detail)"
    }
}

// MARK: - 上报脚本写出的信号文件

/// `stagebar-signal.sh` 写出的单个会话文件：`~/.stagebar/signals/<bundle>-<session>.json`。
struct AgentSignalRecord: Equatable {
    let bundleID: String
    let sessionID: String
    let state: AgentWorkState
    let event: String
    let detail: String?
    let timestamp: Date

    /// 宽松解析：任何字段不对都当作无效文件（忽略），绝不因为一个损坏的文件抛错。
    init?(json: Any, now: Date = Date()) {
        guard let dict = json as? [String: Any],
              let bundleID = dict["bundleId"] as? String,
              Self.isSafeToken(bundleID),
              let stateName = dict["state"] as? String,
              let state = AgentWorkState(rawValue: stateName),
              state.isRaw
        else { return nil }

        let session = (dict["sessionId"] as? String).flatMap { Self.isSafeToken($0) ? $0 : nil } ?? "default"
        self.bundleID = bundleID
        self.sessionID = session
        self.state = state

        if let event = dict["event"] as? String, Self.isSafeToken(event) {
            self.event = event
        } else {
            self.event = ""
        }
        if let detail = (dict["detail"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !detail.isEmpty, detail.count <= 80 {
            self.detail = detail
        } else {
            self.detail = nil
        }

        if let seconds = (dict["ts"] as? NSNumber)?.doubleValue, seconds > 0 {
            let date = Date(timeIntervalSince1970: seconds)
            // 时钟被拨快 / 文件来自别的机器：不让「未来」的时间戳让信号永不过期
            self.timestamp = min(date, now)
        } else {
            self.timestamp = .distantPast
        }
    }

    /// 只接受 `[A-Za-z0-9._-]`：它来自外部进程，会被用作字典键，不该含任何控制字符或路径分隔符。
    static func isSafeToken(_ text: String) -> Bool {
        !text.isEmpty
            && text.count <= 128
            && text.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "_" || scalar == "-")
            }
    }
}

// MARK: - 受支持的应用

/// 首批支持的 GUI Agent。各家 Hook 配置文件的真实结构见 `AgentHookInstaller`。
enum SupportedAgentKind: String, CaseIterable, Identifiable, Codable {
    case zcode
    case minimaxCode
    case gemini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .zcode: return "ZCode"
        case .minimaxCode: return "MiniMax Code"
        case .gemini: return "Gemini"
        }
    }

    /// 应用可能使用的 Bundle ID；第一个是主标识。MiniMax 同时兼容国际版。
    var bundleIDs: [String] {
        switch self {
        case .zcode: return ["dev.zcode.app"]
        case .minimaxCode: return ["com.minimax.agent.cn", "com.minimax.agent"]
        case .gemini: return ["com.google.GeminiMacOS"]
        }
    }

    var primaryBundleID: String {
        bundleIDs[0]
    }

    /// 支持通过生命周期 Hook 上报。
    var supportsHooks: Bool {
        true
    }

    /// Gemini 以只读窗口探测为主，Hook 只是可选的兼容来源。
    var isHookOptional: Bool {
        self == .gemini
    }

    /// 支持辅助功能只读探测。
    var supportsAXObserving: Bool {
        self == .gemini
    }

    /// Hook 配置文件相对用户主目录的路径。
    var hookConfigRelativePath: String? {
        switch self {
        case .zcode: return ".zcode/cli/config.json"
        case .minimaxCode: return ".minimax/hooks.json"
        case .gemini: return ".gemini/config/hooks.json"
        }
    }

    /// 这个 Bundle ID 属于哪一款受支持的应用；不属于则为 nil。
    static func matching(bundleID: String) -> SupportedAgentKind? {
        allCases.first { kind in kind.bundleIDs.contains(bundleID) }
    }
}

// MARK: - 安装状态

/// 某款应用的 Hook 上报是否已配置，供设置页展示。
struct AgentHookSetupState: Equatable {
    var configFileURL: URL?
    /// 配置文件里存在指向 `stagebar-signal.sh` 的条目。
    var isInstalled = false
    /// 配置文件存在，但用户把 Hook 总开关明确设成了关闭——StageBar 不替用户打开它。
    var isExplicitlyDisabled = false
    /// 读取配置时出错（例如 JSON 损坏）。启用 / 停用都会被拦下，不会去改这个文件。
    var readError: String?

    var statusLabel: String {
        if let readError {
            return "配置文件无法读取：\(readError)"
        }
        if isExplicitlyDisabled {
            return "Hook 总开关已被手动关闭"
        }
        return isInstalled ? "已启用" : "未配置"
    }
}
