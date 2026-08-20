// The composition root. Callbacks flow one way from here; state lives in
// the HUD model. Hold ⌥Space to talk; ⌥⇧Space to talk about the image on
// your clipboard. Release → transcribe locally → governed run → HUD text
// + spoken reply.

import AppKit
import AVFoundation
import Foundation
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let hud = HUD()
    private let live = LiveTranscriber()
    private var liveStart: Task<Bool, Never>?
    private let vad = VAD()
    private let events = EventStream()
    private var openMicOn = false
    private var openMicPreference: Bool {
        get { UserDefaults.standard.bool(forKey: "openMic") }
        set { UserDefaults.standard.set(newValue, forKey: "openMic") }
    }
    private var vadTalking = false
    /// Who started the current listening session — decides who ends it.
    /// hold: key release. tap/vad: Silero speechEnd (or a tap).
    enum SessionKind { case hold, tap, vad }
    private var sessionKind: SessionKind?
    private var sessionVADTemporary = false
    private var idleCancel: DispatchWorkItem?
    private var firstDeltaAt: Date?
    private var kokoroVoices: [String] = []
    private let speaker = Speaker()
    private var talkKey: HotKey?
    private var talkWithImageKey: HotKey?
    private var client: ApiaryClient?
    private var agents: [AgentInfo] = []
    private var pendingImage: RunAttachment?
    private var busy = false
    private var responseTask: Task<Void, Never>?
    private var responseGeneration = 0
    private var lastReply: String = ""

    private var selectedNpub: String? {
        get { UserDefaults.standard.string(forKey: "agent") }
        set { UserDefaults.standard.set(newValue, forKey: "agent") }
    }
    private var speakReplies: Bool {
        get { UserDefaults.standard.object(forKey: "speak") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "speak") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "apiary-voice")
        rebuildMenu()

        registerHotKeys()
        Settings.shared.onHotKeysChanged = { [weak self] in
            self?.registerHotKeys()
            self?.rebuildMenu()
        }
        // While a recorder captures, the global hotkeys must be OFF or the
        // system swallows the very combo being recorded.
        Settings.shared.onRecordingChanged = { [weak self] recording in
            if recording {
                self?.talkKey?.unregister(); self?.talkKey = nil
                self?.talkWithImageKey?.unregister(); self?.talkWithImageKey = nil
            } else {
                self?.registerHotKeys()
            }
        }

        vad.onEvent = { [weak self] ev in self?.vadEvent(ev) }
        vad.onProbability = { [weak self] probability in
            self?.hud.model.voiceLevel = Double(probability)
        }
        hud.model.onDismiss = { [weak self] in
            self?.speaker.stop()
            self?.hud.model.phase = .idle
            self?.hud.model.interactionHint = ""
            self?.hud.hide()
        }
        speaker.onFinished = { [weak self] in
            guard let self else { return }
            if case .speaking = self.hud.model.phase { self.hud.model.phase = .idle }
            self.hud.hide(after: 6)
        }
        connect()
        loadKokoroVoices()
        // Live subscription: routines that deliver to `companion` are spoken here.
        events.onEvent = { [weak self] ev in self?.hostEvent(ev) }
        events.onStatus = { [weak self] _ in self?.rebuildMenu() }
        events.start()
        // Prepare Apple's entirely local speech model before the first turn.
        // Restored open-mic mode waits for this so its first detected phrase
        // is never spent loading inference resources.
        Task { [weak self] in
            guard let self else { return }
            await self.live.prewarm()
            if self.openMicPreference { self.setOpenMic(true) }
        }
        // Debug: APIARY_VOICE_OPENMIC=1 turns open mic on at launch (so a
        // terminal run can reproduce startup problems without the menu).
        if ProcessInfo.processInfo.environment["APIARY_VOICE_OPENMIC"] == "1" {
            openMicPreference = true
        }
        LiveTranscriber.requestMicAccess { ok in
            Task { @MainActor in if !ok { self.flash("Microphone access is off — enable it in System Settings → Privacy → Microphone.") } }
        }
        if let phase = ProcessInfo.processInfo.environment["APIARY_VOICE_HUD_PREVIEW"] {
            showHUDPreview(phase)
        }
    }

    /// Developer-only visual check. It is inert unless the environment
    /// variable is explicitly present and never makes a host request.
    private func showHUDPreview(_ phase: String) {
        NSApp.activate(ignoringOtherApps: true)
        hud.model.agentName = "Scout"
        hud.model.heard = "Can you compare the two proposals and tell me which one is easier to maintain?"
        hud.model.reply = "The second proposal is easier to maintain. It has fewer moving parts, keeps authorization in one place, and leaves the fast voice path alone."
        hud.model.meta = "first word 0.8s · 2.1s"
        hud.model.interactionHint = "Talk again to interrupt"
        hud.model.phase = switch phase {
        case "listening": .listening
        case "thinking": .thinking("reviewing proposals")
        case "error": .error
        default: .speaking
        }
        if phase == "listening" { hud.model.reply = "" }
        if phase == "thinking" { hud.model.reply = "" }
        if phase == "error" {
            hud.model.heard = ""
            hud.model.reply = "The Apiary host did not respond. Check that the desktop app is running, then try again."
        }
        hud.model.compact = false
        hud.show()
        if let output = ProcessInfo.processInfo.environment["APIARY_VOICE_HUD_PREVIEW_OUTPUT"] {
            DispatchQueue.main.async { [weak self] in
                try? self?.hud.renderPreview(to: URL(fileURLWithPath: output))
            }
        }
    }

    private func registerHotKeys() {
        talkKey?.unregister()
        talkWithImageKey?.unregister()
        let s = Settings.shared
        if (s.talkCombo.isModifierOnly || s.talkWithImageCombo.isModifierOnly), !HotKey.accessibilityTrusted {
            HotKey.requestAccessibility()
            flash("Holding a single modifier key needs Accessibility access — allow apiary-voice in System Settings → Privacy & Security → Accessibility, then relaunch.")
        }
        talkKey = HotKey(s.talkCombo)
        wire(talkKey!, mode: s.talkMode, withImage: false)
        // A second key equal to the first would shadow it — skip it then.
        if s.talkWithImageCombo != s.talkCombo {
            talkWithImageKey = HotKey(s.talkWithImageCombo)
            wire(talkWithImageKey!, mode: s.talkWithImageMode, withImage: true)
        } else {
            talkWithImageKey = nil
        }
    }

    /// Hold: press listens, release sends. Double-tap: tap-tap toggles
    /// listening on; a lone tap while listening sends (so does tap-tap).
    private func wire(_ key: HotKey, mode: HotKey.Mode, withImage: Bool) {
        key.mode = mode
        key.onPress = { [weak self] in self?.beginTalk(withImage: withImage, kind: .hold) }
        key.onRelease = { [weak self] in if self?.sessionKind == .hold { self?.endTalk() } }
        key.onDoubleTap = { [weak self] in
            guard let self else { return }
            if self.liveStart != nil { self.endTalk() } else { self.beginTalk(withImage: withImage, kind: .tap) }
        }
        key.onSingleTap = { [weak self] in
            guard let self else { return }
            if self.liveStart != nil { self.endTalk() }
            else if self.speaker.isSpeaking { self.speaker.stop(); self.hud.hide() } // tap = hush
        }
    }

    // MARK: host

    private func connect() {
        guard let host = ApiaryClient.discover() else {
            client = nil
            hud.model.agentName = "no host"
            rebuildMenu()
            return
        }
        client = ApiaryClient(host: host)
        Task {
            do {
                agents = try await client!.agents().filter { $0.ratified }
                if selectedNpub == nil || !agents.contains(where: { $0.npub == selectedNpub }) {
                    selectedNpub = agents.first(where: { $0.active })?.npub ?? agents.first?.npub
                }
                hud.model.agentName = currentAgent?.name ?? "agent"
                rebuildMenu()
            } catch {
                flash("Could not read the agent roster: \(error.localizedDescription)")
            }
        }
    }

    private var currentAgent: AgentInfo? { agents.first { $0.npub == selectedNpub } }

    /// Kokoro's voice list (GET /v1/audio/voices), cached for the menu.
    private func loadKokoroVoices() {
        let base = Settings.shared.kokoroURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: base + "/v1/audio/voices") else { return }
        Task { [weak self] in
            var req = URLRequest(url: url); req.timeoutInterval = 3
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = obj["voices"] as? [String] else { return }
            await MainActor.run { self?.kokoroVoices = list; self?.rebuildMenu() }
        }
    }

    /// Cheap: one small file read. Swaps the client if the host moved
    /// (new port/token after a desktop relaunch) or appeared/vanished.
    private func refreshHostIfMoved() {
        let now = ApiaryClient.discover()
        switch (client?.host, now) {
        case (nil, nil): return
        case (nil, .some): connect()
        case (.some, nil): client = nil; rebuildMenu()
        case (.some(let a), .some(let b)):
            if a.url != b.url || a.token != b.token { connect() }
        }
    }

    // MARK: host events (routines → companion)

    private func hostEvent(_ ev: [String: Any]) {
        guard let type = ev["type"] as? String else { return }
        switch type {
        case "routine.delivered":
            let text = (ev["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let routine = ev["routine"] as? String ?? "routine"
            let agent = agents.first { $0.npub == (ev["npub"] as? String ?? "") }?.name ?? "agent"
            Log.write("events: routine.delivered \(agent)/\(routine) \(text.count) chars")
            // Don't talk over the human: if a session is open, show only.
            hud.model.heard = ""
            hud.model.reply = text
            hud.model.meta = "\(agent) · routine \(routine)"
            hud.model.agentName = agent
            hud.model.phase = .speaking
            hud.model.interactionHint = "Talk again to interrupt"
            lastReply = text
            hud.show(); hud.relayout()
            if speakReplies, liveStart == nil, !busy {
                speaker.speak(text)
            } else {
                hud.model.phase = .idle
                hud.hide(after: 12)
            }
        default:
            break
        }
    }

    // MARK: open mic (Silero VAD decides turns; barge-in while speaking)

    private func setOpenMic(_ on: Bool) {
        openMicOn = on
        openMicPreference = on
        hud.model.voiceLevel = 0
        if on {
            Log.write("openmic: starting")
            Task {
                do {
                    try await vad.start()
                    Log.write("openmic: vad started")
                    hud.model.phase = .idle
                    hud.model.heard = ""; hud.model.reply = ""; hud.model.meta = "open mic — just talk"
                    hud.model.interactionHint = "Open mic is ready — just talk"
                    hud.show(); hud.hide(after: 3)
                } catch {
                    openMicOn = false
                    flash("Open mic could not start: \(error.localizedDescription)")
                }
                updateStatusIcon(); rebuildMenu()
            }
        } else {
            vad.stop()
            if vadTalking { vadTalking = false; Task { _ = await live.stop(); self.settleMic() } }
            settleMic()
            updateStatusIcon(); rebuildMenu()
        }
    }

    private func vadEvent(_ ev: VAD.Event) {
        Log.write("vad: \(ev) speaking=\(speaker.isSpeaking) session=\(String(describing: sessionKind)) busy=\(busy)")
        switch ev {
        case .speechStart:
            idleCancel?.cancel(); idleCancel = nil
            // Talking over the agent interrupts both playback and the
            // client-side stream, then immediately opens a new turn. The
            // host may finish its already-admitted inference for accounting,
            // but stale deltas can no longer reach this conversation.
            if speaker.isSpeaking { speaker.stop() }
            if openMicOn, busy, liveStart == nil {
                responseGeneration &+= 1
                responseTask?.cancel()
                responseTask = nil
                busy = false
                Log.write("vad: barge-in cancelled the active response")
            }
            // A hands-free session (double-tap) is already listening; open
            // mic starts one now.
            guard openMicOn, !busy, liveStart == nil else { return }
            vadTalking = true
            beginTalk(withImage: false, preroll: true, kind: .vad)
        case .speechEnd:
            // End of the human's turn ends any session that is not a HOLD
            // (hold ends on key release; a pause mid-hold is not a turn end).
            guard liveStart != nil, sessionKind != .hold else { return }
            vadTalking = false
            endTalk()
        }
    }

    /// Double-tap sessions borrow the VAD for end-of-turn even when open
    /// mic is off; it's released after the turn.
    private func ensureSessionVAD() {
        guard !vad.isActive else { return }
        sessionVADTemporary = true
        Task {
            do { try await vad.start() } catch { Log.write("vad: session start failed: \(error.localizedDescription)") }
        }
    }
    private func releaseSessionVAD() {
        guard sessionVADTemporary, !openMicOn else { return }
        sessionVADTemporary = false
        vad.stop()
        settleMic()
    }

    /// Stop the shared mic when nothing is listening (the orange dot in the
    /// menu bar should mean something).
    private func settleMic() {
        if !live.isRunning && !vad.isActive && Mic.shared.isRunning { Mic.shared.stop() }
    }

    private func updateStatusIcon() {
        statusItem.button?.image = NSImage(
            systemSymbolName: openMicOn ? "waveform.circle.fill" : "waveform.circle",
            accessibilityDescription: "apiary-voice")
    }

    // MARK: talk

    private func beginTalk(withImage: Bool, preroll: Bool = false, kind: SessionKind = .hold) {
        Log.write("talk: begin kind=\(kind) image=\(withImage) preroll=\(preroll) busy=\(busy) live=\(liveStart != nil)")
        guard !busy, liveStart == nil else { return }
        sessionKind = kind
        speaker.stop()
        if speakReplies { speaker.warm() }
        if kind == .tap {
            ensureSessionVAD()
            // Nobody spoke: cancel rather than listen forever.
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.sessionKind == .tap, self.liveStart != nil else { return }
                Log.write("talk: idle cancel")
                self.cancelTalk()
            }
            idleCancel = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: w)
        }
        pendingImage = withImage ? Visual.clipboardImageAttachment() : nil
        hud.model.attachedImage = pendingImage != nil
        if withImage && pendingImage == nil { flash("No image on the clipboard."); return }
        hud.model.phase = .listening
        hud.model.heard = ""
        hud.model.reply = ""
        hud.model.meta = ""
        hud.model.interactionHint = switch kind {
        case .hold: "Release the talk key to send"
        case .tap: "Pause or tap the talk key to send"
        case .vad: "Pause when you are finished"
        }
        hud.show()
        live.onPartial = { [weak self] text in
            self?.hud.model.heard = text
            self?.hud.relayout()
        }
        liveStart = Task {
            do { try await live.start(withPreroll: preroll); return true } catch { flash(error.localizedDescription); return false }
        }
    }

    private func cancelTalk() {
        guard let starting = liveStart else { return }
        liveStart = nil
        sessionKind = nil
        Task {
            _ = await starting.value
            _ = await live.stop()
            hud.model.phase = .idle
            hud.model.meta = "no speech heard"
            hud.model.interactionHint = "No speech heard"
            hud.hide(after: 1.5)
            releaseSessionVAD()
            settleMic()
        }
    }

    private func endTalk() {
        guard let starting = liveStart else { return }
        liveStart = nil
        idleCancel?.cancel(); idleCancel = nil
        let endedKind = sessionKind
        sessionKind = nil
        defer { if endedKind == .tap { releaseSessionVAD() } }
        // The desktop's port and token change on every launch — re-read
        // discovery before each run so a restarted host is picked up.
        refreshHostIfMoved()
        let image = pendingImage
        pendingImage = nil
        busy = true
        responseGeneration &+= 1
        let responseID = responseGeneration
        hud.model.phase = .transcribing
        hud.model.voiceLevel = 0
        hud.model.interactionHint = "Finishing your sentence locally"
        responseTask = Task {
            defer {
                if responseGeneration == responseID {
                    busy = false
                    responseTask = nil
                }
            }
            // A release can beat the analyzer spin-up; wait for it.
            guard await starting.value, live.isRunning else {
                hud.model.phase = .idle; hud.hide(); return
            }
            // Transcription ran WHILE the key was held; this only settles
            // the last phrase (tens of ms), not a full pass.
            let stopped = await live.stop()
            Log.write("talk: end → transcript=\(stopped.map { "\"\($0)\"" } ?? "nil")")
            settleMic()
            guard let text = stopped, !text.isEmpty else {
                // A quick tap (or silence) is the dismiss gesture: stop
                // speaking, drop the panel.
                speaker.stop()
                hud.model.phase = .idle
                hud.hide()
                return
            }
            guard let client, let npub = selectedNpub else {
                flash(ClientError.noHost.localizedDescription)
                return
            }
            do {
                hud.model.heard = text
                hud.model.phase = .thinking("")
                hud.model.interactionHint = openMicOn ? "Speak to interrupt" : "Waiting for \(hud.model.agentName)"
                hud.relayout()
                let started = Date()
                let progress: @Sendable (String) -> Void = { [weak self] ev in
                    Task { @MainActor in
                        guard let self, self.responseGeneration == responseID else { return }
                        self.hud.model.phase = .thinking(ev == "thinking" ? "" : ev)
                    }
                }
                // Streaming: the reply text grows in the HUD as it arrives
                // and the speaker starts on the first full sentence — the
                // ear hears sentence one while the model is still writing.
                let wantSpeech = speakReplies
                firstDeltaAt = nil
                if wantSpeech { speaker.beginStream() }
                let onDelta: @Sendable (String) -> Void = { [weak self] d in
                    Task { @MainActor in
                        guard let self, self.responseGeneration == responseID else { return }
                        if self.firstDeltaAt == nil {
                            self.firstDeltaAt = Date()
                            self.hud.model.reply = ""
                            self.hud.model.phase = wantSpeech ? .speaking : .thinking("")
                            self.hud.model.interactionHint = wantSpeech ? "Talk again to interrupt" : "Reply arriving live"
                        }
                        self.hud.model.reply += d
                        self.hud.relayout()
                        if wantSpeech { self.speaker.feed(d) }
                    }
                }
                let result: RunResult
                do {
                    result = try await client.run(npub: npub, task: Self.voiceTask(text), taskClass: "voice",
                                                  attachments: image.map { [$0] } ?? [], onEvent: progress, onDelta: onDelta)
                } catch let e as URLError where e.code == .cannotConnectToHost || e.code == .networkConnectionLost {
                    // Host restarted between discovery and run: re-read
                    // discovery and try once more before giving up.
                    guard let fresh = ApiaryClient.discover() else { throw e }
                    let retry = ApiaryClient(host: fresh)
                    self.client = retry
                    result = try await retry.run(npub: npub, task: Self.voiceTask(text), taskClass: "voice",
                                                 attachments: image.map { [$0] } ?? [], onEvent: progress, onDelta: onDelta)
                }
                let secs = Date().timeIntervalSince(started)
                Log.write(String(format: "talk: reply %d chars in %.1fs (%@); speaking=%@ engine=%@",
                                 result.text.count, secs, result.model ?? "?", wantSpeech ? "yes" : "no",
                                 Settings.shared.voiceEngine.rawValue))
                lastReply = result.text
                hud.model.reply = result.text.isEmpty ? "(no reply)" : result.text
                var meta = String(format: "%.1fs", secs)
                if let f = firstDeltaAt { meta = String(format: "first word %.1fs · ", f.timeIntervalSince(started)) + meta }
                if let m = result.model { meta += " · \(m)" }
                if let i = result.inputTokens, let o = result.outputTokens { meta += " · \(i)+\(o) tok" }
                hud.model.meta = meta
                hud.model.attachedImage = false
                hud.relayout()
                if wantSpeech, !result.text.isEmpty {
                    hud.model.phase = .speaking
                    hud.model.interactionHint = "Talk again to interrupt"
                    speaker.endStream() // speaks the tail; onFinished hides the HUD
                } else {
                    speaker.stop()
                    hud.model.phase = .idle
                    hud.model.interactionHint = ""
                    hud.hide(after: 8)
                }
                rebuildMenu()
            } catch is CancellationError {
                Log.write("talk: response cancelled")
            } catch let error as URLError where error.code == .cancelled {
                Log.write("talk: response stream cancelled")
            } catch {
                Log.write("talk: run error: \(error.localizedDescription)")
                hud.model.phase = .error
                hud.model.reply = error.localizedDescription
                hud.model.interactionHint = "Review this message, then try again"
                hud.relayout()
                hud.hide(after: 8)
            }
        }
    }

    /// The companion is a spoken exchange: the operator's words plus a
    /// standing note about the medium, so replies fit the ear (short,
    /// plain, no markdown) unless the person asks for detail. This is
    /// instruction (operator door), so it belongs in the task itself.
    static func voiceTask(_ spoken: String) -> String {
        spoken
            + "\n\n(Spoken to you through apiary-voice and read back aloud: answer in one to three "
            + "short sentences of plain conversational text — no markdown, lists, or headers — unless "
            + "asked for detail. If something is better shown than said, say so briefly.)"
    }

    private func flash(_ message: String) {
        hud.model.phase = .error
        hud.model.heard = ""
        hud.model.reply = message
        hud.model.voiceLevel = 0
        hud.model.interactionHint = "Review this message, then try again"
        hud.show()
        hud.relayout()
        hud.hide(after: 5)
    }

    // MARK: menu

    private func rebuildMenu() {
        let menu = NSMenu()
        let hostLine = (client.map { "Host: \($0.host.url.absoluteString)" } ?? "Host: not found") + (events.connected ? " · events live" : "")
        menu.addItem(withTitle: hostLine, action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "Reconnect", action: #selector(reconnect), keyEquivalent: "r").target = self
        menu.addItem(.separator())

        if agents.isEmpty {
            menu.addItem(withTitle: "No ratified agents", action: nil, keyEquivalent: "")
        } else {
            for a in agents {
                let item = NSMenuItem(title: "\(a.name)\(a.active ? "" : "  (inactive)")",
                                      action: #selector(pickAgent(_:)), keyEquivalent: "")
                item.representedObject = a.npub
                item.state = a.npub == selectedNpub ? .on : .off
                item.target = self
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        let s = Settings.shared
        let how = { (m: HotKey.Mode, c: HotKey.Combo) -> String in
            m == .hold ? "Hold \(c.display)" : "Double-tap \(c.display)"
        }
        menu.addItem(withTitle: "\(how(s.talkMode, s.talkCombo)) to talk", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "\(how(s.talkWithImageMode, s.talkWithImageCombo)) to talk about clipboard image", action: nil, keyEquivalent: "")
        let om = NSMenuItem(title: "Open mic (hands-free, Silero VAD)", action: #selector(toggleOpenMic), keyEquivalent: "m")
        om.state = openMicOn ? .on : .off
        om.target = self
        menu.addItem(om)
        let sp = NSMenuItem(title: "Speak replies", action: #selector(toggleSpeak), keyEquivalent: "")
        sp.state = speakReplies ? .on : .off
        sp.target = self
        menu.addItem(sp)
        let voiceItem = NSMenuItem(title: "Voice", action: nil, keyEquivalent: "")
        voiceItem.submenu = buildVoiceMenu()
        menu.addItem(voiceItem)
        menu.addItem(.separator())
        let copy = NSMenuItem(title: "Copy last reply", action: #selector(copyLast), keyEquivalent: "c")
        copy.target = self
        copy.isEnabled = !lastReply.isEmpty
        menu.addItem(copy)
        let stop = NSMenuItem(title: "Stop speaking", action: #selector(stopSpeaking), keyEquivalent: ".")
        stop.target = self
        menu.addItem(stop)
        menu.addItem(.separator())
        let prefs = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        switch SMAppService.mainApp.status {
        case .enabled: login.state = .on
        case .requiresApproval:
            login.state = .mixed
            login.toolTip = "Approve Apiary Voice in System Settings → General → Login Items"
        default: login.state = .off
        }
        menu.addItem(login)
        menu.addItem(withTitle: "Quit Apiary Voice", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    /// Quality first, novelties out of the way. Apple ships the good
    /// voices (Enhanced / Premium: Ava, Zoe, Evan, Tom, Samantha Enhanced…)
    /// as downloads; without them the menu is compact defaults + gag
    /// voices, which is what "the voice options are terrible" looks like.
    private func buildVoiceMenu() -> NSMenu {
        let voices = NSMenu()
        let st = Settings.shared
        // --- Kokoro (local server) — checked when it is the active engine
        let kokoroOn = st.voiceEngine == .kokoro
        let kh = NSMenuItem(title: kokoroOn ? "Kokoro — local server (active)" : "Kokoro — local server", action: nil, keyEquivalent: "")
        kh.isEnabled = false
        voices.addItem(kh)
        let list = kokoroVoices.isEmpty
            ? ["af_heart", "af_bella", "af_nova", "af_sarah", "am_adam", "am_michael", "bf_emma", "bm_george"]
            : kokoroVoices
        for v in list {
            let it = NSMenuItem(title: "   \(Self.kokoroLabel(v))", action: #selector(pickKokoroVoice(_:)), keyEquivalent: "")
            it.representedObject = v
            it.state = (kokoroOn && v == st.kokoroVoice) ? .on : .off
            it.target = self
            voices.addItem(it)
        }
        voices.addItem(.separator())
        // --- System voices, in a submenu, checked only when system is the engine
        let sysOn = st.voiceEngine == .system
        let all = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        let isNovelty = { (v: AVSpeechSynthesisVoice) in
            v.identifier.hasPrefix("com.apple.speech.synthesis.voice.") || v.identifier.contains(".eloquence.")
        }
        let good = all.filter { $0.quality != .default }.sorted {
            $0.quality.rawValue != $1.quality.rawValue ? $0.quality.rawValue > $1.quality.rawValue : $0.name < $1.name
        }
        let plain = all.filter { $0.quality == .default && !isNovelty($0) }.sorted { $0.name < $1.name }
        let novelty = all.filter { $0.quality == .default && isNovelty($0) }.sorted { $0.name < $1.name }
        func item(_ v: AVSpeechSynthesisVoice) -> NSMenuItem {
            let q = v.quality == .premium ? " · Premium" : v.quality == .enhanced ? " · Enhanced" : ""
            let it = NSMenuItem(title: "\(v.name) (\(v.language))\(q)", action: #selector(pickVoice(_:)), keyEquivalent: "")
            it.representedObject = v.identifier
            it.state = (sysOn && v.identifier == speaker.voiceIdentifier) ? .on : .off
            it.target = self
            return it
        }
        let sys = NSMenu()
        if good.isEmpty {
            let none = NSMenuItem(title: "No Enhanced/Premium voices installed", action: nil, keyEquivalent: "")
            none.isEnabled = false
            sys.addItem(none)
        } else {
            good.forEach { sys.addItem(item($0)) }
        }
        let dl = NSMenuItem(title: "Download better voices…", action: #selector(openVoiceDownloads), keyEquivalent: "")
        dl.target = self
        sys.addItem(dl)
        sys.addItem(.separator())
        plain.forEach { sys.addItem(item($0)) }
        if !novelty.isEmpty {
            let sub = NSMenu()
            novelty.forEach { sub.addItem(item($0)) }
            let nov = NSMenuItem(title: "Novelty", action: nil, keyEquivalent: "")
            nov.submenu = sub
            sys.addItem(.separator())
            sys.addItem(nov)
        }
        let sysItem = NSMenuItem(title: sysOn ? "System voice (active)" : "System voice", action: nil, keyEquivalent: "")
        sysItem.submenu = sys
        voices.addItem(sysItem)
        return voices
    }

    /// "af_heart" → "Heart (American, female)".
    static func kokoroLabel(_ id: String) -> String {
        let parts = id.split(separator: "_", maxSplits: 1).map(String.init)
        guard parts.count == 2, parts[0].count == 2 else { return id }
        let accent = parts[0].first == "b" ? "British" : "American"
        let gender = parts[0].last == "m" ? "male" : "female"
        return "\(parts[1].capitalized) (\(accent), \(gender))"
    }

    @objc private func pickKokoroVoice(_ item: NSMenuItem) {
        guard let v = item.representedObject as? String else { return }
        Settings.shared.kokoroVoice = v
        Settings.shared.voiceEngine = .kokoro
        rebuildMenu()
    }

    /// System Settings → Accessibility → Spoken Content, where "System
    /// voice → Manage Voices…" downloads Enhanced/Premium voices. Once
    /// installed they appear at the top of the Voice menu automatically.
    @objc private func openVoiceDownloads() {
        let candidates = [
            "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent",
            "x-apple.systempreferences:com.apple.preference.universalaccess?SpokenContent",
        ]
        for c in candidates {
            if let u = URL(string: c), NSWorkspace.shared.open(u) { break }
        }
        flash("In Spoken Content: System voice → Manage Voices… → download an Enhanced or Premium voice (Ava, Zoe, Evan, Tom, Samantha). It appears at the top of the Voice menu when done.")
    }

    @objc private func reconnect() { connect() }
    @objc private func pickAgent(_ item: NSMenuItem) {
        selectedNpub = item.representedObject as? String
        hud.model.agentName = currentAgent?.name ?? "agent"
        rebuildMenu()
    }
    @objc private func toggleSpeak() { speakReplies.toggle(); rebuildMenu() }
    @objc private func toggleOpenMic() { setOpenMic(!openMicOn) }
    @objc private func pickVoice(_ item: NSMenuItem) {
        speaker.voiceIdentifier = item.representedObject as? String
        Settings.shared.voiceEngine = .system
        rebuildMenu()
    }
    @objc private func copyLast() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastReply, forType: .string)
    }
    @objc private func stopSpeaking() { speaker.stop() }
    @objc private func openSettings() { SettingsWindow.shared.show() }
    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled || service.status == .requiresApproval {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            flash("Could not change Launch at Login: \(error.localizedDescription)")
        }
        rebuildMenu()
    }
}
