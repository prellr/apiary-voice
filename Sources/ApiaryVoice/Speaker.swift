// Voice out, on this Mac: AVSpeechSynthesizer. Nothing leaves the machine.

import AVFoundation
import FluidAudio
import Foundation

@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private let synth = AVSpeechSynthesizer()
    private let nativeKokoro = KokoroAneManager()
    private var nativeKokoroReady = false
    private var nativeKokoroInit: Task<Void, Never>?
    var onFinished: (() -> Void)?
    var voiceIdentifier: String? {
        get { UserDefaults.standard.string(forKey: "voice") }
        set { UserDefaults.standard.set(newValue, forKey: "voice") }
    }

    override init() {
        super.init()
        synth.delegate = self
        if Settings.shared.voiceEngine == .kokoro {
            prepareNativeKokoro()
        }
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
    // Deltas arrive faster than speech; sentences are cut at punctuation
    // and played in order. Kokoro runs one MPS synthesis at a time: starting
    // every sentence concurrently makes each request slower and can leave
    // cancelled work occupying the GPU after the user interrupts.
    private var pendingText = ""
    private var queue: [String] = []
    private var playing = false
    private var streamOpen = false
    /// Bumped by stop()/beginStream(); a pump awaiting a fetch that finds
    /// the generation moved on must not touch the (new) queue.
    private var generation = 0

    /// Keep the CoreML Kokoro chain resident while the human is talking.
    /// Initialization downloads only on first use and never synthesizes
    /// discarded audio.
    func warm() {
        guard Settings.shared.voiceEngine == .kokoro else { return }
        prepareNativeKokoro()
    }

    private func prepareNativeKokoro() {
        guard nativeKokoroInit == nil else { return }
        let manager = nativeKokoro
        let started = Date()
        nativeKokoroInit = Task { [weak self] in
            do {
                try await manager.initialize(preloadVoices: ["af_heart"])
                guard !Task.isCancelled, let self else { return }
                self.nativeKokoroReady = true
                Log.write(String(format: "kokoro-coreml: ready after %.2fs", Date().timeIntervalSince(started)))
            } catch {
                Log.write("kokoro-coreml: unavailable; using service fallback: \(error.localizedDescription)")
            }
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
                if next == s.endIndex {
                    // A completed short answer often arrives in only one or
                    // two deltas. Start synthesis at terminal punctuation
                    // instead of waiting for the stream's Finished event.
                    if c == ".", i > s.startIndex, s[s.index(before: i)].isNumber { return nil }
                    return next
                }
                if s[next].isWhitespace || s[next] == "\n" { return next }
            }
            i = s.index(after: i)
        }
        return nil
    }

    private func enqueue(_ sentence: String) {
        if Settings.shared.voiceEngine == .kokoro {
            queue.append(sentence)
            pumpQueue()
        } else {
            speakSystem(sentence) // AVSpeechSynthesizer queues utterances itself
        }
    }

    private func pumpQueue() {
        guard !playing, let sentence = queue.first else { return }
        playing = true
        let gen = generation
        let base = Settings.shared.kokoroURL.trimmingCharacters(in: .whitespaces)
        let voice = Settings.shared.kokoroVoice
        let native = nativeKokoro
        let useNative = nativeKokoroReady && voice == "af_heart"
        let started = Date()
        kokoroTask = Task { [weak self] in
            let data: Data?
            if useNative {
                data = try? await native.synthesize(text: sentence, voice: voice)
            } else {
                data = await Speaker.fetchKokoro(base: base, voice: voice, text: sentence)
            }
            guard let self, self.generation == gen else { return } // stopped meanwhile
            if !self.queue.isEmpty { self.queue.removeFirst() }
            Log.write(String(format: "kokoro %@ sentence ready in %.3fs (%d chars)", useNative ? "CoreML" : "service", Date().timeIntervalSince(started), sentence.count))
            if let d = data, let p = try? AVAudioPlayer(data: d) {
                p.delegate = self
                self.player = p
                p.play()
                // audioPlayerDidFinishPlaying → playing=false → pumpQueue
            } else {
                // Kokoro unavailable: fall back to the system voice for this
                // sentence so the stream continues audibly.
                self.playing = false
                self.speakSystem(sentence)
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
        let native = nativeKokoro
        let useNative = nativeKokoroReady && voice == "af_heart"
        kokoroTask = Task { [weak self] in
            do {
                let data: Data?
                if useNative {
                    data = try await native.synthesize(text: text, voice: voice)
                } else {
                    data = await Speaker.fetchKokoro(base: base, voice: voice, text: text)
                }
                guard let data, !data.isEmpty else {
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
