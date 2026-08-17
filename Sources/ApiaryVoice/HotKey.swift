// Global hold-to-talk hotkey via Carbon RegisterEventHotKey — delivers
// press AND release without Accessibility/Input-Monitoring permission
// (unlike NSEvent global monitors / CGEvent taps). Default ⌥Space.

import Carbon
import Foundation

@MainActor
final class HotKey {
    struct Combo: Equatable {
        var keyCode: UInt32
        var modifiers: UInt32   // Carbon modifier mask (optionKey, shiftKey, cmdKey, controlKey)
        static let optionSpace = Combo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
        static let optionShiftSpace = Combo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey))
        var display: String {
            var s = ""
            if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
            if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
            if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
            if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
            s += keyCode == UInt32(kVK_Space) ? "Space" : "key\(keyCode)"
            return s
        }
    }

    private var ref: EventHotKeyRef?
    private let id: UInt32
    private static var handlerInstalled = false
    private static var registry: [UInt32: HotKey] = [:]
    private static var nextId: UInt32 = 1

    let combo: Combo
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?

    init(_ combo: Combo) {
        self.combo = combo
        self.id = HotKey.nextId
        HotKey.nextId += 1
        HotKey.installHandlerOnce()
        HotKey.registry[id] = self
        let hk = EventHotKeyID(signature: OSType(0x4150_4956), id: id) // 'APIV'
        RegisterEventHotKey(combo.keyCode, combo.modifiers, hk, GetApplicationEventTarget(), 0, &ref)
    }

    func unregister() {
        if let r = ref { UnregisterEventHotKey(r) }
        ref = nil
        HotKey.registry[id] = nil
    }

    private static func installHandlerOnce() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hkid = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hkid)
            let kind = GetEventKind(event)
            let keyId = hkid.id
            // Carbon calls us on the main thread; hop explicitly for the
            // actor and look the key up there.
            Task { @MainActor in
                guard let hk = HotKey.registry[keyId] else { return }
                if kind == UInt32(kEventHotKeyPressed) { hk.onPress?() }
                else if kind == UInt32(kEventHotKeyReleased) { hk.onRelease?() }
            }
            return noErr
        }, types.count, &types, nil, nil)
    }
}
