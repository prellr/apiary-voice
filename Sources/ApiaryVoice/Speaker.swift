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
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
        kokoroTask?.cancel(); kokoroTask = nil
        if let p = player, p.isPlaying { p.stop(); player = nil; onFinished?() }
    }

    var isSpeaking: Bool { synth.isSpeaking || (player?.isPlaying ?? false) }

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
        Task { @MainActor in self.player = nil; self.onFinished?() }
    }
}
