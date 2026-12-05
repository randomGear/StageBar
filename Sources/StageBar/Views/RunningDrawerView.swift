import AppKit
import SwiftUI

// MARK: - Layout Metrics（视图与 AppDelegate 共用，保证面板尺寸与内容严格一致）

enum RunningDrawerMetrics {
    /// 抽屉的理想宽度（两列卡片）；屏幕太窄时由 AppDelegate 收窄。
    static let width: CGFloat = 468
    static let minWidth: CGFloat = 260
    static let cardHeight: CGFloat = 54
    static let rowSpacing: CGFloat = 8
    static let columnSpacing: CGFloat = 8
    static let gridInset: CGFloat = 10
    static let headerHeight: CGFloat = 38
    static let footerHeight: CGFloat = 40
    static let emptyHeight: CGFloat = 104

    /// 网格以外的高度：顶栏 + 底栏 + 两条分割线。
    static let fixedHeight = headerHeight + footerHeight + 2

    /// 网格区高度：空列表显示占位说明；有内容时按行数计算，行数受 `maxGridHeight` 限制，超出部分在抽屉内滚动。
    static func gridHeight(visibleCount: Int, maxGridHeight: CGFloat) -> CGFloat {
        if visibleCount <= 0 { return emptyHeight }
        let neededRows = max(1, (visibleCount + 1) / 2)
        let perRow = cardHeight + rowSpacing
        let maxRows = max(1, Int((maxGridHeight - gridInset * 2 + rowSpacing) / perRow))
        let rows = min(neededRows, maxRows)
        return gridInset * 2 + CGFloat(rows) * cardHeight + CGFloat(rows - 1) * rowSpacing
    }

    /// 抽屉与停靠栏的间距、与屏幕可见区域边缘的最小间距、贴着折叠入口一侧的留白。
    static let gap: CGFloat = 4
    static let screenInset: CGFloat = 4
    static let anchorInset: CGFloat = 6

    /// 抽屉面板的位置，以及内容视图应采用的宽度与网格可用高度。
    struct Placement: Equatable {
        let frame: NSRect
        let width: CGFloat
        let maxGridHeight: CGFloat
    }

    /// 抽屉面板的位置与尺寸（纯函数，便于离线验证）：
    /// 左侧停靠 → 贴停靠栏右侧、靠底部、向右展开；右侧停靠 → 贴左侧、靠底部、向左展开；
    /// 顶部停靠 → 贴下方、靠末端、向下展开；底部停靠 → 贴上方、靠末端、向上展开。
    /// 整体夹紧在 `visible`（屏幕可见区域）内；屏幕过窄时收窄，过矮时让网格内滚动。
    static func placement(dock: DockPosition, hudFrame: NSRect, visible: NSRect, visibleCount: Int) -> Placement {
        let isVertical = dock.isVerticalEdge

        let availableHeight = isVertical
            ? hudFrame.height - screenInset * 2
            : visible.height - hudFrame.height - gap - screenInset * 2
        let widthLimit = isVertical
            ? visible.width - hudFrame.width - gap - screenInset * 2
            : visible.width - screenInset * 2
        let resolvedWidth = min(width, max(minWidth, widthLimit))
        let resolvedMaxGridHeight = max(cardHeight + gridInset * 2, availableHeight - fixedHeight)
        let height = fixedHeight + gridHeight(visibleCount: visibleCount, maxGridHeight: resolvedMaxGridHeight)

        var origin: NSPoint
        switch dock {
        case .left:
            origin = NSPoint(x: hudFrame.maxX + gap, y: hudFrame.minY + anchorInset)
        case .right:
            origin = NSPoint(x: hudFrame.minX - gap - resolvedWidth, y: hudFrame.minY + anchorInset)
        case .top:
            origin = NSPoint(x: hudFrame.maxX - resolvedWidth - anchorInset, y: hudFrame.minY - gap - height)
        case .bottom:
            origin = NSPoint(x: hudFrame.maxX - resolvedWidth - anchorInset, y: hudFrame.maxY + gap)
        case .popover:
            // 弹出模式没有折叠入口，也不会有抽屉；退回到停靠栏原点
            origin = hudFrame.origin
        }

        let minX = visible.minX + screenInset
        let minY = visible.minY + screenInset
        let frame = NSRect(
            x: min(max(origin.x, minX), max(minX, visible.maxX - resolvedWidth - screenInset)),
            y: min(max(origin.y, minY), max(minY, visible.maxY - height - screenInset)),
            width: resolvedWidth,
            height: height
        )
        return Placement(frame: frame, width: resolvedWidth, maxGridHeight: resolvedMaxGridHeight)
    }
}

// MARK: - Drawer Content

/// 「全桌面运行中」横向抽屉的内容：列出尚未接管的运行中应用，支持筛选、直接切换、一键接管与右键操作。
/// 面板本身（位置 / 收起 / Esc）由 AppDelegate 负责，外观与 HUDPanel 一致。
struct RunningDrawerView: View {
    @ObservedObject var store: StageStore
    /// 面板宽度（AppDelegate 按屏幕可用宽度算出）。
    let width: CGFloat
    /// 网格区可用高度，超出部分在抽屉内滚动。
    let maxGridHeight: CGFloat
    let onClose: () -> Void

    var body: some View {
        let apps = store.visibleRunningDrawerApps

        VStack(spacing: 0) {
            drawerHeader(count: apps.count)
            Divider().opacity(0.22)
            if apps.isEmpty {
                emptyState
            } else {
                cardGrid(apps)
            }
            Divider().opacity(0.22)
            drawerFooter
        }
        .frame(width: width)
        // 接管 / 忽略后卡片平滑移出
        .animation(.easeOut(duration: 0.18), value: apps)
        .background(VisualEffectBackground(material: .hudWindow, lightMaterial: .menu, blendingMode: .behindWindow))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
    }

    private var filter: Binding<RunningDrawerFilter> {
        Binding(get: { store.runningDrawerFilter }, set: { store.setRunningDrawerFilter($0) })
    }

    private func drawerHeader(count: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "square.on.square")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text("全桌面运行中")
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .fixedSize()
            // 分段筛选器约占 255pt，这里只剩约 49pt：写成「N 个未接管」即使缩到 0.8 倍仍会被截成省略号
            Text("\(count) 个应用")
                .font(.system(size: 10.5, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()

            Spacer(minLength: 6)

            Picker("筛选", selection: filter) {
                ForEach(RunningDrawerFilter.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: RunningDrawerMetrics.headerHeight)
    }

    private func cardGrid(_ apps: [UnmanagedRunningApp]) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: RunningDrawerMetrics.columnSpacing),
                    GridItem(.flexible(), spacing: RunningDrawerMetrics.columnSpacing)
                ],
                alignment: .leading,
                spacing: RunningDrawerMetrics.rowSpacing
            ) {
                ForEach(apps) { app in
                    RunningDrawerCard(
                        app: app,
                        metrics: store.unmanagedMetrics(for: app),
                        onSelect: { store.selectUnmanagedApp(app) },
                        onAdopt: { store.adoptRunningApp(app) },
                        onGather: { store.gatherUnmanagedApp(app) },
                        onIgnore: { store.ignoreRunningApp(app) },
                        onQuit: { store.quitUnmanagedApp(app) },
                        onForceQuit: { store.quitUnmanagedApp(app, force: true) }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .padding(RunningDrawerMetrics.gridInset)
        }
        .frame(height: RunningDrawerMetrics.gridHeight(visibleCount: apps.count, maxGridHeight: maxGridHeight))
    }

    private var emptyState: some View {
        let ignoredCount = store.ignoredRunningAppIDs.count

        return VStack(spacing: 5) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(.secondary)
            Text("没有未接管的运行中应用")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text(ignoredCount > 0
                 ? "已忽略 \(ignoredCount) 个应用，可在「偏好设置 › 工作区」清空"
                 : "从 Spotlight、Dock 或其它桌面打开的软件会出现在这里")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .frame(height: RunningDrawerMetrics.emptyHeight)
    }

    /// 底栏高度固定：没有异屏应用时显示状态文案，避免探测结果到达时面板高度来回跳变。
    private var drawerFooter: some View {
        let offSpaceCount = store.unmanagedOffSpaceApps.count

        return HStack(spacing: 8) {
            if offSpaceCount > 0 {
                Button {
                    store.gatherAllOffSpaceUnmanagedApps()
                } label: {
                    Text("一键收拢异屏（\(offSpaceCount)）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.onAccent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.accentFill(0.85))
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)

                Spacer()
                Text("收拢会礼貌重启到当前桌面")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.statusGreen)
                Text("都在当前桌面，没有异屏应用")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: RunningDrawerMetrics.footerHeight)
    }
}

// MARK: - Card

private struct RunningDrawerCard: View {
    let app: UnmanagedRunningApp
    let metrics: AppMetrics
    let onSelect: () -> Void
    let onAdopt: () -> Void
    let onGather: () -> Void
    let onIgnore: () -> Void
    let onQuit: () -> Void
    let onForceQuit: () -> Void

    @State private var isHovered = false

    private var isOffSpace: Bool {
        StageStore.isOffSpace(metrics.spaceStatus)
    }

    private var memColor: Color {
        if metrics.memoryGB >= 3.0 { return Color.statusRed }
        if metrics.memoryGB >= 1.5 { return Color.statusOrange }
        return .secondary
    }

    private var dotColor: Color {
        isOffSpace ? Color.statusOrange : Color.statusGreen
    }

    private var borderColor: Color {
        if metrics.isFrontmost { return Color.accentColor.opacity(0.8) }
        if isOffSpace { return Color.statusOrange.opacity(0.45) }
        return Color.primary.opacity(isHovered ? 0.18 : 0.07)
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    ZStack(alignment: .bottomTrailing) {
                        Image(nsImage: app.icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 30, height: 30)

                        Circle()
                            .fill(dotColor)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(app.name)
                                .font(.system(size: 12, weight: metrics.isFrontmost ? .semibold : .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            if isOffSpace {
                                Text(metrics.spaceStatus == .inNativeFullScreen ? "全屏" : "异屏")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(Color.statusOrange)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Color.statusOrange.opacity(0.16))
                                    .clipShape(Capsule())
                                    .layoutPriority(1)
                            }
                        }

                        Text("\(metrics.compactMemory) · \(metrics.formattedCPU)")
                            .font(.system(size: 9.5, design: .rounded))
                            .foregroundStyle(memColor)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)

            Button(action: onAdopt) {
                Text("+ 接管")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.onAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.accentFill(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .frame(height: RunningDrawerMetrics.cardHeight)
        .frame(maxWidth: .infinity)
        .background(isHovered ? Color.primary.opacity(0.11) : Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(borderColor, lineWidth: metrics.isFrontmost ? 1.3 : 0.8)
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            contextMenu
        }
    }

    @ViewBuilder
    private var contextMenu: some View {
        Button("切换过去", action: onSelect)
        if isOffSpace {
            Button("收拢到当前桌面", action: onGather)
        }
        Divider()
        Button("忽略此应用", action: onIgnore)
        Divider()
        Button("退出", action: onQuit)
        Button("强制退出（卡死时）", action: onForceQuit)
    }
}

// MARK: - Entry Region（供 AppDelegate 判断点击是否落在入口格上）

/// 入口格的可点击区域上报：AppDelegate 用它区分「点在入口格上（切换开合）」与「点在停靠栏其它位置（视为抽屉外部）」。
struct RunningDrawerEntryRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> RegionView {
        RegionView()
    }

    func updateNSView(_ nsView: RegionView, context: Context) {}

    final class RegionView: NSView {
        /// 最近挂到窗口上的入口格；同一时刻只有一种停靠布局在显示。
        static weak var visible: RegionView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                Self.visible = self
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        /// 事件是否落在这个入口格内（统一换算到屏幕坐标后比较，外扩 2pt 容忍边缘点击）。
        static func contains(_ event: NSEvent) -> Bool {
            guard let region = visible, let regionWindow = region.window else { return false }
            let frame = regionWindow.convertToScreen(region.convert(region.bounds, to: nil))
            let point = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            return frame.insetBy(dx: -2, dy: -2).contains(point)
        }
    }
}

// MARK: - Shared Entry Pieces

/// 入口格的数据与提示文案（三种布局共用）。
@MainActor
private struct RunningDrawerEntryModel {
    let count: Int
    let offSpaceCount: Int
    let isActive: Bool

    init(store: StageStore) {
        count = store.unmanagedRunningApps.count
        offSpaceCount = store.unmanagedOffSpaceApps.count
        isActive = store.isRunningDrawerOpen
    }

    var hasOffSpace: Bool { offSpaceCount > 0 }

    /// 角标：含异屏应用时橙色高亮，其余跟随系统强调色。
    var badgeFill: Color {
        hasOffSpace ? Color.statusOrange.opacity(0.18) : Color.accentFill(0.85)
    }

    var badgeInk: Color {
        hasOffSpace ? Color.statusOrange : Color.onAccent
    }

    var tooltip: HoverTooltipInfo {
        HoverTooltipInfo(
            title: "全桌面运行中（\(count) 个未接管）",
            detail: hasOffSpace
                ? "其中 \(offSpaceCount) 个在其它桌面或系统全屏。点击横向展开抽屉：可直接切换、一键接管进主列表，或收拢 / 忽略 / 退出。"
                : "点击横向展开抽屉：浏览所有桌面上正在运行、但尚未加入主列表的应用，可直接切换或一键接管。"
        )
    }

    /// 抽屉展开方向的箭头（弹出模式下没有入口）。
    func chevronSymbol(for position: DockPosition) -> String {
        switch position {
        case .left: return "chevron.right"
        case .right: return "chevron.left"
        case .top: return "chevron.down"
        case .bottom: return "chevron.up"
        case .popover: return "chevron.right"
        }
    }
}

/// 入口图标：叠放的两个窗口，表示「所有桌面上正在运行的应用」。
private struct RunningDrawerEntryIcon: View {
    let size: CGFloat
    let fontSize: CGFloat
    let isActive: Bool

    var body: some View {
        Image(systemName: "square.on.square")
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
            .frame(width: size, height: size)
            .background(isActive ? Color.accentColor.opacity(0.22) : Color.accentColor.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
    }
}

/// 未接管数量角标。
/// 注意用 `fixedSize()` 而不是 `layoutPriority`：后者放在 `ZStack(alignment: .topTrailing)` 里会让
/// `ZStack` 报告的理想高度坍缩（实测 53 → 36），精简入口格的说明文字就会压到图标上。
private struct RunningDrawerCountBadge: View {
    let text: String
    let fill: Color
    let ink: Color

    var body: some View {
        Text(text)
            .font(.system(size: 8.5, weight: .bold, design: .rounded))
            .foregroundStyle(ink)
            .padding(.horizontal, 4)
            .padding(.vertical, 0.5)
            .background(fill)
            .clipShape(Capsule())
            .fixedSize()
    }
}

// MARK: - Entries（三种停靠布局各 1 格，绝不平铺未接管应用）

/// 精简侧边栏（58px）里的折叠入口。
struct RunningDrawerCompactEntry: View {
    @ObservedObject var store: StageStore

    var body: some View {
        let model = RunningDrawerEntryModel(store: store)

        Button {
            store.toggleRunningDrawer()
        } label: {
            VStack(spacing: 3) {
                ZStack(alignment: .topTrailing) {
                    RunningDrawerEntryIcon(size: 28, fontSize: 14, isActive: model.isActive)

                    if model.count > 0 {
                        RunningDrawerCountBadge(text: "\(model.count)", fill: model.badgeFill, ink: model.badgeInk)
                            .offset(x: 5, y: -4)
                    }
                }

                Text(model.hasOffSpace ? "含异屏" : "运行中")
                    .font(.system(size: 8.5, weight: model.hasOffSpace ? .bold : .medium, design: .rounded))
                    .foregroundStyle(model.hasOffSpace ? Color.statusOrange : Color.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(entryBackground(isActive: model.isActive))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(entryBorder(model: model), lineWidth: model.isActive ? 1.3 : 0.8)
            )
        }
        .buttonStyle(.plain)
        .background(RunningDrawerEntryRegion())
        .onHover { hovering in
            store.showTooltip(hovering ? RunningDrawerEntryModel(store: store).tooltip : nil)
        }
        .contextMenu {
            Button("展开 / 收起「全桌面运行中」抽屉") { store.toggleRunningDrawer() }
            Divider()
            Button("清空已忽略应用") { store.clearIgnoredRunningApps() }
        }
    }
}

/// 展开侧边栏（232px）里的折叠入口行。
struct RunningDrawerExpandedEntry: View {
    @ObservedObject var store: StageStore

    var body: some View {
        let model = RunningDrawerEntryModel(store: store)

        Button {
            store.toggleRunningDrawer()
        } label: {
            HStack(spacing: 8) {
                RunningDrawerEntryIcon(size: 24, fontSize: 12, isActive: model.isActive)

                VStack(alignment: .leading, spacing: 1) {
                    Text("全桌面运行中")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle(model))
                        .font(.system(size: 10))
                        .foregroundStyle(model.hasOffSpace ? Color.statusOrange : Color.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if model.count > 0 {
                    RunningDrawerCountBadge(text: "\(model.count)", fill: model.badgeFill, ink: model.badgeInk)
                }

                Image(systemName: model.chevronSymbol(for: store.dockPosition))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(entryBackground(isActive: model.isActive))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(RunningDrawerEntryRegion())
        .onHover { hovering in
            store.showTooltip(hovering ? model.tooltip : nil)
        }
        .contextMenu {
            Button("展开 / 收起「全桌面运行中」抽屉") { store.toggleRunningDrawer() }
            Divider()
            Button("清空已忽略应用") { store.clearIgnoredRunningApps() }
        }
    }

    /// 入口行只有约 116pt 放副标题：中性状态只写结论，写成「N 个未接管 · 都在当前桌面」会被截成省略号。
    private func subtitle(_ model: RunningDrawerEntryModel) -> String {
        if model.count == 0 { return "没有未接管的应用" }
        if model.hasOffSpace { return "\(model.offSpaceCount) 个在异屏或全屏" }
        return "都在当前桌面"
    }
}

/// 顶部 / 底部横向条末端的折叠入口（24px 图标按钮 + 角标）。
struct RunningDrawerStripEntry: View {
    @ObservedObject var store: StageStore

    @State private var isHovered = false

    var body: some View {
        let model = RunningDrawerEntryModel(store: store)

        Button {
            store.toggleRunningDrawer()
        } label: {
            ZStack(alignment: .topTrailing) {
                RunningDrawerEntryIcon(size: 24, fontSize: 12, isActive: model.isActive)
                    .background(
                        model.isActive
                            ? Color.clear
                            : (isHovered ? Color.primary.opacity(0.10) : Color.clear)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                if model.count > 0 {
                    RunningDrawerCountBadge(text: "\(model.count)", fill: model.badgeFill, ink: model.badgeInk)
                        // 横向条只有 10pt 尾部留白，角标少溢出 1pt，避免贴到条端的圆角上
                        .offset(x: 5, y: -4)
                }
            }
            // 角标用 offset 溢出到图标外（与 ACP 芯片的做法一致），不占布局，保持与相邻图标对齐
        }
        .buttonStyle(.plain)
        .background(RunningDrawerEntryRegion())
        .onHover { hovering in
            isHovered = hovering
            store.showTooltip(hovering ? model.tooltip : nil)
        }
        .contextMenu {
            Button("展开 / 收起「全桌面运行中」抽屉") { store.toggleRunningDrawer() }
            Divider()
            Button("清空已忽略应用") { store.clearIgnoredRunningApps() }
        }
    }
}

@MainActor
private func entryBackground(isActive: Bool) -> Color {
    isActive ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.06)
}

@MainActor
private func entryBorder(model: RunningDrawerEntryModel) -> Color {
    if model.isActive { return Color.accentColor.opacity(0.8) }
    if model.hasOffSpace { return Color.statusOrange.opacity(0.45) }
    return Color.primary.opacity(0.08)
}
