import SwiftUI

// MARK: - 应用图标的三个固定角落
//
// 三条受管应用行视图（精简侧栏的 Tile、顶部 / 底部横条的 Chip、展开态的卡片）共用：
// - 左下角：透明的槽位序号 1~9（全局快捷键开启且应用在 1~9 槽位内时才显示；由行视图摆在容器角落）；
// - 右上角：未读 Agent 邮件红角标（仅有未读时显示）；
// - 右下角：普通运行态的灰点，或 Agent 的「完成 ✓」「等待审批 !」徽章（工作中不画点，见 `AgentWorkStateDecoration`）。
// 三样东西各占一个角：数字不再像未读提示，未读数也不再挤在标题行里。

/// 图标本体 + 右上角未读邮件角标 + 右下角状态灯。
struct StageAppIconBadgeView: View {
    @Environment(\.agentSignalContext) private var agentSignals

    let bundleID: String
    let icon: NSImage
    var size: CGFloat = 28
    var isRunning: Bool
    var unreadMailCount: Int = 0
    var statusDotDiameter: CGFloat = 7
    /// 未读角标探出图标外框多少（占角标自身宽 / 高的比例）。纵向 0.5 = 中心正好落在图标框的上缘上，
    /// 一半压在图标的透明留白里、一半探到上面。横向精简形态也是 0.5（中心落在图标框右上角上）；
    /// 展开形态的图标右边紧跟着标题，横向只探出 0.15，再宽的角标也压不到标题的第一个字。
    var unreadBadgeProtrusion: CGSize = CGSize(width: 0.5, height: 0.5)

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .opacity(isRunning ? 1.0 : 0.55)
                .overlay(alignment: .topTrailing) {
                    // 用对齐参考线而不是 offset：角标有一到三位，宽度不固定。
                    // 它不占布局尺寸；行视图的底色自己带圆角，不再整体 clipShape，否则探出去的一角会被切掉。
                    // 参考线必须挂在 `Group` 上：直接写在 `if` 里的视图，参考线会被外层的条件包装吞掉，
                    // 角标整个退回图标框内（实测右缘与图标框右缘重合）。
                    Group {
                        if unreadMailCount > 0 {
                            UnreadMailBadge(count: unreadMailCount)
                        }
                    }
                    .alignmentGuide(.trailing) { $0.width * (1 - unreadBadgeProtrusion.width) }
                    .alignmentGuide(.top) { $0.height * unreadBadgeProtrusion.height }
                }

            AppStatusDot(
                signal: agentSignals.signal(for: bundleID),
                isRunning: isRunning,
                diameter: statusDotDiameter
            )
        }
    }
}

/// 未读 Agent 邮件角标：红底、浅色粗体数字，超过 99 显示 99+。
struct UnreadMailBadge: View {
    let count: Int

    private var text: String { count > 99 ? "99+" : "\(count)" }

    var body: some View {
        Text(text)
            .font(.system(size: 8.5, weight: .bold, design: .rounded).monospacedDigit())
            .foregroundStyle(Color.unreadBadgeText)
            .padding(.horizontal, text.count > 1 ? 3.5 : 0)
            .frame(minWidth: 11, minHeight: 11)
            .background(Capsule().fill(Color.unreadBadgeFill))
            // 极细的反色描边：角标探到图标外面，压在深浅不一的行底色上都收得住边
            .overlay(Capsule().strokeBorder(Color.contrastInk(0.45), lineWidth: 0.6))
            .fixedSize()
            .accessibilityLabel("\(count) 条待处理的协作动态")
    }
}

/// 左下角的槽位序号：透明底，只用次要文字色，不加底框、胶囊与描边。
struct StageSlotNumberLabel: View {
    let number: Int

    var body: some View {
        Text("\(number)")
            .font(.system(size: 9, weight: .medium, design: .rounded).monospacedDigit())
            .foregroundStyle(Color.secondary.opacity(0.85))
            .fixedSize()
            .accessibilityLabel("槽位 \(number)")
    }
}

extension View {
    /// 在容器左下角（内边距之内）放槽位序号；`number` 为 nil 时什么都不画。
    func stageSlotNumber(_ number: Int?, inset: CGFloat = 3) -> some View {
        overlay(alignment: .bottomLeading) {
            if let number {
                StageSlotNumberLabel(number: number)
                    .padding(inset)
            }
        }
    }
}
