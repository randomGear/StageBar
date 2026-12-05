import Carbon
import Foundation

extension HotKeyModifierScheme {
    /// Carbon 修饰键位掩码。
    var carbonModifiers: UInt32 {
        switch self {
        case .option: return UInt32(optionKey)
        case .control: return UInt32(controlKey)
        case .commandShift: return UInt32(cmdKey | shiftKey)
        case .disabled: return 0
        }
    }

    /// 徽标用的修饰键符号。
    var symbol: String {
        switch self {
        case .option: return "⌥"
        case .control: return "⌃"
        case .commandShift: return "⌘⇧"
        case .disabled: return ""
        }
    }

    /// 槽位快捷键徽标，如 `⌥1`；关闭全局快捷键时为 `nil`（侧边栏相应隐藏徽标）。
    func slotBadge(_ slot: Int) -> String? {
        guard self != .disabled else { return nil }
        return "\(symbol)\(slot)"
    }

    /// 呼出 / 隐藏面板的快捷键徽标，如 ``⌥` ``；关闭全局快捷键时为 `nil`。
    var toggleBadge: String? {
        guard self != .disabled else { return nil }
        return "\(symbol)`"
    }
}

final class HotKeyManager {
    static let shared = HotKeyManager()

    /// 本轮被系统拒绝注册的快捷键徽标，供设置页展示。
    /// 注意：macOS 允许不同进程注册相同的全局快捷键且不报错，所以与其它应用撞车不会出现在这里。
    private(set) var failedHotKeys: [String] = []

    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?
    private var onSelectSlot: ((Int) -> Void)?
    private var onToggleSidebar: (() -> Void)?

    private static let signature: OSType = 0x53544252 // 'STBR'
    private static let toggleSlotID: UInt32 = 99

    // macOS virtual key codes for ANSI 1...9
    private static let numberKeyCodes: [UInt32] = [
        UInt32(kVK_ANSI_1),
        UInt32(kVK_ANSI_2),
        UInt32(kVK_ANSI_3),
        UInt32(kVK_ANSI_4),
        UInt32(kVK_ANSI_5),
        UInt32(kVK_ANSI_6),
        UInt32(kVK_ANSI_7),
        UInt32(kVK_ANSI_8),
        UInt32(kVK_ANSI_9)
    ]

    private init() {}

    /// 首次接入回调并注册全局快捷键。
    func configure(
        scheme: HotKeyModifierScheme,
        toggleEnabled: Bool,
        onSelectSlot: @escaping (Int) -> Void,
        onToggleSidebar: @escaping () -> Void
    ) {
        self.onSelectSlot = onSelectSlot
        self.onToggleSidebar = onToggleSidebar
        apply(scheme: scheme, toggleEnabled: toggleEnabled)
    }

    /// 热更新快捷键方案：注销旧 HotKey，再按新方案重新注册（回调保持不变）。
    func apply(scheme: HotKeyModifierScheme, toggleEnabled: Bool) {
        unregisterAll()
        failedHotKeys = []

        let wantsSlots = scheme != .disabled
        let wantsToggle = toggleEnabled && scheme != .disabled
        guard wantsSlots || wantsToggle else { return }

        installEventHandler()

        // 修饰键 + 1...9 → 槽位
        if wantsSlots {
            for (idx, keyCode) in Self.numberKeyCodes.enumerated() {
                let slot = idx + 1
                register(
                    keyCode: keyCode,
                    modifiers: scheme.carbonModifiers,
                    id: UInt32(slot),
                    label: scheme.slotBadge(slot) ?? "\(slot)"
                )
            }
        }

        // 修饰键 + ` (Grave) → 显示 / 隐藏停靠栏
        if wantsToggle {
            register(
                keyCode: UInt32(kVK_ANSI_Grave),
                modifiers: scheme.carbonModifiers,
                id: Self.toggleSlotID,
                label: scheme.toggleBadge ?? "`"
            )
        }
    }

    private func installEventHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, eventRef, _ -> OSStatus in
            guard let eventRef else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == HotKeyManager.signature else {
                return noErr
            }

            let id = hotKeyID.id
            DispatchQueue.main.async {
                if id == HotKeyManager.toggleSlotID {
                    HotKeyManager.shared.onToggleSidebar?()
                } else if id >= 1 && id <= 9 {
                    HotKeyManager.shared.onSelectSlot?(Int(id - 1))
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandler
        )
    }

    private func register(keyCode: UInt32, modifiers: UInt32, id: UInt32, label: String) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
        } else {
            failedHotKeys.append(label)
        }
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()

        if let handler = eventHandler {
            RemoveEventHandler(handler)
            eventHandler = nil
        }
    }

    deinit {
        unregisterAll()
    }
}
