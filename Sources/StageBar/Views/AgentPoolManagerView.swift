import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 第 1 层（支持目录 & 本机扫描）→ 第 2 层（我的 Agent Pool）添加面板 & 单项属性编辑器
//
// 严格遵循三层拆分：
// 1. `AddAgentCatalogSheet`：先扫描本机已支持的 GUI 与 ACP 工具（只读，不自动写入 Pool），
//    用户显式点击「加入 Pool」或切到「自定义添加」才会把工具纳入自己的 Agent Pool。
// 2. `AgentEditorSheet`：编辑已在 Pool 中的单个 Agent 属性（名称、model_id、启动命令/参数、并发策略、
//    自定义能力标签、连通性自检、归档/恢复、移出 Pool）。
// 严格使用 Theme.swift 语义色。

// MARK: - 启动参数解析辅助

private enum AgentCommandArgsParser {
    static func parse(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    static func format(_ args: [String]) -> String {
        args.joined(separator: " ")
    }

    static func commandLinePreview(path: String, args: [String]) -> String {
        let base = URL(fileURLWithPath: path).lastPathComponent
        if args.isEmpty { return base }
        return ([base] + args).joined(separator: " ")
    }
}

// MARK: - 1. AddAgentCatalogSheet（第 1 层：环境扫描 + 自定义添加）

struct AddAgentCatalogSheet: View {
    @ObservedObject var store: StageStore
    let onClose: () -> Void

    enum SheetTab: String, CaseIterable, Identifiable {
        case scan = "从本机扫描 ACP"
        case custom = "自定义 ACP"
        var id: String { rawValue }
    }

    @State private var selectedTab: SheetTab = .scan
    @State private var showUninstalledACP: Bool = false
    @State private var feedbackText: String? = nil
    @State private var feedbackIsError: Bool = false

    // 自定义添加 ACP 表单状态
    @State private var slugInput: String = ""
    @State private var displayNameInput: String = ""
    @State private var commandPathInput: String = ""
    @State private var commandArgsInput: String = ""
    @State private var modelIDInput: String = ""
    @State private var concurrencyMode: AgentConcurrencyMode = .multiSession
    @State private var customCapsInput: String = ""
    @State private var autoVerifyAfterCreate: Bool = true

    private var locatableACPItems: [DiscoveredACPCatalogItem] {
        store.discoveredACPCatalog
            .filter { $0.scanState.isInstalledLocally }
            .sorted { lhs, rhs in
                let lIn = store.isCatalogACPAgentInPool(lhs)
                let rIn = store.isCatalogACPAgentInPool(rhs)
                if lIn != rIn { return !lIn }
                if lhs.scanState.sortRank != rhs.scanState.sortRank {
                    return lhs.scanState.sortRank < rhs.scanState.sortRank
                }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    private var uninstalledACPItems: [DiscoveredACPCatalogItem] {
        store.discoveredACPCatalog.filter { !$0.scanState.isInstalledLocally }
    }

    private var availableToAddCount: Int {
        locatableACPItems.filter { $0.scanState.isLocatable && !store.isCatalogACPAgentInPool($0) }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.22)

            if selectedTab == .scan {
                scanTabContent
            } else {
                customAddTabContent
            }

            if let feedbackText {
                Divider().opacity(0.16)
                HStack(spacing: 6) {
                    Image(systemName: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(feedbackIsError ? Color.statusRed : Color.statusGreen)
                    Text(feedbackText)
                        .font(.system(size: 11))
                        .foregroundStyle(feedbackIsError ? Color.statusRed : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        self.feedbackText = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background((feedbackIsError ? Color.statusRed : Color.statusGreen).opacity(0.08))
            }

            Divider().opacity(0.22)
            footerBar
        }
        .frame(width: 580)
        .frame(minHeight: 460, maxHeight: 600)
        .onAppear {
            store.rescanLocalCatalog()
        }
    }

    // MARK: - Header & Footer

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("添加 ACP Agent 到我的 Pool")
                        .font(.system(size: 14, weight: .semibold))
                    Text("扫描本机已安装的 ACP CLI 工具（或桥接适配器），按需挑选加入执行池")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    store.rescanLocalCatalog()
                    showFeedback("已完成本机 ACP CLI 环境重新扫描", isError: false)
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(selectedTab != .scan)
            }

            HStack(spacing: 10) {
                Picker("", selection: $selectedTab) {
                    ForEach(SheetTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)

                Spacer(minLength: 8)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if selectedTab == .scan {
                Text(
                    availableToAddCount > 0
                        ? "本机还有 \(availableToAddCount) 个已定位工具可加入 Pool"
                        : "本机已定位的目录工具均已加入 Pool"
                )
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                Spacer()
                Button("完成") { onClose() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
            } else {
                Spacer()
                Button("取消") { onClose() }
                    .controlSize(.regular)
                Button("加入并验证") {
                    submitCustomAgent()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!canSubmitCustom)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Tab 1: 从本机扫描添加

    private var scanTabContent: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 16) {
                acpCatalogSection
            }
            .padding(16)
        }
    }

    private var acpCatalogSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("命令行 ACP Agent")
                    .font(.system(size: 12, weight: .semibold))
                Text("本机已检测到 \(locatableACPItems.count) / \(store.discoveredACPCatalog.count)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            if locatableACPItems.isEmpty {
                emptyCatalogPlaceholder("未在 PATH / Homebrew / nvm / local 扫描到内置 ACP 工具，可切到「自定义添加」手动指定 CLI 路径与参数。")
            } else {
                VStack(spacing: 6) {
                    ForEach(locatableACPItems) { item in
                        acpCatalogRow(item)
                    }
                }
            }

            if !uninstalledACPItems.isEmpty {
                DisclosureGroup(
                    "其他支持的 ACP 工具（本机未安装，\(uninstalledACPItems.count) 个）",
                    isExpanded: $showUninstalledACP
                ) {
                    VStack(spacing: 5) {
                        ForEach(uninstalledACPItems) { item in
                            uninstalledACPRow(item)
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
        }
    }

    private func acpCatalogRow(_ item: DiscoveredACPCatalogItem) -> some View {
        let inPool = store.isCatalogACPAgentInPool(item)
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.system(size: 12.5, weight: .semibold))
                    acpScanBadge(item.scanState)
                }

                switch item.scanState {
                case .ready(let path, let args):
                    Text(path + (args.isEmpty ? "" : " " + args.joined(separator: " ")))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                case .bridgeAvailable(let nativeCLIPath, _, let bridgeArgs, _):
                    Text("已定位 CLI：\(nativeCLIPath)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("桥接命令：npx \(bridgeArgs.joined(separator: " "))（或执行 \(item.installHint) 全局安装）")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                case .needsAdapter(let nativeCLIPath, let hint):
                    Text("已定位 CLI：\(nativeCLIPath) · 缺少 ACP 适配器（请运行：\(hint)）")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.statusOrange)
                        .lineLimit(2)
                case .notInstalled:
                    EmptyView()
                }
            }

            Spacer(minLength: 8)

            if inPool {
                Label("已在 Pool", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.statusGreen)
            } else {
                switch item.scanState {
                case .ready:
                    Button("加入 Pool") {
                        addACPCatalogItem(item)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                case .bridgeAvailable:
                    HStack(spacing: 6) {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(item.installHint, forType: .string)
                            showFeedback("已复制安装命令：\(item.installHint)", isError: false)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10.5))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("复制全局安装命令：\(item.installHint)")

                        Button("通过 npx 加入") {
                            addACPCatalogItem(item)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                case .needsAdapter(_, let hint):
                    Button("复制安装命令") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(hint, forType: .string)
                        showFeedback("已复制安装命令：\(hint)", isError: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                case .notInstalled:
                    EmptyView()
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func acpScanBadge(_ state: ACPCatalogScanState) -> some View {
        switch state {
        case .ready:
            Text("ACP 就绪")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Color.statusGreen)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.statusGreen.opacity(0.12), in: Capsule())
        case .bridgeAvailable:
            Text("检测到 CLI · 支持 npx 桥接")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
        case .needsAdapter:
            Text("需装 ACP 适配器")
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Color.statusOrange)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.statusOrange.opacity(0.12), in: Capsule())
        case .notInstalled:
            EmptyView()
        }
    }

    private func uninstalledACPRow(_ item: DiscoveredACPCatalogItem) -> some View {
        HStack(spacing: 8) {
            Text(item.displayName)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            Text(item.installHint)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if !item.installHint.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.installHint, forType: .string)
                    showFeedback("已复制安装提示：\(item.installHint)", isError: false)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("复制安装提示")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: 6))
    }

    private func emptyCatalogPlaceholder(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Tab 2: 自定义添加

    private var customAddTabContent: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                formRow("显示名称") {
                    TextField("如 My ACP Agent", text: $displayNameInput)
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: displayNameInput) { _, newValue in
                            if slugInput.isEmpty || slugInput == Self.derivedSlug(from: String(newValue.dropLast())) {
                                slugInput = Self.derivedSlug(from: newValue)
                            }
                        }
                }

                formRow("唯一标识") {
                    HStack(spacing: 4) {
                        Text("manual:")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                        TextField("slug（字母/数字/-/_）", text: $slugInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                    }
                }

                formRow("可执行文件") {
                    HStack(spacing: 6) {
                        TextField("绝对路径，如 /opt/homebrew/bin/claude-agent-acp", text: $commandPathInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Button("浏览…") {
                            pickCommandExecutable()
                        }
                        .controlSize(.small)
                    }
                }

                formRow("启动参数") {
                    TextField("空格分隔（可选），如 acp 或 -y @agentclientprotocol/claude-agent-acp", text: $commandArgsInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                }

                formRow("默认模型") {
                    TextField("如 claude-sonnet-4-5 / glm-5（可留空）", text: $modelIDInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                }

                formRow("并发策略") {
                    Picker("", selection: $concurrencyMode) {
                        Text("串行独占").tag(AgentConcurrencyMode.exclusive)
                        Text("多会话并行").tag(AgentConcurrencyMode.multiSession)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                formRow("能力标签") {
                    TextField("逗号分隔，如 code, review, vision（可留空）", text: $customCapsInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                }

                Toggle("加入后立即运行连通性自检", isOn: $autoVerifyAfterCreate)
                    .font(.system(size: 11.5))
                    .padding(.leading, 82)
            }
            .padding(16)
        }
    }

    private func formRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            content()
        }
    }

    private var canSubmitCustom: Bool {
        let hasName = !displayNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasSlug = !slugInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasName && hasSlug && !commandPathInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Actions

    private func addACPCatalogItem(_ item: DiscoveredACPCatalogItem) {
        do {
            let added = try store.addCatalogACPAgentToPool(item, autoVerify: true)
            showFeedback("已将「\(added.displayName)」加入 ACP Agent Pool，正在后台验证握手…", isError: false)
        } catch {
            showFeedback(error.localizedDescription, isError: true)
        }
    }

    private func submitCustomAgent() {
        let caps = Self.parseCapabilities(customCapsInput)
        let args = AgentCommandArgsParser.parse(commandArgsInput)
        do {
            _ = try store.createManualAgent(
                slug: slugInput,
                displayName: displayNameInput,
                channelType: .acp,
                modelID: modelIDInput,
                customCapabilities: caps,
                concurrencyMode: concurrencyMode,
                bundleID: "",
                commandPath: commandPathInput,
                commandArgs: args,
                autoVerify: autoVerifyAfterCreate
            )
            onClose()
        } catch {
            showFeedback(error.localizedDescription, isError: true)
        }
    }

    private func pickCommandExecutable() {
        let panel = NSOpenPanel()
        panel.title = "选择 ACP CLI 可执行文件"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        commandPathInput = url.path
        let name = url.lastPathComponent
        if displayNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            displayNameInput = name
        }
        if slugInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            slugInput = Self.derivedSlug(from: name)
        }
    }

    private func showFeedback(_ message: String, isError: Bool) {
        feedbackText = message
        feedbackIsError = isError
    }

    private static func parseCapabilities(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == ";" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func derivedSlug(from name: String) -> String {
        let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            if scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "_") {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return String(out.prefix(48))
    }
}

// MARK: - 2. AgentEditorSheet（单个已在 Pool 中的 Agent 属性编辑器）

enum AgentEditorMode: Identifiable, Equatable {
    case edit(agentID: String)

    var id: String {
        switch self {
        case .edit(let agentID): return "edit-\(agentID)"
        }
    }
}

struct AgentEditorSheet: View {
    @ObservedObject var store: StageStore
    let mode: AgentEditorMode
    var contextProjectID: String? = nil
    let onClose: () -> Void

    @State private var displayNameInput: String = ""
    @State private var bundleIDInput: String = ""
    @State private var commandPathInput: String = ""
    @State private var commandArgsInput: String = ""
    @State private var modelIDInput: String = ""
    /// `"inherit"` 表示跟随全局默认策略；其余为 `HeadlessPermissionPolicy.rawValue`。
    @State private var permissionPolicySelection: String = "inherit"
    @State private var concurrencyMode: AgentConcurrencyMode = .exclusive
    @State private var customCapsInput: String = ""
    @State private var feedbackText: String? = nil
    @State private var feedbackIsError: Bool = false
    @State private var confirmRemoveFromPool: Bool = false

    private var editingAgent: AgentRecord? {
        switch mode {
        case .edit(let id):
            return store.allAgentPoolRecords.first(where: { $0.agentID == id })
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.22)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    if let agent = editingAgent {
                        editFormBody(agent)
                    } else {
                        Text("未找到该 Agent，可能已从 Pool 中移出。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    if let feedbackText {
                        HStack(spacing: 6) {
                            Image(systemName: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(feedbackIsError ? Color.statusRed : Color.statusGreen)
                            Text(feedbackText)
                                .font(.system(size: 11))
                                .foregroundStyle(feedbackIsError ? Color.statusRed : .primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            (feedbackIsError ? Color.statusRed : Color.statusGreen).opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                    }
                }
                .padding(16)
            }

            Divider().opacity(0.22)
            footerBar
        }
        .frame(width: 490)
        .frame(minHeight: 400, maxHeight: 560)
        .onAppear {
            loadInitialState()
        }
        .alert("将此 Agent 移出 Pool？", isPresented: $confirmRemoveFromPool) {
            Button("移出 Pool", role: .destructive) {
                if let agent = editingAgent {
                    removeFromPool(agent)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            if let agent = editingAgent {
                Text("将把「\(agent.displayName)」从你的 Agent Pool 中移出（不会卸载本机软件，也不会删除历史任务记录）。之后随时可通过「+ 添加 Agent」重新加入。")
            }
        }
    }

    // MARK: - Header & Footer

    private var headerBar: some View {
        HStack(spacing: 8) {
            if let agent = editingAgent {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.displayName)
                            .font(.system(size: 13.5, weight: .semibold))
                        Text(agent.channelType.rawValue.uppercased())
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                        Text(agent.source == .discovered ? "目录加入" : "自定义添加")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    }
                    Text(agent.agentID)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                statusPill(for: agent)
            } else {
                Text("编辑 Agent")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            if let agent = editingAgent {
                Button(agent.archived ? "恢复启用" : "归档") {
                    toggleArchive(agent)
                }
                .controlSize(.regular)

                Button("移出 Pool", role: .destructive) {
                    confirmRemoveFromPool = true
                }
                .controlSize(.regular)

                Spacer()

                Button("取消") { onClose() }
                    .controlSize(.regular)
                Button("保存更改") {
                    saveEdits(agent)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(displayNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Spacer()
                Button("关闭") { onClose() }
                    .controlSize(.regular)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Edit Body

    @ViewBuilder
    private func editFormBody(_ agent: AgentRecord) -> some View {
        let isVerifying = store.verifyingAgentIDs.contains(agent.agentID)
        let report = store.agentVerificationReports[agent.agentID]

        if agent.archived {
            HStack(spacing: 6) {
                Image(systemName: "archivebox.fill")
                    .foregroundStyle(Color.statusOrange)
                Text("该 Agent 已归档，不再出现在项目角色分配菜单中；点击左下角「恢复启用」即可重新激活。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.statusOrange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }

        // 连通性验证卡片
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: agent.isConnectivityVerified ? "checkmark.seal.fill" : "checkmark.shield")
                    .font(.system(size: 11.5))
                    .foregroundStyle(agent.isConnectivityVerified ? Color.statusGreen : .secondary)
                Text("连通性自检")
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer()
                Button {
                    store.verifyAgent(id: agent.agentID, projectID: contextProjectID)
                } label: {
                    if isVerifying {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("验证中")
                        }
                    } else {
                        Label("立即自检", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .font(.system(size: 10.5))
                .controlSize(.small)
                .disabled(isVerifying)
            }

            if !agent.verificationSummary.isEmpty {
                Text(agent.verificationSummary)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            } else {
                Text("尚未运行过连通性自检。自检一次后将跨项目生效。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }

            if let report {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(report.checks) { check in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: checkIcon(check.outcome))
                                .font(.system(size: 10))
                                .foregroundStyle(checkColor(check.outcome))
                                .padding(.top, 1)
                            Text(check.label)
                                .font(.system(size: 10.5, weight: .medium))
                            Text(check.detail)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))

        // 可编辑属性
        VStack(alignment: .leading, spacing: 10) {
            formRow("显示名称") {
                TextField("Agent 名称", text: $displayNameInput)
                    .textFieldStyle(.roundedBorder)
            }

            formRow("默认模型") {
                if agent.channelType == .acp {
                    let catalog = store.cachedModelsByAgentID[agent.agentID]
                    let isFetching = store.fetchingModelsAgentIDs.contains(agent.agentID)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            TextField("留空使用 CLI 默认，或点右侧选择模型", text: $modelIDInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5, design: .monospaced))

                            if let models = catalog?.availableModels, !models.isEmpty {
                                Menu("选择") {
                                    Button("留空（跟随 CLI 默认）") {
                                        modelIDInput = ""
                                    }
                                    Divider()
                                    ForEach(models) { model in
                                        Button {
                                            modelIDInput = model.id
                                        } label: {
                                            Text(model.name == model.id ? model.id : "\(model.name)  (\(model.id))")
                                        }
                                    }
                                }
                                .controlSize(.small)
                                .fixedSize()
                            }

                            Button {
                                store.fetchAvailableModels(forAgentID: agent.agentID)
                            } label: {
                                if isFetching {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                        .font(.system(size: 10.5))
                                }
                            }
                            .controlSize(.small)
                            .disabled(isFetching)
                            .help("从本机 ACP CLI 实时拉取可用模型列表")
                        }
                        if let models = catalog?.availableModels, !models.isEmpty {
                            Text("已探测到 \(models.count) 个可用模型；设置后新建会话与后台派发将自动切到此默认模型。")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        } else {
                            Text("点击右侧刷新图标可实时探测该 ACP 支持的模型列表；设置后新建会话与派发默认生效。")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                    }
                } else {
                    TextField("如 claude-sonnet-4-5 / glm-5（用于互斥审查与看板展示）", text: $modelIDInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                }
            }

            if agent.channelType == .acp {
                formRow("权限策略") {
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("", selection: $permissionPolicySelection) {
                            Text("跟随全局默认策略").tag("inherit")
                            Text("跳过所有权限（全自动放行）").tag(HeadlessPermissionPolicy.autoAll.rawValue)
                            Text("工作区安全放行").tag(HeadlessPermissionPolicy.autoSafe.rawValue)
                            Text("每次人工审批").tag(HeadlessPermissionPolicy.askHuman.rawValue)
                        }
                        .labelsHidden()
                        Text("可单独为此 Agent 开启「跳过所有权限」，不会影响池中其他 Agent 的权限边界。")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            formRow("并发策略") {
                Picker("", selection: $concurrencyMode) {
                    Text("串行独占").tag(AgentConcurrencyMode.exclusive)
                    Text("多会话并行").tag(AgentConcurrencyMode.multiSession)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if agent.channelType == .gui {
                formRow("Bundle ID") {
                    if agent.source == .manual {
                        HStack(spacing: 6) {
                            TextField("Bundle ID", text: $bundleIDInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                            Button("选择 .app…") {
                                pickApplicationBundle()
                            }
                            .controlSize(.small)
                        }
                    } else {
                        Text(agent.bundleID.isEmpty ? "—" : agent.bundleID)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            } else {
                formRow("可执行文件") {
                    HStack(spacing: 6) {
                        TextField("可执行文件绝对路径", text: $commandPathInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Button("浏览…") {
                            pickCommandExecutable()
                        }
                        .controlSize(.small)
                    }
                }

                formRow("启动参数") {
                    TextField("空格分隔（留空按默认规格），如 acp 或 -y @agentclientprotocol/claude-agent-acp", text: $commandArgsInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                }
            }

            formRow("自定义标签") {
                TextField("逗号分隔，如 code, review, frontend", text: $customCapsInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
            }

            let systemCaps = agent.capabilities.filter(AgentCapabilityTokens.isSystemCapability)
            if !systemCaps.isEmpty {
                formRow("系统能力") {
                    HStack(spacing: 4) {
                        ForEach(systemCaps.prefix(4), id: \.self) { cap in
                            Text(cap)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                    }
                }
            }
        }
    }

    private func formRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            content()
        }
    }

    // MARK: - Actions

    private func loadInitialState() {
        feedbackText = nil
        feedbackIsError = false
        guard let agent = editingAgent else { return }
        displayNameInput = agent.displayName
        modelIDInput = agent.modelID
        permissionPolicySelection = agent.permissionPolicyOverride?.rawValue ?? "inherit"
        concurrencyMode = agent.concurrencyMode
        bundleIDInput = agent.bundleID
        commandPathInput = agent.commandPath
        commandArgsInput = AgentCommandArgsParser.format(agent.commandArgs)
        let custom = agent.capabilities.filter { !AgentCapabilityTokens.isSystemCapability($0) }
        customCapsInput = custom.joined(separator: ", ")
        if agent.channelType == .acp, store.cachedModelsByAgentID[agent.agentID] == nil {
            store.fetchAvailableModels(forAgentID: agent.agentID)
        }
    }

    private func saveEdits(_ agent: AgentRecord) {
        let caps = Self.parseCapabilities(customCapsInput)
        let parsedArgs = AgentCommandArgsParser.parse(commandArgsInput)
        let commandChanged = agent.channelType != .gui
            && (commandPathInput.trimmingCharacters(in: .whitespacesAndNewlines) != agent.commandPath
                || parsedArgs != agent.commandArgs)
        let overridePolicy: HeadlessPermissionPolicy? = (permissionPolicySelection == "inherit")
            ? nil
            : HeadlessPermissionPolicy(rawValue: permissionPolicySelection)
        do {
            _ = try store.updateAgentPoolProfile(
                agentID: agent.agentID,
                displayName: displayNameInput,
                modelID: modelIDInput,
                customCapabilities: caps,
                concurrencyMode: concurrencyMode,
                bundleID: (agent.source == .manual && agent.channelType == .gui) ? bundleIDInput : nil,
                commandPath: agent.channelType != .gui ? commandPathInput : nil,
                commandArgs: agent.channelType != .gui ? parsedArgs : nil,
                updatePermissionPolicy: agent.channelType == .acp,
                permissionPolicyOverride: overridePolicy
            )
            if commandChanged {
                store.verifyAgent(id: agent.agentID, projectID: contextProjectID)
            }
            onClose()
        } catch {
            feedbackText = error.localizedDescription
            feedbackIsError = true
        }
    }

    private func toggleArchive(_ agent: AgentRecord) {
        do {
            try store.setAgentArchived(agentID: agent.agentID, archived: !agent.archived)
            feedbackText = agent.archived ? "已恢复启用「\(agent.displayName)」" : "已归档「\(agent.displayName)」"
            feedbackIsError = false
        } catch {
            feedbackText = error.localizedDescription
            feedbackIsError = true
        }
    }

    private func removeFromPool(_ agent: AgentRecord) {
        do {
            try store.removeAgentFromPool(agentID: agent.agentID)
            onClose()
        } catch {
            feedbackText = error.localizedDescription
            feedbackIsError = true
        }
    }

    private func pickApplicationBundle() {
        let panel = NSOpenPanel()
        panel.title = "选择桌面 AI 应用（.app）"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let bundle = Bundle(url: url), let bid = bundle.bundleIdentifier, !bid.isEmpty {
            bundleIDInput = bid
        }
    }

    private func pickCommandExecutable() {
        let panel = NSOpenPanel()
        panel.title = "选择 ACP CLI 可执行文件"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        commandPathInput = url.path
    }

    // MARK: - Formatting Helpers

    private func statusPill(for agent: AgentRecord) -> some View {
        let (label, color): (String, Color) = {
            if agent.archived { return ("已归档", .secondary) }
            switch agent.status {
            case .online, .idle: return ("在线", Color.statusGreen)
            case .busy: return ("忙碌", Color.statusOrange)
            case .offline: return ("离线", .secondary)
            }
        }()
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
    }

    private func checkIcon(_ outcome: AgentCheckItem.Outcome) -> String {
        switch outcome {
        case .passed: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .skipped: return "minus.circle"
        }
    }

    private func checkColor(_ outcome: AgentCheckItem.Outcome) -> Color {
        switch outcome {
        case .passed: return Color.statusGreen
        case .failed: return Color.statusRed
        case .skipped: return .secondary
        }
    }

    private static func parseCapabilities(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == ";" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
