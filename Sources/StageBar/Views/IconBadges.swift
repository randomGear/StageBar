import SwiftUI

// MARK: - 槽位序号

/// 三种行视图通过环境读取「要不要显示槽位序号、每个应用的序号是多少」，不用再给构造函数加参数。
/// 序号是快捷键槽位号（`⌥N` 的 N）；全局快捷键关闭时整体不显示。数字本身的画法见 `StageAppIconBadge.swift`。
struct SlotNumberBadgeContext {
    var isEnabled = false
    var numbers: [String: Int] = [:]

    static let off = SlotNumberBadgeContext()

    func number(for bundleID: String) -> Int? {
        isEnabled ? numbers[bundleID] : nil
    }
}

private struct SlotNumberBadgeContextKey: EnvironmentKey {
    static let defaultValue = SlotNumberBadgeContext.off
}

extension EnvironmentValues {
    var slotNumberBadge: SlotNumberBadgeContext {
        get { self[SlotNumberBadgeContextKey.self] }
        set { self[SlotNumberBadgeContextKey.self] = newValue }
    }
}

// MARK: - 快速切换预览态的高亮

private struct QuickSwitchTargetKey: EnvironmentKey {
    /// 预览态里正在高亮的应用（Bundle ID）；不在预览态时为 nil。
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var quickSwitchTargetID: String? {
        get { self[QuickSwitchTargetKey.self] }
        set { self[QuickSwitchTargetKey.self] = newValue }
    }
}

/// 预览态的提示条，例如「松开 ⇧⌥ 切换到「ZCode」 · Esc 取消」。只有一行：放得下多宽由盖住的那块区域决定。
struct QuickSwitchHintPill: View {
    let text: String
    /// 更小的字号与内边距（48pt 高的横向条、58pt 宽的竖条）。
    var compact = false
    /// 撑满被盖住的那块区域（横向条里整组设置按钮的位置），放不下的应用名会省略。
    var expands = false

    var body: some View {
        Text(text)
            .lineLimit(1)
            .truncationMode(.tail)
            .font(.system(size: compact ? 8.5 : 10, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, compact ? 4 : 7)
            .padding(.vertical, compact ? 3 : 4.5)
            // 必须在底色之前撑开：底色跟的是这一层的尺寸，写在外面只会撑大布局、撑不大底色
            .frame(maxWidth: expands ? .infinity : nil, maxHeight: expands ? .infinity : nil)
            .background {
                // 与停靠栏同一种材质，再叠一层强调色：它盖在按钮 / 图标上，半透明底会让下面的东西透出来
                ZStack {
                    VisualEffectBackground(material: .hudWindow, lightMaterial: .menu)
                    Color.accentColor.opacity(0.16)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .accessibilityLabel(text)
    }
}
