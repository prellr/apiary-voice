// Preferences: hotkeys (recorded live) and where delivered images go.
// One small window; values live in UserDefaults; changes apply immediately
// (hotkeys re-register, deliveries use the new folder).

import AppKit
import Carbon
import SwiftUI

// MARK: - persisted settings

@MainActor
final class Settings: ObservableObject {
    static let shared = Settings()

    @Published var talkCombo: HotKey.Combo { didSet { save("talkKey", talkCombo) } }
    @Published var talkWithImageCombo: HotKey.Combo { didSet { save("talkImageKey", talkWithImageCombo) } }
    @Published var downloadsFolder: URL { didSet { UserDefaults.standard.set(downloadsFolder.path, forKey: "downloads") } }

    /// Fired after either combo changes so the app can re-register.
    var onHotKeysChanged: (() -> Void)?
    /// True while a recorder is capturing — the app PAUSES its global
    /// hotkeys, otherwise pressing the current combo is swallowed by the
    /// system before the window ever sees it.
    @Published var recording = false { didSet { onRecordingChanged?(recording) } }
    var onRecordingChanged: ((Bool) -> Void)?

    private init() {
        talkCombo = Settings.load("talkKey") ?? .optionSpace
        talkWithImageCombo = Settings.load("talkImageKey") ?? .optionShiftSpace
        downloadsFolder = UserDefaults.standard.string(forKey: "downloads").map { URL(fileURLWithPath: $0) }
            ?? Settings.defaultDownloads
    }

    static var defaultDownloads: URL {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("apiary-voice", isDirectory: true)
    }

    private func save(_ key: String, _ c: HotKey.Combo) {
        UserDefaults.standard.set(["keyCode": Int(c.keyCode), "modifiers": Int(c.modifiers)], forKey: key)
        onHotKeysChanged?()
    }
    private static func load(_ key: String) -> HotKey.Combo? {
        guard let d = UserDefaults.standard.dictionary(forKey: key),
              let k = d["keyCode"] as? Int, let m = d["modifiers"] as? Int else { return nil }
        return HotKey.Combo(keyCode: UInt32(k), modifiers: UInt32(m))
    }
}

// MARK: - shortcut recorder

/// Click, then press the combination you want. Modifier-only combos are
/// not accepted (Carbon hotkeys need a key); Escape cancels; Delete
/// resets to the default. Turns an NSEvent into a Carbon combo.
struct ShortcutRecorder: NSViewRepresentable {
    @Binding var combo: HotKey.Combo
    let defaultCombo: HotKey.Combo

    func makeNSView(context: Context) -> RecorderView {
        let v = RecorderView()
        v.combo = combo
        v.defaultCombo = defaultCombo
        v.onChange = { combo = $0 }
        return v
    }
    func updateNSView(_ v: RecorderView, context: Context) {
        v.combo = combo
        v.needsDisplay = true
    }

    final class RecorderView: NSView {
        var combo: HotKey.Combo = .optionSpace { didSet { needsDisplay = true } }
        var defaultCombo: HotKey.Combo = .optionSpace
        var onChange: ((HotKey.Combo) -> Void)?
        private var monitor: Any?
        private var recording = false {
            didSet {
                needsDisplay = true
                Settings.shared.recording = recording
                if recording { installMonitor() } else { removeMonitor() }
            }
        }

        override var acceptsFirstResponder: Bool { true }
        override var intrinsicContentSize: NSSize { NSSize(width: 160, height: 26) }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            recording.toggle()
        }
        override func resignFirstResponder() -> Bool { recording = false; return true }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { recording = false }
        }

        /// A local monitor sees every key event this app receives, before
        /// the responder chain — robust to SwiftUI hosting stealing focus.
        private func installMonitor() {
            removeMonitor()
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] ev in
                guard let self, self.recording else { return ev }
                if ev.type == .flagsChanged { self.needsDisplay = true; return ev }
                return self.handle(ev) ? nil : ev
            }
        }
        private func removeMonitor() {
            if let m = monitor { NSEvent.removeMonitor(m) }
            monitor = nil
        }

        /// Returns true when the event was consumed.
        private func handle(_ event: NSEvent) -> Bool {
            if event.keyCode == UInt16(kVK_Escape) { recording = false; return true }
            if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
                combo = defaultCombo; onChange?(combo); recording = false; return true
            }
            let f = event.modifierFlags.intersection([.command, .option, .control, .shift])
            var mods: UInt32 = 0
            if f.contains(.command) { mods |= UInt32(cmdKey) }
            if f.contains(.option) { mods |= UInt32(optionKey) }
            if f.contains(.control) { mods |= UInt32(controlKey) }
            if f.contains(.shift) { mods |= UInt32(shiftKey) }
            guard mods != 0 else { NSSound.beep(); return true } // a bare key would eat normal typing
            combo = HotKey.Combo(keyCode: UInt32(event.keyCode), modifiers: mods)
            onChange?(combo)
            recording = false
            return true
        }
        override func keyDown(with event: NSEvent) {
            if !recording { super.keyDown(with: event) }
        }

        override func draw(_ dirtyRect: NSRect) {
            let r = bounds.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            (recording ? NSColor.controlAccentColor.withAlphaComponent(0.15) : NSColor.controlBackgroundColor).setFill()
            path.fill()
            (recording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
            path.stroke()
            let text = recording ? "Press keys… (esc cancels, ⌫ resets)" : combo.display
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12, weight: recording ? .regular : .medium),
                .foregroundColor: recording ? NSColor.secondaryLabelColor : NSColor.labelColor,
            ]
            let s = NSAttributedString(string: text, attributes: attrs)
            let size = s.size()
            s.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
        }
    }
}

// MARK: - settings view + window

struct SettingsView: View {
    @ObservedObject var settings = Settings.shared

    var body: some View {
        Form {
            Section("Shortcuts") {
                LabeledContent("Hold to talk") {
                    ShortcutRecorder(combo: $settings.talkCombo, defaultCombo: .optionSpace)
                }
                LabeledContent("Hold to talk about clipboard image") {
                    ShortcutRecorder(combo: $settings.talkWithImageCombo, defaultCombo: .optionShiftSpace)
                }
                Text("Click a field, then press a combination with at least one modifier. Escape cancels; Delete restores the default. Both are hold-to-talk: press to listen, release to send.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Images the agent hands back") {
                LabeledContent("Save to") {
                    HStack {
                        Text(abbreviated(settings.downloadsFolder.path))
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: 260, alignment: .leading)
                        Button("Choose…") { choose() }
                        Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([settings.downloadsFolder]) }
                    }
                }
                Text("Each image is saved here and opened in Quick Look immediately.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .padding(.bottom, 8)
    }

    private func abbreviated(_ p: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = settings.downloadsFolder
        panel.prompt = "Use this folder"
        if panel.runModal() == .OK, let url = panel.url {
            settings.downloadsFolder = url
        }
    }
}

@MainActor
final class SettingsWindow {
    static let shared = SettingsWindow()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 320),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "apiary-voice Settings"
            w.contentView = NSHostingView(rootView: SettingsView())
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
