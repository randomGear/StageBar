import AppKit
import Combine
import SwiftUI

/// 高内存小人浮窗的尺寸与贴边定位计算（纯函数，便于测试与四向停靠保持一致）。
enum MemoryAlertMetrics {
    static let size = NSSize(width: 344, height: 124)
    static let edgeGap: CGFloat = 10
    static let screenMargin: CGFloat = 12

    static func panelFrame(
        dock: DockPosition,
        hudFrame: NSRect?,
        visible: NSRect
    ) -> NSRect {
        let w = size.width
        let h = size.height
        let x: CGFloat
        let y: CGFloat

        switch dock {
        case .left:
            let anchorX = (hudFrame?.maxX ?? visible.minX) + edgeGap
            x = min(anchorX, visible.maxX - w - screenMargin)
            y = visible.minY + 24
        case .right:
            let anchorX = (hudFrame?.minX ?? visible.maxX) - edgeGap - w
            x = max(visible.minX + screenMargin, anchorX)
            y = visible.minY + 24
        case .top:
            x = visible.maxX - w - 18
            let anchorY = (hudFrame?.minY ?? visible.maxY) - edgeGap - h
            y = max(visible.minY + screenMargin, anchorY)
        case .bottom:
            x = visible.maxX - w - 18
            let anchorY = (hudFrame?.maxY ?? visible.minY) + edgeGap
            y = min(visible.maxY - h - screenMargin, anchorY)
        case .popover:
            x = visible.maxX - w - 18
            y = visible.maxY - h - 18
        }

        let clampedX = min(max(x, visible.minX + screenMargin), visible.maxX - w - screenMargin)
        let clampedY = min(max(y, visible.minY + screenMargin), visible.maxY - h - screenMargin)
        return NSRect(x: clampedX.rounded(), y: clampedY.rounded(), width: w, height: h)
    }
}

/// 高内存小人提醒浮窗：展示专属的「举重扛 RAM 块」双帧抖动小人，支持一键礼貌重启减负或稍后提醒。
struct MemoryAlertCardView: View {
    let alert: MemoryAlertInfo
    let onRestart: () -> Void
    let onSnooze: () -> Void
    let onDismiss: () -> Void

    @State private var isSquishedFrame = false

    private let frameTimer = Timer.publish(every: 0.44, on: .main, in: .common).autoconnect()

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            StrainingRAMMascotView(isSquished: isSquishedFrame && !reduceMotion)
                .frame(width: 72, height: 72)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(nsImage: alert.icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 16, height: 16)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                    Text(alert.appName)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(alert.formattedMemory)
                        .font(.system(size: 10.5, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Color.statusRed)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.statusRed.opacity(0.14))
                        .clipShape(Capsule())

                    Spacer(minLength: 2)

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .background(Color.primary.opacity(0.06))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                }

                Text(alert.isPreview
                     ? "预览效果：内存超过 \(String(format: "%.1f", alert.thresholdGB)) GB 时小人会来求救！"
                     : "快扛不住啦！已超过 \(String(format: "%.1f", alert.thresholdGB)) GB，礼貌重启可快速减负")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 7) {
                    Button(action: onRestart) {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10, weight: .semibold))
                            Text(alert.isPreview ? "模拟减负" : "一键礼貌重启")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(Color.onAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.accentFill(0.92))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button(action: onSnooze) {
                        Text("30分钟后再说")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.primary.opacity(0.07))
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .frame(width: MemoryAlertMetrics.size.width, height: MemoryAlertMetrics.size.height)
        .background(
            VisualEffectBackground(material: .popover, blendingMode: .behindWindow)
        )
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.statusRed.opacity(0.45), lineWidth: 1.1)
        )
        .shadow(color: Color.shadowInk(0.32), radius: 14, x: 0, y: 6)
        .onReceive(frameTimer) { _ in
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.14)) {
                isSquishedFrame.toggle()
            }
        }
    }
}

/// 加载并播放 `MascotHeavy1.png` ↔ `MascotHeavy2.png` 扛重物抖动小人。
private struct StrainingRAMMascotView: View {
    let isSquished: Bool

    private static let frame1: NSImage? = loadMascot("MascotHeavy1")
    private static let frame2: NSImage? = loadMascot("MascotHeavy2")

    private static func loadMascot(_ name: String) -> NSImage? {
        if let url = Bundle.main.url(forResource: name, withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        return nil
    }

    var body: some View {
        let image = isSquished ? (Self.frame2 ?? Self.frame1) : (Self.frame1 ?? Self.frame2)
        if let image {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .offset(x: isSquished ? 1.2 : -1.2, y: isSquished ? 1.5 : 0)
        } else {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 32))
                .foregroundStyle(Color.statusRed)
        }
    }
}
