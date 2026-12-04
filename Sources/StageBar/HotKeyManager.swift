import Carbon
import Foundation

final class HotKeyManager {
    static let shared = HotKeyManager()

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

    func register(
        onSelectSlot: @escaping (Int) -> Void,
        onToggleSidebar: @escaping () -> Void
    ) {
        unregisterAll()
        self.onSelectSlot = onSelectSlot
        self.onToggleSidebar = onToggleSidebar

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

        // Option + 1...9
        for (idx, keyCode) in Self.numberKeyCodes.enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: UInt32(idx + 1))
            let status = RegisterEventHotKey(
                keyCode,
                UInt32(optionKey),
                id,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
            }
        }

        // Option + ` (Grave) to toggle sidebar visibility
        var toggleRef: EventHotKeyRef?
        let toggleID = EventHotKeyID(signature: Self.signature, id: Self.toggleSlotID)
        let toggleStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_Grave),
            UInt32(optionKey),
            toggleID,
            GetApplicationEventTarget(),
            0,
            &toggleRef
        )
        if toggleStatus == noErr, let toggleRef {
            hotKeyRefs.append(toggleRef)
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
