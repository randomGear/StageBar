import SwiftUI

// MARK: - 应用图标的三个固定角落
//
// 所有停靠栏应用统一按纯净默认 App 展示：
// - 左下角：透明的槽位序号 1~9（全局快捷键开启且应用在 1~9 槽位内时才显示）；
// - 右上角：Owner 待收件红角标（仅被识别为某项目 Owner App 且有未收件消息时显示）；
// - 右下角：普通运行态的中性灰点。

struct StageAppIconBadgeView: View {
    let bundleID: String
    let icon: NSImage
    var size: CGFloat = 28
    var isRunning: Bool
    var unreadMailCount: Int = 0
    var statusDotDiameter: CGFloat = 7
    var unreadBadgeProtrusion: CGSize = CGSize(width: 0.5, height: 0.5)

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .opacity(isRunning ? 1.0 : 0.55)
                .overlay(alignment: .topTrailing) {
                    Group {
                        if unreadMailCount > 0 {
                            UnreadMailBadge(count: unreadMailCount)
                        }
                    }
                    .alignmentGuide(.trailing) { $0.width * (1 - unreadBadgeProtrusion.width) }
                    .alignmentGuide(.top) { $0.height * unreadBadgeProtrusion.height }
                }

            if isRunning {
                Circle()
                    .fill(Color.appRunningDot)
                    .frame(width: statusDotDiameter, height: statusDotDiameter)
                    .overlay(Circle().stroke(Color.contrastInk(0.55), lineWidth: 0.8))
            }
        }
    }
}

/// 未读 Owner 收件角标：红底、浅色粗体数字，超过 99 显示 99+。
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
            .overlay(Capsule().strokeBorder(Color.contrastInk(0.45), lineWidth: 0.6))
            .fixedSize()
            .accessibilityLabel("\(count) 条待收件协作动态")
    }
}

/// 左下角的槽位序号：透明底，只用次要文字色。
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
    func stageSlotNumber(_ number: Int?, inset: CGFloat = 3) -> some View {
        overlay(alignment: .bottomLeading) {
            if let number {
                StageSlotNumberLabel(number: number)
                    .padding(inset)
            }
        }
    }
}
