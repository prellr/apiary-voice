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
    @Published var talkMode: HotKey.Mode {
        didSet { UserDefaults.standard.set(talkMode.rawValue, forKey: "talkMode"); onHotKeysChanged?() }
    }
    @Published var talkWithImageMode: HotKey.Mode {
        didSet { UserDefaults.standard.set(talkWithImageMode.rawValue, forKey: "talkImageMode"); onHotKeysChanged?() }
    }
    @Published var downloadsFolder: URL { didSet { UserDefaults.standard.set(downloadsFolder.path, forKey: "downloads") } }

    /// Reply voice: the system synthesizer, or a local Kokoro server
    /// (OpenAI /v1/audio/speech shape) — better voices, still on this Mac.
    enum VoiceEngine: String, CaseIterable { case system, kokoro }
    @Published var voiceEngine: VoiceEngine { didSet { UserDefaults.standard.set(voiceEngine.rawValue, forKey: "voiceEngine") } }
    @Published var kokoroURL: String { didSet { UserDefaults.standard.set(kokoroURL, forKey: "kokoroURL") } }
    @Published var kokoroVoice: String { didSet { UserDefaults.standard.set(kokoroVoice, forKey: "kokoroVoice") } }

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
        talkMode = HotKey.Mode(rawValue: UserDefaults.standard.string(forKey: "talkMode") ?? "") ?? .hold
        talkWithImageMode = HotKey.Mode(rawValue: UserDefaults.standard.string(forKey: "talkImageMode") ?? "") ?? .hold
        downloadsFolder = UserDefaults.standard.string(forKey: "downloads").map { URL(fileURLWithPath: $0) }
            ?? Settings.defaultDownloads
        voiceEngine = VoiceEngine(rawValue: UserDefaults.standard.string(forKey: "voiceEngine") ?? "") ?? .system
        kokoroURL = UserDefaults.standard.string(forKey: "kokoroURL") ?? "http://127.0.0.1:8880"
        kokoroVoice = UserDefaults.standard.string(forKey: "kokoroVoice") ?? "af_heart"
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
        private var pendingModifier: UInt32?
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
            // Recording is NOT tied to first-responder status: SwiftUI's
            // focus engine reclaims first responder at will, which used
            // to flip recording off before a key arrived. The monitor is
            // the whole mechanism; the window just needs to be key.
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            recording.toggle()
            Log.write("recorder: mouseDown → recording=\(recording)")
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { recording = false }
        }

        /// A local monitor sees every key event this app receives, before
        /// the responder chain — robust to SwiftUI hosting stealing focus.
        private func installMonitor() {
            removeMonitor()
            pendingModifier = nil
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] ev in
                guard let self, self.recording else { return ev }
                if ev.type == .flagsChanged {
                    // A modifier pressed and released ALONE is a valid
                    // hold-to-talk key (right ⌥, fn…). Any keyDown in
                    // between cancels that interpretation.
                    let code = UInt32(ev.keyCode)
                    if HotKey.Combo.modifierKeyCodes.contains(code) {
                        let down = ev.modifierFlags.contains(HotKey.Combo.flag(for: code))
                        Log.write("recorder: flags code=\(code) down=\(down)")
                        if down { self.pendingModifier = code }
                        else if self.pendingModifier == code {
                            self.pendingModifier = nil
                            self.combo = HotKey.Combo(keyCode: code, modifiers: 0)
                            self.onChange?(self.combo)
                            self.recording = false
                            Log.write("recorder: modifier-only → \(self.combo.display)")
                        }
                    }
                    self.needsDisplay = true
                    return ev
                }
                self.pendingModifier = nil
                Log.write("recorder: keyDown code=\(ev.keyCode) mods=\(ev.modifierFlags.rawValue)")
                return self.handle(ev) ? nil : ev
            }
            Log.write("recorder: monitor installed")
        }
        private func removeMonitor() {
            if let m = monitor { NSEvent.removeMonitor(m) }
            monitor = nil
        }

        /// Returns true when the event was consumed.
        private func handle(_ event: NSEvent) -> Bool {
            defer { Log.write("recorder: handled → combo=\(combo.display) recording=\(recording)") }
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
                LabeledContent("Talk") {
                    HStack {
                        ShortcutRecorder(combo: $settings.talkCombo, defaultCombo: .optionSpace)
                        Picker("", selection: $settings.talkMode) {
                            Text("Hold").tag(HotKey.Mode.hold)
                            Text("Double-tap").tag(HotKey.Mode.doubleTap)
                        }
                        .labelsHidden().frame(width: 120)
                    }
                }
                LabeledContent("Talk about clipboard image") {
                    HStack {
                        ShortcutRecorder(combo: $settings.talkWithImageCombo, defaultCombo: .optionShiftSpace)
                        Picker("", selection: $settings.talkWithImageMode) {
                            Text("Hold").tag(HotKey.Mode.hold)
                            Text("Double-tap").tag(HotKey.Mode.doubleTap)
                        }
                        .labelsHidden().frame(width: 120)
                    }
                }
                Text("Click a field, then press a key combination (⌃⌥T…) or tap a single modifier to use on its own (left ⌃, right ⌥, fn — needs the Accessibility permission, which macOS will ask for). Escape cancels; Delete restores the default.\n\nHold: press to listen, release to send. Double-tap: tap the key twice to start listening hands-free; a single tap (or another double-tap) sends.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Reply voice") {
                Picker("Engine", selection: $settings.voiceEngine) {
                    Text("System voice (AVSpeechSynthesizer)").tag(Settings.VoiceEngine.system)
                    Text("Kokoro — local server").tag(Settings.VoiceEngine.kokoro)
                }
                .pickerStyle(.radioGroup)
                if settings.voiceEngine == .kokoro {
                    LabeledContent("Server") {
                        TextField("http://127.0.0.1:8880", text: $settings.kokoroURL)
                            .textFieldStyle(.roundedBorder).frame(width: 220)
                    }
                    LabeledContent("Voice") {
                        TextField("af_heart", text: $settings.kokoroVoice)
                            .textFieldStyle(.roundedBorder).frame(width: 140)
                    }
                    Text("Start it with `services/kokoro/run.sh` in the Apiary repo. Voices: af_heart, af_bella, af_nova, am_adam, am_michael, bf_emma, bm_george… (GET /v1/audio/voices lists them). Kokoro-82M, Apache-2.0, runs on this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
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


// MARK: - tiny file logger (~/Library/Logs/apiary-voice.log)

enum Log {
    nonisolated(unsafe) private static let url: URL = {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("apiary-voice.log")
    }()
    static func write(_ line: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        let data = "\(f.string(from: Date())) \(line)\n".data(using: .utf8)!
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}
