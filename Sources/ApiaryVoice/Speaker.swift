// Voice out, on this Mac: AVSpeechSynthesizer. Nothing leaves the machine.

import AVFoundation
import Foundation

@MainActor
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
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

    func speak(_ text: String) {
        stop()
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
    }

    var isSpeaking: Bool { synth.isSpeaking }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        Task { @MainActor in self.onFinished?() }
    }
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        Task { @MainActor in self.onFinished?() }
    }
}
