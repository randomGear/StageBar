import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AddAppSheet: View {
    @ObservedObject var store: StageStore
    @Environment(\.dismiss) private var dismiss

    @State private var searchText: String = ""
    @State private var installedApps: [ManagedApp] = []
    @State private var runningApps: [ManagedApp] = []
    @State private var selectedTab: PickerTab = .running

    enum PickerTab: String, CaseIterable {
        case running = "正在运行"
        case installed = "全部应用"
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("添加原生应用到容器")
                    .font(.headline)
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 8) {
                Picker("", selection: $selectedTab) {
                    ForEach(PickerTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 180)

                TextField("搜索应用名称...", text: $searchText)
                    .textFieldStyle(.roundedBorder)
            }

            List(displayedApps) { app in
                let alreadyAdded = store.managedApps.contains(where: { $0.bundleIdentifier == app.bundleIdentifier })
                HStack(spacing: 10) {
                    Image(nsImage: app.icon)
                        .resizable()
                        .frame(width: 26, height: 26)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                            .font(.system(size: 13, weight: .medium))
                            .lineLimit(1)
                        Text(app.bundleIdentifier)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    if alreadyAdded {
                        Button("已添加") {
                            store.removeApp(app)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    } else {
                        Button("添加") {
                            store.addApp(app)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 2)
            }
            .listStyle(.inset)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            HStack {
                Button {
                    pickAppFromFinder()
                } label: {
                    Label("从访达选择 .app...", systemImage: "folder")
                }
                .buttonStyle(.bordered)

                Spacer()

                Text("已管理 \(store.managedApps.count) 个应用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 440, height: 480)
        .onAppear {
            loadRunningApps()
            loadInstalledApps()
        }
    }

    private var displayedApps: [ManagedApp] {
        let base = (selectedTab == .running) ? runningApps : installedApps
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return base }
        return base.filter {
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.bundleIdentifier.localizedCaseInsensitiveContains(query)
        }
    }

    private func loadRunningApps() {
        let selfBid = Bundle.main.bundleIdentifier ?? "com.stagebar.app"
        var seen = Set<String>()
        runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> ManagedApp? in
                guard let bid = app.bundleIdentifier, bid != selfBid, !seen.contains(bid) else { return nil }
                seen.insert(bid)
                return ManagedApp(
                    bundleIdentifier: bid,
                    name: app.localizedName ?? bid,
                    appPath: app.bundleURL?.path ?? ""
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func loadInstalledApps() {
        let selfBid = Bundle.main.bundleIdentifier ?? "com.stagebar.app"
        DispatchQueue.global(qos: .userInitiated).async {
            let dirs = [
                "/Applications",
                "/System/Applications",
                "/System/Applications/Utilities",
                NSHomeDirectory() + "/Applications"
            ]
            let fm = FileManager.default
            var found: [ManagedApp] = []
            var seen = Set<String>()

            for dir in dirs {
                guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for item in items where item.hasSuffix(".app") {
                    let fullPath = (dir as NSString).appendingPathComponent(item)
                    guard let bundle = Bundle(path: fullPath),
                          let bid = bundle.bundleIdentifier,
                          bid != selfBid,
                          !seen.contains(bid) else { continue }
                    seen.insert(bid)
                    let displayName = fm.displayName(atPath: fullPath)
                        .replacingOccurrences(of: ".app", with: "")
                    found.append(ManagedApp(bundleIdentifier: bid, name: displayName, appPath: fullPath))
                }
            }

            found.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async {
                self.installedApps = found
            }
        }
    }

    private func pickAppFromFinder() {
        let panel = NSOpenPanel()
        panel.title = "选择要加入 StageBar 的应用"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        if panel.runModal() == .OK {
            for url in panel.urls {
                guard let bundle = Bundle(url: url),
                      let bid = bundle.bundleIdentifier else { continue }
                let name = FileManager.default.displayName(atPath: url.path)
                    .replacingOccurrences(of: ".app", with: "")
                store.addApp(ManagedApp(bundleIdentifier: bid, name: name, appPath: url.path))
            }
        }
    }
}
