// Voice out, on this Mac: AVSpeechSynthesizer. Nothing leaves the machine.

import AVFoundation
import Foundation

@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private let synth = AVSpeechSynthesizer()
    var onFinished: (() -> Void)?
    var voiceIdentifier: String? {
        get { UserDefaults.standard.string(forKey: "voice") }
        set { UserDefaults.standard.set(newValue, forKey: "voice") }
    }

    override init() {
        super.init()
        synth.delegate = self
    }

    /// Highest-quality English voice on the machine (Premium > Enhanced >
    /// Samantha), used until the user picks one.
    static func bestDefaultVoice() -> AVSpeechSynthesisVoice? {
        let en = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        return en.filter { $0.quality == .premium }.first
            ?? en.filter { $0.quality == .enhanced }.first
            ?? en.first { $0.name == "Samantha" }
    }

    private var player: AVAudioPlayer?
    private var kokoroTask: Task<Void, Never>?

    // MARK: sentence queue (streaming replies)
    //
    // Deltas arrive faster than speech; sentences are cut at punctuation,
    // synthesized as soon as they exist (Kokoro fetches run concurrently
    // so sentence N+1 is ready while N plays), and played in order. The
    // system voice queues natively.
    private var pendingText = ""
    private var queue: [Task<Data?, Never>] = []
    private var playing = false
    private var streamOpen = false
    /// Bumped by stop()/beginStream(); a pump awaiting a fetch that finds
    /// the generation moved on must not touch the (new) queue.
    private var generation = 0

    /// Wake the Kokoro server's GPU while the human is still talking and
    /// the model is thinking: idle for >5s, its first synthesis costs
    /// 1.4–2.1s instead of 0.3s — the visible gap between text and voice.
    /// Fire-and-forget; the result is discarded.
    func warm() {
        guard Settings.shared.voiceEngine == .kokoro else { return }
        let base = Settings.shared.kokoroURL.trimmingCharacters(in: .whitespaces)
        let voice = Settings.shared.kokoroVoice
        Task.detached(priority: .utility) {
            _ = await Speaker.fetchKokoro(base: base, voice: voice, text: "Okay.")
        }
    }

    /// Begin a streamed reply: subsequent `feed` calls add text.
    func beginStream() {
        stop()
        pendingText = ""
        queue.removeAll()
        playing = false
        streamOpen = true
    }

    /// Add reply text; complete sentences are spoken as they form.
    func feed(_ delta: String) {
        guard streamOpen else { return }
        pendingText += delta
        while let cut = Speaker.sentenceCut(in: pendingText) {
            let sentence = String(pendingText[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            pendingText = String(pendingText[cut...])
            if !sentence.isEmpty { enqueue(sentence) }
        }
    }

    /// End of reply: speak whatever is left.
    func endStream() {
        guard streamOpen else { return }
        let rest = pendingText.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingText = ""
        if !rest.isEmpty { enqueue(rest) }
        streamOpen = false
        if queue.isEmpty && !playing && !synth.isSpeaking { onFinished?() }
    }

    /// Index just past a sentence-ending punctuation followed by space/end,
    /// once at least ~24 chars have accumulated (avoids "Dr." / "e.g." and
    /// choppy micro-sentences).
    static func sentenceCut(in s: String) -> String.Index? {
        guard s.count >= 24 else { return nil }
        var i = s.startIndex
        var seen = 0
        while i < s.endIndex {
            let c = s[i]
            seen += 1
            if seen >= 24, ".!?…".contains(c) {
                let next = s.index(after: i)
                if next == s.endIndex { return nil } // wait for more; may be mid-number
                if s[next].isWhitespace || s[next] == "\n" { return next }
            }
            i = s.index(after: i)
        }
        return nil
    }

    private func enqueue(_ sentence: String) {
        if Settings.shared.voiceEngine == .kokoro {
            let base = Settings.shared.kokoroURL.trimmingCharacters(in: .whitespaces)
            let voice = Settings.shared.kokoroVoice
            queue.append(Task { await Speaker.fetchKokoro(base: base, voice: voice, text: sentence) })
            pumpQueue()
        } else {
            speakSystem(sentence) // AVSpeechSynthesizer queues utterances itself
        }
    }

    private func pumpQueue() {
        guard !playing, let next = queue.first else { return }
        playing = true
        let gen = generation
        Task { [weak self] in
            let data = await next.value
            guard let self, self.generation == gen else { return } // stopped meanwhile
            if !self.queue.isEmpty { self.queue.removeFirst() }
            if let d = data, let p = try? AVAudioPlayer(data: d) {
                p.delegate = self
                self.player = p
                p.play()
                // audioPlayerDidFinishPlaying → playing=false → pumpQueue
            } else {
                // Kokoro unavailable: fall back to the system voice for this
                // sentence so the stream continues audibly.
                self.playing = false
                self.speakSystem("")
                self.pumpQueue()
            }
        }
    }

    nonisolated static func fetchKokoro(base: String, voice: String, text: String) async -> Data? {
        guard let url = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/audio/speech") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.timeoutInterval = 30
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["input": text, "voice": voice, "response_format": "wav"])
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty else { return nil }
        return data
    }

    func speak(_ text: String) {
        stop()
        if Settings.shared.voiceEngine == .kokoro {
            speakViaKokoro(text)
            return
        }
        let u = AVSpeechUtterance(string: text)
        if let id = voiceIdentifier, let v = AVSpeechSynthesisVoice(identifier: id) {
            u.voice = v
        } else if let v = Speaker.bestDefaultVoice() {
            u.voice = v
        }
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        synth.speak(u)
    }

    func stop() {
        generation &+= 1
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        kokoroTask?.cancel(); kokoroTask = nil
        for t in queue { t.cancel() }
        queue.removeAll()
        pendingText = ""
        streamOpen = false
        playing = false
        if let p = player, p.isPlaying { p.stop(); player = nil; onFinished?() }
    }

    var isSpeaking: Bool { synth.isSpeaking || (player?.isPlaying ?? false) || playing || streamOpen }

    /// Local Kokoro server (OpenAI /v1/audio/speech shape): fetch WAV,
    /// play it. Any failure falls back to the system voice so a reply is
    /// never silent.
    private func speakViaKokoro(_ text: String) {
        let base = Settings.shared.kokoroURL.trimmingCharacters(in: .whitespaces)
        let voice = Settings.shared.kokoroVoice
        guard let url = URL(string: base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/v1/audio/speech") else {
            speakSystem(text); return
        }
        kokoroTask = Task { [weak self] in
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "content-type")
            req.timeoutInterval = 30
            req.httpBody = try? JSONSerialization.data(withJSONObject: [
                "input": text, "voice": voice, "response_format": "wav",
            ])
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty else {
                    throw URLError(.badServerResponse)
                }
                guard !Task.isCancelled, let self else { return }
                let p = try AVAudioPlayer(data: data)
                p.delegate = self
                self.player = p
                p.play()
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.speakSystem(text) }
            }
        }
    }

    private func speakSystem(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let u = AVSpeechUtterance(string: text)
        if let id = voiceIdentifier, let v = AVSpeechSynthesisVoice(identifier: id) {
            u.voice = v
        } else if let v = Speaker.bestDefaultVoice() {
            u.voice = v
        }
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        synth.speak(u)
    }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in self.onFinished?() }
    }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        Task { @MainActor in self.onFinished?() }
    }
    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.player = nil
            self.playing = false
            if !self.queue.isEmpty {
                self.pumpQueue()
            } else if !self.streamOpen {
                self.onFinished?()
            }
        }
    }
}
