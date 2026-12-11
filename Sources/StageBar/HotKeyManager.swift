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

extension ArrowQuickSwitchScheme {
    /// Carbon 修饰键位掩码。
    var carbonModifiers: UInt32 {
        switch self {
        case .off: return 0
        case .shiftOption: return UInt32(shiftKey | optionKey)
        case .controlOption: return UInt32(controlKey | optionKey)
        }
    }
}

extension ArrowKey {
    /// macOS 虚拟键码。
    var keyCode: UInt32 {
        switch self {
        case .left: return UInt32(kVK_LeftArrow)
        case .right: return UInt32(kVK_RightArrow)
        case .up: return UInt32(kVK_UpArrow)
        case .down: return UInt32(kVK_DownArrow)
        }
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
    private var onArrowQuickSwitch: ((ArrowKey) -> Void)?
    private var onArrowQuickSwitchCancel: (() -> Void)?

    private static let signature: OSType = 0x53544252 // 'STBR'
    private static let toggleSlotID: UInt32 = 99
    /// 方向键快速切换的热键 ID 段，避开槽位 1 ~ 9 与呼出键 99；顺序与 `ArrowKey.allCases` 一致。
    private static let arrowQuickSwitchBaseID: UInt32 = 200
    private static let arrowQuickSwitchCancelID = arrowQuickSwitchBaseID + UInt32(ArrowKey.allCases.count)

    private static var arrowQuickSwitchIDs: Range<UInt32> {
        arrowQuickSwitchBaseID ..< arrowQuickSwitchCancelID
    }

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
        arrowQuickSwitch: ArrowQuickSwitchScheme,
        onSelectSlot: @escaping (Int) -> Void,
        onToggleSidebar: @escaping () -> Void,
        onArrowQuickSwitch: @escaping (ArrowKey) -> Void,
        onArrowQuickSwitchCancel: @escaping () -> Void
    ) {
        self.onSelectSlot = onSelectSlot
        self.onToggleSidebar = onToggleSidebar
        self.onArrowQuickSwitch = onArrowQuickSwitch
        self.onArrowQuickSwitchCancel = onArrowQuickSwitchCancel
        apply(scheme: scheme, toggleEnabled: toggleEnabled, arrowQuickSwitch: arrowQuickSwitch)
    }

    /// 热更新快捷键方案：注销旧 HotKey，再按新方案重新注册（回调保持不变）。
    /// 方向键快速切换与槽位 / 呼出快捷键的方案相互独立，任何一组开着都需要注册。
    func apply(
        scheme: HotKeyModifierScheme,
        toggleEnabled: Bool,
        arrowQuickSwitch: ArrowQuickSwitchScheme
    ) {
        unregisterAll()
        failedHotKeys = []

        let wantsSlots = scheme != .disabled
        let wantsToggle = toggleEnabled && scheme != .disabled
        let wantsArrows = arrowQuickSwitch != .off
        guard wantsSlots || wantsToggle || wantsArrows else { return }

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

        // 修饰键 + 方向键 → 快速切换预览；修饰键 + Esc → 取消预览。
        // 方向键本身被热键吃掉，不会再传给前台应用（所以 `⇧⌥ + ←/→` 在编辑器里会失效，设置里可以换方案）。
        if wantsArrows {
            for (offset, key) in ArrowKey.allCases.enumerated() {
                register(
                    keyCode: key.keyCode,
                    modifiers: arrowQuickSwitch.carbonModifiers,
                    id: Self.arrowQuickSwitchBaseID + UInt32(offset),
                    label: "\(arrowQuickSwitch.symbol)\(key.symbol)"
                )
            }
            register(
                keyCode: UInt32(kVK_Escape),
                modifiers: arrowQuickSwitch.carbonModifiers,
                id: Self.arrowQuickSwitchCancelID,
                label: "\(arrowQuickSwitch.symbol)Esc"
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
                } else if id == HotKeyManager.arrowQuickSwitchCancelID {
                    HotKeyManager.shared.onArrowQuickSwitchCancel?()
                } else if HotKeyManager.arrowQuickSwitchIDs.contains(id),
                          let key = ArrowKey(rawValue: Int(id - HotKeyManager.arrowQuickSwitchBaseID)) {
                    HotKeyManager.shared.onArrowQuickSwitch?(key)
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
