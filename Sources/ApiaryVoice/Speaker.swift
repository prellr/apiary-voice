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

    func speak(_ text: String) {
        stop()
        let u = AVSpeechUtterance(string: text)
        if let id = voiceIdentifier, let v = AVSpeechSynthesisVoice(identifier: id) { u.voice = v }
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
