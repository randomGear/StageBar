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

    /// 返回指定应用在当前桌面上最靠前的标准可见窗口位置（AppKit 坐标）；
    /// 只读 `CGWindowListCopyWindowInfo`，不需要辅助功能或屏幕录制权限。
    static func frontmostWindowFrame(for bundleID: String) -> NSRect? {
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
        guard !pids.isEmpty,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid) else {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.05 {
                continue
            }
            if let onScreen = info[kCGWindowIsOnscreen as String] as? Bool, !onScreen {
                continue
            }
            if let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: boundsDict),
               rect.width >= 200 && rect.height >= 160 {
                return fromQuartzRect(rect)
            }
        }
        return nil
    }

    /// Detects whether each managed app has windows on the current Space, another Space, or native Full-Screen.
    /// `knownOnCurrentSpace` remembers apps that were confirmed on the active Space before Focus Mode hid them.
    /// `axDetail` 为 false 时只依据窗口列表分类、不发起任何 AX 调用（用于未接管的应用：某个卡死的应用
    /// 会让 AX 调用阻塞到超时，放进主线程的轮询会拖垮整个界面）。此时「有窗口但不在当前桌面」一律记为 `.onOtherSpace`。
    static func detectSpaceStatuses(
        for managedApps: [ManagedApp],
        knownOnCurrentSpace: Set<String> = [],
        axDetail: Bool = true
    ) -> [String: AppSpaceStatus] {
        let onScreenPids = normalWindowPIDs(options: [.optionOnScreenOnly, .excludeDesktopElements], requireOnScreenFlag: true)
        let allWindowPids = normalWindowPIDs(options: [.optionAll, .excludeDesktopElements], requireOnScreenFlag: false)
        let axTrusted = axDetail && isAccessibilityTrusted()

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
    /// `onActivated` 在目标应用激活后调用一次（至多一次）：会贴合窗口时排在首次贴合之后，否则在 `openApplication` 回调里。
    static func switchTo(
        target: ManagedApp,
        allManaged: [ManagedApp],
        workspaceRect: NSRect,
        focusMode: Bool,
        sameSpaceMode: Bool,
        onActivated: (() -> Void)? = nil
    ) {
        let runningInstances = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)
        let primary = runningInstances.first(where: { $0.activationPolicy == .regular }) ?? runningInstances.first
        let isAlreadyRunning = (primary != nil)
        let fitsToWorkspace = sameSpaceMode && isAccessibilityTrusted()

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

                    guard fitsToWorkspace else {
                        onActivated?()
                        return
                    }

                    let delays: [TimeInterval] = isAlreadyRunning ? [0.06, 0.30] : [0.55, 1.35]
                    for delay in delays {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            let latest = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)
                            exitFullScreenAndFillRect(for: latest, targetRect: workspaceRect)
                            if delay == delays.first {
                                onActivated?()
                            }
                        }
                    }
                }
            }
        } else {
            if focusMode {
                hideOtherManagedApps(except: target.bundleIdentifier, allManaged: allManaged)
            }
            guard fitsToWorkspace else {
                onActivated?()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                exitFullScreenAndFillRect(for: runningInstances, targetRect: workspaceRect)
                onActivated?()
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

    /// 把剩余工作区按 `leftFraction` 切成左右并排的两块区域（中间留出干净的细缝）。
    nonisolated static func splitRects(
        in workspaceRect: NSRect,
        leftFraction: CGFloat,
        gap: CGFloat = 6
    ) -> (left: NSRect, right: NSRect) {
        let clampedFraction = min(0.75, max(0.25, leftFraction))
        let effectiveGap = workspaceRect.width > gap * 4 ? gap : 0
        let leftWidth = ((workspaceRect.width - effectiveGap) * clampedFraction).rounded(.down)
        let rightWidth = max(1, workspaceRect.width - effectiveGap - leftWidth)
        let left = NSRect(x: workspaceRect.minX, y: workspaceRect.minY, width: leftWidth, height: workspaceRect.height)
        let right = NSRect(x: left.maxX + effectiveGap, y: workspaceRect.minY, width: rightWidth, height: workspaceRect.height)
        return (left, right)
    }

    /// 一键双窗并排分屏：把主应用贴在左半区，把目标应用激活并贴在右半区（中间留 6pt 细缝）。
    static func splitSideBySide(
        primaryBundleID: String,
        secondary: ManagedApp,
        workspaceRect: NSRect,
        ratio: SplitRatio,
        allManaged: [ManagedApp],
        focusMode: Bool
    ) {
        let rects = splitRects(in: workspaceRect, leftFraction: ratio.leftFraction)
        let trusted = isAccessibilityTrusted()

        if focusMode {
            hideOtherManagedApps(except: [primaryBundleID, secondary.bundleIdentifier], allManaged: allManaged)
        }

        // 先把左半区主应用唤回并贴到左半区
        let primaryInstances = NSRunningApplication.runningApplications(withBundleIdentifier: primaryBundleID)
        if let primary = primaryInstances.first(where: { $0.activationPolicy == .regular }) ?? primaryInstances.first {
            if primary.isHidden { primary.unhide() }
            if trusted {
                unminimizeIfPossible(for: primaryInstances)
                exitFullScreenAndFillRect(for: primaryInstances, targetRect: rects.left)
            }
            primary.activate()
        }

        // 再把右半区目标应用唤起 / 启动并贴到右半区
        let secondaryInstances = NSRunningApplication.runningApplications(withBundleIdentifier: secondary.bundleIdentifier)
        let secondaryPrimary = secondaryInstances.first(where: { $0.activationPolicy == .regular }) ?? secondaryInstances.first
        let secondaryAlreadyRunning = (secondaryPrimary != nil)

        if let secApp = secondaryPrimary {
            if secApp.isHidden { secApp.unhide() }
            if trusted { unminimizeIfPossible(for: secondaryInstances) }
            secApp.activate()
        }

        let applySplitFrames: () -> Void = {
            guard trusted else { return }
            let latestPrimary = NSRunningApplication.runningApplications(withBundleIdentifier: primaryBundleID)
            let latestSecondary = NSRunningApplication.runningApplications(withBundleIdentifier: secondary.bundleIdentifier)
            exitFullScreenAndFillRect(for: latestPrimary, targetRect: rects.left)
            exitFullScreenAndFillRect(for: latestSecondary, targetRect: rects.right)
        }

        if let url = resolveAppURL(for: secondary, runningApp: secondaryPrimary) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.hidesOthers = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { launchedApp, _ in
                DispatchQueue.main.async {
                    if let launchedApp {
                        launchedApp.unhide()
                        launchedApp.activate()
                    }
                    let delays: [TimeInterval] = secondaryAlreadyRunning ? [0.08, 0.35] : [0.55, 1.35]
                    for delay in delays {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            applySplitFrames()
                        }
                    }
                }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                applySplitFrames()
            }
        }
    }

    /// 判断某个窗口当前是否已经贴合在旧的 `workspaceRect` 上（容忍部分应用最小标题栏/网格取整造成的 ~28pt 偏差）。
    nonisolated static func isApproximatelyFitted(_ windowFrame: NSRect, to workspaceRect: NSRect, tolerance: CGFloat = 28) -> Bool {
        abs(windowFrame.minX - workspaceRect.minX) <= tolerance &&
        abs(windowFrame.minY - workspaceRect.minY) <= tolerance &&
        abs(windowFrame.width - workspaceRect.width) <= tolerance &&
        abs(windowFrame.height - workspaceRect.height) <= tolerance
    }

    /// Fits all managed apps currently visible on the active Space into `workspaceRect` so none overlap StageBar.
    static func fitAllVisibleManagedApps(_ managedApps: [ManagedApp], prioritizing frontmostBundleID: String? = nil, to workspaceRect: NSRect) {
        guard isAccessibilityTrusted() else { return }
        let onScreenPids = normalWindowPIDs(options: [.optionOnScreenOnly, .excludeDesktopElements], requireOnScreenFlag: true)
        let orderedApps: [ManagedApp]
        if let frontmostBundleID {
            orderedApps = managedApps.sorted {
                ($0.bundleIdentifier == frontmostBundleID ? 0 : 1) < ($1.bundleIdentifier == frontmostBundleID ? 0 : 1)
            }
        } else {
            orderedApps = managedApps
        }
        for app in orderedApps {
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
    /// `fitsToWorkspace` 为 false 时只退出全屏、不改动窗口尺寸（未接管的应用在关闭「自动避让」时使用）。
    static func gatherToCurrentSpace(
        target: ManagedApp,
        allManaged: [ManagedApp],
        workspaceRect: NSRect,
        focusMode: Bool,
        sameSpaceMode: Bool,
        activateAfter: Bool = true,
        fitsToWorkspace: Bool = true
    ) {
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)

        if isAccessibilityTrusted() && hasNativeFullScreenWindow(for: instances) {
            if fitsToWorkspace {
                exitFullScreenAndFillRect(for: instances, targetRect: workspaceRect)
            } else {
                exitNativeFullScreen(for: instances)
            }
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
        sameSpaceMode: Bool,
        fitsToWorkspace: Bool = true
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
                    activateAfter: isLast,
                    fitsToWorkspace: fitsToWorkspace
                )
            }
        }
    }

    // MARK: - Unmanaged App Space Details（后台队列执行）

    /// AX 单次调用的超时（秒）：受管与未接管应用统一使用，避免某个卡死的应用拖住整个 StageBar 界面。
    nonisolated private static let axProbeTimeout: Float = 0.5

    /// 读取「是否处于原生全屏 / 标准窗口是否全部最小化」，用于把窗口列表分类细化成
    /// `.inNativeFullScreen` 或 `.hiddenOrNoWindow`。**必须在后台队列调用**：卡死的应用会让 AX 调用阻塞到超时，
    /// 放进主线程的轮询会拖垮整个界面。未授权辅助功能时直接返回空结果。
    nonisolated static func axSpaceDetails(for targets: [(bundleID: String, pid: pid_t)]) -> [String: UnmanagedSpaceDetail] {
        guard AXIsProcessTrusted() else { return [:] }

        var result: [String: UnmanagedSpaceDetail] = [:]

        for target in targets {
            let appElement = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(appElement, axProbeTimeout)

            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else {
                continue
            }

            var isFullScreen = false
            var foundStandard = false
            var allStandardMinimized = true

            for window in windows {
                AXUIElementSetMessagingTimeout(window, axProbeTimeout)

                var fullScreenRef: CFTypeRef?
                if !isFullScreen,
                   AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fullScreenRef) == .success,
                   let isFullScreenWindow = fullScreenRef as? Bool, isFullScreenWindow {
                    isFullScreen = true
                }

                if isStandardWindow(window) {
                    foundStandard = true
                    if !isMinimized(window) {
                        allStandardMinimized = false
                    }
                }
            }

            result[target.bundleID] = UnmanagedSpaceDetail(
                pid: target.pid,
                isFullScreen: isFullScreen,
                allStandardMinimized: foundStandard && allStandardMinimized
            )
        }

        return result
    }

    static func hideOtherManagedApps(except activeBundleID: String, allManaged: [ManagedApp]) {
        hideOtherManagedApps(except: [activeBundleID], allManaged: allManaged)
    }

    static func hideOtherManagedApps(except excludedBundleIDs: Set<String>, allManaged: [ManagedApp]) {
        let managedIDs = Set(allManaged.map(\.bundleIdentifier))
        for bid in managedIDs where !excludedBundleIDs.contains(bid) {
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

    private static func fromQuartzRect(_ quartzRect: CGRect) -> NSRect {
        let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main
        let primaryHeight = primaryScreen?.frame.height ?? 1080
        let appKitY = primaryHeight - (quartzRect.origin.y + quartzRect.size.height)
        return NSRect(
            x: quartzRect.origin.x,
            y: appKitY,
            width: quartzRect.size.width,
            height: quartzRect.size.height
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
            AXUIElementSetMessagingTimeout(appElement, axProbeTimeout)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else { continue }
            for win in windows {
                AXUIElementSetMessagingTimeout(win, axProbeTimeout)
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
            AXUIElementSetMessagingTimeout(appElement, axProbeTimeout)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else { continue }
            for win in windows {
                AXUIElementSetMessagingTimeout(win, axProbeTimeout)
                guard isStandardWindow(win) else { continue }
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
            AXUIElementSetMessagingTimeout(appElement, axProbeTimeout)
            guard let win = findTargetWindow(for: appElement) else { continue }
            AXUIElementSetMessagingTimeout(win, axProbeTimeout)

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

    /// 只退出原生全屏，不改动窗口尺寸。
    private static func exitNativeFullScreen(for instances: [NSRunningApplication]) {
        for app in instances {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, axProbeTimeout)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else { continue }
            for win in windows {
                AXUIElementSetMessagingTimeout(win, axProbeTimeout)
                var fsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsRef) == .success,
                   let isFS = fsRef as? Bool, isFS {
                    AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, kCFBooleanFalse)
                    return
                }
            }
        }
    }

    private static func setWindowFrame(_ window: AXUIElement, to appKitRect: NSRect) {
        AXUIElementSetMessagingTimeout(window, axProbeTimeout)
        if isMinimized(window) {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }

        let quartzRect = toQuartzRect(appKitRect)
        var position = CGPoint(x: quartzRect.origin.x, y: quartzRect.origin.y)
        var size = CGSize(width: quartzRect.size.width, height: quartzRect.size.height)

        var currentPos = position
        var posRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
           let posVal = posRef,
           CFGetTypeID(posVal) == AXValueGetTypeID() {
            AXValueGetValue(posVal as! AXValue, .cgPoint, &currentPos)
        }

        // 方向感知的 AX 尺寸/位置写入顺序（彻底消除 Electron / Chromium 与 WindowServer 双向边界夹紧）：
        // - 向左或向上扩展（如列表 232px → 精简 58px，x: 244 → 70 且宽度变大）：必须先移 Position 再扩 Size，
        //   否则在 x=244 原地放大宽度会因超出屏幕右缘被夹紧在旧宽度；
        // - 向右或向下收缩（如精简 58px → 列表 232px，x: 70 → 244 且宽度变小）：必须先缩 Size 再移 Position，
        //   否则带着旧宽度右移会被 WindowServer 弹回左侧。
        let movesLeftOrUp = (position.x < currentPos.x - 0.5) || (position.y < currentPos.y - 0.5)
        if movesLeftOrUp {
            if let posVal = AXValueCreate(.cgPoint, &position) {
                AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
            }
            if let sizeVal = AXValueCreate(.cgSize, &size) {
                AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal)
            }
            if let posVal = AXValueCreate(.cgPoint, &position) {
                AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal)
            }
            if let sizeVal = AXValueCreate(.cgSize, &size) {
                AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal)
            }
        } else {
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
    }

    private static func unminimizeIfPossible(for instances: [NSRunningApplication]) {
        for app in instances {
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appElement, axProbeTimeout)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else { continue }
            for win in windows {
                AXUIElementSetMessagingTimeout(win, axProbeTimeout)
                if isMinimized(win) {
                    AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                    return
                }
            }
        }
    }

    private static func findTargetWindow(for appElement: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(appElement, axProbeTimeout)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef,
           CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let win = focused as! AXUIElement
            AXUIElementSetMessagingTimeout(win, axProbeTimeout)
            if isStandardWindow(win) { return win }
        }

        var mainRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &mainRef) == .success,
           let main = mainRef,
           CFGetTypeID(main) == AXUIElementGetTypeID() {
            let win = main as! AXUIElement
            AXUIElementSetMessagingTimeout(win, axProbeTimeout)
            if isStandardWindow(win) { return win }
        }

        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement] {
            for win in windows {
                AXUIElementSetMessagingTimeout(win, axProbeTimeout)
            }
            let standards = windows.filter { isStandardWindow($0) }
            if let visible = standards.first(where: { !isMinimized($0) }) { return visible }
            return standards.first ?? windows.first
        }

        return nil
    }

    // 纯 AX 读取、不触碰任何主线程状态：声明为 nonisolated，供后台队列的 `axSpaceDetails` 复用。
    nonisolated private static func isStandardWindow(_ element: AXUIElement) -> Bool {
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String {
            return subrole == (kAXStandardWindowSubrole as String)
        }
        return true
    }

    nonisolated private static func isMinimized(_ element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &ref) == .success,
           let minimized = ref as? Bool {
            return minimized
        }
        return false
    }
}
