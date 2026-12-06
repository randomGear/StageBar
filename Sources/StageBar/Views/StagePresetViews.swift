import AppKit
import SwiftUI

/// 精简垂直边缘 / 顶部 / 底部横条上的紧凑舞台切换菜单。
struct StagePresetCompactMenu: View {
    @ObservedObject var store: StageStore
    let showName: Bool
    let onOpenSettings: () -> Void

    var body: some View {
        Menu {
            Section("切换舞台场景") {
                ForEach(store.stagePresets) { preset in
                    Button {
                        store.selectStage(preset.id)
                    } label: {
                        HStack {
                            Image(systemName: preset.icon)
                            Text("\(preset.name)（\(preset.apps.count)）")
                            if preset.id == store.activeStageID {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Divider()

            Menu("快速新建舞台") {
                ForEach(StagePreset.templates, id: \.name) { template in
                    Button {
                        store.createStage(name: template.name, icon: template.icon, copyingCurrentApps: false)
                    } label: {
                        Label("新建「\(template.name)」空舞台", systemImage: template.icon)
                    }
                }
                Divider()
                Button {
                    store.createStage(
                        name: "\(store.activeStage.name) 副本",
                        icon: store.activeStage.icon,
                        copyingCurrentApps: true
                    )
                } label: {
                    Label("复制当前舞台应用", systemImage: "plus.square.on.square")
                }
            }

            Button {
                onOpenSettings()
            } label: {
                Label("管理舞台分组…", systemImage: "slider.horizontal.3")
            }
        } label: {
            if showName {
                HStack(spacing: 4) {
                    Image(systemName: store.activeStage.icon)
                        .font(.system(size: 10, weight: .semibold))
                    Text(store.activeStage.name)
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)
                    if store.stagePresets.count > 1 {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .opacity(0.65)
                    }
                }
                .foregroundStyle(store.stagePresets.count > 1 ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                    (store.stagePresets.count > 1 ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                )
                .clipShape(Capsule())
            } else {
                VStack(spacing: 1) {
                    Image(systemName: store.activeStage.icon)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(store.stagePresets.count > 1 ? Color.accentColor : Color.secondary)
                    Text(store.activeStage.name)
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(width: 42, height: 28)
                .background(
                    store.stagePresets.count > 1 ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering in
            store.showTooltip(hovering ? HoverTooltipInfo(
                title: "当前舞台：\(store.activeStage.name)（共 \(store.stagePresets.count) 组）",
                detail: "点击切换或新建「工作 / 创作 / 日常」舞台，整组应用列表与快捷键槽位同步切换。"
            ) : nil)
        }
    }
}

/// 展开侧边栏与弹出面板顶部的水平舞台胶囊栏，一目了然且可一键切换或快速新建。
struct StagePresetRibbonView: View {
    @ObservedObject var store: StageStore
    let onOpenSettings: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(store.stagePresets) { preset in
                    let isActive = preset.id == store.activeStageID
                    Button {
                        store.selectStage(preset.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: preset.icon)
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(preset.name)
                                .font(.system(size: 10.5, weight: isActive ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isActive ? Color.onAccent : Color.primary.opacity(0.82))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isActive ? Color.accentFill(0.92) : Color.primary.opacity(0.06)
                        )
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if store.stagePresets.count > 1 {
                            Button(role: .destructive) {
                                store.deleteStage(id: preset.id)
                            } label: {
                                Label("删除舞台「\(preset.name)」", systemImage: "trash")
                            }
                        }
                        Button {
                            onOpenSettings()
                        } label: {
                            Label("管理舞台分组…", systemImage: "slider.horizontal.3")
                        }
                    }
                }

                Menu {
                    ForEach(StagePreset.templates, id: \.name) { template in
                        Button {
                            store.createStage(name: template.name, icon: template.icon, copyingCurrentApps: false)
                        } label: {
                            Label("新建「\(template.name)」舞台", systemImage: template.icon)
                        }
                    }
                    Divider()
                    Button {
                        store.createStage(
                            name: "\(store.activeStage.name) 副本",
                            icon: store.activeStage.icon,
                            copyingCurrentApps: true
                        )
                    } label: {
                        Label("复制当前舞台", systemImage: "plus.square.on.square")
                    }
                    Button {
                        onOpenSettings()
                    } label: {
                        Label("管理舞台分组…", systemImage: "slider.horizontal.3")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.06))
                        .clipShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .onHover { hovering in
                    store.showTooltip(hovering ? HoverTooltipInfo(
                        title: "新建舞台场景",
                        detail: "把常用软件按「工作 / 创作 / 日常」分组管理，每组独享 1~9 快捷键槽位。"
                    ) : nil)
                }
            }
        }
    }
}

/// 「偏好设置 › 工作区」中的多舞台场景管理区块。
struct StagePresetsSettingsSection: View {
    @ObservedObject var store: StageStore
    @State private var newStageName = ""
    @State private var newStageIcon = "laptopcomputer"
    @State private var copyCurrentApps = false

    var body: some View {
        Section("多舞台场景分组") {
            ForEach(store.stagePresets) { preset in
                StagePresetSettingsRow(store: store, preset: preset)
            }

            HStack(spacing: 8) {
                Picker("", selection: $newStageIcon) {
                    ForEach(StagePreset.iconChoices, id: \.symbol) { item in
                        Label(item.label, systemImage: item.symbol).tag(item.symbol)
                    }
                }
                .labelsHidden()
                .frame(width: 96)

                TextField("新舞台名称（如：工作 / 创作）", text: $newStageName)
                    .textFieldStyle(.roundedBorder)

                Button("新建") {
                    store.createStage(
                        name: newStageName,
                        icon: newStageIcon,
                        copyingCurrentApps: copyCurrentApps
                    )
                    newStageName = ""
                }
                .disabled(newStageName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Toggle("新建时复制当前舞台的应用列表", isOn: $copyCurrentApps)

            Text("按场景把常用应用分组后，在停靠栏点舞台胶囊即可一键整组切换列表与快捷键槽位；也可以在应用右键菜单里把某个应用同步添加到其它舞台。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct StagePresetSettingsRow: View {
    @ObservedObject var store: StageStore
    let preset: StagePreset
    @State private var editingName = ""
    @State private var isEditing = false

    private var isActive: Bool {
        preset.id == store.activeStageID
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: preset.icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .frame(width: 20)

            if isEditing {
                TextField("舞台名称", text: $editingName, onCommit: commitRename)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 160)
                Button("保存") { commitRename() }
                    .controlSize(.small)
                Button("取消") { isEditing = false }
                    .controlSize(.small)
            } else {
                Text(preset.name)
                    .font(.body.weight(isActive ? .semibold : .regular))
                Text("\(preset.apps.count) 个应用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if isActive {
                    Text("当前")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.onAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentFill(0.9))
                        .clipShape(Capsule())
                }
            }

            Spacer()

            if !isEditing {
                if !isActive {
                    Button("切换") {
                        store.selectStage(preset.id)
                    }
                    .controlSize(.small)
                }
                Button("重命名") {
                    editingName = preset.name
                    isEditing = true
                }
                .controlSize(.small)
                if store.stagePresets.count > 1 {
                    Button(role: .destructive) {
                        store.deleteStage(id: preset.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func commitRename() {
        store.renameStage(id: preset.id, name: editingName)
        isEditing = false
    }
}
