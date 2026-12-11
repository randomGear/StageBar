import SwiftUI

// MARK: - 执行图画布（看板右栏的 Live Execution Graph）
//
// 节点和线的位置全由 `TaskGraphLayout.compute`（纯函数，离线可测）定，这里只负责画：
// 点阵和线用 Canvas，节点是原生卡片（能点、有无障碍标签）。配色全在 Theme.swift 的 graph* 一组。

struct TaskExecutionGraphView: View {
    let graph: TaskExecutionGraph
    let selectedNodeID: String?
    /// 节点和线的位置，由 `TaskGraphLayout.compute`（纯函数，离线可测）在读库时算好传进来：这里只负责画。
    let layout: TaskGraphLayout
    /// 点节点：传出它的 id；再点一次已经选中的节点传出 nil（取消选中，活动流回到全部）。
    let onSelectNode: (String?) -> Void

    var body: some View {
        GeometryReader { proxy in
            let scale = TaskGraphViewport.fitScale(
                contentWidth: layout.contentSize.width, viewportWidth: proxy.size.width
            )
            let content = CGSize(width: layout.contentSize.width * scale, height: layout.contentSize.height * scale)
            let canvas = TaskGraphViewport.canvasSize(content: content, viewport: proxy.size)
            let offset = TaskGraphViewport.offset(content: content, canvas: canvas)
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        CollabPerf.time(.graphCanvasDraw) {
                            TaskGraphPainter.draw(
                                &context, size: canvas, layout: layout, graph: graph,
                                scale: scale, offset: offset, selectedNodeID: selectedNodeID
                            )
                        }
                    }
                    .frame(width: canvas.width, height: canvas.height)
                    ForEach(graph.nodes) { node in
                        if let frame = layout.frame(of: node.id) {
                            nodeCard(node, frame: frame, scale: scale, offset: offset)
                        }
                    }
                }
                // 画布不小于视口，所以视口永远被点阵铺满；内容比视口小时居中
                .frame(width: canvas.width, height: canvas.height)
            }
        }
        .background(Color.graphCanvas)
    }

    /// 卡片先按原尺寸摆好，再绕左上角缩小，所以「位置」要落在缩小后的那个矩形的中心上：
    /// 直接拿 `frame.midX * scale` 当中心，缩放不是 1 时卡片会往左上偏，和按同样比例画出来的线对不上。
    private func nodeCard(_ node: TaskGraphNode, frame: CGRect, scale: CGFloat, offset: CGPoint) -> some View {
        let isSelected = node.id == selectedNodeID
        let scaledOrigin = CGPoint(x: frame.minX * scale + offset.x, y: frame.minY * scale + offset.y)
        return TaskGraphNodeCard(node: node, kind: graph.kind, isSelected: isSelected) {
            onSelectNode(isSelected ? nil : node.id)
        }
        .frame(width: frame.width, height: frame.height)
        .scaleEffect(scale, anchor: .topLeading)
        .position(x: scaledOrigin.x + frame.width / 2, y: scaledOrigin.y + frame.height / 2)
    }
}

// MARK: - 点阵与连线

/// 画点阵、线、箭头和 retry 回环。抽成独立函数，`body` 里不留绘制代码。
/// `scale` / `offset`：内容比视口宽时整体缩小（下限见 `TaskGraphViewport`），再按画布居中。
enum TaskGraphPainter {
    static let dotSpacing: CGFloat = 18

    static func draw(
        _ context: inout GraphicsContext, size: CGSize, layout: TaskGraphLayout, graph: TaskExecutionGraph,
        scale: CGFloat, offset: CGPoint, selectedNodeID: String?
    ) {
        drawDots(&context, size: size)
        for placement in layout.edges {
            let touchesSelection = selectedNodeID.map { $0 == placement.edge.from || $0 == placement.edge.to } ?? false
            drawEdge(&context, placement, scale: scale, offset: offset, highlighted: touchesSelection)
        }
        drawRetryLoops(&context, layout: layout, graph: graph, scale: scale, offset: offset)
    }

    private static func placed(_ point: CGPoint, _ scale: CGFloat, _ offset: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale + offset.x, y: point.y * scale + offset.y)
    }

    private static func drawDots(_ context: inout GraphicsContext, size: CGSize) {
        // 全部的点并成一条路径、一次填完（`draw(_:at:)` 只收文字和符号，路径得用 `fill`）
        var dots = Path()
        var x: CGFloat = 9
        while x < size.width {
            var y: CGFloat = 9
            while y < size.height {
                dots.addEllipse(in: CGRect(x: x - 0.9, y: y - 0.9, width: 1.8, height: 1.8))
                y += dotSpacing
            }
            x += dotSpacing
        }
        context.fill(dots, with: .color(Color.graphCanvasDot))
    }

    /// 一条线：前进的线从起点节点右侧出、进终点节点左侧；往回走的线从两个节点的底边出、从底下绕回去。
    private static func drawEdge(
        _ context: inout GraphicsContext, _ placement: TaskGraphLayout.EdgePlacement,
        scale: CGFloat, offset: CGPoint, highlighted: Bool
    ) {
        let edge = placement.edge
        let start = placed(placement.start, scale, offset)
        let end = placed(placement.end, scale, offset)
        let color = edgeColor(edge, highlighted: highlighted)
        var path = Path()
        var arrowTip = end
        var labelPoint = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        if placement.isBack {
            let droop = 18 * scale
            // 终点往上收一点，箭头才不会和线头叠在一起
            let landing = CGPoint(x: end.x, y: end.y + 1)
            path.move(to: start)
            path.addCurve(
                to: landing,
                control1: CGPoint(x: start.x, y: start.y + droop),
                control2: CGPoint(x: end.x, y: end.y + droop)
            )
            arrowTip = end
            labelPoint = CGPoint(x: (start.x + end.x) / 2, y: max(start.y, end.y) + droop * 0.75 + 9)
        } else {
            let landing = CGPoint(x: end.x - 1, y: end.y)
            path.move(to: start)
            path.addCurve(
                to: landing,
                control1: CGPoint(x: (start.x + end.x) / 2, y: start.y),
                control2: CGPoint(x: (start.x + end.x) / 2, y: end.y)
            )
            arrowTip = end
        }
        // 不是打回造成的回头线（推进时回到早先的阶段）照常走底下，画成虚线和打回区分
        let dashed = placement.isBack && !edge.returned
        context.stroke(
            path, with: .color(color),
            style: StrokeStyle(lineWidth: highlighted ? 2 : 1.4, lineCap: .round, dash: dashed ? [4, 3] : [])
        )
        // 箭头跟着线进节点的方向：前进的线从左边水平进来，箭头朝右；往回走的线从底下上来，箭头朝上
        context.fill(arrowhead(tip: arrowTip, direction: placement.isBack ? .up : .right), with: .color(color))
        if edge.count > 1 {
            context.draw(
                Text("×\(edge.count)")
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color.graphEdgeLabel),
                at: labelPoint
            )
        }
    }

    private static func edgeColor(_ edge: TaskGraphEdge, highlighted: Bool) -> Color {
        if highlighted { return Color.accentColor }
        if edge.returned { return Color.graphRetry }
        return Color.graphEdge(edge.kind)
    }

    /// 箭头朝哪边 = 线从哪个方向进节点。
    private enum ArrowDirection {
        /// 从左边水平进节点的左边缘（前进的线）。
        case right
        /// 从底下上来，进节点的底边（往回走的线）。
        case up
        /// 从上面绕回来，进节点的顶边（retry 回环）。
        case down
    }

    /// 实心小三角：尖在 `tip`，长 5.5、底边宽 5.6（画布坐标，不随内容缩放）。
    private static func arrowhead(tip: CGPoint, direction: ArrowDirection) -> Path {
        let length: CGFloat = 5.5
        let half: CGFloat = 2.8
        let base: (CGPoint, CGPoint)
        switch direction {
        case .right:
            base = (CGPoint(x: tip.x - length, y: tip.y - half), CGPoint(x: tip.x - length, y: tip.y + half))
        case .up:
            base = (CGPoint(x: tip.x - half, y: tip.y + length), CGPoint(x: tip.x + half, y: tip.y + length))
        case .down:
            base = (CGPoint(x: tip.x - half, y: tip.y - length), CGPoint(x: tip.x + half, y: tip.y - length))
        }
        var arrow = Path()
        arrow.move(to: tip)
        arrow.addLine(to: base.0)
        arrow.addLine(to: base.1)
        arrow.closeSubpath()
        return arrow
    }

    /// 打回过的节点：顶边右侧一个琥珀色的小回环，左边写 `retry #N`。
    private static func drawRetryLoops(
        _ context: inout GraphicsContext, layout: TaskGraphLayout, graph: TaskExecutionGraph,
        scale: CGFloat, offset: CGPoint
    ) {
        for node in graph.nodes where node.retryCount > 0 {
            guard let frame = layout.frame(of: node.id) else { continue }
            let center = placed(CGPoint(x: frame.maxX - 17, y: frame.minY - 6), scale, offset)
            let radius = max(5, 7 * scale)
            var loop = Path()
            let steps = 28
            for step in 0...steps {
                let angle = (150 + Double(step) * 300 / Double(steps)) * Double.pi / 180
                let point = CGPoint(
                    x: center.x + CGFloat(cos(angle)) * radius,
                    y: center.y + CGFloat(sin(angle)) * radius
                )
                if step == 0 { loop.move(to: point) } else { loop.addLine(to: point) }
            }
            context.stroke(loop, with: .color(Color.graphRetry), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            let top = placed(CGPoint(x: frame.maxX - 17, y: frame.minY), scale, offset)
            // 回环从上面绕回来，箭头往下指进节点顶边
            context.fill(arrowhead(tip: CGPoint(x: top.x, y: top.y + 1), direction: .down), with: .color(Color.graphRetry))
            context.draw(
                Text("retry #\(node.retryCount)")
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color.graphRetry),
                at: CGPoint(x: center.x - radius - 25, y: center.y)
            )
        }
    }
}

// MARK: - 节点卡片

struct TaskGraphNodeCard: View {
    let node: TaskGraphNode
    let kind: TaskGraphKind
    let isSelected: Bool
    let action: () -> Void

    private var caption: String { TaskBoardText.nodeCaption(node, kind: kind) }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    TaskGraphStatusIcon(status: node.status, done: node.waitingDone, total: node.waitingTotal)
                    Text(node.title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(Color.graphNodeTitle)
                }
                HStack(spacing: 4) {
                    Text(node.ownerRole)
                        .font(.system(size: 8, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.graphRoleCapsule, in: Capsule())
                        .foregroundStyle(Color.graphNodeSecondary)
                    Spacer(minLength: 2)
                    if !caption.isEmpty {
                        Text(caption)
                            .font(.system(size: 8, weight: .semibold, design: .monospaced))
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(Color.graphStatus(node.status))
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.graphNodeFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.accentColor.opacity(isSelected ? 0.26 : 0))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel("\(node.title)，\(node.stage)，\(node.ownerRole)，\(node.status.label)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// 选中的用强调色；打过回的用琥珀色；其余是普通的暗边。
    private var borderColor: Color {
        if isSelected { return Color.accentColor }
        if node.retryCount > 0 { return Color.graphRetry.opacity(0.6) }
        return Color.graphNodeBorder
    }

    private var helpText: String {
        var lines = ["\(node.title) · \(node.ownerRole) · \(node.status.label)"]
        if node.retryCount > 0 { lines.append("打回 \(node.retryCount) 次") }
        lines.append("点一下：活动流只看这个节点")
        return lines.joined(separator: "\n")
    }
}

/// 节点标题前的状态小图标。在等上游的画成一个环，走完的部分实线。
struct TaskGraphStatusIcon: View {
    let status: TaskGraphNodeStatus
    var done = 0
    var total = 0

    var body: some View {
        switch status {
        case .running:
            Image(systemName: "play.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.graphRunning)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.graphCompleted)
        case .waiting:
            waitingRing
        case .needsHuman:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.graphNeedsHuman)
        case .cancelled:
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.graphCancelled)
        }
    }

    private var waitingRing: some View {
        ZStack {
            Circle()
                .stroke(Color.graphWaiting.opacity(0.35), lineWidth: 1.5)
            Circle()
                .trim(from: 0, to: total > 0 ? CGFloat(done) / CGFloat(total) : 0)
                .stroke(Color.graphWaiting, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 11, height: 11)
    }
}
