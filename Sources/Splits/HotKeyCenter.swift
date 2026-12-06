import Carbon.HIToolbox

/// Registers system-wide hotkeys through Carbon, which needs no extra privacy permission.
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    private static let signature: OSType = 0x53504C54  // 'SPLT'
    private var handlers: [UInt32: () -> Void] = [:]
    private var nextID: UInt32 = 1

    private init() {
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
            )
            HotKeyCenter.shared.handlers[hotKeyID.id]?()
            return noErr
        }, 1, &spec, nil, nil)
    }

    /// Proof of a live registration, needed to release it again.
    struct Registration {
        fileprivate let id: UInt32
        fileprivate let ref: EventHotKeyRef
    }

    /// Returns nil when another app already owns the combination.
    func register(keyCode: Int, modifiers: Int, handler: @escaping () -> Void) -> Registration? {
        let id = nextID
        nextID += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(keyCode), UInt32(modifiers),
            EventHotKeyID(signature: Self.signature, id: id),
            GetApplicationEventTarget(), 0, &ref
        )
        guard status == noErr, let ref else { return nil }
        handlers[id] = handler
        return Registration(id: id, ref: ref)
    }

    func unregister(_ registration: Registration) {
        UnregisterEventHotKey(registration.ref)
        handlers[registration.id] = nil
    }
}
