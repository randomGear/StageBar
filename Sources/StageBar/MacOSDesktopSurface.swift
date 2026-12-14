import AppKit
import ApplicationServices
import ImageIO
import OSLog
import ScreenCaptureKit

/// macOS 窗口后端用到的全部外部能力。正式环境是 `.live`；测试注入假实现——不需要任何系统权限，也不会弹授权框。
struct MacOSDesktopSurfaceEnvironment: Sendable {
    var isScreenCaptureGranted: @Sendable () -> Bool
    var isAccessibilityTrusted: @Sendable () -> Bool
    var windowRecords: @Sendable () -> [DesktopWindowRecord]
    var onScreenWindowIDs: @Sendable () -> Set<CGWindowID>
    var displayBounds: @Sendable () -> [CGRect]
    /// 现在这份 `SCShareableContent` 是不是复用之前取过的（是 → 截屏失败值得刷新后重试一次）
    var captureSourceIsCached: @Sendable () -> Bool
    var refreshCaptureSource: @Sendable () async -> Void
    var captureWindow: @Sendable (CGWindowID, CGSize) async throws -> MacOSDesktopSurface.CapturedImage
    var interactiveElements: @Sendable (pid_t, CGRect, String, Int) async -> DesktopSemanticSummary

    static let live = MacOSDesktopSurface.makeLiveEnvironment()
}

// MARK: - macOS 窗口后端（P0-A 只读）

final class MacOSDesktopSurface: DesktopSurfaceBackend, @unchecked Sendable {
    struct CapturedImage: Sendable {
        let image: CGImage
        let logicalBounds: CGRect
    }

    let kind = SurfaceKind.macOSWindow
    static let maxLongEdge = DesktopSurfaceLimits.maximumCaptureLongEdge
    static let jpegQuality = 0.8
    static let defaultElementLimit = 60

    static let capabilities = SurfaceCapabilities(
        supportsSemanticAX: true,
        supportsBackgroundCapture: true,
        requiresForegroundActivation: true,
        supportsClipboardSync: true
    )

    private let environment: MacOSDesktopSurfaceEnvironment
    private static let logger = Logger(subsystem: "com.stagebar.app", category: "DesktopSurface")

    init(environment: MacOSDesktopSurfaceEnvironment = .live) {
        self.environment = environment
    }

    // MARK: 只读感知

    func listSurfaces() async throws -> [DesktopSurfaceInfo] {
        Self.surfaces(from: environment.windowRecords(), onScreen: environment.onScreenWindowIDs())
    }

    /// 窗口列表 → 可观察的表面。保持窗口列表原来的前后顺序（最前面的窗口在前），同一个窗口编号只留一条。
    static func surfaces(from records: [DesktopWindowRecord], onScreen: Set<CGWindowID>) -> [DesktopSurfaceInfo] {
        var seen = Set<CGWindowID>()
        var surfaces: [DesktopSurfaceInfo] = []
        for record in records where SurfaceFilter.isEligible(record) {
            guard seen.insert(record.windowID).inserted else { continue }
            surfaces.append(DesktopSurfaceInfo(
                id: SurfaceGeometry.surfaceID(forWindowID: record.windowID),
                kind: .macOSWindow,
                title: record.title,
                ownerApp: record.ownerName,
                bundleIdentifier: record.bundleIdentifier,
                logicalBounds: record.bounds,
                isOnCurrentSpace: onScreen.contains(record.windowID),
                capabilities: capabilities
            ))
        }
        return surfaces
    }

    func capture(surfaceID: String, maxLongEdge: CGFloat = MacOSDesktopSurface.maxLongEdge) async throws -> CapturedFrame {
        let windowID = try Self.windowID(for: surfaceID)
        let record = try existingRecord(windowID: windowID, surfaceID: surfaceID)
        guard environment.isScreenCaptureGranted() else {
            throw DesktopSurfaceError.screenRecordingDenied
        }
        // 上限不许超过约定值：截屏默认是要发往云端定位的
        let longEdge = min(max(maxLongEdge, 1), Self.maxLongEdge)
        let pixelSize = SurfaceGeometry.capturePixelSize(forLogicalSize: record.bounds.size, maxLongEdge: longEdge)
        let captured = try await captureWithStaleRetry(windowID: windowID, pixelSize: pixelSize)
        guard let jpegData = Self.encodeJPEG(captured.image, quality: Self.jpegQuality) else {
            throw DesktopSurfaceError.captureFailed("JPEG 编码失败")
        }
        return CapturedFrame(
            surfaceID: surfaceID,
            jpegData: jpegData,
            logicalBounds: captured.logicalBounds,
            pixelSize: CGSize(width: captured.image.width, height: captured.image.height),
            capturedAt: Date()
        )
    }

    func semanticSummary(surfaceID: String, limit: Int) async throws -> DesktopSemanticSummary {
        let windowID = try Self.windowID(for: surfaceID)
        let record = try existingRecord(windowID: windowID, surfaceID: surfaceID)
        guard environment.isAccessibilityTrusted() else {
            throw DesktopSurfaceError.accessibilityDenied
        }
        return await environment.interactiveElements(
            record.pid, record.bounds, record.title, Self.clampedElementLimit(limit)
        )
    }

    // MARK: 动作类接口：P0-A 一律拒绝

    func trySemanticAction(surfaceID: String, intent: String) async throws -> Bool {
        throw DesktopSurfaceError.readOnly("语义动作")
    }

    func perform(surfaceID: String, action: DesktopAction) async throws {
        throw DesktopSurfaceError.readOnly("点击与输入")
    }

    func abortAll() async {
        // 只读阶段没有在途的动作，也没有可中止的东西
    }

    // MARK: 坐标映射

    func mapNormalizedPoint(nx: Double, ny: Double, frame: CapturedFrame) throws -> CGPoint {
        try SurfaceGeometry.mapNormalizedPoint(
            nx: nx, ny: ny, in: frame.logicalBounds, displayBounds: environment.displayBounds()
        )
    }

    // MARK: 内部

    static func windowID(for surfaceID: String) throws -> CGWindowID {
        guard let windowID = SurfaceGeometry.windowID(fromSurfaceID: surfaceID) else {
            throw DesktopSurfaceError.invalidSurfaceID(surfaceID)
        }
        return windowID
    }

    /// 每次读取 / 截屏前都重新取一遍窗口列表：窗口可能已经关了，黑名单里的应用也可能刚开了新窗口。
    /// 这里不看幽灵窗口的阈值——窗口刚被缩小也还是它自己，只要不是黑名单就照常处理。
    private func existingRecord(windowID: CGWindowID, surfaceID: String) throws -> DesktopWindowRecord {
        guard let record = environment.windowRecords().first(where: { $0.windowID == windowID }) else {
            throw DesktopSurfaceError.surfaceNotFound(surfaceID)
        }
        if record.pid == getpid()
            || SurfacePrivacy.isBlocked(bundleIdentifier: record.bundleIdentifier, appName: record.ownerName) {
            throw DesktopSurfaceError.privacyBlocked(record.ownerName)
        }
        return record
    }

    /// 复用的 `SCShareableContent` 过期了（休眠唤醒、显示器拓扑变化之后窗口换了一批）会让窗口找不到或截屏报错：
    /// 刷新一次再试。刚取的新内容还失败，或者请求已经被取消，就不是缓存的问题，原样抛出。
    private func captureWithStaleRetry(windowID: CGWindowID, pixelSize: CGSize) async throws -> CapturedImage {
        let reusedCache = environment.captureSourceIsCached()
        do {
            return try await environment.captureWindow(windowID, pixelSize)
        } catch {
            guard reusedCache, !Task.isCancelled else { throw error }
            await environment.refreshCaptureSource()
            return try await environment.captureWindow(windowID, pixelSize)
        }
    }

    static func clampedElementLimit(_ limit: Int) -> Int {
        min(max(limit, 1), DesktopSurfaceLimits.maximumSemanticElements)
    }

    static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: 正式环境

    fileprivate static func makeLiveEnvironment() -> MacOSDesktopSurfaceEnvironment {
        let cache = ShareableContentCache()
        return MacOSDesktopSurfaceEnvironment(
            isScreenCaptureGranted: { ScreenCapturePermission.isGranted },
            isAccessibilityTrusted: { AXIsProcessTrusted() },
            windowRecords: {
                guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
                    return []
                }
                return list.compactMap(MacOSDesktopSurface.record(from:))
            },
            onScreenWindowIDs: {
                let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
                guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
                    return []
                }
                return Set(list.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
            },
            displayBounds: { MacOSDesktopSurface.quartzDisplayBounds() },
            captureSourceIsCached: { cache.isReused },
            refreshCaptureSource: { cache.invalidate() },
            captureWindow: { windowID, pixelSize in
                let (content, _) = try await cache.current()
                return try await MacOSDesktopSurface.captureLive(windowID: windowID, pixelSize: pixelSize, content: content)
            },
            interactiveElements: { pid, frame, title, limit in
                await DesktopAXReader.shared.interactiveElements(
                    pid: pid, windowFrame: frame, windowTitle: title, limit: limit
                )
            }
        )
    }

    private static func record(from info: [String: Any]) -> DesktopWindowRecord? {
        guard let number = info[kCGWindowNumber as String] as? NSNumber,
              let pid = info[kCGWindowOwnerPID as String] as? NSNumber,
              let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict) else {
            return nil
        }
        // 窗口列表里没有 Bundle ID，按 pid 查一次运行中的应用
        let bundleIdentifier = NSRunningApplication(processIdentifier: pid.int32Value)?.bundleIdentifier
        return DesktopWindowRecord(
            windowID: number.uint32Value,
            pid: pid.int32Value,
            layer: (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
            alpha: (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0,
            bounds: bounds,
            title: info[kCGWindowName as String] as? String ?? "",
            ownerName: info[kCGWindowOwnerName as String] as? String ?? "",
            bundleIdentifier: bundleIdentifier
        )
    }

    /// 各显示器的范围（Quartz 顶左原点的逻辑坐标；副屏可能在负坐标区）
    private static func quartzDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    private static func captureLive(
        windowID: CGWindowID, pixelSize: CGSize, content: SCShareableContent
    ) async throws -> CapturedImage {
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw DesktopSurfaceError.surfaceNotFound(SurfaceGeometry.surfaceID(forWindowID: windowID))
        }
        // 只截这一扇窗口：被别的窗口挡住时照样能截。必须关掉阴影——带阴影的截图会比 SCWindow.frame
        // 四周多出一段，照着它换算点击坐标会系统性偏移。
        // （SDK 里单窗口的开关叫 ignoreShadowsSingleWindow；设计单写的 ignoresShadows 在这个 SDK 上不存在）
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.ignoreShadowsSingleWindow = true
        configuration.showsCursor = false
        configuration.captureResolution = .best
        configuration.width = Int(pixelSize.width)
        configuration.height = Int(pixelSize.height)
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            return CapturedImage(image: image, logicalBounds: window.frame)
        } catch {
            logger.error("desktop window capture failed: \(error.localizedDescription, privacy: .public)")
            throw DesktopSurfaceError.captureFailed(error.localizedDescription)
        }
    }
}

// MARK: - SCShareableContent 缓存

/// `SCShareableContent` 取一次要几十到几百毫秒，所以缓存 5 秒；显示器拓扑变化后立刻作废
/// （休眠唤醒的间隔一定超过 5 秒，靠时限自然过期）。规则和 `TransitionOverlayController` 里那份一致——
/// 那边是主线程上的私有状态，这里独立存一份，不去动过场动画。
final class ShareableContentCache: @unchecked Sendable {
    static let maxAge: TimeInterval = 5

    private let lock = NSLock()
    private var content: SCShareableContent?
    private var updatedAt = Date.distantPast
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidate()
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// 手里有一份还在时限内的缓存（下一次取会复用它）
    var isReused: Bool {
        cachedIfFresh() != nil
    }

    func invalidate() {
        store(nil)
    }

    /// 取当前内容。`reused` 为真表示这次是复用的缓存，没有重新问系统。
    func current() async throws -> (content: SCShareableContent, reused: Bool) {
        if let cached = cachedIfFresh() {
            return (cached, true)
        }
        let fresh = try await SCShareableContent.current
        store(fresh)
        return (fresh, false)
    }

    // 锁只在这两个同步方法里用：异步上下文里直接调 `lock()` 在 Swift 6 模式下是错误。

    private func cachedIfFresh() -> SCShareableContent? {
        lock.lock()
        defer { lock.unlock() }
        guard let content, Date().timeIntervalSince(updatedAt) < Self.maxAge else { return nil }
        return content
    }

    private func store(_ newContent: SCShareableContent?) {
        lock.lock()
        content = newContent
        updatedAt = (newContent == nil) ? .distantPast : Date()
        lock.unlock()
    }
}

// MARK: - 桌面感知只读 AX 读取器（/desktop-mcp 的 desktop_observe 专用）

private final class DesktopAXReader: @unchecked Sendable {
    static let shared = DesktopAXReader()

    private let queue = DispatchQueue(label: "com.stagebar.app.desktop-ax", qos: .userInitiated)
    private let windowTimeout: Float = 0.6
    private let elementTimeout: Float = 0.35
    private static let summaryWalkTimeout: TimeInterval = 3

    private init() {}

    func interactiveElements(
        pid: pid_t, windowFrame: CGRect, windowTitle: String, limit: Int
    ) async -> DesktopSemanticSummary {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: interactiveElementsSync(
                    pid: pid, windowFrame: windowFrame, windowTitle: windowTitle, limit: limit
                ))
            }
        }
    }

    private func interactiveElementsSync(
        pid: pid_t, windowFrame: CGRect, windowTitle: String, limit: Int
    ) -> DesktopSemanticSummary {
        let app = appElement(pid: pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let windows = windowElements(pid: pid)
        var match = "frame"
        var index = windows.firstIndex { Self.framesMatch(frame($0), windowFrame) }
        if index == nil, !windowTitle.isEmpty {
            match = "title"
            index = windows.firstIndex { text($0, kAXTitleAttribute) == windowTitle }
        }
        guard let index else { return DesktopSemanticSummary(elements: []) }
        var summary = DesktopAXSummaryWalk.summary(
            of: windows[index],
            limit: max(limit, 1),
            deadline: Date().addingTimeInterval(Self.summaryWalkTimeout),
            access: desktopAXAccess
        )
        summary.windowMatch = match
        return summary
    }

    private static func framesMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 1 && abs(lhs.minY - rhs.minY) <= 1
            && abs(lhs.width - rhs.width) <= 1 && abs(lhs.height - rhs.height) <= 1
    }

    private var desktopAXAccess: DesktopAXAccess<AXUIElement> {
        func timed(_ element: AXUIElement) -> AXUIElement {
            AXUIElementSetMessagingTimeout(element, elementTimeout)
            return element
        }
        return DesktopAXAccess(
            role: { [self] in text(timed($0), kAXRoleAttribute) },
            subrole: { [self] in text(timed($0), kAXSubroleAttribute) },
            title: { [self] in text(timed($0), kAXTitleAttribute) },
            description: { [self] in text(timed($0), kAXDescriptionAttribute) },
            placeholder: { [self] in text(timed($0), kAXPlaceholderValueAttribute) },
            identifier: { [self] in text(timed($0), kAXIdentifierAttribute) },
            value: { [self] in plainText(timed($0), kAXValueAttribute) },
            isEnabled: { [self] in bool(timed($0), kAXEnabledAttribute) },
            isFocused: { [self] in bool(timed($0), kAXFocusedAttribute) },
            actionNames: { [self] in actionNames(timed($0)) },
            frame: { [self] in frame(timed($0)) },
            children: { [self] in children(timed($0)) }
        )
    }

    private func appElement(pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, windowTimeout)
        return app
    }

    private func windowElements(pid: pid_t) -> [AXUIElement] {
        let app = appElement(pid: pid)
        var windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if windows.isEmpty {
            for name in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
                guard let window = child(app, name), !windows.contains(where: { CFEqual($0, window) }) else { continue }
                windows.append(window)
            }
        }
        return windows
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func text(_ element: AXUIElement, _ name: String) -> String {
        guard let value = attribute(element, name) else { return "" }
        if let string = value as? String { return string }
        guard CFGetTypeID(value) == CFAttributedStringGetTypeID() else { return "" }
        return unsafeBitCast(value, to: NSAttributedString.self).string
    }

    private func plainText(_ element: AXUIElement, _ name: String) -> String {
        let string = text(element, name)
        if !string.isEmpty { return string }
        guard let number = attribute(element, name) as? NSNumber else { return "" }
        return number.stringValue
    }

    private func bool(_ element: AXUIElement, _ name: String) -> Bool? {
        attribute(element, name) as? Bool
    }

    private func child(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    private func children(_ element: AXUIElement) -> [AXUIElement] {
        attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    private func frame(_ element: AXUIElement) -> CGRect {
        var rect = CGRect.zero
        if let value = attribute(element, kAXPositionAttribute), CFGetTypeID(value) == AXValueGetTypeID() {
            _ = AXValueGetValue(value as! AXValue, .cgPoint, &rect.origin)
        }
        if let value = attribute(element, kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID() {
            _ = AXValueGetValue(value as! AXValue, .cgSize, &rect.size)
        }
        return rect
    }
}
