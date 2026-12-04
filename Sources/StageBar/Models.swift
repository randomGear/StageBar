import AppKit
import Foundation

struct ManagedApp: Identifiable, Codable, Equatable, Hashable {
    var id: String { bundleIdentifier }
    let bundleIdentifier: String
    var name: String
    var appPath: String

    var icon: NSImage {
        if !appPath.isEmpty && FileManager.default.fileExists(atPath: appPath) {
            return NSWorkspace.shared.icon(forFile: appPath)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSWorkspace.shared.icon(for: .applicationBundle)
    }
}

enum AppSpaceStatus: Equatable {
    case notRunning
    case onCurrentSpace
    case onOtherSpace
    case inNativeFullScreen
    case hiddenOrNoWindow
}

enum DockPosition: String, CaseIterable, Codable {
    case left = "左侧"
    case right = "右侧"
    case top = "顶部"
    case bottom = "底部"
    case popover = "弹出"

    var isHorizontal: Bool { self == .top || self == .bottom }
    var isVerticalEdge: Bool { self == .left || self == .right }
    var isEdgeDocked: Bool { self != .popover }

    var symbolName: String {
        switch self {
        case .left: return "sidebar.left"
        case .right: return "sidebar.right"
        case .top: return "dock.arrow.up.rectangle"
        case .bottom: return "dock.arrow.down.rectangle"
        case .popover: return "macwindow"
        }
    }
}

struct HoverTooltipInfo: Equatable {
    let title: String
    let detail: String
}

struct AppMetrics: Equatable {
    var isRunning: Bool = false
    var isFrontmost: Bool = false
    var pid: pid_t? = nil
    var processCount: Int = 0
    var memoryBytes: UInt64 = 0
    var cpuPercent: Double = 0.0
    var activeSecondsToday: TimeInterval = 0
    var spaceStatus: AppSpaceStatus = .notRunning

    var memoryMB: Double {
        Double(memoryBytes) / (1024.0 * 1024.0)
    }

    var memoryGB: Double {
        memoryMB / 1024.0
    }

    var formattedMemory: String {
        if !isRunning { return "未运行" }
        if memoryGB >= 1.0 {
            return String(format: "%.1f GB", memoryGB)
        } else {
            return String(format: "%.0f MB", max(1, memoryMB))
        }
    }

    var compactMemory: String {
        if !isRunning { return "未运行" }
        if memoryGB >= 1.0 {
            return String(format: "%.1fG", memoryGB)
        } else {
            return String(format: "%.0fM", max(1, memoryMB))
        }
    }

    var formattedCPU: String {
        if !isRunning { return "-" }
        if cpuPercent >= 10 {
            return String(format: "%.0f%%", cpuPercent)
        } else {
            return String(format: "%.1f%%", cpuPercent)
        }
    }

    var formattedDuration: String {
        let totalMinutes = Int(activeSecondsToday) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        } else if minutes > 0 {
            return "\(minutes)m"
        } else if activeSecondsToday >= 10 {
            return "<1m"
        } else {
            return ""
        }
    }

    var memoryBarRatio: Double {
        guard isRunning else { return 0 }
        return min(1.0, max(0.03, memoryGB / 4.0))
    }
}

enum AppSortMode: String, CaseIterable, Codable {
    case manual = "默认"
    case memory = "内存"
    case cpu = "CPU"
    case duration = "时长"
}

struct DailyUsageRecord: Codable {
    var dateKey: String
    var secondsByBundleID: [String: TimeInterval]
}

enum AppStorage {
    private static let appsKey = "StageBar.managedApps.v1"
    private static let focusModeKey = "StageBar.focusMode.v2"
    private static let sameSpaceModeKey = "StageBar.sameSpaceMode.v1"
    private static let sortModeKey = "StageBar.sortMode.v1"
    private static let showMenuBarStatsKey = "StageBar.showMenuBarStats.v1"
    private static let dockPositionKey = "StageBar.dockPosition.v1"
    private static let compactEdgeKey = "StageBar.compactEdge.v2"
    private static let acpExpandedKey = "StageBar.acpExpanded.v1"
    private static let usageKey = "StageBar.dailyUsage.v1"

    static func todayKey() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    static func loadManagedApps() -> [ManagedApp] {
        if let data = UserDefaults.standard.data(forKey: appsKey),
           let decoded = try? JSONDecoder().decode([ManagedApp].self, from: data) {
            return decoded
        }
        return defaultStarterApps()
    }

    static func saveManagedApps(_ apps: [ManagedApp]) {
        if let data = try? JSONEncoder().encode(apps) {
            UserDefaults.standard.set(data, forKey: appsKey)
        }
    }

    static func loadFocusMode() -> Bool {
        if UserDefaults.standard.object(forKey: focusModeKey) == nil {
            return false
        }
        return UserDefaults.standard.bool(forKey: focusModeKey)
    }

    static func saveFocusMode(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: focusModeKey)
    }

    static func loadSameSpaceMode() -> Bool {
        if UserDefaults.standard.object(forKey: sameSpaceModeKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: sameSpaceModeKey)
    }

    static func saveSameSpaceMode(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: sameSpaceModeKey)
    }

    static func loadSortMode() -> AppSortMode {
        if let raw = UserDefaults.standard.string(forKey: sortModeKey),
           let mode = AppSortMode(rawValue: raw) {
            return mode
        }
        return .manual
    }

    static func saveSortMode(_ mode: AppSortMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: sortModeKey)
    }

    static func loadShowMenuBarStats() -> Bool {
        if UserDefaults.standard.object(forKey: showMenuBarStatsKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: showMenuBarStatsKey)
    }

    static func saveShowMenuBarStats(_ show: Bool) {
        UserDefaults.standard.set(show, forKey: showMenuBarStatsKey)
    }

    static func loadDockPosition() -> DockPosition {
        if let raw = UserDefaults.standard.string(forKey: dockPositionKey),
           let pos = DockPosition(rawValue: raw) {
            return pos
        }
        return .left
    }

    static func saveDockPosition(_ position: DockPosition) {
        UserDefaults.standard.set(position.rawValue, forKey: dockPositionKey)
    }

    static func loadCompactEdge() -> Bool {
        if UserDefaults.standard.object(forKey: compactEdgeKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: compactEdgeKey)
    }

    static func saveCompactEdge(_ compact: Bool) {
        UserDefaults.standard.set(compact, forKey: compactEdgeKey)
    }

    static func loadACPExpanded() -> Bool {
        UserDefaults.standard.bool(forKey: acpExpandedKey)
    }

    static func saveACPExpanded(_ expanded: Bool) {
        UserDefaults.standard.set(expanded, forKey: acpExpandedKey)
    }

    static func loadTodayUsage() -> [String: TimeInterval] {
        guard let data = UserDefaults.standard.data(forKey: usageKey),
              let record = try? JSONDecoder().decode(DailyUsageRecord.self, from: data),
              record.dateKey == todayKey() else {
            return [:]
        }
        return record.secondsByBundleID
    }

    static func saveTodayUsage(_ map: [String: TimeInterval]) {
        let record = DailyUsageRecord(dateKey: todayKey(), secondsByBundleID: map)
        if let data = try? JSONEncoder().encode(record) {
            UserDefaults.standard.set(data, forKey: usageKey)
        }
    }

    private static func defaultStarterApps() -> [ManagedApp] {
        let selfBundle = Bundle.main.bundleIdentifier ?? "com.stagebar.app"
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .filter { $0.bundleIdentifier != nil && $0.bundleIdentifier != selfBundle }

        var result: [ManagedApp] = []
        var seen = Set<String>()

        for app in running {
            guard let bid = app.bundleIdentifier, !seen.contains(bid) else { continue }
            let name = app.localizedName ?? bid
            let path = app.bundleURL?.path ?? ""
            result.append(ManagedApp(bundleIdentifier: bid, name: name, appPath: path))
            seen.insert(bid)
            if result.count >= 6 { break }
        }

        if result.isEmpty {
            let candidates = [
                "com.apple.Safari",
                "com.apple.Terminal",
                "com.apple.Notes",
                "com.apple.finder"
            ]
            for bid in candidates {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                    let name = FileManager.default.displayName(atPath: url.path)
                        .replacingOccurrences(of: ".app", with: "")
                    result.append(ManagedApp(bundleIdentifier: bid, name: name, appPath: url.path))
                }
            }
        }
        return result
    }
}
