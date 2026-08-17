// Global hold-to-talk hotkey via Carbon RegisterEventHotKey — delivers
// press AND release without Accessibility/Input-Monitoring permission
// (unlike NSEvent global monitors / CGEvent taps). Default ⌥Space.

import AppKit
import ApplicationServices
import Carbon
import Foundation

@MainActor
final class HotKey {
    struct Combo: Equatable {
        var keyCode: UInt32
        /// Carbon modifier mask (optionKey, shiftKey, cmdKey, controlKey).
        /// ZERO means "modifier-only": `keyCode` is itself a modifier key
        /// (right ⌥, fn, …) held on its own — the Talkify style. That
        /// path uses a global flags monitor and needs Accessibility.
        var modifiers: UInt32
        static let optionSpace = Combo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))
        static let optionShiftSpace = Combo(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | shiftKey))
        static let rightOption = Combo(keyCode: UInt32(kVK_RightOption), modifiers: 0)
        static let fnKey = Combo(keyCode: UInt32(kVK_Function), modifiers: 0)

        var isModifierOnly: Bool { modifiers == 0 }

        var display: String {
            if isModifierOnly { return Combo.modifierKeyName(keyCode) }
            var s = ""
            if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
            if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
            if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
            if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
            s += Combo.keyName(keyCode)
            return s
        }

        /// The modifier keys that can be held alone, by virtual key code.
        static let modifierKeyCodes: Set<UInt32> = [
            UInt32(kVK_Command), UInt32(kVK_RightCommand),
            UInt32(kVK_Shift), UInt32(kVK_RightShift),
            UInt32(kVK_Option), UInt32(kVK_RightOption),
            UInt32(kVK_Control), UInt32(kVK_RightControl),
            UInt32(kVK_Function),
        ]
        static func modifierKeyName(_ code: UInt32) -> String {
            switch Int(code) {
            case kVK_Command: return "left ⌘"
            case kVK_RightCommand: return "right ⌘"
            case kVK_Shift: return "left ⇧"
            case kVK_RightShift: return "right ⇧"
            case kVK_Option: return "left ⌥"
            case kVK_RightOption: return "right ⌥"
            case kVK_Control: return "left ⌃"
            case kVK_RightControl: return "right ⌃"
            case kVK_Function: return "fn"
            default: return "key\(code)"
            }
        }
        /// The NSEvent flag a modifier key code sets.
        static func flag(for code: UInt32) -> NSEvent.ModifierFlags {
            switch Int(code) {
            case kVK_Command, kVK_RightCommand: return .command
            case kVK_Shift, kVK_RightShift: return .shift
            case kVK_Option, kVK_RightOption: return .option
            case kVK_Control, kVK_RightControl: return .control
            case kVK_Function: return .function
            default: return []
            }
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

    /// How the key is used: HOLD (press = listen, release = send) or
    /// DOUBLE-TAP (tap-tap = start listening hands-free; a later single tap
    /// or tap-tap = send). Both work for key combos and lone modifiers.
    enum Mode: String, CaseIterable { case hold, doubleTap }

    let combo: Combo
    var mode: Mode = .hold
    /// Hold mode.
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    /// Double-tap mode.
    var onDoubleTap: (() -> Void)?
    var onSingleTap: (() -> Void)?

    private var lastRelease: Date?
    private var pendingSingle: DispatchWorkItem?
    static let doubleTapWindow: TimeInterval = 0.4

    /// Raw press/release from either backend, routed by mode.
    fileprivate func pressed() {
        if mode == .hold { onPress?() }
    }
    fileprivate func released() {
        switch mode {
        case .hold:
            onRelease?()
        case .doubleTap:
            let now = Date()
            if let last = lastRelease, now.timeIntervalSince(last) < HotKey.doubleTapWindow {
                pendingSingle?.cancel(); pendingSingle = nil
                lastRelease = nil
                onDoubleTap?()
            } else {
                lastRelease = now
                let w = DispatchWorkItem { [weak self] in
                    self?.pendingSingle = nil
                    self?.onSingleTap?()
                }
                pendingSingle = w
                DispatchQueue.main.asyncAfter(deadline: .now() + HotKey.doubleTapWindow, execute: w)
            }
        }
    }

    init(_ combo: Combo) {
        self.combo = combo
        self.id = HotKey.nextId
        HotKey.nextId += 1
        HotKey.registry[id] = self
        if combo.isModifierOnly {
            HotKey.installFlagsMonitorsOnce()
        } else {
            HotKey.installHandlerOnce()
            let hk = EventHotKeyID(signature: OSType(0x4150_4956), id: id) // 'APIV'
            RegisterEventHotKey(combo.keyCode, combo.modifiers, hk, GetApplicationEventTarget(), 0, &ref)
        }
    }

    func unregister() {
        if let r = ref { UnregisterEventHotKey(r) }
        ref = nil
        HotKey.registry[id] = nil
    }

    // MARK: modifier-only (flags monitor; needs Accessibility for the
    // global half — without it only presses inside our own windows arrive)

    private static var flagsMonitorsInstalled = false
    private static var held: Set<UInt32> = []
    /// Modifier presses that modified another key (⌃C) are not taps.
    private static var usedAsModifier: Set<UInt32> = []

    static var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    /// Ask macOS for Accessibility (shows the system prompt once).
    static func requestAccessibility() {
        // The literal key string sidesteps the non-Sendable global.
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    private static func installFlagsMonitorsOnce() {
        guard !flagsMonitorsInstalled else { return }
        flagsMonitorsInstalled = true
        let handle: (NSEvent) -> Void = { ev in
            let code = UInt32(ev.keyCode)
            guard Combo.modifierKeyCodes.contains(code) else { return }
            let down = ev.modifierFlags.contains(Combo.flag(for: code))
            Task { @MainActor in
                let was = held.contains(code)
                if down && !was {
                    held.insert(code)
                    usedAsModifier.remove(code)
                    for hk in registry.values where hk.combo.isModifierOnly && hk.combo.keyCode == code {
                        hk.pressed()
                    }
                } else if !down && was {
                    held.remove(code)
                    let tainted = usedAsModifier.remove(code) != nil
                    for hk in registry.values where hk.combo.isModifierOnly && hk.combo.keyCode == code {
                        if hk.mode == .hold || !tainted { hk.released() }
                    }
                }
            }
        }
        NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: handle)
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { ev in handle(ev); return ev }
        // Any key pressed while a modifier is held taints that modifier's
        // press: ⌃C ⌃V is two shortcuts, not a double-tap.
        let keyed: (NSEvent) -> Void = { _ in
            Task { @MainActor in usedAsModifier.formUnion(held) }
        }
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keyed)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { ev in keyed(ev); return ev }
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
                if kind == UInt32(kEventHotKeyPressed) { hk.pressed() }
                else if kind == UInt32(kEventHotKeyReleased) { hk.released() }
            }
            return noErr
        }, types.count, &types, nil, nil)
    }
}
