import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class WindowController {
    static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)

        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func primaryRunningApp(for bundleID: String) -> NSRunningApplication? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        return apps.first(where: { $0.activationPolicy == .regular }) ?? apps.first
    }

    /// Detects whether each managed app has windows on the current Space, another Space, or native Full-Screen.
    /// `knownOnCurrentSpace` remembers apps that were confirmed on the active Space before Focus Mode hid them.
    static func detectSpaceStatuses(
        for managedApps: [ManagedApp],
        knownOnCurrentSpace: Set<String> = []
    ) -> [String: AppSpaceStatus] {
        let onScreenPids = normalWindowPIDs(options: [.optionOnScreenOnly, .excludeDesktopElements], requireOnScreenFlag: true)
        let allWindowPids = normalWindowPIDs(options: [.optionAll, .excludeDesktopElements], requireOnScreenFlag: false)
        let axTrusted = isAccessibilityTrusted()

        var result: [String: AppSpaceStatus] = [:]

        for app in managedApps {
            let instances = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier)
            guard let primary = instances.first(where: { $0.activationPolicy == .regular }) ?? instances.first else {
                result[app.bundleIdentifier] = .notRunning
                continue
            }

            if primary.isHidden {
                if knownOnCurrentSpace.contains(app.bundleIdentifier) {
                    result[app.bundleIdentifier] = .onCurrentSpace
                } else {
                    result[app.bundleIdentifier] = .hiddenOrNoWindow
                }
                continue
            }

            let pids = Set(instances.map(\.processIdentifier))

            if axTrusted && hasNativeFullScreenWindow(for: instances) {
                result[app.bundleIdentifier] = .inNativeFullScreen
                continue
            }

            if !pids.isDisjoint(with: onScreenPids) {
                result[app.bundleIdentifier] = .onCurrentSpace
                continue
            }

            if !pids.isDisjoint(with: allWindowPids) {
                if axTrusted && allStandardWindowsAreMinimized(for: instances) {
                    result[app.bundleIdentifier] = .hiddenOrNoWindow
                } else {
                    result[app.bundleIdentifier] = .onOtherSpace
                }
            } else {
                result[app.bundleIdentifier] = .hiddenOrNoWindow
            }
        }

        return result
    }

    /// Switches to `target`. When `sameSpaceMode` is enabled (and AX is trusted),
    /// exits native full-screen if needed and fits the window into `workspaceRect` (remaining screen area).
    static func switchTo(
        target: ManagedApp,
        allManaged: [ManagedApp],
        workspaceRect: NSRect,
        focusMode: Bool,
        sameSpaceMode: Bool
    ) {
        let runningInstances = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)
        let primary = runningInstances.first(where: { $0.activationPolicy == .regular }) ?? runningInstances.first
        let isAlreadyRunning = (primary != nil)

        if let app = primary {
            if app.isHidden {
                app.unhide()
            }
            if isAccessibilityTrusted() {
                unminimizeIfPossible(for: runningInstances)
            }
            app.activate()
        }

        if let url = resolveAppURL(for: target, runningApp: primary) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.hidesOthers = false

            NSWorkspace.shared.openApplication(at: url, configuration: config) { launchedApp, _ in
                DispatchQueue.main.async {
                    if let launchedApp {
                        launchedApp.unhide()
                        launchedApp.activate()
                    }

                    if focusMode {
                        hideOtherManagedApps(except: target.bundleIdentifier, allManaged: allManaged)
                    }

                    guard sameSpaceMode && isAccessibilityTrusted() else { return }

                    let delays: [TimeInterval] = isAlreadyRunning ? [0.06, 0.30] : [0.55, 1.35]
                    for delay in delays {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            let latest = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)
                            exitFullScreenAndFillRect(for: latest, targetRect: workspaceRect)
                        }
                    }
                }
            }
        } else {
            if focusMode {
                hideOtherManagedApps(except: target.bundleIdentifier, allManaged: allManaged)
            }
            if sameSpaceMode && isAccessibilityTrusted() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                    exitFullScreenAndFillRect(for: runningInstances, targetRect: workspaceRect)
                }
            }
        }
    }

    /// Refits an already-running app to the new remaining workspace rect (e.g. when changing dock position).
    static func fitRunningApp(bundleID: String, to workspaceRect: NSRect) {
        guard isAccessibilityTrusted() else { return }
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !instances.isEmpty else { return }
        exitFullScreenAndFillRect(for: instances, targetRect: workspaceRect)
    }

    /// Fits all managed apps currently visible on the active Space into `workspaceRect` so none overlap StageBar.
    static func fitAllVisibleManagedApps(_ managedApps: [ManagedApp], to workspaceRect: NSRect) {
        guard isAccessibilityTrusted() else { return }
        let onScreenPids = normalWindowPIDs(options: [.optionOnScreenOnly, .excludeDesktopElements], requireOnScreenFlag: true)
        for app in managedApps {
            let instances = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleIdentifier)
            guard !instances.isEmpty else { continue }
            let pids = Set(instances.map(\.processIdentifier))
            if !pids.isDisjoint(with: onScreenPids) {
                exitFullScreenAndFillRect(for: instances, targetRect: workspaceRect)
            }
        }
    }

    /// Brings an app onto the current Desktop:
    /// - If in native full-screen and AX is trusted, exits native full-screen & fills remaining workspace without restarting.
    /// - Otherwise politely terminates and relaunches it right on the current Desktop.
    static func gatherToCurrentSpace(
        target: ManagedApp,
        allManaged: [ManagedApp],
        workspaceRect: NSRect,
        focusMode: Bool,
        sameSpaceMode: Bool,
        activateAfter: Bool = true
    ) {
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)

        if isAccessibilityTrusted() && hasNativeFullScreenWindow(for: instances) {
            exitFullScreenAndFillRect(for: instances, targetRect: workspaceRect)
            if activateAfter {
                switchTo(
                    target: target,
                    allManaged: allManaged,
                    workspaceRect: workspaceRect,
                    focusMode: focusMode,
                    sameSpaceMode: sameSpaceMode
                )
            }
            return
        }

        restartApp(
            target: target,
            allManaged: allManaged,
            workspaceRect: workspaceRect,
            focusMode: focusMode,
            sameSpaceMode: sameSpaceMode,
            activateAfter: activateAfter
        )
    }

    static func gatherAllToCurrentSpace(
        targets: [ManagedApp],
        allManaged: [ManagedApp],
        workspaceRect: NSRect,
        focusMode: Bool,
        sameSpaceMode: Bool
    ) {
        for (index, app) in targets.enumerated() {
            let isLast = (index == targets.count - 1)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 0.22) {
                gatherToCurrentSpace(
                    target: app,
                    allManaged: allManaged,
                    workspaceRect: workspaceRect,
                    focusMode: isLast ? focusMode : false,
                    sameSpaceMode: sameSpaceMode,
                    activateAfter: isLast
                )
            }
        }
    }

    static func hideOtherManagedApps(except activeBundleID: String, allManaged: [ManagedApp]) {
        let managedIDs = Set(allManaged.map(\.bundleIdentifier))
        for bid in managedIDs where bid != activeBundleID {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bid) {
                if !app.isHidden {
                    app.hide()
                }
            }
        }
    }

    static func quitApp(bundleID: String, force: Bool = false) {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            if force {
                app.forceTerminate()
            } else {
                app.terminate()
            }
        }
    }

    static func restartApp(
        target: ManagedApp,
        allManaged: [ManagedApp],
        workspaceRect: NSRect,
        focusMode: Bool,
        sameSpaceMode: Bool,
        activateAfter: Bool = true
    ) {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)
        for app in running {
            app.terminate()
        }

        var attempts = 0

        func pollAndRelaunch() {
            attempts += 1
            let stillRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier).isEmpty
            if !stillRunning {
                if activateAfter {
                    switchTo(
                        target: target,
                        allManaged: allManaged,
                        workspaceRect: workspaceRect,
                        focusMode: focusMode,
                        sameSpaceMode: sameSpaceMode
                    )
                } else if let url = resolveAppURL(for: target, runningApp: nil) {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = false
                    NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            guard sameSpaceMode && isAccessibilityTrusted() else { return }
                            let latest = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)
                            exitFullScreenAndFillRect(for: latest, targetRect: workspaceRect)
                        }
                    }
                }
            } else if attempts < 24 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    pollAndRelaunch()
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            pollAndRelaunch()
        }
    }

    // MARK: - Private Helpers

    private static func toQuartzRect(_ appKitRect: NSRect) -> CGRect {
        let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main
        let primaryHeight = primaryScreen?.frame.height ?? 1080
        let axY = primaryHeight - (appKitRect.origin.y + appKitRect.size.height)
        return CGRect(
            x: appKitRect.origin.x,
            y: axY,
            width: appKitRect.size.width,
            height: appKitRect.size.height
        )
    }

    private static func normalWindowPIDs(options: CGWindowListOption, requireOnScreenFlag: Bool) -> Set<pid_t> {
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var pids = Set<pid_t>()
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t else {
                continue
            }
            // Ignore invisible / transparent overlay windows (common in Electron / Chrome / WeChat)
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.05 {
                continue
            }
            if requireOnScreenFlag {
                if let onScreen = info[kCGWindowIsOnscreen as String] as? Bool, !onScreen {
                    continue
                }
            }
            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: boundsDict),
               rect.width >= 200 && rect.height >= 160 {
                pids.insert(pid)
            }
        }
        return pids
    }

    private static func resolveAppURL(for app: ManagedApp, runningApp: NSRunningApplication?) -> URL? {
        if let bundleURL = runningApp?.bundleURL, FileManager.default.fileExists(atPath: bundleURL.path) {
            return bundleURL
        }
        if !app.appPath.isEmpty && FileManager.default.fileExists(atPath: app.appPath) {
            return URL(fileURLWithPath: app.appPath)
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleIdentifier)
    }

    private static func hasNativeFullScreenWindow(for instances: [NSRunningApplication]) -> Bool {
        for app in instances {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else { continue }
            for win in windows {
                var fsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success,
                   let isFS = fsRef as? Bool, isFS {
                    return true
                }
            }
        }
        return false
    }

    private static func allStandardWindowsAreMinimized(for instances: [NSRunningApplication]) -> Bool {
        var foundStandard = false
        for app in instances {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else { continue }
            for win in windows where isStandardWindow(win) {
                foundStandard = true
                if !isMinimized(win) {
                    return false
                }
            }
        }
        return foundStandard
    }

    private static func exitFullScreenAndFillRect(for instances: [NSRunningApplication], targetRect: NSRect) {
        let ordered = instances.sorted {
            ($0.activationPolicy == .regular ? 0 : 1) < ($1.activationPolicy == .regular ? 0 : 1)
        }

        for app in ordered {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            guard let win = findTargetWindow(for: appElement) else { continue }

            var fsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success,
               let isFS = fsRef as? Bool, isFS {
                AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                    setWindowFrame(win, to: targetRect)
                }
                return
            }

            setWindowFrame(win, to: targetRect)
            return
        }
    }

    private static func setWindowFrame(_ window: AXUIElement, to appKitRect: NSRect) {
        if isMinimized(window) {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        let quartzRect = toQuartzRect(appKitRect)
        var position = CGPoint(x: quartzRect.origin.x, y: quartzRect.origin.y)
        var size = CGSize(width: quartzRect.size.width, height: quartzRect.size.height)

        // Proven macOS sequence: Size -> Position -> Size.
        // Shrinking Size first prevents WindowServer from clamping Position back to x=0 on full-width windows.
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal)
        }
        if let posVal = AXValueCreate(.cgPoint, &position) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
        }
        if let sizeVal = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal)
        }
        if let posVal = AXValueCreate(.cgPoint, &position) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
        }
    }

    private static func unminimizeIfPossible(for instances: [NSRunningApplication]) {
        for app in instances {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else { continue }
            for win in windows where isMinimized(win) {
                AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                return
            }
        }
    }

    private static func findTargetWindow(for appElement: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef,
           CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let win = focused as! AXUIElement
            if isStandardWindow(win) { return win }
        }

        var mainRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &mainRef) == .success,
           let main = mainRef,
           CFGetTypeID(main) == AXUIElementGetTypeID() {
            let win = main as! AXUIElement
            if isStandardWindow(win) { return win }
        }

        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement] {
            let standards = windows.filter { isStandardWindow($0) }
            if let visible = standards.first(where: { !isMinimized($0) }) { return visible }
            return standards.first ?? windows.first
        }

        return nil
    }

    private static func isStandardWindow(_ element: AXUIElement) -> Bool {
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String {
            return subrole == (kAXStandardWindowSubrole as String)
        }
        return true
    }

    private static func isMinimized(_ element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &ref) == .success,
           let minimized = ref as? Bool {
            return minimized
        }
        return false
    }
}
