import SwiftUI

// MARK: - 「版本」区块里的应用内更新控件
//
// `GeneralSettingsTab.updateStatus` 只按 `UpdateCheckState` 分发，各状态的布局放在这里的小视图里，
// 避免 `SettingsView.swift` 的单个 body 表达式过大拖慢类型推断。

/// 下载中：有总大小时显示确定进度条与百分比，否则显示不确定进度条；随时可以取消。
struct UpdateDownloadProgressView: View {
    let info: UpdateInfo
    let progress: Double?
    let onCancel: () -> Void

    private var fraction: Double { max(0, min(progress ?? 0, 1)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("正在下载 v\(info.version)…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if progress != nil {
                    Text("\(Int((fraction * 100).rounded()))%")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Button("取消", action: onCancel)
            }
            if progress != nil {
                ProgressView(value: fraction)
                    .controlSize(.small)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }
}

/// 校验 / 安装这类瞬时阶段：小号转圈加一句说明。
struct UpdatePhaseView: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

/// Release 带 ZIP 产物：主按钮直接应用内更新，同时保留手动下载入口，下方紧凑展示更新说明。
struct AutoUpdateOfferView: View {
    let info: UpdateInfo
    let didCopyUpgradeCommand: Bool
    let onUpdate: () -> Void
    let onOpenReleasePage: () -> Void
    let onCopyCommand: () -> Void

    @State private var showsAllReleaseNotes = false

    var body: some View {
        Label("发现新版本 v\(info.version)", systemImage: "arrow.down.circle")
            .font(.callout)
            .foregroundStyle(Color.statusGreen)
        HStack {
            Button("前往下载", action: onOpenReleasePage)
            Button(didCopyUpgradeCommand ? "已复制 ✓" : "复制一键升级命令", action: onCopyCommand)
            Spacer()
            Button("立即更新到 v\(info.version)", action: onUpdate)
                .buttonStyle(.borderedProminent)
        }
        releaseNotes
    }

    /// 默认只露前三行，篇幅长时提供「展开全部」。
    @ViewBuilder
    private var releaseNotes: some View {
        if let notes = info.releaseNotes {
            let rendered = Self.renderedNotes(notes)
            let lineCount = rendered.characters.filter(\.isNewline).count + 1
            VStack(alignment: .leading, spacing: 4) {
                Text(rendered)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(showsAllReleaseNotes ? nil : 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                if lineCount > 3 {
                    Button(showsAllReleaseNotes ? "收起更新说明" : "展开全部更新说明") {
                        withAnimation(.snappy(duration: 0.2)) {
                            showsAllReleaseNotes.toggle()
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.link)
                }
            }
        }
    }

    /// Release 正文是 Markdown：用 Foundation 自带的解析器识别标题、列表、链接与加粗（零依赖）。
    ///
    /// 解析器只用「呈现意图」标记块边界、不含换行，而 `Text` 并不会据此断行（实测标题、列表项、段落连成一段），
    /// 所以这里按最内层块的归属自己补上换行：列表项前加「• 」，标题加粗。解析失败就按纯文本显示。
    static func renderedNotes(_ markdown: String) -> AttributedString {
        guard let parsed = try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .full)) else {
            return AttributedString(markdown)
        }
        var result = AttributedString()
        var currentBlock: Int?
        for run in parsed.runs {
            // 组件由内到外排列，如 [paragraph, listItem, unorderedList]
            let components = run.presentationIntent?.components ?? []
            let kinds = components.map { "\($0.kind)" }
            var chunk = AttributedString(parsed[run.range])
            if let blockID = components.first?.identity {
                if blockID != currentBlock {
                    if !result.characters.isEmpty {
                        result += AttributedString("\n")
                    }
                    if kinds.contains(where: { $0.hasPrefix("listItem") }) {
                        result += AttributedString("• ")
                    }
                }
                currentBlock = blockID
            }
            if kinds.contains(where: { $0.hasPrefix("header") || $0.hasPrefix("heading") }) {
                chunk.inlinePresentationIntent = .stronglyEmphasized
            }
            result += chunk
        }
        return result
    }
}

/// Release 没有 ZIP 产物：只能前往下载页手动安装（旧版界面）。
struct ManualUpdateOfferView: View {
    let info: UpdateInfo
    let didCopyUpgradeCommand: Bool
    let onOpenReleasePage: () -> Void
    let onCopyCommand: () -> Void

    var body: some View {
        Label("发现新版本 v\(info.version)", systemImage: "arrow.down.circle")
            .font(.callout)
            .foregroundStyle(Color.statusGreen)
        HStack {
            Button("前往下载", action: onOpenReleasePage)
            Button(didCopyUpgradeCommand ? "已复制 ✓" : "复制一键升级命令", action: onCopyCommand)
        }
    }
}

/// 检查或更新失败：红色说明原因，提供「重试」与「前往下载」。
struct UpdateFailureView: View {
    let message: String
    let onRetry: () -> Void
    let onOpenReleasePage: () -> Void

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(Color.statusRed)
        HStack {
            Button("前往下载", action: onOpenReleasePage)
            Spacer()
            Button("重试", action: onRetry)
        }
    }
}
