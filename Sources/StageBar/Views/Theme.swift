import AppKit
import SwiftUI

// MARK: - 自适应调色板（浅色 / 深色 / 系统强调色）
//
// 卡片填充与分割线直接写 `Color.primary.opacity(...)`：深色外观下等价于原先的
// `Color.white.opacity(...)`，浅色外观下自动变为深色薄雾；选中 / 主交互高亮统一用
// `Color.accentColor`。这里只收口无法用单个语义色表达的派生色，全部通过
// `NSColor(name:dynamicProvider:)` 按所在视图的 effective appearance 解析。

extension Color {
    /// 状态语义色：绿 = 运行中 / 已验证，橙 = 待审批 / 异屏，红 = 错误 / 危险操作。
    /// 深色外观沿用系统色（与原先的 `Color.green` 等逐像素一致）；系统色的浅色变体明度
    /// 与浅灰 HUD 表面几乎相同（实测对比度仅 ~1.2:1），因此浅色外观下换成更深的同色相色阶。
    static let statusGreen = statusColor(lightHex: 0x187536, dark: .systemGreen)
    static let statusOrange = statusColor(lightHex: 0xAD4C07, dark: .systemOrange)
    static let statusRed = statusColor(lightHex: 0xC81E1E, dark: .systemRed)

    /// Agent 工作状态色。「工作中」是低噪的中性灰：它只出现在容器底边的流光跑马灯、胶囊与气泡的文字里，
    /// 不再用蓝色圆点抢注意力。浅色外观下用深灰、深色外观下用亮一档的灰，两种表面上都读得清但不跳。
    /// 等待确认 = 待审批的橙；刚刚完成 = 已完成的绿。
    static let agentWorking = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.71, green: 0.72, blue: 0.75, alpha: 1)
            : NSColor(srgbRed: 0.40, green: 0.41, blue: 0.44, alpha: 1)
    })
    static let agentWaiting = statusOrange
    static let agentFinished = statusGreen

    /// 图标右下角「完成 ✓」「等待审批 !」徽章的底色。与状态色同一个色相，只是深色外观下再深一档：
    /// 徽章里是白色符号，而 `agentFinished` / `agentWaiting` 在深色外观下沿用的系统绿 / 系统橙很亮，
    /// 白符号只有 1.9 : 1 / 2.1 : 1；这里浅色外观 5.8 : 1 / 5.5 : 1，深色外观 5.0 : 1 / 5.0 : 1（白符号对底色，sRGB 相对亮度）。
    /// 容器的薄底、描边、呼吸条不用它，仍用 `agentFinished` / `agentWaiting`。
    static let agentFinishedBadgeFill = statusColor(
        lightHex: 0x187536,
        dark: NSColor(srgbRed: 0.06, green: 0.50, blue: 0.27, alpha: 1)
    )
    static let agentWaitingBadgeFill = statusColor(
        lightHex: 0xAD4C07,
        dark: NSColor(srgbRed: 0.72, green: 0.32, blue: 0.02, alpha: 1)
    )
    /// 徽章里的 ✓ / ! 符号。固定为白色，不跟系统强调色走（强调色为黄 / 橙 / 绿时 `onAccent` 会变成深墨）。
    static let agentBadgeSymbol = Color(nsColor: .white)

    static func agentSignalColor(_ state: AgentWorkState) -> Color {
        switch state {
        case .working: return agentWorking
        case .waiting: return agentWaiting
        case .justFinished: return agentFinished
        case .idle: return .secondary
        }
    }

    /// 状态徽章（完成 / 等待审批）的底色。
    static func agentBadgeFill(_ state: AgentWorkState) -> Color {
        switch state {
        case .waiting: return agentWaitingBadgeFill
        case .justFinished, .working, .idle: return agentFinishedBadgeFill
        }
    }

    /// 普通应用的「运行中」小圆点：两种外观下都是柔和的低对比中性灰（相对停靠栏底色约 2 ~ 2.6 : 1）。
    /// 彩色只留给 Agent 状态徽章（完成的绿、等待审批的橙），普通运行态不去抢注意力。
    /// 深色外观下尤其不能调亮：实测灰色亮度 0.72 时对比度会到 5 : 1，比图标角上的状态徽章还显眼。
    static let appRunningDot = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0.60, green: 0.60, blue: 0.63, alpha: 0.50)
            : NSColor(srgbRed: 0.46, green: 0.46, blue: 0.49, alpha: 0.62)
    })

    /// 未读 Agent 邮件角标的红底。比 `statusRed` 的深色变体再深一档：深色外观下系统红偏亮，
    /// 白字对比度不到 3 : 1；这里两种外观下都在 5 : 1 以上。
    static let unreadBadgeFill = statusColor(
        lightHex: 0xC81E1E,
        dark: NSColor(srgbRed: 0.80, green: 0.16, blue: 0.16, alpha: 1)
    )
    /// 红色角标上的数字。不用 `onAccent`：它跟的是系统强调色，强调色为黄 / 橙 / 绿时会变成深墨，放到红底上读不清。
    static let unreadBadgeText = Color(nsColor: .white)

    private static func statusColor(lightHex: UInt32, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            guard !isDark else { return dark }
            return NSColor(
                srgbRed: CGFloat((lightHex >> 16) & 0xFF) / 255,
                green: CGFloat((lightHex >> 8) & 0xFF) / 255,
                blue: CGFloat(lightHex & 0xFF) / 255,
                alpha: 1
            )
        })
    }

    /// 纯色强调填充（⌥N 徽标、「收拢」等主操作按钮、选中的排序分段），其上文字使用 `onAccent`。
    /// 深色外观下按 `darkOpacity` 与深色表面叠色（保持既有观感）；浅色外观下完全不透明——
    /// 半透明强调色叠在浅色表面上会被冲淡，白字对比度会从 ~4:1 掉到 ~2.8:1。
    static func accentFill(_ darkOpacity: Double) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return isDark
                ? NSColor.controlAccentColor.withAlphaComponent(CGFloat(darkOpacity))
                : NSColor.controlAccentColor
        })
    }

    /// 纯色强调填充上的前景色。常规强调色（蓝 / 紫 / 粉 / 红 / 石墨）下为白色；
    /// 偏亮的强调色（黄 / 橙 / 绿）下自动换成近黑色，避免出现白字黄底这类低对比度组合。
    /// 通过 dynamic provider 在绘制时按「当前外观 + 当前强调色」解析：运行期切换系统强调色后，
    /// 即使视图没有重新求值（例如已存在的 ACP 消息气泡，其输入未变因而不会刷新 body），也能立即跟上。
    static let onAccent = Color(nsColor: NSColor(name: nil) { appearance in
        var luminance: CGFloat = 0
        appearance.performAsCurrentDrawingAppearance {
            guard let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) else { return }
            func linear(_ channel: CGFloat) -> CGFloat {
                channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
            }
            luminance = 0.2126 * linear(accent.redComponent)
                + 0.7152 * linear(accent.greenComponent)
                + 0.0722 * linear(accent.blueComponent)
        }
        return luminance > 0.35 ? NSColor(white: 0.08, alpha: 1) : NSColor.white
    })

    /// 与正文相反的「反向墨色」：深色外观下为黑、浅色外观下为白。
    /// 用于状态点描边、工作台顶栏 / 输入区这类需要与正文形成明暗反差的薄层。
    static func contrastInk(_ opacity: Double) -> Color {
        Color(nsColor: .textBackgroundColor).opacity(opacity)
    }

    /// 投影专用色：两种外观下都保持黑色（`Color.primary` 在深色外观下会变成白色光晕）。
    static func shadowInk(_ opacity: Double) -> Color {
        Color(nsColor: .shadowColor).opacity(opacity)
    }

    // MARK: 执行图（看板右栏的 Live Execution Graph）
    //
    // 执行图的画布在浅色 / 深色外观下都是暗色点阵，所以这一组颜色不跟外观走，固定取在暗底上读得清的值。
    // 浅色外观下的 statusGreen / Orange / Red 是为浅底调的深色，放到暗底上发闷，不能直接拿来用。

    /// 点阵画布的底色和点。
    static let graphCanvas = Color(nsColor: NSColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 1))
    static let graphCanvasDot = Color(nsColor: .white).opacity(0.09)
    /// 节点卡片：底、描边、文字、负责人胶囊。
    static let graphNodeFill = Color(nsColor: NSColor(srgbRed: 0.17, green: 0.19, blue: 0.23, alpha: 1))
    static let graphNodeBorder = Color(nsColor: .white).opacity(0.14)
    static let graphNodeTitle = Color(nsColor: .white).opacity(0.92)
    static let graphNodeSecondary = Color(nsColor: .white).opacity(0.58)
    static let graphRoleCapsule = Color(nsColor: .white).opacity(0.10)
    /// 三种线：阶段推进、拆出子任务、等上游。
    static let graphEdgeTransition = Color(nsColor: .white).opacity(0.34)
    static let graphEdgeSpawn = Color(nsColor: .white).opacity(0.48)
    static let graphEdgeDependsOn = Color(nsColor: NSColor(srgbRed: 0.45, green: 0.78, blue: 1.0, alpha: 1))
    /// 节点状态。在等上游的用淡紫，不和打回的琥珀色撞。
    static let graphRunning = Color.accentColor
    static let graphCompleted = Color(nsColor: NSColor(srgbRed: 0.40, green: 0.82, blue: 0.52, alpha: 1))
    static let graphWaiting = Color(nsColor: NSColor(srgbRed: 0.74, green: 0.64, blue: 1.0, alpha: 1))
    static let graphNeedsHuman = Color(nsColor: NSColor(srgbRed: 1.0, green: 0.47, blue: 0.44, alpha: 1))
    static let graphCancelled = Color(nsColor: .white).opacity(0.45)
    /// 打回：返回线和节点顶上的 retry 回环，琥珀色。
    static let graphRetry = Color(nsColor: NSColor(srgbRed: 1.0, green: 0.72, blue: 0.20, alpha: 1))
    /// 画布上的小字（retry 回环的标注、同一条线走过几次）和空状态文字。
    static let graphEdgeLabel = Color(nsColor: .white).opacity(0.66)
    static let graphEmptyText = Color(nsColor: .white).opacity(0.45)

    static func graphEdge(_ kind: TaskGraphEdgeKind) -> Color {
        switch kind {
        case .spawn: return graphEdgeSpawn
        case .dependsOn: return graphEdgeDependsOn
        case .transition: return graphEdgeTransition
        }
    }

    static func graphStatus(_ status: TaskGraphNodeStatus) -> Color {
        switch status {
        case .running: return graphRunning
        case .completed: return graphCompleted
        case .waiting: return graphWaiting
        case .needsHuman: return graphNeedsHuman
        case .cancelled: return graphCancelled
        }
    }
}
