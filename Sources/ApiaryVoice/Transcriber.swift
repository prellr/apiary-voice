// On-device speech-to-text: Apple's SpeechAnalyzer/SpeechTranscriber
// (macOS 26). Audio never leaves this Mac — the agent only ever receives
// the words. Same code path as Apiary's apple-speech sidecar.

import AVFoundation
import Foundation
import Speech

enum Transcriber {
    static func transcribe(file url: URL, locale: Locale = Locale(identifier: "en-US")) async throws -> String {
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await req.downloadAndInstall() // one-time on-device model install
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let file = try AVAudioFile(forReading: url)
        let collector = Task { () -> String in
            var parts: [String] = []
            for try await result in transcriber.results where result.isFinal {
                parts.append(String(result.text.characters))
            }
            return parts.joined(separator: " ")
        }
        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        let text = try await collector.value
        try? FileManager.default.removeItem(at: url) // raw audio is transient
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
