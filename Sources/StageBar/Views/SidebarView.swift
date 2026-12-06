import AppKit
import SwiftUI

struct VisualEffectBackground: NSViewRepresentable {
    /// 深色外观下使用的材质（保持既有观感）。
    var material: NSVisualEffectView.Material = .hudWindow
    /// 浅色外观下使用的材质；为 nil 时两种外观共用 `material`。
    /// `.hudWindow` 的浅色变体是中灰色（~#C5），正文次级色与状态色的对比度都偏低，
    /// 因此停靠栏在浅色外观下改用更明亮的菜单材质。
    var lightMaterial: NSVisualEffectView.Material? = nil
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    @Environment(\.colorScheme) private var colorScheme

    private var resolvedMaterial: NSVisualEffectView.Material {
        colorScheme == .dark ? material : (lightMaterial ?? material)
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = resolvedMaterial
        view.blendingMode = blendingMode
        view.state = .active
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = resolvedMaterial
        nsView.blendingMode = blendingMode
        nsView.state = .active
    }
}

struct StageBarBrandMark: View {
    var size: CGFloat = 16

    var body: some View {
        if let url = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
           let nsImg = NSImage(contentsOf: url) {
            Image(nsImage: nsImg)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .foregroundStyle(.blue)
        } else {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: size * 0.82, weight: .semibold))
                .foregroundStyle(.blue)
        }
    }
}

struct FloatingTooltipBubbleView: View {
    let info: HoverTooltipInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(info.title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.primary)
            if !info.detail.isEmpty {
                Text(info.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .frame(maxWidth: 300, alignment: .leading)
        .background(
            // 自适应系统材质：浅色外观下为浅色气泡，深色外观下为深色气泡
            VisualEffectBackground(material: .popover, blendingMode: .behindWindow)
        )
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8)
        )
        .shadow(color: Color.shadowInk(0.42), radius: 10, x: 0, y: 4)
        .padding(4)
    }
}

/// 停靠栏应用按钮的轻柔按压回弹反馈（不干扰悬浮与拖拽排序）。
private struct StageBarTactileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(
                NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    ? nil
                    : .spring(response: 0.18, dampingFraction: 0.72),
                value: configuration.isPressed
            )
    }
}

struct MonitorPanelView: View {
    @ObservedObject var store: StageStore
    let onOpenAddApp: () -> Void
    let onHidePanel: () -> Void
    let onOpenSettings: () -> Void
    let onQuitStageBar: () -> Void

    /// 正在被拖拽排序的应用 bundleID（三条受管应用列表共用）。
    @State private var draggingAppID: String?
    /// 停靠栏当前活跃应用高亮滑块的共享几何命名空间。
    @Namespace private var activeAppNamespace

    private var activeSlideAnimation: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil
            : .spring(response: 0.30, dampingFraction: 0.78)
    }

    /// 拖拽排序的接线；搜索筛选时不允许拖拽。
    private var appReorderLink: AppReorderLink {
        AppReorderLink(
            isEnabled: store.searchText.isEmpty,
            draggingID: $draggingAppID,
            onDragStarted: { store.showTooltip(nil) },
            moveBefore: { store.moveApp(fromID: $0, toBeforeID: $1) }
        )
    }

    var body: some View {
        ZStack {
            VisualEffectBackground(material: .hudWindow, lightMaterial: .menu, blendingMode: .behindWindow)

            Group {
                if store.dockPosition.isHorizontal {
                    horizontalStripLayout
                } else if store.dockPosition.isVerticalEdge {
                    verticalEdgeLayout
                } else {
                    popoverLayout
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
    }

    // MARK: - 1. Horizontal Strip Layout (Top / Bottom)

    private var horizontalStripLayout: some View {
        let compact = store.isCompactEdge
        return HStack(spacing: compact ? 8 : 10) {
            // Left identity + live summary + stage switcher
            HStack(spacing: 6) {
                StageBarBrandMark(size: compact ? 16 : 18)

                if compact {
                    Text(store.compactTotalMemory)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("StageBar")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("\(store.compactTotalMemory) · \(store.formattedTotalCPU)")
                            .font(.system(size: 10, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                }

                StagePresetCompactMenu(store: store, showName: true, onOpenSettings: onOpenSettings)
            }
            .padding(.leading, 10)

            if store.activeSplitPair != nil {
                Button {
                    store.exitSplitMode()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("退出分屏")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    store.showTooltip(hovering ? HoverTooltipInfo(
                        title: "当前正处于双窗并排分屏",
                        detail: "点击恢复满屏贴合；普通点击任意应用也会自动退出分屏。"
                    ) : nil)
                }
            }

            if store.sameSpaceMode && !store.hasAccessibilityPermission {
                Button("授权避让") {
                    store.requestAccessibility()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.statusOrange)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.statusOrange.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .onHover { hovering in
                    store.showTooltip(hovering ? HoverTooltipInfo(
                        title: "开启「辅助功能」防止窗口重叠",
                        detail: "授权后应用窗口会自动缩放到剩余区域，不再被 StageBar 遮挡。仅重编译更新版本时需要重新勾选一次，平时无需重复授权。"
                    ) : nil)
                }
            }

            if !store.offSpaceApps.isEmpty {
                Button("收拢 \(store.offSpaceApps.count)") {
                    store.gatherAllOffSpaceApps()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.onAccent)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.accentFill(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .onHover { hovering in
                    store.showTooltip(hovering ? HoverTooltipInfo(
                        title: "检测到 \(store.offSpaceApps.count) 个应用在其它桌面",
                        detail: "不在同一桌面的应用切换时会触发 macOS 滑屏动画。点击此处可一键礼貌重启并收拢到当前桌面。"
                    ) : nil)
                }
            } else if store.allRunningOnCurrentSpace {
                Text("同桌面")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.statusGreen)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.statusGreen.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .onHover { hovering in
                        store.showTooltip(hovering ? HoverTooltipInfo(
                            title: "✓ 所有已运行应用均在当前桌面",
                            detail: "同桌面切换不会触发 macOS 滑屏动画。"
                        ) : nil)
                    }
            }

            Divider()
                .frame(height: compact ? 22 : 28)
                .opacity(0.25)

            // Center horizontal app list (Collapsible ACP hub [slot 1] + native apps [slot 2...])
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: compact ? 5 : 6) {
                    if store.hasACPSlot {
                        ACPHorizontalHubChip(
                            store: store,
                            isCompact: compact,
                            onOpenWorkspace: { store.openDefaultACPWorkspace() },
                            onToggleExpand: { store.toggleACPExpanded() },
                            onTooltip: { store.showTooltip($0) }
                        )

                        if store.isACPExpanded {
                            ForEach(store.acpSessions) { session in
                                ACPHorizontalChip(
                                    session: session,
                                    isActive: store.isACPWorkspaceVisible && store.activeACPSessionID == session.id,
                                    isCompact: compact,
                                    onSelect: { store.selectACPSession(session.id) },
                                    onTooltip: { store.showTooltip($0) }
                                )
                            }
                        }

                        Divider()
                            .frame(height: compact ? 20 : 24)
                            .opacity(0.28)
                            .padding(.horizontal, 2)
                    }

                    ForEach(store.displayedApps) { app in
                        let appMetrics = store.metrics(for: app)
                        HorizontalAppChip(
                            app: app,
                            metrics: appMetrics,
                            slotBadge: store.slotBadge(for: app),
                            isCompact: compact,
                            isInSplitPair: store.activeSplitPair?.contains(app.bundleIdentifier) == true,
                            isOverMemoryThreshold: store.isOverMemoryThreshold(appMetrics),
                            otherStages: store.stagePresets.filter { $0.id != store.activeStageID },
                            activeNamespace: activeAppNamespace,
                            canMoveUp: store.managedApps.first != app,
                            canMoveDown: store.managedApps.last != app,
                            onSelect: { store.handleAppClick(app) },
                            onSplit: { store.splitWithApp(app, ratio: $0) },
                            onExitSplit: { store.exitSplitMode() },
                            onCopyToStage: { store.addApp(app, toStageID: $0) },
                            onGather: { store.gatherAppToCurrentSpace(app) },
                            onRestart: { store.restartApp(app) },
                            onQuit: { store.quitApp(app, force: false) },
                            onForceQuit: { store.quitApp(app, force: true) },
                            onMoveUp: { store.moveUp(app) },
                            onMoveDown: { store.moveDown(app) },
                            onMoveToFront: { store.moveAppToFront(app) },
                            onMoveToLast: { store.moveAppToLast(app) },
                            reorder: appReorderLink,
                            onRemove: { store.removeApp(app) },
                            onTooltip: { store.showTooltip($0) }
                        )
                    }
                }
                .animation(activeSlideAnimation, value: store.frontmostBundleID)
                .padding(.vertical, compact ? 4 : 6)
            }

            Divider()
                .frame(height: compact ? 22 : 28)
                .opacity(0.25)

            // Right dock position + quick toggles
            HStack(spacing: 4) {
                HUDIconButton(
                    systemName: compact ? "list.bullet" : "square.grid.2x2",
                    isActive: false,
                    tooltip: HoverTooltipInfo(
                        title: compact ? "展开详情模式" : "切换为精简图标模式",
                        detail: compact
                            ? "点击展开以显示应用名称与实时内存/CPU 数字。"
                            : "点击切换为纯图标精简条，减少屏幕占用。"
                    ),
                    onHoverChanged: { store.showTooltip($0) },
                    action: { store.toggleCompactEdge() }
                )

                dockPositionMenuButton
                sameSpaceButton
                focusModeButton
                settingsButton
                addButton
                // 横向条末端的「全桌面运行中」折叠入口（1 格）
                if store.showRunningDrawerEntry {
                    RunningDrawerStripEntry(store: store)
                }
            }
            .padding(.trailing, 10)
        }
    }

    // MARK: - 2. Vertical Edge Sidebar Layout (Left / Right)

    private var verticalEdgeLayout: some View {
        let compact = store.isCompactEdge
        return VStack(spacing: 0) {
            if compact {
                VStack(spacing: 6) {
                    StagePresetCompactMenu(store: store, showName: false, onOpenSettings: onOpenSettings)

                    HUDIconButton(
                        systemName: "list.bullet",
                        isActive: false,
                        tooltip: HoverTooltipInfo(
                            title: "展开详情模式",
                            detail: "展开侧边栏以显示应用名称、实时内存条与 CPU。"
                        ),
                        onHoverChanged: { store.showTooltip($0) },
                        action: { store.toggleCompactEdge() }
                    )

                    dockPositionMenuButton
                    sameSpaceButton
                    focusModeButton
                    settingsButton
                }
                .padding(.top, 8)
                .padding(.bottom, 8)
            } else {
                VStack(spacing: 7) {
                    HStack(spacing: 4) {
                        StageBarBrandMark(size: 16)
                        Text("StageBar")
                            .font(.system(size: 13, weight: .semibold))

                        Spacer()

                        HUDIconButton(
                            systemName: "square.grid.2x2",
                            isActive: false,
                            tooltip: HoverTooltipInfo(
                                title: "切换为精简图标模式",
                                detail: "缩小为 58px 极简图标条，留出更多工作区宽度。"
                            ),
                            onHoverChanged: { store.showTooltip($0) },
                            action: { store.toggleCompactEdge() }
                        )
                        dockPositionMenuButton
                        sameSpaceButton
                        focusModeButton
                    }

                    StagePresetRibbonView(store: store, onOpenSettings: onOpenSettings)
                }
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 8)
            }

            if store.activeSplitPair != nil {
                Button {
                    store.exitSplitMode()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: compact ? 9.5 : 10.5, weight: .semibold))
                        Text(compact ? "分屏" : "双窗分屏中 · 点击恢复满屏")
                            .font(.system(size: compact ? 9 : 10, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.accentColor)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, compact ? 8 : 10)
                .padding(.bottom, 6)
                .onHover { hovering in
                    store.showTooltip(hovering ? HoverTooltipInfo(
                        title: "双窗并排分屏模式",
                        detail: "点击退出分屏并恢复满屏贴合；按住 ⇧ 点击其它应用可切换分屏搭档。"
                    ) : nil)
                }
            }

            if store.sameSpaceMode && !store.hasAccessibilityPermission {
                if compact {
                    Button {
                        store.requestAccessibility()
                    } label: {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.statusOrange)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(Color.statusOrange.opacity(0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    .onHover { hovering in
                        store.showTooltip(hovering ? HoverTooltipInfo(
                            title: "授权「辅助功能」防止窗口重叠",
                            detail: "点击去开启权限，让受管应用自动缩放到侧边栏以外的剩余区域不再重叠。仅在更新重新编译版本后需重新勾选一次，日常使用无需重复授权。"
                        ) : nil)
                    }
                } else {
                    accessibilityBanner
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                }
            }

            if let warning = store.recentSpaceSwitchWarning {
                if compact {
                    Button {
                        store.dismissSpaceSwitchWarning()
                    } label: {
                        Text("切屏!")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.statusOrange)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(Color.statusOrange.opacity(0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 5)
                    .onHover { hovering in
                        store.showTooltip(hovering ? HoverTooltipInfo(title: "检测到刚才发生了桌面切换", detail: warning) : nil)
                    }
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.left.arrow.right.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.statusOrange)
                        Text(warning)
                            .font(.system(size: 10))
                            .foregroundStyle(.primary.opacity(0.9))
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.statusOrange.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                }
            }

            if !store.offSpaceApps.isEmpty {
                if compact {
                    Button {
                        store.gatherAllOffSpaceApps()
                    } label: {
                        Text("收拢\(store.offSpaceApps.count)")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.onAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(Color.accentFill(0.85))
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                    .onHover { hovering in
                        store.showTooltip(hovering ? HoverTooltipInfo(
                            title: "一键收拢到当前桌面",
                            detail: "有 \(store.offSpaceApps.count) 个应用在其它桌面，点击礼貌重启收拢到当前桌面。"
                        ) : nil)
                    }
                } else {
                    offSpaceBanner
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                }
            } else if store.allRunningOnCurrentSpace {
                if compact {
                    Text("同屏")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.statusGreen)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3.5)
                        .background(Color.statusGreen.opacity(0.13))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                        .onHover { hovering in
                            store.showTooltip(hovering ? HoverTooltipInfo(
                                title: "✓ 全部在当前桌面",
                                detail: "当前运行的 \(store.runningCount) 个受管应用都在同一个桌面，切换不会滑屏。"
                            ) : nil)
                        }
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.statusGreen)
                        Text("全部在当前桌面（零滑屏切换）")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.statusGreen)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.statusGreen.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                }
            }

            Divider()
                .opacity(0.22)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 6) {
                    if store.hasACPSlot {
                        if compact {
                            ACPCompactHubTile(
                                store: store,
                                onOpenWorkspace: { store.openDefaultACPWorkspace() },
                                onToggleExpand: { store.toggleACPExpanded() },
                                onTooltip: { store.showTooltip($0) }
                            )

                            if store.isACPExpanded {
                                ForEach(store.acpSessions) { session in
                                    ACPCompactEdgeTile(
                                        session: session,
                                        isActive: store.isACPWorkspaceVisible && store.activeACPSessionID == session.id,
                                        onSelect: { store.selectACPSession(session.id) },
                                        onTooltip: { store.showTooltip($0) }
                                    )
                                }
                            }
                        } else {
                            ACPExpandedHubCard(
                                store: store,
                                isNarrow: true,
                                onOpenWorkspace: { store.openDefaultACPWorkspace() },
                                onToggleExpand: { store.toggleACPExpanded() },
                                onTooltip: { store.showTooltip($0) }
                            )

                            if store.isACPExpanded {
                                ForEach(store.acpSessions) { session in
                                    ACPExpandedEdgeRow(
                                        session: session,
                                        isActive: store.isACPWorkspaceVisible && store.activeACPSessionID == session.id,
                                        onSelect: { store.selectACPSession(session.id) },
                                        onTooltip: { store.showTooltip($0) }
                                    )
                                    .padding(.leading, 8)
                                }
                            }
                        }

                        Divider()
                            .opacity(0.22)
                            .padding(.vertical, 2)
                    }

                    ForEach(Array(store.displayedApps.enumerated()), id: \.element.id) { _, app in
                        let appMetrics = store.metrics(for: app)
                        let inSplit = store.activeSplitPair?.contains(app.bundleIdentifier) == true
                        let overRAM = store.isOverMemoryThreshold(appMetrics)
                        let others = store.stagePresets.filter { $0.id != store.activeStageID }
                        if compact {
                            CompactEdgeAppTile(
                                app: app,
                                metrics: appMetrics,
                                slotBadge: store.slotBadge(for: app),
                                dockPosition: store.dockPosition,
                                isInSplitPair: inSplit,
                                isOverMemoryThreshold: overRAM,
                                otherStages: others,
                                activeNamespace: activeAppNamespace,
                                canMoveUp: store.managedApps.first != app,
                                canMoveDown: store.managedApps.last != app,
                                onSelect: { store.handleAppClick(app) },
                                onSplit: { store.splitWithApp(app, ratio: $0) },
                                onExitSplit: { store.exitSplitMode() },
                                onCopyToStage: { store.addApp(app, toStageID: $0) },
                                onGather: { store.gatherAppToCurrentSpace(app) },
                                onRestart: { store.restartApp(app) },
                                onQuit: { store.quitApp(app, force: false) },
                                onForceQuit: { store.quitApp(app, force: true) },
                                onMoveUp: { store.moveUp(app) },
                                onMoveDown: { store.moveDown(app) },
                                onMoveToFront: { store.moveAppToFront(app) },
                                onMoveToLast: { store.moveAppToLast(app) },
                                reorder: appReorderLink,
                                onRemove: { store.removeApp(app) },
                                onTooltip: { store.showTooltip($0) }
                            )
                        } else {
                            MonitorAppCard(
                                app: app,
                                metrics: appMetrics,
                                slotBadge: store.slotBadge(for: app),
                                isKeyboardSelected: false,
                                isNarrow: true,
                                isInSplitPair: inSplit,
                                isOverMemoryThreshold: overRAM,
                                otherStages: others,
                                activeNamespace: activeAppNamespace,
                                canReorder: store.sortMode == .manual,
                                canMoveUp: store.managedApps.first != app,
                                canMoveDown: store.managedApps.last != app,
                                onSelect: { store.handleAppClick(app) },
                                onSplit: { store.splitWithApp(app, ratio: $0) },
                                onExitSplit: { store.exitSplitMode() },
                                onCopyToStage: { store.addApp(app, toStageID: $0) },
                                onGather: { store.gatherAppToCurrentSpace(app) },
                                onRestart: { store.restartApp(app) },
                                onQuit: { store.quitApp(app, force: false) },
                                onForceQuit: { store.quitApp(app, force: true) },
                                onMoveUp: { store.moveUp(app) },
                                onMoveDown: { store.moveDown(app) },
                                onMoveToFront: { store.moveAppToFront(app) },
                                onMoveToLast: { store.moveAppToLast(app) },
                                reorder: appReorderLink,
                                onRemove: { store.removeApp(app) },
                                onTooltip: { store.showTooltip($0) }
                            )
                            // 标识跟随应用而不是位置：拖拽排序时卡片才会滑动让位，而不是原地换内容
                            .id(app.id)
                        }
                    }
                }
                .animation(activeSlideAnimation, value: store.frontmostBundleID)
                .padding(.horizontal, compact ? 6 : 10)
                .padding(.vertical, 8)
            }

            Divider()
                .opacity(0.22)

            if compact {
                VStack(spacing: 6) {
                    // 精简侧边栏底部的「全桌面运行中」折叠入口（1 格）
                    if store.showRunningDrawerEntry {
                        RunningDrawerCompactEntry(store: store)
                            .padding(.horizontal, 6)
                    }
                    Text(store.compactTotalMemory)
                        .font(.system(size: 9.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                    addButton
                }
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 7) {
                    HStack {
                        Text("\(store.compactTotalMemory) · CPU \(store.formattedTotalCPU)")
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                        Spacer()
                        settingsButton
                        HUDIconButton(
                            systemName: "eye.slash",
                            isActive: false,
                            tooltip: hidePanelTooltip,
                            onHoverChanged: { store.showTooltip($0) },
                            action: onHidePanel
                        )
                    }

                    Button {
                        onOpenAddApp()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text("添加常用应用")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.10))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)

                    // 展开侧边栏底部的「全桌面运行中」折叠入口（1 格）
                    if store.showRunningDrawerEntry {
                        RunningDrawerExpandedEntry(store: store)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
    }

    // MARK: - 3. Popover Layout (Menu Bar Dropdown)

    private var popoverLayout: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    StageBarBrandMark(size: 16)
                    Text("StageBar")
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                        .layoutPriority(1)
                }

                HStack(spacing: 4) {
                    Circle()
                        .fill(Color.statusGreen.opacity(0.9))
                        .frame(width: 6, height: 6)
                    // 读数位数较多时允许缩小 / 截断，避免把标题挤成两行
                    Text("\(store.runningCount)/\(store.managedApps.count) · \(store.compactTotalMemory) · \(store.formattedTotalCPU)")
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color.primary.opacity(0.07))
                .clipShape(Capsule())

                Spacer()

                HStack(spacing: 3) {
                    dockPositionMenuButton
                    sameSpaceButton
                    focusModeButton
                    menuBarStatsButton
                    pinButton
                    addButton
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            StagePresetRibbonView(store: store, onOpenSettings: onOpenSettings)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            controlsRow
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            if store.sameSpaceMode && !store.hasAccessibilityPermission {
                accessibilityBanner
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            if !store.offSpaceApps.isEmpty {
                offSpaceBanner
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            if store.hasACPSlot {
                popoverACPBar
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
            }

            Divider()
                .opacity(0.22)

            if store.displayedApps.isEmpty {
                emptyStateView
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 6) {
                            ForEach(Array(store.displayedApps.enumerated()), id: \.element.id) { index, app in
                                let appMetrics = store.metrics(for: app)
                                MonitorAppCard(
                                    app: app,
                                    metrics: appMetrics,
                                    slotBadge: store.slotBadge(for: app),
                                    isKeyboardSelected: index == store.selectedIndex,
                                    isNarrow: false,
                                    isInSplitPair: store.activeSplitPair?.contains(app.bundleIdentifier) == true,
                                    isOverMemoryThreshold: store.isOverMemoryThreshold(appMetrics),
                                    otherStages: store.stagePresets.filter { $0.id != store.activeStageID },
                                    activeNamespace: activeAppNamespace,
                                    canReorder: store.sortMode == .manual,
                                    canMoveUp: store.managedApps.first != app,
                                    canMoveDown: store.managedApps.last != app,
                                    onSelect: { store.handleAppClick(app) },
                                    onSplit: { store.splitWithApp(app, ratio: $0) },
                                    onExitSplit: { store.exitSplitMode() },
                                    onCopyToStage: { store.addApp(app, toStageID: $0) },
                                    onGather: { store.gatherAppToCurrentSpace(app) },
                                    onRestart: { store.restartApp(app) },
                                    onQuit: { store.quitApp(app, force: false) },
                                    onForceQuit: { store.quitApp(app, force: true) },
                                    onMoveUp: { store.moveUp(app) },
                                    onMoveDown: { store.moveDown(app) },
                                    onMoveToFront: { store.moveAppToFront(app) },
                                    onMoveToLast: { store.moveAppToLast(app) },
                                    reorder: appReorderLink,
                                    onRemove: { store.removeApp(app) },
                                    onTooltip: { store.showTooltip($0) }
                                )
                                .id(app.id)
                            }
                        }
                        .animation(activeSlideAnimation, value: store.frontmostBundleID)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                    }
                    .onChange(of: store.selectedIndex) { _, newIndex in
                        let apps = store.displayedApps
                        if newIndex >= 0 && newIndex < apps.count {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(apps[newIndex].id, anchor: .center)
                            }
                        }
                    }
                }
            }

            Divider()
                .opacity(0.22)

            HStack(spacing: 8) {
                Text(popoverHint)
                    .font(.system(size: 10.5, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("偏好设置…") {
                    onOpenSettings()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                Button("退出") {
                    onQuitStageBar()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
    }

    /// 底部快捷键提示，随快捷键方案变化（关闭对应快捷键的片段自动省略）。
    private var popoverHint: String {
        var parts: [String] = []
        if store.toggleHotKeyEnabled, let toggle = store.hotKeyScheme.toggleBadge {
            parts.append("\(toggle) 呼出/收起")
        }
        if let first = store.hotKeyScheme.slotBadge(1) {
            // 用短横线而非波浪号：中英混排里「⌃1~9」的波浪号会被渲染成贯穿整行的长横线
            parts.append("\(first)–9 瞬切")
        }
        parts.append("↑↓回车 切换")
        return parts.joined(separator: " · ")
    }

    // MARK: - Shared Controls

    private var popoverACPBar: some View {
        VStack(spacing: 6) {
            ACPExpandedHubCard(
                store: store,
                isNarrow: false,
                onOpenWorkspace: { store.openDefaultACPWorkspace() },
                onToggleExpand: { store.toggleACPExpanded() },
                onTooltip: { store.showTooltip($0) }
            )

            if store.isACPExpanded {
                VStack(spacing: 5) {
                    ForEach(store.acpSessions) { session in
                        ACPExpandedEdgeRow(
                            session: session,
                            isActive: store.isACPWorkspaceVisible && store.activeACPSessionID == session.id,
                            onSelect: { store.selectACPSession(session.id) },
                            onTooltip: { store.showTooltip($0) }
                        )
                    }
                }
                .padding(.leading, 12)
            }
        }
    }

    private var dockPositionMenuButton: some View {
        DockPositionMenuButton(
            currentPosition: store.dockPosition,
            onSelect: { store.setDockPosition($0) },
            onHoverChanged: { store.showTooltip($0) }
        )
    }

    private var sameSpaceButton: some View {
        HUDIconButton(
            systemName: "rectangle.inset.filled",
            isActive: store.sameSpaceMode,
            tooltip: HoverTooltipInfo(
                title: store.sameSpaceMode ? "自动占满剩余工作区（已开启）" : "自动占满剩余工作区（已关闭）",
                detail: "切换应用时自动退出系统全屏，并将应用贴合到 StageBar 以外的剩余屏幕空间，零滑屏切换。"
            ),
            onHoverChanged: { store.showTooltip($0) },
            action: { store.toggleSameSpaceMode() }
        )
    }

    private var focusModeButton: some View {
        HUDIconButton(
            systemName: store.focusMode ? "eye.slash.fill" : "eye.slash",
            isActive: store.focusMode,
            tooltip: HoverTooltipInfo(
                title: store.focusMode ? "专注隐藏（已开启）" : "专注隐藏（已关闭）",
                detail: "切换到某个应用时，自动隐藏列表里的其他受管应用，保持桌面清爽。"
            ),
            onHoverChanged: { store.showTooltip($0) },
            action: { store.toggleFocusMode() }
        )
    }

    private var menuBarStatsButton: some View {
        HUDIconButton(
            systemName: "menubar.rectangle",
            isActive: store.menuBarDisplayMode != .iconOnly,
            tooltip: HoverTooltipInfo(
                title: "菜单栏显示：\(store.menuBarDisplayMode.label)",
                detail: "点击循环切换：图标 + 内存 + CPU → 图标 + 内存 → 仅图标。也可在「偏好设置 › 通用」中选择。"
            ),
            onHoverChanged: { store.showTooltip($0) },
            action: { store.cycleMenuBarDisplayMode() }
        )
    }

    private var settingsButton: some View {
        HUDIconButton(
            systemName: "gearshape",
            isActive: false,
            tooltip: HoverTooltipInfo(
                title: "偏好设置… (⌘,)",
                detail: "开机自启、外观、快捷键、停靠位置与 ACP 代理等设置。"
            ),
            onHoverChanged: { store.showTooltip($0) },
            action: onOpenSettings
        )
    }

    private var hidePanelTooltip: HoverTooltipInfo {
        if store.toggleHotKeyEnabled, let badge = store.hotKeyScheme.toggleBadge {
            return HoverTooltipInfo(
                title: "暂时隐藏侧边栏 (\(badge))",
                detail: "随时再按 \(badge) 或点顶部菜单栏图标重新呼出。"
            )
        }
        return HoverTooltipInfo(
            title: "暂时隐藏侧边栏",
            detail: "随时点击顶部菜单栏图标重新呼出。"
        )
    }

    private var pinButton: some View {
        HUDIconButton(
            systemName: store.isPinned ? "pin.fill" : "pin",
            isActive: store.isPinned,
            tooltip: HoverTooltipInfo(
                title: store.isPinned ? "固定悬浮（已固定）" : "固定悬浮（用完自动收起）",
                detail: "固定后点击面板外部不会自动关闭，并可拖动到桌面任意位置。"
            ),
            onHoverChanged: { store.showTooltip($0) },
            action: { store.togglePin() }
        )
    }

    private var addButton: some View {
        HUDIconButton(
            systemName: "plus",
            isActive: false,
            tooltip: HoverTooltipInfo(
                title: "添加常用应用",
                detail: "从正在运行或已安装的 Mac 软件中添加/管理监控与快切列表。"
            ),
            onHoverChanged: { store.showTooltip($0) },
            action: onOpenAddApp
        )
    }

    private var controlsRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("筛选应用...", text: $store.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                if !store.searchText.isEmpty {
                    Button {
                        store.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.07))
            .clipShape(RoundedRectangle(cornerRadius: 7))

            HStack(spacing: 2) {
                ForEach(AppSortMode.allCases, id: \.self) { mode in
                    Button {
                        store.setSortMode(mode)
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 10.5, weight: store.sortMode == mode ? .semibold : .regular))
                            .foregroundStyle(store.sortMode == mode ? Color.onAccent : Color.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(store.sortMode == mode ? Color.accentFill(0.75) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
    }

    private var accessibilityBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.statusOrange)
            Text("开启辅助功能以自动贴合剩余工作区")
                .font(.system(size: 10.5))
                .foregroundStyle(.primary.opacity(0.9))
                .lineLimit(1)
            Spacer()
            Button("授权") {
                store.requestAccessibility()
            }
            .buttonStyle(.plain)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.statusOrange)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.statusOrange.opacity(0.18))
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.statusOrange.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.statusOrange.opacity(0.3), lineWidth: 0.8)
        )
    }

    private var offSpaceBanner: some View {
        let count = store.offSpaceApps.count
        let allFullScreen = store.offSpaceApps.allSatisfy {
            store.spaceStatusByBundleID[$0.bundleIdentifier] == .inNativeFullScreen
        }

        return HStack(spacing: 6) {
            Image(systemName: "rectangle.stack.badge.play")
                .font(.system(size: 11))
                .foregroundStyle(Color.accentColor)

            Text(allFullScreen
                 ? "\(count) 个应用在系统全屏"
                 : "\(count) 个应用在其它桌面")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)

            Spacer()

            Button(allFullScreen ? "退全屏" : "一键收拢") {
                store.gatherAllOffSpaceApps()
            }
            .buttonStyle(.plain)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.onAccent)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.accentFill(0.85))
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.accentColor.opacity(0.14))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 0.8)
        )
    }

    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "app.badge.checkmark")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text(store.searchText.isEmpty ? "还没有添加常用应用" : "没有匹配的应用")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            if store.searchText.isEmpty {
                Button("添加常用应用") {
                    onOpenAddApp()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Horizontal App Chip (Top / Bottom Dock Strip)

private struct HorizontalAppChip: View {
    let app: ManagedApp
    let metrics: AppMetrics
    let slotBadge: String?
    let isCompact: Bool
    let isInSplitPair: Bool
    let isOverMemoryThreshold: Bool
    let otherStages: [StagePreset]
    let activeNamespace: Namespace.ID
    let canMoveUp: Bool
    let canMoveDown: Bool

    let onSelect: () -> Void
    let onSplit: (SplitRatio) -> Void
    let onExitSplit: () -> Void
    let onCopyToStage: (String) -> Void
    let onGather: () -> Void
    let onRestart: () -> Void
    let onQuit: () -> Void
    let onForceQuit: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onMoveToFront: () -> Void
    let onMoveToLast: () -> Void
    let reorder: AppReorderLink
    let onRemove: () -> Void
    let onTooltip: (HoverTooltipInfo?) -> Void

    @State private var isHovered = false

    private var isOffSpace: Bool {
        metrics.spaceStatus == .onOtherSpace || metrics.spaceStatus == .inNativeFullScreen
    }

    private var memColor: Color {
        if isOverMemoryThreshold || metrics.memoryGB >= 3.0 { return Color.statusRed }
        if metrics.memoryGB >= 1.5 { return Color.statusOrange }
        return .secondary
    }

    private var baseChipBackground: Color {
        if isInSplitPair && !metrics.isFrontmost { return Color.accentColor.opacity(0.09) }
        return isHovered ? Color.primary.opacity(0.11) : Color.primary.opacity(0.05)
    }

    private var baseChipBorderColor: Color {
        if isInSplitPair { return Color.accentColor.opacity(0.55) }
        if isOverMemoryThreshold { return Color.statusRed.opacity(0.55) }
        if isOffSpace { return Color.statusOrange.opacity(0.45) }
        return Color.primary.opacity(isHovered ? 0.18 : 0.07)
    }

    private var dotColor: Color {
        guard metrics.isRunning else { return Color.gray.opacity(0.45) }
        return isOffSpace ? Color.statusOrange : Color.statusGreen
    }

    private func buildTooltip() -> HoverTooltipInfo {
        var detailParts: [String] = []
        if metrics.isRunning {
            detailParts.append("内存 \(metrics.formattedMemory)")
            detailParts.append("CPU \(metrics.formattedCPU)")
            if metrics.processCount > 1 { detailParts.append("\(metrics.processCount) 进程") }
            if !metrics.formattedDuration.isEmpty { detailParts.append("今日 \(metrics.formattedDuration)") }
        } else {
            detailParts.append("未运行，点击启动")
        }
        if metrics.spaceStatus == .onOtherSpace {
            detailParts.append("当前在其它桌面")
        } else if metrics.spaceStatus == .inNativeFullScreen {
            detailParts.append("当前在系统全屏")
        }
        let shortcutStr = slotBadge.map { " (\($0))" } ?? ""
        return HoverTooltipInfo(
            title: "\(app.name)\(shortcutStr)",
            detail: detailParts.joined(separator: " · ") + "（⇧+点击并排分屏，右键可重启/退出）"
        )
    }

    var body: some View {
        HStack(spacing: 7) {
            chipMainButton
            chipGatherButton
        }
        .padding(.horizontal, isCompact ? 6 : 9)
        .padding(.vertical, isCompact ? 4 : 5)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(baseChipBackground)
                if metrics.isFrontmost {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.accentColor.opacity(0.22))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.82), lineWidth: 1.3)
                        )
                        .overlay(alignment: .bottom) {
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: isCompact ? 16 : 24, height: 2.5)
                                .padding(.bottom, 1.5)
                        }
                        .matchedGeometryEffect(id: "activeAppHighlight", in: activeNamespace)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(metrics.isFrontmost ? .clear : baseChipBorderColor, lineWidth: 0.8)
        )
        .onHover { hovering in
            isHovered = hovering
            onTooltip(hovering ? buildTooltip() : nil)
        }
        .contextMenu {
            chipContextMenu
        }
        .appReorderable(app, link: reorder)
    }

    private var chipMainButton: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                ZStack(alignment: .bottomTrailing) {
                    Image(nsImage: app.icon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: isCompact ? 28 : 26, height: isCompact ? 28 : 26)
                        .opacity(metrics.isRunning ? 1.0 : 0.55)

                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
                }

                if !isCompact {
                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 4) {
                            Text(app.name)
                                .font(.system(size: 12, weight: metrics.isFrontmost ? .semibold : .medium))
                                .foregroundStyle(metrics.isRunning ? .primary : .secondary)
                                .lineLimit(1)

                            if let slot = slotBadge {
                                Text(slot)
                                    .font(.system(size: 9, design: .rounded))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack(spacing: 4) {
                            Text(metrics.compactMemory)
                                .foregroundStyle(memColor)
                            if metrics.isRunning {
                                Text("· \(metrics.formattedCPU)")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .font(.system(size: 9.5, design: .rounded))
                    }
                }
            }
        }
        .buttonStyle(StageBarTactileButtonStyle())
    }

    @ViewBuilder
    private var chipGatherButton: some View {
        if isOffSpace {
            Button(action: onGather) {
                Text(metrics.spaceStatus == .inNativeFullScreen ? "退全屏" : "收拢")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.onAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.accentFill(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var chipContextMenu: some View {
        Button("切换到前台并铺满剩余区域", action: onSelect)
        Menu("与当前应用并排分屏") {
            ForEach(SplitRatio.allCases, id: \.self) { ratio in
                Button("并排分屏（\(ratio.label)）") {
                    onSplit(ratio)
                }
            }
        }
        if isInSplitPair {
            Button("退出分屏，恢复满屏", action: onExitSplit)
        }
        if !otherStages.isEmpty {
            Menu("同步添加到其它舞台") {
                ForEach(otherStages) { stage in
                    Button {
                        onCopyToStage(stage.id)
                    } label: {
                        Label(stage.name, systemImage: stage.icon)
                    }
                }
            }
        }
        if metrics.isRunning {
            Divider()
            Button("收拢到当前桌面（重启）", action: onGather)
            Button("重启应用", action: onRestart)
            Button("退出应用", action: onQuit)
            Button("强制退出（卡死时）", action: onForceQuit)
        }
        if canMoveUp || canMoveDown {
            Divider()
            if canMoveUp {
                Button("左移一位", action: onMoveUp)
                Button("移到最前", action: onMoveToFront)
            }
            if canMoveDown {
                Button("右移一位", action: onMoveDown)
                Button("移到最后", action: onMoveToLast)
            }
        }
        Divider()
        Button("从列表移除", role: .destructive, action: onRemove)
    }
}

// MARK: - Compact Vertical Edge Tile (68px Left/Right Mode)

private struct CompactEdgeAppTile: View {
    let app: ManagedApp
    let metrics: AppMetrics
    let slotBadge: String?
    let dockPosition: DockPosition
    let isInSplitPair: Bool
    let isOverMemoryThreshold: Bool
    let otherStages: [StagePreset]
    let activeNamespace: Namespace.ID
    let canMoveUp: Bool
    let canMoveDown: Bool

    let onSelect: () -> Void
    let onSplit: (SplitRatio) -> Void
    let onExitSplit: () -> Void
    let onCopyToStage: (String) -> Void
    let onGather: () -> Void
    let onRestart: () -> Void
    let onQuit: () -> Void
    let onForceQuit: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onMoveToFront: () -> Void
    let onMoveToLast: () -> Void
    let reorder: AppReorderLink
    let onRemove: () -> Void
    let onTooltip: (HoverTooltipInfo?) -> Void

    @State private var isHovered = false

    private var isOffSpace: Bool {
        metrics.spaceStatus == .onOtherSpace || metrics.spaceStatus == .inNativeFullScreen
    }

    private var memColor: Color {
        if isOverMemoryThreshold || metrics.memoryGB >= 3.0 { return Color.statusRed }
        if metrics.memoryGB >= 1.5 { return Color.statusOrange }
        return .secondary
    }

    private var baseTileBackground: Color {
        if isInSplitPair && !metrics.isFrontmost { return Color.accentColor.opacity(0.09) }
        return isHovered ? Color.primary.opacity(0.10) : Color.primary.opacity(0.04)
    }

    private var baseTileBorderColor: Color {
        if isInSplitPair { return Color.accentColor.opacity(0.55) }
        if isOverMemoryThreshold { return Color.statusRed.opacity(0.55) }
        if isOffSpace { return Color.statusOrange.opacity(0.45) }
        return Color.primary.opacity(isHovered ? 0.16 : 0.05)
    }

    private var dotColor: Color {
        guard metrics.isRunning else { return Color.gray.opacity(0.45) }
        return isOffSpace ? Color.statusOrange : Color.statusGreen
    }

    private func buildTooltip() -> HoverTooltipInfo {
        let shortcutStr = slotBadge.map { " (\($0))" } ?? ""
        var parts: [String] = metrics.isRunning
            ? ["内存 \(metrics.formattedMemory)", "CPU \(metrics.formattedCPU)"]
            : ["未运行"]
        if !metrics.formattedDuration.isEmpty { parts.append("今日 \(metrics.formattedDuration)") }
        switch metrics.spaceStatus {
        case .onCurrentSpace:
            parts.append("✓ 当前桌面（同桌面瞬切）")
        case .onOtherSpace:
            parts.append("⚠️ 在其它桌面（点击会切桌面，右键可收拢）")
        case .inNativeFullScreen:
            parts.append("⚠️ 原生全屏独立桌面（点击或右键可退全屏）")
        default:
            break
        }
        switch ACPDiscovery.classifyNativeApp(app) {
        case .acpClient(let label):
            parts.append("[\(label)]")
        case .aiApp(let label, _):
            parts.append("[\(label)]")
        case .standard:
            break
        }
        parts.append("⇧+点击并排分屏")
        return HoverTooltipInfo(title: "\(app.name)\(shortcutStr)", detail: parts.joined(separator: " · "))
    }

    var body: some View {
        Button(action: onSelect) {
            tileContent
        }
        .buttonStyle(StageBarTactileButtonStyle())
        .onHover { hovering in
            isHovered = hovering
            onTooltip(hovering ? buildTooltip() : nil)
        }
        .contextMenu {
            tileContextMenu
        }
        .appReorderable(app, link: reorder)
    }

    private var tileContent: some View {
        VStack(spacing: 3) {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: app.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
                    .opacity(metrics.isRunning ? 1.0 : 0.55)

                Circle()
                    .fill(dotColor)
                    .frame(width: 7.5, height: 7.5)
                    .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
            }

            if metrics.isRunning {
                Text(isOffSpace ? "异屏" : metrics.compactMemory)
                    .font(.system(size: 8.5, weight: isOffSpace ? .bold : .medium, design: .rounded))
                    .foregroundStyle(isOffSpace ? Color.statusOrange : memColor)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(baseTileBackground)
                if metrics.isFrontmost {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.20))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.82), lineWidth: 1.3)
                        )
                        .overlay(alignment: dockPosition == .right ? .trailing : .leading) {
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: 2.8, height: 18)
                                .padding(dockPosition == .right ? .trailing : .leading, 1.5)
                        }
                        .matchedGeometryEffect(id: "activeAppHighlight", in: activeNamespace)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(metrics.isFrontmost ? .clear : baseTileBorderColor, lineWidth: 0.8)
        )
    }

    @ViewBuilder
    private var tileContextMenu: some View {
        Button("切换到前台并铺满剩余区域", action: onSelect)
        Menu("与当前应用并排分屏") {
            ForEach(SplitRatio.allCases, id: \.self) { ratio in
                Button("并排分屏（\(ratio.label)）") {
                    onSplit(ratio)
                }
            }
        }
        if isInSplitPair {
            Button("退出分屏，恢复满屏", action: onExitSplit)
        }
        if !otherStages.isEmpty {
            Menu("同步添加到其它舞台") {
                ForEach(otherStages) { stage in
                    Button {
                        onCopyToStage(stage.id)
                    } label: {
                        Label(stage.name, systemImage: stage.icon)
                    }
                }
            }
        }
        if metrics.isRunning {
            Divider()
            Button("收拢到当前桌面（重启）", action: onGather)
            Button("重启应用", action: onRestart)
            Button("退出应用", action: onQuit)
            Button("强制退出（卡死时）", action: onForceQuit)
        }
        if canMoveUp || canMoveDown {
            Divider()
            if canMoveUp {
                Button("上移一位", action: onMoveUp)
                Button("移到最前", action: onMoveToFront)
            }
            if canMoveDown {
                Button("下移一位", action: onMoveDown)
                Button("移到最后", action: onMoveToLast)
            }
        }
        Divider()
        Button("从列表移除", role: .destructive, action: onRemove)
    }
}

// MARK: - Full Vertical App Card (Expanded Left/Right & Popover)

private struct MonitorAppCard: View {
    let app: ManagedApp
    let metrics: AppMetrics
    let slotBadge: String?
    let isKeyboardSelected: Bool
    let isNarrow: Bool
    let isInSplitPair: Bool
    let isOverMemoryThreshold: Bool
    let otherStages: [StagePreset]
    let activeNamespace: Namespace.ID
    let canReorder: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool

    let onSelect: () -> Void
    let onSplit: (SplitRatio) -> Void
    let onExitSplit: () -> Void
    let onCopyToStage: (String) -> Void
    let onGather: () -> Void
    let onRestart: () -> Void
    let onQuit: () -> Void
    let onForceQuit: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onMoveToFront: () -> Void
    let onMoveToLast: () -> Void
    let reorder: AppReorderLink
    let onRemove: () -> Void
    let onTooltip: (HoverTooltipInfo?) -> Void

    @State private var isHovered = false

    private var isMemoryElevated: Bool {
        isOverMemoryThreshold || metrics.memoryGB >= 1.5
    }

    private var barColor: Color {
        if isOverMemoryThreshold || metrics.memoryGB >= 3.0 { return Color.statusRed }
        if isMemoryElevated { return Color.statusOrange }
        return .accentColor
    }

    private var isOffSpace: Bool {
        metrics.spaceStatus == .onOtherSpace || metrics.spaceStatus == .inNativeFullScreen
    }

    var body: some View {
        HStack(spacing: 8) {
            mainButtonContent
            trailingActions
        }
        .padding(.horizontal, isNarrow ? 8 : 10)
        .padding(.vertical, isNarrow ? 7 : 8)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(cardBackground)
                if metrics.isFrontmost {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1.2)
                        )
                        .matchedGeometryEffect(id: "activeAppHighlight", in: activeNamespace)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(metrics.isFrontmost ? .clear : borderColor, lineWidth: isKeyboardSelected ? 1.2 : 0.8)
        )
        .overlay(alignment: .leading) {
            if metrics.isFrontmost {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 3, height: 26)
                    .padding(.leading, 2)
                    .matchedGeometryEffect(id: "activeAppBar", in: activeNamespace)
            }
        }
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                isHovered = hovering
            }
            if !hovering {
                onTooltip(nil)
            }
        }
        .contextMenu {
            contextMenuContent
        }
        .appReorderable(app, link: reorder)
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        Button("切换到前台并铺满剩余区域", action: onSelect)
        Menu("与当前应用并排分屏") {
            ForEach(SplitRatio.allCases, id: \.self) { ratio in
                Button("并排分屏（\(ratio.label)）") {
                    onSplit(ratio)
                }
            }
        }
        if isInSplitPair {
            Button("退出分屏，恢复满屏", action: onExitSplit)
        }
        if !otherStages.isEmpty {
            Menu("同步添加到其它舞台") {
                ForEach(otherStages) { stage in
                    Button {
                        onCopyToStage(stage.id)
                    } label: {
                        Label(stage.name, systemImage: stage.icon)
                    }
                }
            }
        }
        if metrics.isRunning {
            Divider()
            Button("收拢到当前桌面（重启）", action: onGather)
            Button("重启应用", action: onRestart)
            Button("退出应用", action: onQuit)
            Button("强制退出（卡死时）", action: onForceQuit)
        }
        if canReorder && (canMoveUp || canMoveDown) {
            Divider()
            if canMoveUp {
                Button("上移一位", action: onMoveUp)
                Button("移到最前", action: onMoveToFront)
            }
            if canMoveDown {
                Button("下移一位", action: onMoveDown)
                Button("移到最后", action: onMoveToLast)
            }
        }
        Divider()
        Button("从监控列表移除", role: .destructive, action: onRemove)
    }

    private var mainButtonContent: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                appIconWithDot
                appMetricsColumn
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(StageBarTactileButtonStyle())
    }

    private var appIconWithDot: some View {
        ZStack(alignment: .bottomTrailing) {
            Image(nsImage: app.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: isNarrow ? 28 : 32, height: isNarrow ? 28 : 32)
                .opacity(metrics.isRunning ? 1.0 : 0.55)

            Circle()
                .fill(metrics.isRunning ? (isOffSpace ? Color.statusOrange : Color.statusGreen) : Color.gray.opacity(0.45))
                .frame(width: 7.5, height: 7.5)
                .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1.1))
        }
    }

    private var appMetricsColumn: some View {
        VStack(alignment: .leading, spacing: 3.5) {
            titleRow
            memoryProgressBar
            statsRow
        }
    }

    private var titleRow: some View {
        HStack(spacing: 4) {
            Text(app.name)
                .font(.system(size: isNarrow ? 12.5 : 13, weight: metrics.isFrontmost ? .semibold : .medium))
                .foregroundStyle(metrics.isRunning ? .primary : .secondary)
                .lineLimit(1)

            if !isNarrow {
                statusBadge
            }

            Spacer(minLength: 2)

            if !isHovered && !isOffSpace, let slot = slotBadge {
                Text(slot)
                    .font(.system(size: 9.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if metrics.spaceStatus == .onOtherSpace {
            Text("在其它桌面")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Color.statusOrange)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.statusOrange.opacity(0.16))
                .clipShape(Capsule())
        } else if metrics.spaceStatus == .inNativeFullScreen {
            Text("原生全屏")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Color.statusOrange)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.statusOrange.opacity(0.16))
                .clipShape(Capsule())
        } else if metrics.isRunning && metrics.processCount > 1 {
            Text("\(metrics.processCount) 进程")
                .font(.system(size: 9.5, design: .rounded))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.primary.opacity(0.07))
                .clipShape(Capsule())
        }
    }

    private var memoryProgressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(barColor.opacity(metrics.isRunning ? 0.85 : 0))
                    .frame(width: geo.size.width * metrics.memoryBarRatio)
            }
        }
        .frame(height: 3)
    }

    private var statsRow: some View {
        HStack(spacing: 6) {
            Text(isNarrow ? metrics.compactMemory : metrics.formattedMemory)
                .foregroundStyle(metrics.isRunning ? (isMemoryElevated ? barColor : .secondary) : .secondary)
                .fontWeight(metrics.memoryGB >= 1.5 ? .semibold : .regular)

            if metrics.isRunning {
                Text(isNarrow ? metrics.formattedCPU : "CPU \(metrics.formattedCPU)")
                    .foregroundStyle(metrics.cpuPercent >= 50 ? Color.statusOrange : .secondary)
            }

            if !metrics.formattedDuration.isEmpty {
                Text(isNarrow ? metrics.formattedDuration : "今日 \(metrics.formattedDuration)")
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .font(.system(size: 10, design: .rounded))
        .lineLimit(1)
    }

    @ViewBuilder
    private var trailingActions: some View {
        if isOffSpace && !isHovered {
            Button(action: onGather) {
                Text(metrics.spaceStatus == .inNativeFullScreen ? "退全屏" : "收拢")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.onAccent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color.accentFill(0.85))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
        } else if isHovered && metrics.isRunning {
            HStack(spacing: 3) {
                if isOffSpace {
                    Button(action: onGather) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.onAccent)
                            .frame(width: 22, height: 22)
                            .background(Color.accentFill(0.85))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        onTooltip(hovering ? HoverTooltipInfo(
                            title: metrics.spaceStatus == .inNativeFullScreen ? "退出系统全屏" : "收拢到当前桌面（重启）",
                            detail: metrics.spaceStatus == .inNativeFullScreen
                                ? "退出 \(app.name) 的原生全屏并贴合剩余工作区。"
                                : "礼貌重启 \(app.name)，让它重新打开在当前桌面里。"
                        ) : nil)
                    }
                }

                Button(action: onRestart) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.10))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    onTooltip(hovering ? HoverTooltipInfo(
                        title: "重启 \(app.name)",
                        detail: "礼貌退出后重新启动，适合处理卡顿或内存泄漏。"
                    ) : nil)
                }

                Button(action: onQuit) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.statusRed.opacity(0.85))
                        .frame(width: 22, height: 22)
                        .background(Color.statusRed.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    onTooltip(hovering ? HoverTooltipInfo(
                        title: "退出 \(app.name)",
                        detail: "正常退出以释放内存（右键菜单可强制退出）。"
                    ) : nil)
                }
            }
            .transition(.opacity)
        }
    }

    private var cardBackground: Color {
        if isKeyboardSelected { return Color.accentColor.opacity(0.20) }
        if isInSplitPair && !metrics.isFrontmost { return Color.accentColor.opacity(0.09) }
        if isHovered { return Color.primary.opacity(0.10) }
        return Color.primary.opacity(0.045)
    }

    private var borderColor: Color {
        if isKeyboardSelected { return Color.accentColor.opacity(0.8) }
        if isInSplitPair { return Color.accentColor.opacity(0.55) }
        if isOverMemoryThreshold { return Color.statusRed.opacity(0.55) }
        if isOffSpace { return Color.statusOrange.opacity(0.35) }
        return Color.primary.opacity(isHovered ? 0.16 : 0.06)
    }
}

private struct HUDIconButton: View {
    let systemName: String
    let isActive: Bool
    let tooltip: HoverTooltipInfo
    let onHoverChanged: (HoverTooltipInfo?) -> Void
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .frame(width: 24, height: 24)
                .background(
                    isActive
                        ? Color.accentColor.opacity(0.18)
                        : (hovered ? Color.primary.opacity(0.10) : Color.clear)
                )
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            hovered = isHovering
            onHoverChanged(isHovering ? tooltip : nil)
        }
        .onChange(of: tooltip) { _, newTip in
            if hovered {
                onHoverChanged(newTip)
            }
        }
    }
}

private final class MenuActionHandler: NSObject {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }
    @objc func invoke() {
        handler()
    }
}

private struct DockPositionMenuButton: View {
    let currentPosition: DockPosition
    let onSelect: (DockPosition) -> Void
    let onHoverChanged: (HoverTooltipInfo?) -> Void

    @State private var hovered = false

    private var tooltip: HoverTooltipInfo {
        HoverTooltipInfo(
            title: "停靠方向：\(currentPosition.rawValue)",
            detail: "点击选择停靠位置（左侧 / 右侧 / 顶部 / 底部 / 菜单栏弹出）。"
        )
    }

    var body: some View {
        Button {
            onHoverChanged(nil)
            showDirectionMenu()
        } label: {
            Image(systemName: currentPosition.symbolName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.secondary)
                .frame(width: 24, height: 24)
                .background(hovered ? Color.primary.opacity(0.10) : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            hovered = isHovering
            onHoverChanged(isHovering ? tooltip : nil)
        }
        .onChange(of: currentPosition) { _, _ in
            if hovered {
                onHoverChanged(tooltip)
            }
        }
    }

    private func showDirectionMenu() {
        let menu = NSMenu()
        var retainedHandlers: [MenuActionHandler] = []

        let edgePositions: [(DockPosition, String)] = [
            (.left, "停靠在屏幕左侧"),
            (.right, "停靠在屏幕右侧"),
            (.top, "停靠在屏幕顶部"),
            (.bottom, "停靠在屏幕底部")
        ]

        for (pos, title) in edgePositions {
            let item = NSMenuItem(title: title, action: #selector(MenuActionHandler.invoke), keyEquivalent: "")
            let handler = MenuActionHandler { onSelect(pos) }
            retainedHandlers.append(handler)
            item.target = handler
            item.representedObject = handler
            item.state = (pos == currentPosition) ? .on : .off
            item.image = NSImage(systemSymbolName: pos.symbolName, accessibilityDescription: pos.rawValue)
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let popItem = NSMenuItem(title: "菜单栏弹出模式", action: #selector(MenuActionHandler.invoke), keyEquivalent: "")
        let popHandler = MenuActionHandler { onSelect(.popover) }
        retainedHandlers.append(popHandler)
        popItem.target = popHandler
        popItem.representedObject = popHandler
        popItem.state = (currentPosition == .popover) ? .on : .off
        popItem.image = NSImage(systemSymbolName: DockPosition.popover.symbolName, accessibilityDescription: "弹出")
        menu.addItem(popItem)

        withExtendedLifetime(retainedHandlers) {
            _ = menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }
}

// MARK: - ACP Sidebar / Strip Tiles

/// ACP 运行状态点：固定状态语义色，不跟随强调色（否则石墨强调色会与「未连接」灰色混淆）。
private func acpDotColor(for state: ACPAgentRunState) -> Color {
    switch state {
    case .disconnected: return .gray.opacity(0.55)
    case .connecting: return .yellow
    case .ready: return Color.statusGreen
    case .thinking: return .blue
    case .needsApproval: return Color.statusOrange
    case .error: return Color.statusRed
    }
}

@MainActor
private func acpTooltip(for session: ACPSessionController) -> HoverTooltipInfo {
    var parts: [String] = [session.agent.badgeText, "状态：\(session.runState.label)"]
    if !session.agent.versionText.isEmpty {
        parts.append("v\(session.agent.versionText)")
    }
    if session.childPID != nil {
        parts.append("内存 \(session.formattedMemory) · CPU \(session.formattedCPU)")
    }
    parts.append("点击打开内置 ACP 工作台")
    return HoverTooltipInfo(title: "\(session.agent.displayName) (ACP Agent)", detail: parts.joined(separator: " · "))
}

private struct ACPCompactEdgeTile: View {
    @ObservedObject var session: ACPSessionController
    let isActive: Bool
    let onSelect: () -> Void
    let onTooltip: (HoverTooltipInfo?) -> Void

    @State private var isHovered = false

    private var tileBG: Color {
        if isActive { return Color.accentColor.opacity(0.24) }
        return isHovered ? Color.primary.opacity(0.11) : Color.accentColor.opacity(0.08)
    }

    private var tileBorder: Color {
        if isActive { return Color.accentColor.opacity(0.85) }
        if session.runState == .needsApproval { return Color.statusOrange.opacity(0.8) }
        return Color.primary.opacity(isHovered ? 0.22 : 0.10)
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 2) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: session.agent.symbolName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 28, height: 28)
                            .background(Color.accentColor.opacity(0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                        Text("ACP")
                            .font(.system(size: 6.5, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.onAccent)
                            .padding(.horizontal, 2.5)
                            .padding(.vertical, 0.5)
                            .background(Color.accentFill(0.9))
                            .clipShape(Capsule())
                            .offset(x: 4, y: -3)
                    }

                    Circle()
                        .fill(acpDotColor(for: session.runState))
                        .frame(width: 7.5, height: 7.5)
                        .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
                }

                Text(session.runState == .needsApproval ? "审批" : (session.childPID != nil ? session.formattedMemory.replacingOccurrences(of: " ", with: "") : "ACP"))
                    .font(.system(size: 8, weight: .medium, design: .rounded))
                    .foregroundStyle(session.runState == .needsApproval ? Color.statusOrange : Color.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(tileBG)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tileBorder, lineWidth: isActive ? 1.4 : 0.8)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            onTooltip(hovering ? acpTooltip(for: session) : nil)
        }
    }
}

private struct ACPExpandedEdgeRow: View {
    @ObservedObject var session: ACPSessionController
    let isActive: Bool
    let onSelect: () -> Void
    let onTooltip: (HoverTooltipInfo?) -> Void

    @State private var isHovered = false

    /// 绿 = 已完成 ACP 握手验证，蓝 = 未验证；固定语义色，避免与绿色强调色下的「已验证」混淆。
    private var badgeColor: Color {
        session.agent.isVerified ? Color.statusGreen : Color.blue
    }

    private var subtitleText: String {
        if session.childPID != nil {
            return "\(session.runState.label) · \(session.formattedMemory) · \(session.formattedCPU)"
        }
        return "\(session.runState.label) · 点击打开对话"
    }

    private var rowBackground: Color {
        if isActive { return Color.accentColor.opacity(0.22) }
        return isHovered ? Color.primary.opacity(0.10) : Color.accentColor.opacity(0.06)
    }

    private var rowBorder: Color {
        if isActive { return Color.accentColor.opacity(0.8) }
        if session.runState == .needsApproval { return Color.statusOrange.opacity(0.75) }
        return Color.primary.opacity(0.08)
    }

    var body: some View {
        Button(action: onSelect) {
            rowContent
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            onTooltip(hovering ? acpTooltip(for: session) : nil)
        }
    }

    private var rowContent: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: session.agent.symbolName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.16))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                Circle()
                    .fill(acpDotColor(for: session.runState))
                    .frame(width: 7.5, height: 7.5)
                    .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(session.agent.displayName)
                        .font(.system(size: 12.5, weight: isActive ? .semibold : .medium))
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(session.agent.badgeText)
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(badgeColor.opacity(0.16))
                        .clipShape(Capsule())
                }

                Text(subtitleText)
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(session.runState == .needsApproval ? Color.statusOrange : Color.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(rowBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(rowBorder, lineWidth: isActive ? 1.3 : 0.8)
        )
    }
}

private struct ACPHorizontalChip: View {
    @ObservedObject var session: ACPSessionController
    let isActive: Bool
    let isCompact: Bool
    let onSelect: () -> Void
    let onTooltip: (HoverTooltipInfo?) -> Void

    @State private var isHovered = false

    private var chipBG: Color {
        if isActive { return Color.accentColor.opacity(0.24) }
        return isHovered ? Color.primary.opacity(0.12) : Color.accentColor.opacity(0.08)
    }

    private var chipBorder: Color {
        if isActive { return Color.accentColor.opacity(0.85) }
        if session.runState == .needsApproval { return Color.statusOrange.opacity(0.75) }
        return Color.accentColor.opacity(0.25)
    }

    var body: some View {
        Button(action: onSelect) {
            chipContent
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            onTooltip(hovering ? acpTooltip(for: session) : nil)
        }
    }

    private var chipContent: some View {
        HStack(spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: session.agent.symbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 26, height: 26)
                    .background(Color.accentColor.opacity(0.18))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                Circle()
                    .fill(acpDotColor(for: session.runState))
                    .frame(width: 7, height: 7)
                    .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
            }

            if !isCompact {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(session.agent.displayName)
                            .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                            .lineLimit(1)
                        Text("ACP")
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(session.runState.label)
                        .font(.system(size: 9.5, design: .rounded))
                        .foregroundStyle(session.runState == .needsApproval ? Color.statusOrange : Color.secondary)
                }
            }
        }
        .padding(.horizontal, isCompact ? 6 : 8)
        .padding(.vertical, 4)
        .background(chipBG)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(chipBorder, lineWidth: isActive ? 1.3 : 0.8)
        )
    }
}

// MARK: - Unified Collapsible ACP Hub (Slot 1)

@MainActor
private func acpHubTooltip(for store: StageStore) -> HoverTooltipInfo {
    let names = store.acpSessions.map(\.agent.displayName).joined(separator: " / ")
    let slotBadge = store.hotKeyScheme.slotBadge(1)
    var detail = "共 \(store.acpSessions.count) 个 ACP 代理（\(names)）"
    if let slotBadge {
        detail += " · 按 \(slotBadge) 秒切内置 ACP 工作台"
    }
    if store.acpApprovalCount > 0 {
        detail = "\(store.acpApprovalCount) 个代理等待审批 · " + detail
    }
    return HoverTooltipInfo(title: slotBadge.map { "ACP AI 工作台 (\($0))" } ?? "ACP AI 工作台", detail: detail)
}

private struct ACPCompactHubTile: View {
    @ObservedObject var store: StageStore
    let onOpenWorkspace: () -> Void
    let onToggleExpand: () -> Void
    let onTooltip: (HoverTooltipInfo?) -> Void

    @State private var isHovered = false

    private var aggState: ACPAgentRunState { store.aggregateACPState }
    private var isActive: Bool { store.isACPWorkspaceVisible }

    private var tileBG: Color {
        if isActive { return Color.accentColor.opacity(0.24) }
        return isHovered ? Color.primary.opacity(0.11) : Color.accentColor.opacity(0.10)
    }

    private var tileBorder: Color {
        if isActive { return Color.accentColor.opacity(0.85) }
        if aggState == .needsApproval { return Color.statusOrange.opacity(0.8) }
        return Color.accentColor.opacity(0.32)
    }

    var body: some View {
        VStack(spacing: 3) {
            Button(action: onOpenWorkspace) {
                VStack(spacing: 2) {
                    ZStack(alignment: .bottomTrailing) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "sparkles.rectangle.stack.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 28, height: 28)
                                .background(Color.accentColor.opacity(0.18))
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                            if let badge = store.hotKeyScheme.slotBadge(1) {
                                Text(badge)
                                    .font(.system(size: 6.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(Color.onAccent)
                                    .padding(.horizontal, 2.5)
                                    .padding(.vertical, 0.5)
                                    .background(Color.accentFill(0.92))
                                    .clipShape(Capsule())
                                    .offset(x: 4, y: -3)
                            }
                        }

                        Circle()
                            .fill(acpDotColor(for: aggState))
                            .frame(width: 7.5, height: 7.5)
                            .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
                    }

                    Text(store.acpApprovalCount > 0 ? "审批" : "ACP")
                        .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(store.acpApprovalCount > 0 ? Color.statusOrange : Color.primary.opacity(0.85))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 6)
                .padding(.bottom, 3)
            }
            .buttonStyle(.plain)

            Button(action: onToggleExpand) {
                HStack(spacing: 2) {
                    Image(systemName: store.isACPExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7.5, weight: .bold))
                    Text("\(store.acpSessions.count)")
                        .font(.system(size: 8, weight: .semibold, design: .rounded))
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2.5)
                .background(Color.primary.opacity(0.06))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                onTooltip(hovering ? HoverTooltipInfo(
                    title: store.isACPExpanded ? "折叠 ACP 代理列表" : "展开 ACP 代理列表",
                    detail: "展开后可单独查看并直达每个 ACP Agent（共 \(store.acpSessions.count) 个）。"
                ) : nil)
            }
        }
        .background(tileBG)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tileBorder, lineWidth: isActive ? 1.4 : 0.9)
        )
        .onHover { hovering in
            isHovered = hovering
            onTooltip(hovering ? acpHubTooltip(for: store) : nil)
        }
    }
}

private struct ACPExpandedHubCard: View {
    @ObservedObject var store: StageStore
    let isNarrow: Bool
    let onOpenWorkspace: () -> Void
    let onToggleExpand: () -> Void
    let onTooltip: (HoverTooltipInfo?) -> Void

    @State private var isHovered = false

    private var aggState: ACPAgentRunState { store.aggregateACPState }
    private var isActive: Bool { store.isACPWorkspaceVisible }

    private var subtitleText: String {
        if store.acpApprovalCount > 0 {
            return "\(store.acpApprovalCount) 个待审批 · \(store.acpSessions.count) 代理"
        }
        return "\(store.acpSessions.count) 个代理 · \(store.acpCompactMemory)"
    }

    private var cardBG: Color {
        if isActive { return Color.accentColor.opacity(0.22) }
        return isHovered ? Color.primary.opacity(0.11) : Color.accentColor.opacity(0.08)
    }

    private var cardBorder: Color {
        if isActive { return Color.accentColor.opacity(0.85) }
        if aggState == .needsApproval { return Color.statusOrange.opacity(0.75) }
        return Color.accentColor.opacity(0.30)
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onOpenWorkspace) {
                HStack(spacing: 8) {
                    ZStack(alignment: .bottomTrailing) {
                        Image(systemName: "sparkles.rectangle.stack.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 28, height: 28)
                            .background(Color.accentColor.opacity(0.18))
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                        Circle()
                            .fill(acpDotColor(for: aggState))
                            .frame(width: 7.5, height: 7.5)
                            .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("ACP 工作台")
                                .font(.system(size: isNarrow ? 12.5 : 13, weight: .semibold))
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            if let badge = store.hotKeyScheme.slotBadge(1) {
                                Text(badge)
                                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(Color.onAccent)
                                    .padding(.horizontal, 4.5)
                                    .padding(.vertical, 1)
                                    .background(Color.accentFill(0.85))
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                        }

                        Text(subtitleText)
                            .font(.system(size: 10, design: .rounded))
                            .foregroundStyle(store.acpApprovalCount > 0 ? Color.statusOrange : Color.secondary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onToggleExpand) {
                Image(systemName: store.isACPExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 26)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                onTooltip(hovering ? HoverTooltipInfo(
                    title: store.isACPExpanded ? "折叠 ACP 代理列表" : "展开 ACP 代理列表",
                    detail: "点击展开或收起各个本地 ACP Agent 子项。"
                ) : nil)
            }
        }
        .padding(.horizontal, isNarrow ? 8 : 10)
        .padding(.vertical, 7)
        .background(cardBG)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: isActive ? 1.3 : 0.9)
        )
        .onHover { hovering in
            isHovered = hovering
            onTooltip(hovering ? acpHubTooltip(for: store) : nil)
        }
    }
}

private struct ACPHorizontalHubChip: View {
    @ObservedObject var store: StageStore
    let isCompact: Bool
    let onOpenWorkspace: () -> Void
    let onToggleExpand: () -> Void
    let onTooltip: (HoverTooltipInfo?) -> Void

    @State private var isHovered = false

    private var aggState: ACPAgentRunState { store.aggregateACPState }
    private var isActive: Bool { store.isACPWorkspaceVisible }

    private var chipBG: Color {
        if isActive { return Color.accentColor.opacity(0.24) }
        return isHovered ? Color.primary.opacity(0.12) : Color.accentColor.opacity(0.10)
    }

    private var chipBorder: Color {
        if isActive { return Color.accentColor.opacity(0.85) }
        if aggState == .needsApproval { return Color.statusOrange.opacity(0.8) }
        return Color.accentColor.opacity(0.32)
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onOpenWorkspace) {
                HStack(spacing: 6) {
                    ZStack(alignment: .bottomTrailing) {
                        Image(systemName: "sparkles.rectangle.stack.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 26, height: 26)
                            .background(Color.accentColor.opacity(0.18))
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                        Circle()
                            .fill(acpDotColor(for: aggState))
                            .frame(width: 7, height: 7)
                            .overlay(Circle().stroke(Color.contrastInk(0.65), lineWidth: 1))
                    }

                    if !isCompact {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 4) {
                                Text("ACP")
                                    .font(.system(size: 11.5, weight: .semibold))
                                if let badge = store.hotKeyScheme.slotBadge(1) {
                                    Text(badge)
                                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                                        .foregroundStyle(Color.onAccent)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 0.5)
                                        .background(Color.accentFill(0.85))
                                        .clipShape(RoundedRectangle(cornerRadius: 3.5))
                                }
                            }
                            Text(store.acpApprovalCount > 0 ? "\(store.acpApprovalCount) 待审批" : "\(store.acpSessions.count) 代理")
                                .font(.system(size: 9.5, design: .rounded))
                                .foregroundStyle(store.acpApprovalCount > 0 ? Color.statusOrange : Color.secondary)
                        }
                    }
                }
            }
            .buttonStyle(.plain)

            Button(action: onToggleExpand) {
                Image(systemName: store.isACPExpanded ? "chevron.left" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 24)
                    .background(Color.primary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                onTooltip(hovering ? HoverTooltipInfo(
                    title: store.isACPExpanded ? "折叠 ACP 代理" : "展开 ACP 代理",
                    detail: "点击展开或收起各个本地 ACP Agent。"
                ) : nil)
            }
        }
        .padding(.leading, isCompact ? 5 : 8)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .background(chipBG)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(chipBorder, lineWidth: isActive ? 1.3 : 0.9)
        )
        .onHover { hovering in
            isHovered = hovering
            onTooltip(hovering ? acpHubTooltip(for: store) : nil)
        }
    }
}
