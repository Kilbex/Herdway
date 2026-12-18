import AppKit
import Carbon

/// Carbon registers one chord with the window server and does not observe other applications' keystrokes.
@MainActor final class LiveShortcut {
    static let shared = LiveShortcut()
    private static let signature: OSType = 0x476e7479
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var action: (() -> Void)?

    func configure(enabled: Bool, action: @escaping () -> Void) -> Bool {
        if !enabled { unregister(); return true }
        self.action = action
        if key != nil { return true }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr, id.signature == 0x476e7479, id.id == 1 else { return OSStatus(eventNotHandledErr) }
            Task { @MainActor in LiveShortcut.shared.action?() }
            return noErr
        }, 1, &type, nil, &handler)
        guard installed == noErr,
              RegisterEventHotKey(UInt32(kVK_ANSI_G), UInt32(controlKey | optionKey | cmdKey), EventHotKeyID(signature: Self.signature, id: 1),
                                  GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &key) == noErr else { unregister(); return false }
        return true
    }
    func unregister() {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
        key = nil; handler = nil; action = nil
    }
}
