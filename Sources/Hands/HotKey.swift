import Carbon
import Foundation

/// A system-wide hotkey via Carbon. Needs no Accessibility permission and
/// reports both press and release, which gives us push-to-talk.
final class HotKey {
    private var ref: EventHotKeyRef?
    let id: UInt32

    private static var handlers: [UInt32: (Bool) -> Void] = [:]
    private static var installed = false
    private static var nextID: UInt32 = 1

    init?(keyCode: UInt32, modifiers: UInt32, handler: @escaping (_ pressed: Bool) -> Void) {
        HotKey.installHandler()
        id = HotKey.nextID
        HotKey.nextID += 1
        let hkID = EventHotKeyID(signature: OSType(0x4841_4E44), id: id) // 'HAND'
        var r: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, hkID, GetApplicationEventTarget(), 0, &r)
        guard status == noErr, let r else { return nil }
        ref = r
        HotKey.handlers[id] = handler
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        HotKey.handlers[id] = nil
    }

    private static func installHandler() {
        guard !installed else { return }
        installed = true
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return noErr }
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            if let h = HotKey.handlers[hk.id] {
                DispatchQueue.main.async { h(pressed) }
            }
            return noErr
        }, specs.count, &specs, nil, nil)
    }
}

enum KeyCodes {
    static let space: UInt32 = 49
    static let escape: UInt32 = 53
    static let controlOption = UInt32(controlKey | optionKey)
}
