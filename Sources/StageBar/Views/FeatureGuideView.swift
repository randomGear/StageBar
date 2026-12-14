import AppKit
import Combine
import SwiftUI

/// 偏好设置「通用」页顶部的五幕核心功能原生微缩动画导览。
enum FeatureGuideTopic: String, CaseIterable, Identifiable {
    case focusStage
    case splitScreen
    case crossSpace
    case quickSwitchMascot
    case aiCollaboration

    var id: String { rawValue }

    var pillTitle: String {
        switch self {
        case .focusStage: return "专注舞台"
        case .splitScreen: return "⇧ 双窗分屏"
        case .crossSpace: return "跨桌面收拢"
        case .quickSwitchMascot: return "快切与过场"
        case .aiCollaboration: return "AI 协作收件"
        }
    }

    var symbolName: String {
        switch self {
        case .focusStage: return "eye.slash.fill"
        case .splitScreen: return "rectangle.split.2x1.fill"
        case .crossSpace: return "rectangle.on.rectangle.angled"
        case .quickSwitchMascot: return "keyboard.fill"
        case .aiCollaboration: return "tray.full.fill"
        }
    }

    var headline: String {
        switch self {
        case .focusStage:
            return "单页专注模式（默认开启）：桌面永远只留当前舞台"
        case .splitScreen:
            return "按住 ⇧ Shift 点击：一键双窗并排分屏"
        case .crossSpace:
            return "跨桌面（Space）感知与一键收拢"
        case .quickSwitchMascot:
            return "槽位快捷键盲切 & 糯米小人拖入过场"
        case .aiCollaboration:
            return "多 Owner 红点收件 + 纯 ACP 后台自动接力"
        }
    }

    var detail: String {
        switch self {
        case .focusStage:
            return "切换应用时自动把停靠栏里的其他受管应用 ⌘H 暂藏后台（进程不断、零叠窗），未接管的便签/聊天小窗原位保留。拨动下方「单页专注模式」开关可实时对比。"
        case .splitScreen:
            return "普通左键点击单窗铺满；按住 ⇧ Shift 点击另一个应用（或右键菜单选分屏），立即按设定比例左右并排贴合。"
        case .crossSpace:
            return "自动探测应用在当前桌面还是其他桌面/全屏空间，无需来回滑屏找窗口，在右键菜单或「发现」抽屉一键收拢回眼前。"
        case .quickSwitchMascot:
            return "用 ⌥1 ~ ⌥9 直达固定槽位，或按住修饰键加方向键「松开即切」；切换时支持聚焦微光或星标糯米小人把窗口拖入舞台。"
        case .aiCollaboration:
            return "自动识别项目的指挥端 Owner App，后台纯 ACP 角色（开发 ⇄ 审查）自动接力；需验收或待审批时响提示音并亮红点，收件即自动消点。"
        }
    }
}

struct FeatureGuideCardView: View {
    @ObservedObject var store: StageStore

    @State private var selectedTopic: FeatureGuideTopic = .focusStage
    @State private var tick: Int = 0
    @State private var isVisible = false

    /// 100ms 节拍驱动五幕微缩剧场（包含 6 帧糯米小人奔跑与弹簧阶段切换），仅在通用页可见时推进。
    private let clock = Timer.publish(every: 0.10, on: .main, in: .common).autoconnect()

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            topicSelectorRow

            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.primary.opacity(0.04))

                GuideWallpaperDots()
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))

                sceneContent
                    .padding(10)
            }
            .frame(height: 156)
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
            )

            footerDescriptionRow
        }
        .padding(.vertical, 4)
        .onAppear {
            isVisible = true
            tick = 0
        }
        .onDisappear {
            isVisible = false
        }
        .onReceive(clock) { _ in
            guard isVisible, !reduceMotion else { return }
            tick = (tick + 1) % 4800
        }
    }

    private var topicSelectorRow: some View {
        HStack(spacing: 5) {
            ForEach(FeatureGuideTopic.allCases) { topic in
                let active = (selectedTopic == topic)
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.84)) {
                        selectedTopic = topic
                        tick = 0
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: topic.symbolName)
                            .font(.system(size: 10, weight: .semibold))
                        Text(topic.pillTitle)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .foregroundStyle(active ? Color.onAccent : Color.primary.opacity(0.78))
                    .background(
                        Capsule()
                            .fill(active ? Color.accentFill(0.95) : Color.primary.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 2)

            if !reduceMotion {
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                        tick = 0
                    }
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("重播当前动画")
            }
        }
    }

    @ViewBuilder
    private var sceneContent: some View {
        switch selectedTopic {
        case .focusStage:
            FocusStageMiniScene(focusEnabled: store.focusMode, tick: reduceMotion ? 18 : tick)
        case .splitScreen:
            SplitScreenMiniScene(leftFraction: store.splitRatio.leftFraction, tick: reduceMotion ? 20 : tick)
        case .crossSpace:
            CrossSpaceMiniScene(tick: reduceMotion ? 22 : tick)
        case .quickSwitchMascot:
            MascotSwitchMiniScene(
                slotBadge: store.hotKeyScheme.slotBadge(2) ?? "⌥2",
                tick: reduceMotion ? 24 : tick,
                reduceMotion: reduceMotion
            )
        case .aiCollaboration:
            AICollabMiniScene(tick: reduceMotion ? 24 : tick)
        }
    }

    private var footerDescriptionRow: some View {
        HStack(alignment: .bottom, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(selectedTopic.headline)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(selectedTopic.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            contextualActionButton
        }
    }

    @ViewBuilder
    private var contextualActionButton: some View {
        switch selectedTopic {
        case .focusStage:
            Button {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                    store.toggleFocusMode()
                }
            } label: {
                Label(
                    store.focusMode ? "专注已开启" : "专注已关闭",
                    systemImage: store.focusMode ? "checkmark.circle.fill" : "circle"
                )
                .font(.system(size: 11, weight: .semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .foregroundStyle(store.focusMode ? Color.onAccent : Color.primary)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(store.focusMode ? Color.accentFill(0.92) : Color.primary.opacity(0.08))
                )
            }
            .buttonStyle(.plain)
        case .splitScreen, .crossSpace:
            Button("工作区设置 →") {
                store.selectedSettingsTab = .workspace
            }
            .controlSize(.small)
        case .quickSwitchMascot:
            Button("快捷键设置 →") {
                store.selectedSettingsTab = .hotKeys
            }
            .controlSize(.small)
        case .aiCollaboration:
            Button("AI 协作设置 →") {
                store.selectedSettingsTab = .aiCollaboration
            }
            .controlSize(.small)
        }
    }
}

// MARK: - 微缩桌面背景点阵与通用小积木

private struct GuideWallpaperDots: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            let step: CGFloat = 14
            var y: CGFloat = 8
            while y < size.height {
                var x: CGFloat = 8
                while x < size.width {
                    path.addEllipse(in: CGRect(x: x, y: y, width: 1.4, height: 1.4))
                    x += step
                }
                y += step
            }
            context.fill(path, with: .color(Color.primary.opacity(0.09)))
        }
        .allowsHitTesting(false)
    }
}

private struct MiniDockRail<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 6) {
            content
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 5)
        .frame(width: 38)
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.8)
        )
    }
}

private struct MiniDockAppTile: View {
    let label: String
    let isActive: Bool
    var showRunningDot: Bool = true
    var unreadCount: Int = 0
    var shiftTag: Bool = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(isActive ? Color.accentFill(0.95) : Color.primary.opacity(0.09))
                .frame(width: 26, height: 26)

            Text(label)
                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                .foregroundStyle(isActive ? Color.onAccent : Color.primary.opacity(0.82))

            if showRunningDot {
                Circle()
                    .fill(Color.statusGreen)
                    .frame(width: 5, height: 5)
                    .offset(x: 8.5, y: 8.5)
            }

            if unreadCount > 0 {
                Text("\(unreadCount)")
                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.onAccent)
                    .padding(.horizontal, 3.5)
                    .padding(.vertical, 0.5)
                    .background(Capsule().fill(Color.statusRed))
                    .offset(x: 9, y: -9)
                    .transition(.scale.combined(with: .opacity))
            }

            if shiftTag {
                Text("⇧")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Color.onAccent)
                    .padding(.horizontal, 3)
                    .background(Capsule().fill(Color.statusOrange))
                    .offset(x: -8, y: -9)
            }
        }
        .frame(width: 28, height: 28)
    }
}

private struct MiniWindowChrome: View {
    let title: String
    let badge: String?
    let isHighlighted: Bool
    var subtitle: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Circle().fill(Color.statusRed.opacity(0.85)).frame(width: 5.5, height: 5.5)
                Circle().fill(Color.statusOrange.opacity(0.85)).frame(width: 5.5, height: 5.5)
                Circle().fill(Color.statusGreen.opacity(0.85)).frame(width: 5.5, height: 5.5)
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.leading, 2)
                Spacer(minLength: 2)
                if let badge {
                    Text(badge)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHighlighted ? Color.onAccent : .secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(isHighlighted ? Color.accentFill(0.92) : Color.primary.opacity(0.08))
                        )
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4.5)
            .background(Color.primary.opacity(0.06))

            VStack(alignment: .leading, spacing: 4) {
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.primary.opacity(0.10))
                    .frame(height: 5)
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.primary.opacity(0.07))
                    .frame(width: 86, height: 5)
            }
            .padding(7)
            Spacer(minLength: 0)
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isHighlighted ? Color.accentFill(0.9) : Color.primary.opacity(0.16),
                    lineWidth: isHighlighted ? 1.5 : 0.9
                )
        )
        .shadow(color: Color.shadowInk(isHighlighted ? 0.16 : 0.08), radius: isHighlighted ? 6 : 3, x: 0, y: 2)
    }
}

// MARK: - 第 1 幕：专注舞台（实时联动 store.focusMode）

private struct FocusStageMiniScene: View {
    let focusEnabled: Bool
    let tick: Int

    /// 每 4.0 秒完成一次「在编辑器 A → 切换到小窗口终端 >_」循环。
    private var switchedToTerminal: Bool {
        (tick % 40) >= 12
    }

    var body: some View {
        HStack(spacing: 10) {
            MiniDockRail {
                MiniDockAppTile(label: "A", isActive: !switchedToTerminal)
                MiniDockAppTile(label: "C", isActive: false)
                MiniDockAppTile(label: ">_", isActive: switchedToTerminal)
            }

            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let hideOld = focusEnabled && switchedToTerminal

                ZStack(alignment: .topLeading) {
                    // 旧受管窗口 #2：Chrome
                    MiniWindowChrome(
                        title: "Chrome · 文档",
                        badge: hideOld ? "⌘H 暂藏" : "叠在背后",
                        isHighlighted: false
                    )
                    .frame(width: w * 0.66, height: h * 0.78)
                    .offset(x: hideOld ? -22 : w * 0.10, y: hideOld ? 18 : 6)
                    .scaleEffect(hideOld ? 0.84 : 1.0)
                    .opacity(hideOld ? 0.0 : 0.74)

                    // 旧受管窗口 #1：Antigravity
                    MiniWindowChrome(
                        title: "Antigravity · 代码",
                        badge: !switchedToTerminal ? "前台活跃" : "叠在背后",
                        isHighlighted: !switchedToTerminal,
                        subtitle: !switchedToTerminal ? "点击左侧 >_ 切换到小窗终端…" : "未开专注时旧窗一直垫在底下"
                    )
                    .frame(width: !switchedToTerminal ? w * 0.72 : w * 0.64, height: !switchedToTerminal ? h * 0.86 : h * 0.76)
                    .offset(x: hideOld ? -24 : (!switchedToTerminal ? 2 : 16), y: hideOld ? 12 : (!switchedToTerminal ? 2 : 14))
                    .scaleEffect(hideOld ? 0.84 : 1.0)
                    .opacity(hideOld ? 0.0 : (!switchedToTerminal ? 1.0 : 0.82))

                    // 切过来的目标中小窗：Terminal
                    if switchedToTerminal {
                        MiniWindowChrome(
                            title: "Terminal — zsh（非全屏小窗）",
                            badge: "当前舞台",
                            isHighlighted: true,
                            subtitle: focusEnabled
                                ? "背后旧受管窗已自动 ⌘H 清场，只露清爽壁纸"
                                : "专注关闭：背后叠着 2 层旧窗口，视觉杂乱"
                        )
                        .frame(width: w * 0.62, height: h * 0.72)
                        .offset(x: 8, y: 10)
                        .transition(.scale(scale: 0.94).combined(with: .opacity))
                    }

                    // 右下角未接管小工具：始终不受影响
                    VStack(alignment: .leading, spacing: 2) {
                        Text("📌 便签 / 微信")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("未接管 · 始终保留")
                            .font(.system(size: 8.5))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color(nsColor: .windowBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.22), style: StrokeStyle(lineWidth: 0.9, dash: [3, 2]))
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)

                    // 左下角实时状态胶囊
                    Text(
                        focusEnabled
                            ? (switchedToTerminal ? "✓ 已自动 ⌘H 暂藏 A、C（侧栏绿点常亮，进程不断）" : "准备切换应用…")
                            : "⚠ 专注已关闭：桌面同时叠压 3 个受管窗口"
                    )
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(focusEnabled ? Color.statusGreen : Color.statusOrange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(Color(nsColor: .windowBackgroundColor).opacity(0.94))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder((focusEnabled ? Color.statusGreen : Color.statusOrange).opacity(0.35), lineWidth: 0.8)
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
                .animation(.spring(response: 0.42, dampingFraction: 0.82), value: switchedToTerminal)
                .animation(.spring(response: 0.36, dampingFraction: 0.82), value: focusEnabled)
            }
        }
    }
}

// MARK: - 第 2 幕：⇧ Shift 一键双窗并排分屏

private struct SplitScreenMiniScene: View {
    let leftFraction: CGFloat
    let tick: Int

    private var phase: Int {
        let step = tick % 42
        if step < 11 { return 0 }      // 单窗铺满
        if step < 17 { return 1 }      // 亮起 ⇧ Shift 提示
        return 2                       // 左右并排贴合
    }

    var body: some View {
        HStack(spacing: 10) {
            MiniDockRail {
                MiniDockAppTile(label: "A", isActive: true)
                MiniDockAppTile(label: "C", isActive: phase == 2, shiftTag: phase >= 1)
                MiniDockAppTile(label: ">_", isActive: false)
            }

            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let gap: CGFloat = 6
                let isSplit = (phase == 2)
                let leftW = isSplit ? ((w - gap) * leftFraction) : w
                let rightW = max(60, w - gap - leftW)

                ZStack(alignment: .topLeading) {
                    MiniWindowChrome(
                        title: "Antigravity",
                        badge: isSplit ? "左主窗" : "单窗铺满",
                        isHighlighted: true,
                        subtitle: isSplit ? "自动收缩让出右半区" : "普通点击：占满整个剩余工作区"
                    )
                    .frame(width: leftW, height: h)

                    if isSplit {
                        MiniWindowChrome(
                            title: "Chrome",
                            badge: "⇧ 右副窗",
                            isHighlighted: true,
                            subtitle: "按住 ⇧ 点击第二个图标秒拼双屏"
                        )
                        .frame(width: rightW, height: h)
                        .offset(x: leftW + gap, y: 0)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }

                    if phase == 1 {
                        Text("按住 ⇧ Shift 点击「C」…")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.onAccent)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Color.statusOrange))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.42, dampingFraction: 0.82), value: phase)
                .animation(.spring(response: 0.36, dampingFraction: 0.84), value: leftFraction)
            }
        }
    }
}

// MARK: - 第 3 幕：跨桌面（Space）探测与一键收拢

private struct CrossSpaceMiniScene: View {
    let tick: Int

    private var gathered: Bool {
        (tick % 40) >= 16
    }

    var body: some View {
        HStack(spacing: 10) {
            MiniDockRail {
                MiniDockAppTile(label: "A", isActive: !gathered)
                MiniDockAppTile(label: "N", isActive: gathered)
            }

            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let leftSpaceW = w * 0.63
                let rightSpaceW = w - leftSpaceW - 8

                ZStack(alignment: .topLeading) {
                    // 当前桌面 1 容器
                    VStack(alignment: .leading) {
                        Text("当前桌面 1")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(7)
                    .frame(width: leftSpaceW, height: h, alignment: .topLeading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.accentFill(0.35), lineWidth: 1)
                    )

                    // 远端桌面 2 容器
                    VStack(alignment: .leading) {
                        Text("桌面 2（异屏）")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(7)
                    .frame(width: rightSpaceW, height: h, alignment: .topLeading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    )
                    .offset(x: leftSpaceW + 8, y: 0)

                    // 飞越桌面边界收拢回来的 Notes 窗口
                    MiniWindowChrome(
                        title: "Notes",
                        badge: gathered ? "已收拢至当前屏" : "散落在异屏",
                        isHighlighted: gathered,
                        subtitle: gathered ? "无需切屏寻找，已在当前桌面贴合就位" : "点击「收拢到当前桌面」…"
                    )
                    .frame(
                        width: gathered ? (leftSpaceW - 14) : (rightSpaceW - 14),
                        height: gathered ? (h - 30) : (h - 46)
                    )
                    .offset(
                        x: gathered ? 7 : (leftSpaceW + 15),
                        y: gathered ? 23 : 28
                    )
                }
                .animation(.spring(response: 0.48, dampingFraction: 0.80), value: gathered)
            }
        }
    }
}

// MARK: - 第 4 幕：快捷键盲切 & 真实 6 帧糯米小人拖入过场

private struct MascotSwitchMiniScene: View {
    let slotBadge: String
    let tick: Int
    let reduceMotion: Bool

    private static let runFrames: [NSImage] = (0...5).compactMap { loadMascot("MascotRun\($0)") }
    private static let wipeFrames: [NSImage] = [1, 2].compactMap { loadMascot("MascotWipe\($0)") }

    private static func loadMascot(_ name: String) -> NSImage? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }

    var body: some View {
        let cycle = tick % 36 // 3.6s 一轮：0~5 按键 -> 6~21 小人狂蹬拖窗 -> 22~35 落位擦汗
        let progress: CGFloat = {
            if reduceMotion { return 1.0 }
            if cycle < 6 { return 0.0 }
            if cycle >= 22 { return 1.0 }
            return CGFloat(cycle - 6) / 16.0
        }()
        let isDragging = !reduceMotion && (6..<22).contains(cycle)
        let isWiping = reduceMotion || cycle >= 22

        HStack(spacing: 10) {
            MiniDockRail {
                MiniDockAppTile(label: "1", isActive: cycle < 4 && !reduceMotion)
                MiniDockAppTile(label: "2", isActive: reduceMotion || cycle >= 4)
                MiniDockAppTile(label: "3", isActive: false)
            }

            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let targetW = w * 0.78
                let winX = -targetW * 0.65 * (1.0 - progress) + 6

                ZStack(alignment: .topLeading) {
                    MiniWindowChrome(
                        title: "第 2 槽位应用 · 已切入舞台",
                        badge: slotBadge,
                        isHighlighted: progress >= 0.95,
                        subtitle: isWiping ? "糯米小人拖入落位（亦可选零延迟微光聚焦）" : "星标糯米小人奋力把目标窗口拖入舞台…"
                    )
                    .frame(width: targetW, height: h - 12)
                    .offset(x: winX, y: 6)
                    .opacity(0.35 + 0.65 * Double(progress))

                    // 真实糯米小人精灵帧
                    if let mascotImage = currentMascotFrame(cycle: cycle, isDragging: isDragging) {
                        Image(nsImage: mascotImage)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 48, height: 48)
                            .offset(
                                x: min(w - 54, max(8, winX + targetW - 22)),
                                y: h - 54
                            )
                    }

                    // 右上角按键触发提示
                    HStack(spacing: 4) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 10, weight: .semibold))
                        Text("按下 \(slotBadge)")
                            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(Color.onAccent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.accentFill(0.92)))
                    .scaleEffect((cycle < 6 && !reduceMotion) ? 1.08 : 1.0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
                .animation(.easeOut(duration: 0.10), value: cycle)
            }
        }
    }

    private func currentMascotFrame(cycle: Int, isDragging: Bool) -> NSImage? {
        if isDragging, !Self.runFrames.isEmpty {
            return Self.runFrames[cycle % Self.runFrames.count]
        }
        if !Self.wipeFrames.isEmpty {
            return Self.wipeFrames[(cycle / 3) % Self.wipeFrames.count]
        }
        return Self.runFrames.first
    }
}

// MARK: - 第 5 幕：多 Owner 红点收件 + 纯 ACP 后台自动接力

private struct AICollabMiniScene: View {
    let tick: Int

    /// 0: developer 运行中 -> 1: 自动接力给 reviewer -> 2: 汇报给 Owner 亮红点 1 + 提示音 -> 3: 收件后红点自动熄灭
    private var stage: Int {
        let step = tick % 48
        if step < 12 { return 0 }
        if step < 24 { return 1 }
        if step < 36 { return 2 }
        return 3
    }

    var body: some View {
        HStack(spacing: 10) {
            MiniDockRail {
                MiniDockAppTile(
                    label: "A",
                    isActive: stage >= 2,
                    unreadCount: stage == 2 ? 1 : 0
                )
                MiniDockAppTile(label: "AI", isActive: stage < 2)
            }

            HStack(spacing: 8) {
                // 左卡：指挥端 Owner App
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Text("Owner 指挥端")
                            .font(.system(size: 10.5, weight: .semibold))
                        Spacer(minLength: 2)
                        statusPill(
                            text: stage == 2 ? "🔔 新收件 1" : (stage == 3 ? "✓ 已收消点" : "安静免轮询"),
                            color: stage == 2 ? Color.statusRed : (stage == 3 ? Color.statusGreen : .secondary)
                        )
                    }
                    Text(
                        stage == 2
                            ? "图标亮红点并响 Glass 提示音，等待按需收件"
                            : (stage == 3 ? "调用 check_inbox 收件，红点瞬间自动清零" : "无 60s 定时器打扰，平时完全静默")
                    )
                    .font(.system(size: 9.8))
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    Spacer(minLength: 0)
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(stage >= 2 ? Color.accentFill(0.85) : Color.primary.opacity(0.14), lineWidth: stage >= 2 ? 1.4 : 0.9)
                )

                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)

                // 右卡：纯 ACP 执行池
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Text("纯 ACP 执行池")
                            .font(.system(size: 10.5, weight: .semibold))
                        Spacer(minLength: 2)
                        statusPill(
                            text: stage == 0 ? "dev 运行中" : (stage == 1 ? "review 接力" : "空闲"),
                            color: stage < 2 ? Color.statusGreen : .secondary
                        )
                    }

                    HStack(spacing: 4) {
                        roleStepBadge("developer", active: stage == 0, done: stage > 0)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                        roleStepBadge("reviewer", active: stage == 1, done: stage > 1)
                    }

                    Text(stage < 2 ? "无头 ACP 后台自动接力流转" : "空闲自动回收内存，重发原位复用")
                        .font(.system(size: 9.8))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .windowBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(stage < 2 ? Color.statusGreen.opacity(0.75) : Color.primary.opacity(0.14), lineWidth: stage < 2 ? 1.4 : 0.9)
                )
            }
            .animation(.spring(response: 0.38, dampingFraction: 0.84), value: stage)
        }
    }

    private func statusPill(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    private func roleStepBadge(_ name: String, active: Bool, done: Bool) -> some View {
        HStack(spacing: 2.5) {
            Image(systemName: done ? "checkmark.circle.fill" : (active ? "bolt.fill" : "circle"))
                .font(.system(size: 8.5))
            Text(name)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
        }
        .foregroundStyle(active ? Color.onAccent : (done ? Color.statusGreen : .secondary))
        .padding(.horizontal, 5.5)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(active ? Color.accentFill(0.9) : Color.primary.opacity(0.06))
        )
    }
}
