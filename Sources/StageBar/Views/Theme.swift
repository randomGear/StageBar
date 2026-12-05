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
}
