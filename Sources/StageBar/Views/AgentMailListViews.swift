import AppKit
import SwiftUI

// MARK: - 邮局中栏与角色筛选的小组件
//
// 这里放「单封 / 主题」双视图、「全部角色」与角色筛选胶囊、角色与 App 的关联入口。
// 它们只管画；查数据、改筛选状态都在 `AgentMailWindowView` 里。

// MARK: - 中栏容器

/// 协作台中栏：第一行是「动态 | 协作单」与发起协作，第二行是状态筛选与角色筛选胶囊，下面按视图模式放动态列表或协作单列表。
/// 两个列表的 `isLoading` 只在列表为空时才有区别（有内容时刷新不打扰正在看的那一行）。
/// 这一块也比数据、不比回调，数据没变整栏跳过（为什么这样做见 `AgentMailWindowView.swift` 顶栏上方的说明）。
struct AgentMailMiddleColumn: View, Equatable {
    @Binding var viewMode: MailListViewMode
    @Binding var threadFilter: AgentMailWindowView.ThreadFilter
    @Binding var unreadOnly: Bool
    let roleFilter: MailRoleFilter?
    let onRoleFilterChange: (MailRoleFilterDirection) -> Void
    let onClearRoleFilter: () -> Void
    let onNewThread: () -> Void

    let messageItems: [MailMessageListItem]
    let selectedMessageID: String?
    let isMessageListLoading: Bool
    let onSelectMessage: (MailMessageListItem) -> Void
    let onAckMessage: (String, MailMessageStatus) -> Void
    let onCopyMessageID: (String) -> Void

    let threads: [MailThreadSummary]
    let selectedThreadID: String?
    let isThreadListLoading: Bool
    let hasMoreOlderThreads: Bool
    let isLoadingOlderThreads: Bool
    let onSelectThread: (String) -> Void
    let onLoadOlderThreads: () -> Void
    let onToggleResolve: (MailThread) -> Void
    let onMarkAllRead: (String) -> Void
    let onCopyThreadID: (String) -> Void
    /// 「单封」列表的右键「去处理」。
    var onDispatchMessage: ((MailMessageListItem, MailDispatchMode) -> Void)? = nil

    var body: some View {
        let _ = CollabPerf.note(.middleColumnBody)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("", selection: $viewMode) {
                    ForEach(MailListViewMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 118)

                Spacer(minLength: 6)

                Button(action: onNewThread) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.onAccent)
                        .frame(width: 26, height: 24)
                        .background(Color.accentFill(0.9))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("发起协作")
            }
            .padding(.horizontal, 10)
            .padding(.top, 9)
            .padding(.bottom, 8)

            filterBar

            Divider().opacity(0.18)

            switch viewMode {
            case .messages:
                AgentMailMessageListColumn(
                    items: messageItems,
                    selectedMessageID: selectedMessageID,
                    isLoading: isMessageListLoading,
                    unreadOnly: unreadOnly,
                    hasRoleFilter: roleFilter != nil,
                    onSelect: onSelectMessage,
                    onAck: onAckMessage,
                    onCopyMessageID: onCopyMessageID,
                    onNewThread: onNewThread,
                    onDispatch: onDispatchMessage
                )
            case .threads:
                AgentMailThreadListColumn(
                    threads: threads,
                    selectedThreadID: selectedThreadID,
                    isLoading: isThreadListLoading,
                    hasMoreOlderThreads: hasMoreOlderThreads,
                    isLoadingOlderThreads: isLoadingOlderThreads,
                    onSelectThread: onSelectThread,
                    onNewThread: onNewThread,
                    onLoadOlderThreads: onLoadOlderThreads,
                    onToggleResolve: onToggleResolve,
                    onMarkAllRead: onMarkAllRead,
                    onCopyThreadID: onCopyThreadID
                )
            }
        }
    }

    /// 状态筛选与角色筛选胶囊。一行放得下就挨着放；角色名长、放不下时胶囊单独占一行（分段控件压不小，硬挤会把胶囊顶出中栏）。
    /// `ViewThatFits` 只有所选那一项那么宽，外面要再撑满并靠左，否则整条会飘在中栏正中（离屏截图里看到的）。
    private var filterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                statusFilter
                roleChip
            }
            VStack(alignment: .leading, spacing: 6) {
                statusFilter
                roleChip
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.bottom, 9)
    }

    @ViewBuilder
    private var roleChip: some View {
        if let roleFilter {
            MailRoleFilterChip(filter: roleFilter, onChange: onRoleFilterChange, onClear: onClearRoleFilter)
        }
    }

    /// 「单封」视图是 `全部 | 未读`，「主题」视图沿用 `全部 | 进行中 | 已解决`。
    private var statusFilter: some View {
        Group {
            switch viewMode {
            case .messages:
                Picker("", selection: $unreadOnly) {
                    Text("全部").tag(false)
                    Text("待处理").tag(true)
                }
            case .threads:
                Picker("", selection: $threadFilter) {
                    ForEach(AgentMailWindowView.ThreadFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
    }

    /// 只比当前这个视图用得上的那一半：「单封」视图下主题列表在后台换了，这一栏不用重算。
    static func == (lhs: AgentMailMiddleColumn, rhs: AgentMailMiddleColumn) -> Bool {
        guard lhs.viewMode == rhs.viewMode, lhs.roleFilter == rhs.roleFilter else { return false }
        switch lhs.viewMode {
        case .messages:
            return lhs.unreadOnly == rhs.unreadOnly && lhs.messageItems == rhs.messageItems
                && lhs.selectedMessageID == rhs.selectedMessageID && lhs.isMessageListLoading == rhs.isMessageListLoading
        case .threads:
            return lhs.threadFilter == rhs.threadFilter && lhs.threads == rhs.threads
                && lhs.selectedThreadID == rhs.selectedThreadID && lhs.isThreadListLoading == rhs.isThreadListLoading
                && lhs.hasMoreOlderThreads == rhs.hasMoreOlderThreads && lhs.isLoadingOlderThreads == rhs.isLoadingOlderThreads
        }
    }
}

/// 左栏点了某个角色后，中栏按它筛选：哪个角色、哪个方向。nil（在外层）表示「全部角色」。
struct MailRoleFilter: Equatable {
    var role: String
    var direction: MailRoleFilterDirection
}

/// 右栏看的是协作单的完整往来，还是只看「动态」视图里点开的那一条。
enum MailDetailContext: String, CaseIterable, Identifiable {
    case thread = "完整上下文"
    case single = "仅看这条"
    var id: String { rawValue }
}

// MARK: - 中栏「单封」视图

/// 中栏「单封」视图：一封封平铺，新的在前。
struct AgentMailMessageListColumn: View {
    let items: [MailMessageListItem]
    let selectedMessageID: String?
    let isLoading: Bool
    let unreadOnly: Bool
    let hasRoleFilter: Bool
    let onSelect: (MailMessageListItem) -> Void
    let onAck: (String, MailMessageStatus) -> Void
    let onCopyMessageID: (String) -> Void
    let onNewThread: () -> Void
    /// 右键「去处理」。
    var onDispatch: ((MailMessageListItem, MailDispatchMode) -> Void)? = nil

    var body: some View {
        if items.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在读取协作动态…")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                } else {
                    Image(systemName: "tray")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(Color.secondary)
                    Text(emptyText)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                    if !hasRoleFilter {
                        Button("发起协作", action: onNewThread)
                            .controlSize(.small)
                    }
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 6) {
                    ForEach(items) { item in
                        AgentMailMessageRow(
                            item: item,
                            isSelected: item.id == selectedMessageID,
                            onSelect: { onSelect(item) },
                            onAck: { onAck(item.messageID, $0) },
                            onCopyMessageID: { onCopyMessageID(item.messageID) },
                            onDispatch: onDispatch.map { handle in { mode in handle(item, mode) } }
                        )
                    }
                }
                .padding(8)
            }
        }
    }

    private var emptyText: String {
        if hasRoleFilter { return "这个角色筛选下没有协作" }
        if unreadOnly { return "没有待处理的动态" }
        return "还没有协作动态"
    }
}

/// 「动态」视图里的一行：路由与时间、标题、首行预览、状态标签，右下角标出它在所属协作单里排第几条。
struct AgentMailMessageRow: View, Equatable {
    let item: MailMessageListItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onAck: (MailMessageStatus) -> Void
    let onCopyMessageID: () -> Void
    /// 右键「去处理」：让收件角色去处理这一封。
    var onDispatch: ((MailDispatchMode) -> Void)? = nil

    private var isUnread: Bool { item.status == .unread }

    private var route: String {
        item.fromRole == item.toRole ? "\(item.fromRole)（备忘）" : "\(item.fromRole) → \(item.toRole)"
    }

    private var positionText: String {
        item.threadMessageCount > 1 ? "第 \(item.indexInThread)/\(item.threadMessageCount) 条" : "独立的一条"
    }

    private var statusColor: Color {
        switch item.status {
        case .unread: return Color.statusOrange
        case .read: return Color.secondary
        case .done: return Color.statusGreen
        }
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    // 未读左侧的蓝点；已读留出同样的位置，各行文字才对得齐
                    Circle()
                        .fill(isUnread ? Color.accentColor : Color.clear)
                        .frame(width: 6, height: 6)
                    Text(route)
                        .font(.system(size: 10.5, weight: isUnread ? .semibold : .medium, design: .monospaced))
                        .foregroundStyle(isUnread ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(AgentMailNormalizer.formatRelativeTime(ms: item.createdAt))
                        .font(.system(size: 9.5))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }

                Text(item.subject)
                    .font(.system(size: 12, weight: isUnread ? .semibold : .medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)

                if !item.bodyPreview.isEmpty {
                    Text(item.bodyPreview)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(2)
                }

                HStack(spacing: 5) {
                    HStack(spacing: 3) {
                        if item.status == .done {
                            Image(systemName: "checkmark")
                                .font(.system(size: 7.5, weight: .bold))
                        }
                        Text(item.status.label)
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(statusColor.opacity(0.12), in: Capsule())

                    Spacer(minLength: 0)

                    Text(positionText)
                        .font(.system(size: 9))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }
            .padding(9)
            // 未读比已读略深一点底色，不靠蓝点也能扫出来
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(isUnread ? 0.065 : 0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 0.9)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("复制 message_id", action: onCopyMessageID)
            if item.status == .unread {
                Button("接手") { onAck(.read) }
            }
            if item.status != .done {
                Button("完成") { onAck(.done) }
            }
            // 发给 owner 的是给人看的，没有可去的 Agent
            if item.toRole != "owner", let onDispatch {
                Divider()
                Menu("去处理（交给 \(item.toRole) 的这条）") {
                    MailDispatchMenuItems(onDispatch: onDispatch)
                }
            }
        }
    }

    static func == (lhs: AgentMailMessageRow, rhs: AgentMailMessageRow) -> Bool {
        lhs.item == rhs.item && lhs.isSelected == rhs.isSelected
    }
}

// MARK: - 角色筛选胶囊

/// 中栏顶部的筛选胶囊：`发给 glm ▾`，下拉切换方向，右侧的 × 清掉筛选。
struct MailRoleFilterChip: View {
    let filter: MailRoleFilter
    let onChange: (MailRoleFilterDirection) -> Void
    let onClear: () -> Void

    var body: some View {
        // 胶囊底色挂在菜单外面：菜单 label 里的内边距和背景在无边框按钮样式下靠不住（字号、颜色同理，见 MailRoleBindingControl）
        HStack(spacing: 1) {
            Menu {
                ForEach(MailRoleFilterDirection.allCases) { direction in
                    Button {
                        onChange(direction)
                    } label: {
                        if direction == filter.direction {
                            Label(direction.label(for: filter.role), systemImage: "checkmark")
                        } else {
                            Text(direction.label(for: filter.role))
                        }
                    }
                }
            } label: {
                Text("\(filter.direction.label(for: filter.role)) \(Image(systemName: "chevron.down"))")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("切换筛选方向：交给这个角色的 / 它发起的 / 全部协作")

            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("清除角色筛选")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Color.accentColor.opacity(0.14), in: Capsule())
    }
}

// MARK: - 左栏「全部角色」

/// 「协作角色」最上面的「全部角色」：项目里一共几封、几封未读；点它清掉角色筛选。
struct MailAllRolesRow: View {
    let isSelected: Bool
    let messageCount: Int
    let unreadCount: Int
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 5) {
                Image(systemName: "person.2")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                Text("全部角色")
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 2)
                Text(unreadCount > 0 ? "\(messageCount) 条 · \(unreadCount) 待处理" : "\(messageCount) 条")
                    .font(.system(size: 9, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("显示项目里的全部动态。点下面的某个角色，可以只看与它相关的")
    }
}

// MARK: - 角色与 App 的关联

/// 「关联到 App」菜单的内容：候选应用（当前生效的打勾）、取消关联、恢复自动。
/// 角色行里的行内入口和右键子菜单共用这一份。
struct MailRoleBindingMenuItems: View {
    let role: MailRoleSummary
    let candidates: [MailBindingCandidate]
    let onBind: (String?) -> Void

    var body: some View {
        if candidates.isEmpty {
            Text("本机没有可关联的应用")
        }
        ForEach(candidates) { candidate in
            Button {
                onBind(candidate.bundleID)
            } label: {
                if role.bundleID == candidate.bundleID {
                    Label(candidate.name, systemImage: "checkmark")
                } else {
                    Text(candidate.name)
                }
            }
        }
        if role.bindingSource != .none {
            Divider()
            Button("取消关联") { onBind("") }
        }
        // 做过手动决定（绑定了，或明确不要关联）的，才可以恢复成自动
        if role.manualBundleID != nil {
            Button("恢复自动（按会话上报或 Agent 名）") { onBind(nil) }
        }
    }
}

/// 角色行最下面那一行：已关联时写应用名（自动推断的注明「自动关联」），没关联时是一个柔和的入口，不再是橙色告警。
/// 点开就是「关联到 App」的菜单。
struct MailRoleBindingControl: View {
    let role: MailRoleSummary
    let candidates: [MailBindingCandidate]
    /// Bundle ID → 应用名；找不到时原样显示 Bundle ID。
    let appName: (String) -> String?
    /// 受管应用在停靠栏里的路径（取图标用），没有就按 Bundle ID 找。
    let appPath: (String) -> String?
    let onBind: (String?) -> Void

    @State private var isHovered = false

    var body: some View {
        Menu {
            MailRoleBindingMenuItems(role: role, candidates: candidates, onBind: onBind)
        } label: {
            // macOS 的无边框菜单会把 label 里的「Image + Text」拍平成原生按钮的「图片 + 标题」：图片按原始尺寸、标题按系统字号画，
            // 挂在它们上面的字号 / 颜色全都不管用（挂在外层 HStack 上也一样）。所以要整行做成一个 Text、图标当行内图片，
            // 字号和颜色直接挂在 Text 上。
            labelText
                .font(.system(size: 9))
                .foregroundStyle(role.bundleID == nil && isHovered ? Color.accentColor : Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .onHover { isHovered = $0 }
        .help(helpText)
    }

    private var labelText: Text {
        if let bundleID = role.bundleID {
            let icon = MailAppIcon.inlineIcon(bundleID: bundleID, appPath: appPath(bundleID), edge: 11)
            return Text("\(Image(nsImage: icon)) \(role.bindingSource.label) \(appName(bundleID) ?? bundleID)")
        }
        return Text("\(Image(systemName: "link.badge.plus")) 未绑定应用 · 关联…")
    }

    private var helpText: String {
        if let bundleID = role.bundleID {
            return "已关联 \(bundleID)。点开可以改绑或取消关联"
        }
        return "关联后，交给这个角色的待处理动态会在停靠栏对应应用图标右上角显示红角标，点击角色也可以直接切到那个窗口"
    }
}

// MARK: - 关联 App 的图标

/// 按 Bundle ID 取应用图标；找不到时退回受管应用的路径，再不行（没绑定）用通用的应用图标。
/// 结果缓存：同一个应用每一行都会来取。
struct MailAppIcon: View {
    let bundleID: String?
    var appPath: String?
    var size: CGFloat = 24

    /// 只在主线程上读写。
    @MainActor private static var cache: [String: NSImage] = [:]

    var body: some View {
        Image(nsImage: MailAppIcon.icon(bundleID: bundleID, appPath: appPath))
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
    }

    @MainActor
    private static func icon(bundleID: String?, appPath: String?) -> NSImage {
        let key = "\(bundleID ?? "")|\(appPath ?? "")"
        if let cached = cache[key] { return cached }
        // 只缓存真正找到的应用图标：没找到时每次都重查，应用之后装上了（或被加进停靠栏、带上了路径）才能换成真图标
        if let bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return cached(NSWorkspace.shared.icon(forFile: url.path), key)
        }
        if let appPath, !appPath.isEmpty, FileManager.default.fileExists(atPath: appPath) {
            return cached(NSWorkspace.shared.icon(forFile: appPath), key)
        }
        return NSWorkspace.shared.icon(for: .application)
    }

    @MainActor
    private static func cached(_ image: NSImage, _ key: String) -> NSImage {
        cache[key] = image
        return image
    }

    /// 给 `Text` 当行内图片用的小图标：包一层「按目标尺寸重画」的 NSImage，自然尺寸就是 `edge`，画的时候按屏幕倍率取位图所以不糊。
    /// 菜单的 label 里 `Image(nsImage:)` 上的 `.resizable()` / `.frame()` 不起作用（见 `MailRoleBindingControl`），只能这样给尺寸。
    @MainActor
    static func inlineIcon(bundleID: String?, appPath: String?, edge: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            icon(bundleID: bundleID, appPath: appPath).draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }
}
