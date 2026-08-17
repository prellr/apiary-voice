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
            s += Combo.keyName(keyCode)
            return s
        }
        static func keyName(_ code: UInt32) -> String {
            switch Int(code) {
            case kVK_Space: return "Space"
            case kVK_Return: return "↩"
            case kVK_Tab: return "⇥"
            case kVK_Escape: return "⎋"
            case kVK_F1: return "F1"
            case kVK_F2: return "F2"
            case kVK_F3: return "F3"
            case kVK_F4: return "F4"
            case kVK_F5: return "F5"
            case kVK_F6: return "F6"
            case kVK_F7: return "F7"
            case kVK_F8: return "F8"
            case kVK_F9: return "F9"
            case kVK_F10: return "F10"
            case kVK_F11: return "F11"
            case kVK_F12: return "F12"
            case kVK_LeftArrow: return "←"
            case kVK_RightArrow: return "→"
            case kVK_UpArrow: return "↑"
            case kVK_DownArrow: return "↓"
            default: break
            }
            // Letters/digits/punctuation: ask the current keyboard layout.
            if let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
               let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) {
                let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
                var deadKeys: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var length = 0
                let status = data.withUnsafeBytes { raw -> OSStatus in
                    let layout = raw.baseAddress!.assumingMemoryBound(to: UCKeyboardLayout.self)
                    return UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0,
                                          UInt32(LMGetKbdType()), UInt32(kUCKeyTranslateNoDeadKeysMask),
                                          &deadKeys, chars.count, &length, &chars)
                }
                if status == noErr, length > 0 {
                    return String(utf16CodeUnits: chars, count: length).uppercased()
                }
            }
            return "key\(code)"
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
