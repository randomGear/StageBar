import AppKit
import SwiftUI

// MARK: - 侧边栏各行读取信号用的上下文

/// 由 `MonitorPanelView` 通过环境注入。侧边栏三种行视图的构造函数都有几十个参数，
/// 状态灯不该再给每一个都加一组参数。
struct AgentSignalContext {
    /// 各应用当前的状态；`idle` 不在其中。
    var signals: [String: AgentSignalSnapshot] = [:]
    /// 已经启用 Hook 上报的 Bundle ID。
    var hookEnabledBundleIDs: Set<String> = []
    /// Gemini 的只读窗口探测开关。
    var geminiAXEnabled = false
    /// 打开偏好设置并定位到「Agent 信号」页。
    var openSettings: () -> Void = {}

    static let empty = AgentSignalContext()

    func signal(for bundleID: String) -> AgentSignalSnapshot? {
        signals[bundleID]
    }

    /// 受支持、但还没有任何信号来源的应用：右键菜单里给它一个「开启工作状态灯…」。
    func enableAction(for bundleID: String) -> (() -> Void)? {
        guard let kind = SupportedAgentKind.matching(bundleID: bundleID) else { return nil }
        if hookEnabledBundleIDs.contains(bundleID) { return nil }
        if kind.supportsAXObserving, geminiAXEnabled { return nil }
        return openSettings
    }
}

private struct AgentSignalContextKey: EnvironmentKey {
    static let defaultValue = AgentSignalContext.empty
}

extension EnvironmentValues {
    var agentSignalContext: AgentSignalContext {
        get { self[AgentSignalContextKey.self] }
        set { self[AgentSignalContextKey.self] = newValue }
    }
}

// MARK: - 状态徽章与小尺寸指示
//
// 三种状态各有一套固定的视觉语法，全应用一致：
// - 工作中：低噪。图标角上不画任何点，只在容器底边有一条灰色流光（见 `AgentWorkStateDecoration`）；
//   小尺寸处（胶囊、气泡）是三点「输入中」。
// - 刚刚完成：绿色圆徽章 + 白色 ✓，容器底边一条常亮绿线。
// - 等待确认：橙色圆徽章 + 白色 !（比完成态略大），容器带暖橙薄底与呼吸竖条。它比完成态更醒目。
// 系统「减弱动态效果」开启时全部静止，只靠形状和颜色区分。

/// 「完成 ✓」「等待审批 !」的圆形徽章：语义色实心圆 + 白色粗体符号 + 一圈反色细描边。
struct AgentSymbolBadge: View {
    let symbol: String
    let fill: Color
    var diameter: CGFloat = 12.5
    /// 描边宽度：图标角上的徽章靠它从图标里收出边来；胶囊 / 气泡里的迷你版细一点。
    var strokeWidth: CGFloat = 0.9

    var body: some View {
        ZStack {
            Circle().fill(fill)
            Image(systemName: symbol)
                .font(.system(size: diameter * 0.56, weight: .bold))
                .foregroundStyle(Color.agentBadgeSymbol)
        }
        .frame(width: diameter, height: diameter)
        .overlay(Circle().strokeBorder(Color.contrastInk(0.9), lineWidth: strokeWidth))
        .fixedSize()
    }
}

/// 仅供离线自测：强制按「减弱动态效果」（或按正常动态）渲染。真机上这个开关在系统设置里，探针进程改不了它。
nonisolated(unsafe) var agentMotionOverrideIsReduced: Bool?

/// 系统「减弱动态效果」是否开启：SwiftUI 的环境值与 AppKit 的查询都看，设置变化时环境值会触发重新求值。
@MainActor
func agentMotionIsReduced(_ environmentValue: Bool) -> Bool {
    if let override = agentMotionOverrideIsReduced { return override }
    return environmentValue || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
}

/// 图标右下角的状态徽章：进入时轻快地弹入；减弱动态效果时直接出现。
/// 只动缩放、不动透明度：动画万一被系统高负载卡住，徽章也只是小一圈，不会留下一片看不见的空白。
struct AgentStateBadge: View {
    let state: AgentWorkState
    var diameter: CGFloat = 12.5

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var hasAppeared = false

    private var symbol: String {
        state == .waiting ? "exclamationmark" : "checkmark"
    }

    var body: some View {
        AgentSymbolBadge(symbol: symbol, fill: Color.agentBadgeFill(state), diameter: diameter)
            .scaleEffect(hasAppeared || agentMotionIsReduced(systemReduceMotion) ? 1 : 0.4)
            .onAppear {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.58)) {
                    hasAppeared = true
                }
            }
            .accessibilityLabel("Agent 状态：\(state.label)")
    }
}

/// 「输入中」三点：灰色小点依次起伏。减弱动态效果时是静止的三点。
struct AgentTypingDots: View {
    var diameter: CGFloat = 2.8

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var isWaving = false

    var body: some View {
        let animates = !agentMotionIsReduced(systemReduceMotion)
        HStack(spacing: 1.5) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.agentWorking)
                    .frame(width: diameter, height: diameter)
                    .scaleEffect(animates && isWaving ? 1 : 0.8)
                    .opacity(animates ? (isWaving ? 1 : 0.45) : 0.85)
                    .animation(
                        animates ? .easeInOut(duration: 0.42).repeatForever(autoreverses: true).delay(Double(index) * 0.14) : nil,
                        value: isWaving
                    )
            }
        }
        .onAppear { restart() }
        .onChange(of: systemReduceMotion) { _, _ in restart() }
    }

    @MainActor
    private func restart() {
        // 先无动画地复位：上一轮还在跑的重复动画不会接着驱动画面
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) { isWaving = false }
        guard !agentMotionIsReduced(systemReduceMotion) else { return }
        // 隔一拍再起跳：复位和起跳挤在同一次布局里的话，重复动画会从复位前的状态接着跑
        DispatchQueue.main.async { isWaving = true }
    }
}

/// 胶囊、气泡里的小尺寸状态指示：工作中 = 三点「输入中」，刚刚完成 = 迷你 ✓，等待确认 = 迷你 !。
/// 高度固定，状态切换时旁边的那一行文字不会上下跳。
struct AgentWorkStateMark: View {
    let state: AgentWorkState
    var symbolDiameter: CGFloat = 9.5

    var body: some View {
        Group {
            switch state {
            case .working:
                AgentTypingDots()
            case .justFinished, .waiting:
                AgentSymbolBadge(
                    symbol: state == .waiting ? "exclamationmark" : "checkmark",
                    fill: Color.agentBadgeFill(state),
                    diameter: symbolDiameter,
                    strokeWidth: 0.7
                )
            case .idle:
                Circle()
                    .fill(Color.secondary.opacity(0.5))
                    .frame(width: 6, height: 6)
            }
        }
        .frame(height: 10)
    }
}

/// 侧边栏图标角上的状态徽章。彩色只属于 Agent 信号：
/// 「刚刚完成」「等待确认」是带符号的圆徽章（分别停留 20 秒 / 直到用户处理）；「工作中」这里什么都不画，
/// 视觉收口到容器底边的流光；没有信号时，正在运行的应用是一个静态的中性灰点，未启动的应用不显示任何圆点。
struct AppStatusDot: View {
    let signal: AgentSignalSnapshot?
    var isRunning = false
    var diameter: CGFloat = 7

    var body: some View {
        // 右下对齐：普通运行态的灰点和改动前落在同一个位置，只有徽章会探出图标右下角 2pt
        ZStack(alignment: .bottomTrailing) {
            switch signal?.state {
            case .justFinished:
                AgentStateBadge(state: .justFinished, diameter: 12.5)
                    .offset(x: 2, y: 2)
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            case .waiting:
                // 比完成态大 0.5pt：等待审批的视觉权重要压过完成
                AgentStateBadge(state: .waiting, diameter: 13)
                    .offset(x: 2, y: 2)
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            case .working, .idle, .none:
                if signal == nil, isRunning {
                    Circle()
                        .fill(Color.appRunningDot)
                        .frame(width: diameter, height: diameter)
                        .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
                        .transition(.opacity)
                }
            }
        }
        .animation(.easeInOut(duration: 0.3), value: signal?.state)
        .animation(.easeInOut(duration: 0.3), value: isRunning)
    }
}

/// 展开态卡片标题旁的状态胶囊：「⋯ 工作中」「✓ 刚刚完成」「! 等待确认」。
struct AgentStatePill: View {
    let state: AgentWorkState

    var body: some View {
        HStack(spacing: 4) {
            AgentWorkStateMark(state: state)
            Text(state.label)
                .font(.system(size: 9.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(Color.agentSignalColor(state))
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(Color.agentSignalColor(state).opacity(0.16))
        .clipShape(Capsule())
        .accessibilityLabel("Agent 状态：\(state.label)")
    }
}
