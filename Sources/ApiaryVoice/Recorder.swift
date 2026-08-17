// Microphone → CAF file while the key is held. Recording is the only
// thing that touches the mic; transcription happens on the file after
// release (the same SpeechAnalyzer path Apiary's apple-speech sidecar
// uses — proven, ~1s for a short utterance).

import AVFoundation
import Foundation

final class Recorder {
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    private(set) var url: URL?
    private(set) var startedAt: Date?

    var isRecording: Bool { engine.isRunning }

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "apiary-voice", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no microphone input available"])
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apiary-voice-\(getpid())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let out = dir.appendingPathComponent("utterance-\(UInt64(Date().timeIntervalSince1970 * 1000)).caf")
        file = try AVAudioFile(forWriting: out, settings: format.settings)
        url = out
        startedAt = Date()
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            try? self?.file?.write(from: buffer)
        }
        engine.prepare()
        try engine.start()
    }

    /// Stop and return the recorded file (nil if nothing usable). Very
    /// short taps (< 300 ms) are treated as accidental and discarded.
    func stop() -> URL? {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        file = nil // flush + close
        defer { url = nil; startedAt = nil }
        guard let u = url, let s = startedAt else { return nil }
        if Date().timeIntervalSince(s) < 0.3 {
            try? FileManager.default.removeItem(at: u)
            return nil
        }
        return u
    }

    static func requestMicAccess(_ done: @escaping @Sendable (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }
}
