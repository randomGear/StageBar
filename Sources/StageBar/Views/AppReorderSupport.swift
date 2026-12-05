import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 受管应用拖拽排序（CompactEdgeAppTile / HorizontalAppChip / MonitorAppCard 共用）
//
// 拖拽的全部接线都收在这里，`SidebarView` 只需给每个应用项挂上 `.appReorderable(_:link:)`，
// 避免本就很大的 `SidebarView.swift` 再增加类型推断负担。

/// 父视图交给每个应用项的拖拽接线；同一条列表里的所有项共用同一个 `draggingID`。
struct AppReorderLink {
    /// 为 false 时不启动拖拽（搜索筛选中，界面顺序不再等于 `managedApps` 的顺序）。
    let isEnabled: Bool
    /// 正在被拖拽应用的 bundleID；被拖拽的项据此降低透明度。
    let draggingID: Binding<String?>
    /// 拖拽开始时调用（先清掉悬浮气泡，免得气泡停在拖拽途中）。
    let onDragStarted: () -> Void
    /// 把 `draggedID` 对应的应用移到 `targetID` 对应应用所在的位置：向上拖排在它之前，向下拖排在它之后。
    let moveBefore: (_ draggedID: String, _ targetID: String) -> Void
}

/// 拖拽载荷：只携带应用的 bundleID。
enum AppReorderPayload {
    /// 只在 StageBar 自己进程内可见的拖拽类型——从其它应用拖进来的文本不会被当成排序。
    static let typeIdentifier = "com.stagebar.app.managed-app-reorder"
    static let contentType = UTType(exportedAs: typeIdentifier)

    static func provider(carrying bundleID: String) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: typeIdentifier, visibility: .ownProcess) { completion in
            completion(Data(bundleID.utf8), nil)
            return nil
        }
        return provider
    }
}

/// `onDrag` 没有结束回调（松手在列表外时 `performDrop` 也不会被调用）。
/// 拖拽会话由按住的鼠标键维持，所以每 0.1s 查一次 `pressedMouseButtons`，全部松开即视为结束并复位透明度。
@MainActor
final class AppDragSessionWatcher {
    private static var current: AppDragSessionWatcher?
    private var timer: Timer?
    private let onEnd: () -> Void

    private init(onEnd: @escaping () -> Void) {
        self.onEnd = onEnd
    }

    static func start(onEnd: @escaping () -> Void) {
        current?.finish(callBack: false)
        let watcher = AppDragSessionWatcher(onEnd: onEnd)
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak watcher] _ in
            MainActor.assumeIsolated {
                watcher?.tick()
            }
        }
        // 拖拽期间系统可能切到事件追踪 mode，放进 common modes 才不会被挂起
        RunLoop.main.add(timer, forMode: .common)
        watcher.timer = timer
        current = watcher
    }

    private func tick() {
        if NSEvent.pressedMouseButtons == 0 {
            finish(callBack: true)
        }
    }

    private func finish(callBack: Bool) {
        timer?.invalidate()
        timer = nil
        if AppDragSessionWatcher.current === self {
            AppDragSessionWatcher.current = nil
        }
        if callBack {
            onEnd()
        }
    }
}

/// 每个应用项上的落点：被拖拽的应用进入哪一项，就占掉那一项原本的位置（实时让位预览）——
/// 向上拖排在目标之前，向下拖排在目标之后，拖到末项即排到最后一位。
struct AppReorderDropDelegate: DropDelegate {
    let target: ManagedApp
    let link: AppReorderLink

    func validateDrop(info: DropInfo) -> Bool {
        link.draggingID.wrappedValue != nil && info.hasItemsConforming(to: [AppReorderPayload.contentType])
    }

    func dropEntered(info: DropInfo) {
        guard validateDrop(info: info) else { return }
        reorderBeforeTarget()
    }

    func performDrop(info: DropInfo) -> Bool {
        link.draggingID.wrappedValue = nil
        return true
    }

    /// 与 `DropInfo` 无关，便于离线验证。方向语义见 `StageStore.moveApp(fromID:toBeforeID:)`。
    func reorderBeforeTarget() {
        guard let draggingID = link.draggingID.wrappedValue, draggingID != target.bundleIdentifier else { return }
        withAnimation(.snappy(duration: 0.18)) {
            link.moveBefore(draggingID, target.bundleIdentifier)
        }
    }
}

private struct AppReorderModifier: ViewModifier {
    let app: ManagedApp
    let link: AppReorderLink

    func body(content: Content) -> some View {
        content
            .opacity(link.draggingID.wrappedValue == app.bundleIdentifier ? 0.45 : 1)
            .onDrag {
                link.onDragStarted()
                link.draggingID.wrappedValue = app.bundleIdentifier
                AppDragSessionWatcher.start {
                    link.draggingID.wrappedValue = nil
                }
                return AppReorderPayload.provider(carrying: app.bundleIdentifier)
            }
            .onDrop(of: [AppReorderPayload.contentType], delegate: AppReorderDropDelegate(target: app, link: link))
    }
}

extension View {
    /// 给受管应用项挂接拖拽排序（载荷是 `app.bundleIdentifier`）。搜索筛选时不挂接，避免按筛选后的顺序重排。
    @ViewBuilder
    func appReorderable(_ app: ManagedApp, link: AppReorderLink) -> some View {
        if link.isEnabled {
            modifier(AppReorderModifier(app: app, link: link))
        } else {
            self
        }
    }
}
