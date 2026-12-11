import SwiftUI

// MARK: - Agent 工作状态的容器级装饰
//
// 三种受管应用行视图（横条里的芯片、精简侧栏的格子、展开态的卡片）把它放进各自的底色层，
// 顺序在「前台强调」之下、内容之上之外——也就是所有内容（图标、未读角标、槽位序号）的下面：
// - 工作中：底边内侧一条 2pt 的灰色流光跑马灯（低噪，代替原来的蓝色圆点）；
// - 刚刚完成：整格一层翠绿薄底 + 底边一条常亮绿线，不在前台时再加一圈绿描边；
// - 等待确认：整格一层暖橙薄底 + 呼吸的橙色竖条，不在前台时再加一圈橙描边。
// 因为画在内容之下，探出图标外缘的未读角标和左下角的槽位序号都不会被压到。
// 系统「减弱动态效果」开启时流光与呼吸都静止，只靠形状和颜色区分。

/// 放进行底色层里的那一张装饰。
struct AgentWorkStateDecoration: View {
    /// `nil` = 没有信号（只有普通运行态的灰点）。
    let state: AgentWorkState?
    /// 在前台时行自己有强调色的填充与描边：状态的描边让位，底边被强调条占着的那条边也让位。
    let isFrontmost: Bool
    let cornerRadius: CGFloat
    /// 等待确认的呼吸竖条放哪一侧。
    let pulseEdge: HorizontalEdge
    /// 呼吸竖条顶对齐时离容器顶边的距离；`nil` = 在容器里垂直居中。
    /// 精简形态的左下角有槽位序号：竖条要贴着图标顶端走、长度封顶，居中的话下端会撞上序号。
    var pulseTopInset: CGFloat?
    /// 顶对齐时竖条的长度（居中时按容器高度自适应）。
    var pulseHeight: CGFloat = 18
    /// 工作中的流光、完成态的绿线贴哪条边。
    let lineEdge: VerticalEdge

    var body: some View {
        ZStack {
            tint
            switch state {
            case .working:
                AgentMarqueeBar(edge: lineEdge)
            case .justFinished:
                stateLine(color: Color.agentFinished)
                stateBorder(color: Color.agentFinished, opacity: 0.6, lineWidth: 1.1)
            case .waiting:
                pulseBar
                stateBorder(color: Color.agentWaiting, opacity: 0.85, lineWidth: 1.2)
            case .idle, .none:
                EmptyView()
            }
        }
        // 流光与竖条贴着容器边缘走，按容器的圆角裁一下，两头不会戳出圆角外
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .animation(.easeInOut(duration: 0.25), value: state)
        .accessibilityHidden(true)
    }

    /// 整格薄底：完成约 0.12、等待确认约 0.16。
    private var tint: Color {
        switch state {
        case .justFinished: Color.agentFinished.opacity(0.12)
        case .waiting: Color.agentWaiting.opacity(0.16)
        case .working, .idle, .none: Color.clear
        }
    }

    @ViewBuilder
    private var pulseBar: some View {
        if let pulseTopInset {
            WaitingPulseBar(fixedHeight: pulseHeight)
                .padding(.top, pulseTopInset)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(pulseEdge == .leading ? .leading : .trailing, 2)
                .frame(maxWidth: .infinity, alignment: pulseEdge == .leading ? .leading : .trailing)
        } else {
            WaitingPulseBar()
                .padding(pulseEdge == .leading ? .leading : .trailing, 2)
                .frame(maxWidth: .infinity, alignment: pulseEdge == .leading ? .leading : .trailing)
        }
    }

    @ViewBuilder
    private func stateLine(color: Color) -> some View {
        VStack(spacing: 0) {
            if lineEdge == .top {
                Capsule().fill(color).frame(height: 2).padding(.horizontal, 6).padding(.top, 1)
            }
            Spacer(minLength: 0)
            if lineEdge == .bottom {
                Capsule().fill(color).frame(height: 2).padding(.horizontal, 6).padding(.bottom, 1)
            }
        }
    }

    @ViewBuilder
    private func stateBorder(color: Color, opacity: Double, lineWidth: CGFloat) -> some View {
        if !isFrontmost {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(color.opacity(opacity), lineWidth: lineWidth)
        }
    }
}

/// 底边内侧的灰色流光：低透明灰轨 + 一段圆角高亮从左向右循环平扫。
/// 减弱动态效果时是一段静止的半透明灰条。
struct AgentMarqueeBar: View {
    let edge: VerticalEdge

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var isSweeping = false

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let trackWidth = max(0, width - 12)
            let segmentWidth = max(10, trackWidth * 0.34)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.agentWorking.opacity(0.16))
                if agentMotionIsReduced(systemReduceMotion) {
                    Capsule()
                        .fill(Color.agentWorking.opacity(0.45))
                        .frame(width: segmentWidth)
                } else {
                    Capsule()
                        .fill(Color.agentWorking.opacity(0.85))
                        .frame(width: segmentWidth)
                        .offset(x: isSweeping ? trackWidth - segmentWidth : 0)
                        .animation(.linear(duration: 1.6).repeatForever(autoreverses: false), value: isSweeping)
                }
            }
            .frame(width: trackWidth, height: 2)
            .frame(width: width, height: proxy.size.height, alignment: edge == .bottom ? .bottom : .top)
            .padding(edge == .bottom ? .bottom : .top, 1)
        }
        .onAppear { restart() }
        .onChange(of: systemReduceMotion) { _, _ in restart() }
    }

    @MainActor
    private func restart() {
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) { isSweeping = false }
        guard !agentMotionIsReduced(systemReduceMotion) else { return }
        // 隔一拍再起跳：复位和起跳挤在同一次布局里的话，重复动画会从复位前的状态接着跑
        DispatchQueue.main.async { isSweeping = true }
    }
}

/// 等待确认的呼吸竖条：3pt 宽，贴着容器一侧，高约为容器的一半（18 ~ 30pt）；
/// 传了 `fixedHeight` 就用固定长度（精简形态里避开左下角的槽位序号）。
/// 减弱动态效果时常亮不闪。
struct WaitingPulseBar: View {
    var fixedHeight: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var isBreathing = false

    var body: some View {
        Group {
            if let fixedHeight {
                capsule(height: fixedHeight)
            } else {
                // 撑满容器高度，竖条在里面垂直居中
                GeometryReader { proxy in
                    capsule(height: min(30, max(18, proxy.size.height * 0.55)))
                        .frame(width: 3, height: proxy.size.height)
                }
                .frame(width: 3)
            }
        }
        .onAppear { restart() }
        .onChange(of: systemReduceMotion) { _, _ in restart() }
    }

    @ViewBuilder
    private func capsule(height: CGFloat) -> some View {
        // 减弱动态效果：常亮、全长。不能再套缩放与透明度 —— `isBreathing` 起不来，会永远停在起始那一帧（半透明、缩到 62%）
        if agentMotionIsReduced(systemReduceMotion) {
            Capsule()
                .fill(Color.agentWaiting)
                .frame(width: 3, height: height)
        } else {
            Capsule()
                .fill(Color.agentWaiting)
                .frame(width: 3, height: height)
                .scaleEffect(y: isBreathing ? 1 : 0.62, anchor: .center)
                .opacity(isBreathing ? 1 : 0.55)
                .animation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: isBreathing)
        }
    }

    @MainActor
    private func restart() {
        var reset = Transaction()
        reset.disablesAnimations = true
        withTransaction(reset) { isBreathing = false }
        guard !agentMotionIsReduced(systemReduceMotion) else { return }
        DispatchQueue.main.async { isBreathing = true }
    }
}
