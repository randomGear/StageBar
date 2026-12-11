import CoreGraphics
import Foundation

// MARK: - 桌面表面抽象
//
// `/desktop-mcp` 的工具（以及以后的云端视觉定位）只面向 `DesktopSurfaceBackend` 编程，不写
// `if kind == .macOSWindow`。P1 接入 Linux 虚拟桌面容器时，上层不用改。

/// 桌面上可以被观察（P0-C 起可以被操作）的一块表面。P0 只有本机窗口，虚拟桌面容器留给 P1。
enum SurfaceKind: String, Codable, Sendable {
    case macOSWindow
    case virtualContainer
}

struct SurfaceCapabilities: Codable, Sendable, Equatable {
    /// 能不能静默读无障碍树（不抢前台）
    let supportsSemanticAX: Bool
    /// 被别的窗口挡住时能不能后台抓图
    let supportsBackgroundCapture: Bool
    /// 像素点击之前要不要先切到前台
    let requiresForegroundActivation: Bool
    /// 支不支持剪贴板快照粘贴
    let supportsClipboardSync: Bool

    var jsonObject: [String: Bool] {
        [
            "supports_semantic_ax": supportsSemanticAX,
            "supports_background_capture": supportsBackgroundCapture,
            "requires_foreground_activation": requiresForegroundActivation,
            "supports_clipboard_sync": supportsClipboardSync
        ]
    }
}

struct DesktopSurfaceInfo: Codable, Sendable, Identifiable, Equatable {
    /// 如 "macos:win:12345" 或 "container:linux-01"
    let id: String
    let kind: SurfaceKind
    let title: String
    let ownerApp: String
    let bundleIdentifier: String?
    /// Quartz 顶左原点的逻辑坐标（点）。副屏可能在负坐标区，不要截断
    let logicalBounds: CGRect
    let isOnCurrentSpace: Bool
    let capabilities: SurfaceCapabilities

    /// 进 JSON 用：矩形和尺寸都写成四个 / 两个键，不交给 `Codable`
    var jsonObject: [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "kind": kind.rawValue,
            "title": title,
            "owner_app": ownerApp,
            "logical_bounds": logicalBounds.jsonObject,
            "is_on_current_space": isOnCurrentSpace,
            "capabilities": capabilities.jsonObject
        ]
        if let bundleIdentifier {
            dict["bundle_identifier"] = bundleIdentifier
        }
        return dict
    }
}

struct CapturedFrame: Sendable, Equatable {
    let surfaceID: String
    /// 已经缩到长边不超过上限的 JPEG
    let jpegData: Data
    /// 抓图瞬间的窗口逻辑矩形：防漂移校验和坐标映射都以它为准
    let logicalBounds: CGRect
    let pixelSize: CGSize
    let capturedAt: Date
}

enum LogicalModifier: String, Codable, Sendable {
    case primary    // macOS -> Command，Linux 容器 -> Control
    case control
    case alt        // macOS -> Option，Linux 容器 -> Alt
    case shift
}

enum DesktopAction: Sendable, Equatable {
    case click(normalizedX: Double, normalizedY: Double, doubleClick: Bool = false) // [0, 1000]
    case typeText(String)
    case hotkey(key: String, modifiers: [LogicalModifier])
    case scroll(deltaY: Int32)
}

protocol DesktopSurfaceBackend: Sendable {
    var kind: SurfaceKind { get }
    func listSurfaces() async throws -> [DesktopSurfaceInfo]
    func capture(surfaceID: String, maxLongEdge: CGFloat) async throws -> CapturedFrame
    /// 无障碍摘要的完整结果：控件清单之外还带「走访了多少节点」「有没有密码框」「窗口是怎么对上的」
    func semanticSummary(surfaceID: String, limit: Int) async throws -> DesktopSemanticSummary
    func observeSemanticElements(surfaceID: String, limit: Int) async throws -> [[String: String]]
    func trySemanticAction(surfaceID: String, intent: String) async throws -> Bool
    func mapNormalizedPoint(nx: Double, ny: Double, frame: CapturedFrame) throws -> CGPoint
    func perform(surfaceID: String, action: DesktopAction) async throws
    func abortAll() async
}

extension DesktopSurfaceBackend {
    /// 协议里约定的清单形式：只要控件本身。
    func observeSemanticElements(surfaceID: String, limit: Int) async throws -> [[String: String]] {
        try await semanticSummary(surfaceID: surfaceID, limit: limit).elements
    }
}

/// 对外约定的上限。调用方传得再大也不超过这里。
enum DesktopSurfaceLimits {
    /// 截屏长边上限（像素）：1280 够云端定位看清控件，JPEG 之后一般一两百 KB
    static let maximumCaptureLongEdge: CGFloat = 1280
    /// 无障碍控件摘要一次最多返回几个
    static let maximumSemanticElements = 200
}

// MARK: - 错误

/// 桌面后端的错误。`code` 原样进工具结果，调用方按码处理；`message` 给人看。
enum DesktopSurfaceError: Error, Equatable, Sendable {
    case invalidSurfaceID(String)
    case invalidArgument(String)
    case surfaceNotFound(String)
    case privacyBlocked(String)
    case screenRecordingDenied
    case accessibilityDenied
    case normalizedOutOfRange(nx: Double, ny: Double)
    case pointOutOfBounds(CGPoint)
    case pointOffDisplay(CGPoint)
    case invalidFrame
    case windowMoved
    case readOnly(String)
    case captureFailed(String)
    case observeFailed(String)

    var code: String {
        switch self {
        case .invalidSurfaceID: return "invalid_surface_id"
        case .invalidArgument: return "invalid_argument"
        case .surfaceNotFound: return "surface_not_found"
        case .privacyBlocked: return "privacy_blocked"
        case .screenRecordingDenied: return "screen_recording_denied"
        case .accessibilityDenied: return "accessibility_denied"
        case .normalizedOutOfRange: return "normalized_out_of_range"
        case .pointOutOfBounds: return "point_out_of_bounds"
        case .pointOffDisplay: return "point_off_display"
        case .invalidFrame: return "invalid_frame"
        case .windowMoved: return "window_moved"
        case .readOnly: return "read_only"
        case .captureFailed: return "capture_failed"
        case .observeFailed: return "observe_failed"
        }
    }

    var message: String {
        switch self {
        case .invalidSurfaceID(let id):
            return "surface_id 格式不对：\(id)（本机窗口是 macos:win:<窗口编号>）"
        case .invalidArgument(let reason):
            return "参数不合法：\(reason)"
        case .surfaceNotFound(let id):
            return "窗口不存在或已关闭：\(id)"
        case .privacyBlocked(let app):
            return "「\(app)」在隐私黑名单里，不列出、不读取、不截屏"
        case .screenRecordingDenied:
            return "StageBar 没有屏幕录制权限，截不了屏（系统设置 › 隐私与安全性 › 屏幕录制）"
        case .accessibilityDenied:
            return "StageBar 没有辅助功能权限，读不到无障碍树（系统设置 › 隐私与安全性 › 辅助功能）"
        case .normalizedOutOfRange(let nx, let ny):
            return "归一化坐标越界：x=\(nx)，y=\(ny)（取值范围 0 ~ 1000）"
        case .pointOutOfBounds(let point):
            return "换算出来的落点不在窗口里：(\(point.x), \(point.y))"
        case .pointOffDisplay(let point):
            return "换算出来的落点不在任何一块显示器上：(\(point.x), \(point.y))"
        case .invalidFrame:
            return "窗口矩形无效（宽或高不大于 0）"
        case .windowMoved:
            return "窗口在抓图之后移动了，落点作废"
        case .readOnly(let what):
            return "P0-A 只读，\(what)要到 P0-C 才开放"
        case .captureFailed(let reason):
            return "截屏失败：\(reason)"
        case .observeFailed(let reason):
            return "读取无障碍树失败：\(reason)"
        }
    }

    var jsonObject: [String: String] {
        ["code": code, "message": message]
    }
}

extension DesktopSurfaceError: LocalizedError {
    var errorDescription: String? { message }
}

// MARK: - 无障碍摘要

/// 无障碍树里前若干个可交互控件的摘要（`observeSemanticElements` 的完整结果）
struct DesktopSemanticSummary: Sendable, Equatable {
    var elements: [[String: String]] = []
    /// 实际走访的节点数（时限到了或节点数到上限就停）
    var visitedNodes = 0
    /// 走访过的节点里有密码框。P0-B 往云端发截图之前要先看这个标记
    var containsSecureField = false
    /// 清单不完整：后面还有没返回的控件（撞到上限），或者有时限 / 节点数到了上限而没走完
    var truncated = false
    /// 无障碍窗口是怎么和窗口列表对上的：frame / title；没对上为 nil（这时清单是空的，不拿别的窗口冒充）
    var windowMatch: String?
}

// MARK: - 无障碍摘要的遍历逻辑

/// 遍历无障碍树时要的属性读取。正式环境包的是 `AXUIElement` 的调用（带超时，跑在 `AgentAXReader` 的后台队列上）；
/// 测试给的是假树——这样「密码框除了角色什么都不读」这类保证可以离线验证。
struct DesktopAXAccess<Node> {
    var role: (Node) -> String
    var subrole: (Node) -> String
    var title: (Node) -> String
    var description: (Node) -> String
    var placeholder: (Node) -> String
    var identifier: (Node) -> String
    /// 已经把数字 / 布尔转成文字的值
    var value: (Node) -> String
    var isEnabled: (Node) -> Bool?
    var isFocused: (Node) -> Bool?
    var actionNames: (Node) -> [String]
    var frame: (Node) -> CGRect
    var children: (Node) -> [Node]
}

/// 从窗口出发广度优先走访，收集前若干个可交互控件的摘要。只读，不发任何动作。
enum DesktopAXSummaryWalk {
    static let secureFieldRole = "AXSecureTextField"
    /// 一眼就是控件的角色
    static let interactiveRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXTab",
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSlider", "AXIncrementor", "AXLink",
        "AXDisclosureTriangle", "AXSwitch", "AXColorWell"
    ]
    /// 肯定不是控件的（容器、静态文本、图片、表格的行和格……）。
    /// 两个名单都不在的角色才值得再问一次「有没有按压动作」
    static let inertRoles: Set<String> = [
        "AXApplication", "AXWindow", "AXSheet", "AXDrawer", "AXPopover", "AXGroup", "AXScrollArea", "AXSplitGroup",
        "AXNavigator", "AXToolbar", "AXMenuBar", "AXMenu", "AXOutline", "AXTable", "AXBrowser", "AXList", "AXUnknown",
        "AXWebArea", "AXLayoutArea", "AXLayoutItem", "AXGenericElement", "AXGrowArea", "AXHandle", "AXRuler",
        "AXRulerMarker", "AXLevelIndicator", "AXMatte", "AXPageController", "AXBusyIndicator", "AXProgressIndicator",
        "AXValueIndicator", "AXColumn", "AXStaticText", "AXImage", "AXHeading", "AXCell", "AXRow", "AXTabGroup",
        "AXRadioButtonGroup", "AXStack", "AXScrollBar", "AXSplitter", "AXClipView"
    ]
    /// 值是用户敲进去的内容的角色：摘要里不带值
    static let valueFreeRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let pressAction = "AXPress"
    static let nodeLimit = 6000
    static let depthLimit = 80

    static func summary<Node>(
        of root: Node, limit: Int, deadline: Date, access: DesktopAXAccess<Node>
    ) -> DesktopSemanticSummary {
        var summary = DesktopSemanticSummary(elements: [])
        var pending: [(Node, Int)] = [(root, 0)]
        var head = 0
        // 多收一个：收满 limit 个就停的话，分不清「正好这么多」和「被截断了」
        let wanted = limit + 1
        while head < pending.count, summary.visitedNodes < nodeLimit,
              summary.elements.count < wanted, Date() < deadline {
            let (node, depth) = pending[head]
            head += 1
            summary.visitedNodes += 1
            let role = access.role(node)
            // 密码框：只读「角色」这一个属性来认出它，标题、值、子节点一概不碰
            if role == secureFieldRole {
                summary.containsSecureField = true
                continue
            }
            let subrole = interactiveRoles.contains(role) ? access.subrole(node) : ""
            // AppKit 和网页里的密码框都是「AXTextField + AXSecureTextField 子角色」
            if subrole == secureFieldRole {
                summary.containsSecureField = true
                continue
            }
            // 只有前两个名单都不在的角色才去问动作列表（省掉绝大多数节点上的一次调用）
            let hasPressAction = !interactiveRoles.contains(role) && !inertRoles.contains(role)
                && access.actionNames(node).contains(pressAction)
            if interactiveRoles.contains(role) || hasPressAction {
                summary.elements.append(describe(node, role: role, subrole: subrole, access: access))
            }
            guard depth < depthLimit else { continue }
            for child in access.children(node) {
                pending.append((child, depth + 1))
            }
        }
        // 清单不完整的两种情况：时限 / 节点数到了上限而还有节点没走到；或者多收了一个（后面确实还有）
        summary.truncated = head < pending.count || summary.elements.count > limit
        if summary.elements.count > limit {
            summary.elements.removeLast()
        }
        return summary
    }

    /// 一个控件的摘要：角色、标题、描述、占位、标识、值、可用、焦点、位置大小、动作。空的不带。
    private static func describe<Node>(
        _ node: Node, role: String, subrole: String, access: DesktopAXAccess<Node>
    ) -> [String: String] {
        var item: [String: String] = ["role": role]
        if !subrole.isEmpty { item["subrole"] = String(subrole.prefix(40)) }
        let title = access.title(node)
        if !title.isEmpty { item["title"] = String(title.prefix(120)) }
        let description = access.description(node)
        if !description.isEmpty { item["description"] = String(description.prefix(120)) }
        let placeholder = access.placeholder(node)
        if !placeholder.isEmpty { item["placeholder"] = String(placeholder.prefix(120)) }
        let identifier = access.identifier(node)
        if !identifier.isEmpty { item["identifier"] = String(identifier.prefix(120)) }
        // 文本输入框的值是用户敲进去的内容，不带
        if !valueFreeRoles.contains(role) {
            let value = access.value(node)
            if !value.isEmpty { item["value"] = String(value.prefix(200)) }
        }
        item["enabled"] = (access.isEnabled(node) ?? true) ? "true" : "false"
        if access.isFocused(node) == true { item["focused"] = "true" }
        let rect = access.frame(node)
        item["frame"] = "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
        let actions = access.actionNames(node)
        if !actions.isEmpty { item["actions"] = actions.joined(separator: ",") }
        return item
    }
}

// MARK: - 几何换算

enum SurfaceGeometry {
    /// 归一化坐标的上限（0 ~ 1000，和云端视觉定位接口的 1000 × 1000 网格一致）
    static let normalizedMax = 1000.0
    static let surfaceIDPrefix = "macos:win:"

    static func surfaceID(forWindowID windowID: CGWindowID) -> String {
        "\(surfaceIDPrefix)\(windowID)"
    }

    static func windowID(fromSurfaceID surfaceID: String) -> CGWindowID? {
        guard surfaceID.hasPrefix(surfaceIDPrefix) else { return nil }
        let digits = surfaceID.dropFirst(surfaceIDPrefix.count)
        guard !digits.isEmpty, digits.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return UInt32(digits)
    }

    /// 归一化坐标（0 ~ 1000）→ 屏幕上的点（Quartz 顶左原点）。
    ///
    /// - 不对全局坐标做任何截断：副屏在负坐标区，`max(0, x)` 会把落点悄悄挪到主屏上。
    /// - `n = 1000` 落在右 / 下边缘上，往里收半个点，保证落点一定在窗口内部。
    /// - 越界一律报错：归一化值超范围、落点不在窗口矩形里、落点不在任何一块显示器上。
    static func mapNormalizedPoint(nx: Double, ny: Double, in frame: CGRect, displayBounds: [CGRect]) throws -> CGPoint {
        guard nx.isFinite, ny.isFinite,
              (0...normalizedMax).contains(nx), (0...normalizedMax).contains(ny) else {
            throw DesktopSurfaceError.normalizedOutOfRange(nx: nx, ny: ny)
        }
        guard frame.width >= 1, frame.height >= 1, frame.minX.isFinite, frame.minY.isFinite else {
            throw DesktopSurfaceError.invalidFrame
        }
        var x = frame.minX + nx / normalizedMax * frame.width
        var y = frame.minY + ny / normalizedMax * frame.height
        if x >= frame.maxX { x = frame.maxX - 0.5 }
        if y >= frame.maxY { y = frame.maxY - 0.5 }
        let point = CGPoint(x: x, y: y)
        guard frame.contains(point) else {
            throw DesktopSurfaceError.pointOutOfBounds(point)
        }
        guard displayBounds.contains(where: { $0.contains(point) }) else {
            throw DesktopSurfaceError.pointOffDisplay(point)
        }
        return point
    }

    /// 截屏输出的像素尺寸：长边不超过 `maxLongEdge`，小窗口最多按 2 倍（Retina）取。
    static func capturePixelSize(forLogicalSize size: CGSize, maxLongEdge: CGFloat) -> CGSize {
        let longEdge = max(size.width, size.height)
        guard longEdge > 0, maxLongEdge > 0, longEdge.isFinite else {
            return CGSize(width: 1, height: 1)
        }
        let scale = min(2, maxLongEdge / longEdge)
        return CGSize(
            width: max(1, (size.width * scale).rounded()),
            height: max(1, (size.height * scale).rounded())
        )
    }
}

// MARK: - 窗口条目与过滤

/// 窗口列表里的一条（`CGWindowListCopyWindowInfo` 的纯值形式；测试可以直接构造）
struct DesktopWindowRecord: Sendable, Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let layer: Int
    let alpha: Double
    let bounds: CGRect
    let title: String
    let ownerName: String
    let bundleIdentifier: String?
}

/// 隐私黑名单：不列、不读、不截。按 Bundle ID 精确匹配，再按应用名兜底（改过 Bundle ID 的构建、第三方密码管理器）。
/// 这份名单不提供绕过开关；要放宽得改代码、重新发版。
enum SurfacePrivacy {
    static let blockedBundleIdentifiers: Set<String> = [
        // StageBar 自己：协作台窗口里有别的 Agent 发来的内容，截自己没有意义，还会递归出镜
        "com.stagebar.app",
        "com.apple.keychainaccess",
        "com.apple.systempreferences",
        "com.apple.passwords",
        "com.agilebits.onepassword",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword4",
        "com.1password.1password",
        "com.bitwarden.desktop",
        "com.dashlane.dashlane",
        "com.lastpass.lastpass",
        "com.logmein.lastpass",
        "com.enpass.enpass",
        "org.keepassxc.keepassxc",
        "org.keepassx.keepassx",
        "com.markmcguill.strongbox"
    ]

    static let blockedNameKeywords: [String] = [
        "keychain", "钥匙串", "密码", "password", "1password", "bitwarden",
        "keepass", "lastpass", "dashlane", "enpass", "strongbox"
    ]

    static func isBlocked(bundleIdentifier: String?, appName: String?) -> Bool {
        if let bundleIdentifier, blockedBundleIdentifiers.contains(bundleIdentifier.lowercased()) {
            return true
        }
        if let appName {
            let lowered = appName.lowercased()
            return blockedNameKeywords.contains { lowered.contains($0) }
        }
        return false
    }
}

enum SurfaceFilter {
    /// 和 `WindowController` 探测窗口时同一组阈值：alpha < 0.05 或不足 200 × 160 的是隐形窗口
    /// （Chrome / Electron 关了窗口之后还留着的空壳），不算可观察的窗口。
    static func isGhostWindow(alpha: Double, bounds: CGRect) -> Bool {
        alpha < 0.05 || bounds.width < 200 || bounds.height < 160
    }

    static func isEligible(_ record: DesktopWindowRecord) -> Bool {
        record.layer == 0
            && record.pid != getpid()
            && !isGhostWindow(alpha: record.alpha, bounds: record.bounds)
            && !SurfacePrivacy.isBlocked(bundleIdentifier: record.bundleIdentifier, appName: record.ownerName)
    }
}

// MARK: - 矩形 / 尺寸进 JSON

extension CGRect {
    var jsonObject: [String: Double] {
        ["x": minX, "y": minY, "width": width, "height": height]
    }
}

extension CGSize {
    var jsonObject: [String: Double] {
        ["width": width, "height": height]
    }
}
