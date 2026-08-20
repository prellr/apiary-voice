// Streaming on-device transcription: the mic feeds SpeechAnalyzer WHILE
// the key is held, so the transcript is ready the instant you release
// (and the HUD shows words as you say them). Audio never leaves this Mac.
// Replaces the record-then-transcribe path, which cost ~1s after release.

@preconcurrency import AVFoundation
import Foundation
import Speech

@MainActor
final class LiveTranscriber {
    private var sinkId: UUID?
    private var ownsMic = false
    private var running = false
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var feeder: Feeder?
    private var collector: Task<String, Error>?
    private var prewarmTask: Task<Void, Error>?
    private var startedAt: Date?
    private(set) var liveText: String = ""

    /// Called on the main actor with the running (volatile + final) text.
    var onPartial: ((String) -> Void)?

    var isRunning: Bool { running }

    /// Load and retain Apple's local speech model before a human starts a
    /// turn. The task is shared by launch, open-mic restoration, and an early
    /// hotkey press, so preparation happens once without racing duplicate
    /// analyzers.
    func prewarm(locale: Locale = Locale(identifier: "en-US")) async {
        if prewarmTask == nil {
            prewarmTask = Task {
                let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
                guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                    throw NSError(domain: "apiary-voice", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "no compatible audio format for the transcriber"])
                }
                let analyzer = SpeechAnalyzer(
                    modules: [transcriber],
                    options: .init(priority: .userInitiated, modelRetention: .processLifetime)
                )
                try await analyzer.prepareToAnalyze(in: format)
            }
        }
        let started = Date()
        do {
            try await prewarmTask?.value
            Log.write(String(format: "transcriber: model ready after %.2fs", Date().timeIntervalSince(started)))
        } catch {
            Log.write("transcriber: prewarm failed: \(error.localizedDescription)")
        }
    }

    /// `withPreroll`: feed the mic's recent audio first (open-mic mode,
    /// where the VAD's speech-start fires a beat after you began talking).
    func start(locale: Locale = Locale(identifier: "en-US"), withPreroll: Bool = false) async throws {
        await prewarm(locale: locale)
        // "Short tap" is measured from the REQUEST, not from when the
        // analyzer finished spinning up (~1s) — a VAD-triggered turn that
        // ends 1.2s after speech began is a real utterance, not a tap.
        startedAt = Date()
        let t0 = Date()
        // Volatile results = live partials; finals arrive as phrases settle.
        let t = SpeechTranscriber(locale: locale,
                                  transcriptionOptions: [],
                                  reportingOptions: [.volatileResults],
                                  attributeOptions: [])
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
            try await req.downloadAndInstall()
        }
        // Voice is latency-sensitive on every turn. Keep the entirely local
        // model resident for this process and explicitly preheat it before
        // accepting audio; otherwise short VAD turns can end while Speech is
        // still lazily loading its resources.
        let a = SpeechAnalyzer(
            modules: [t],
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) else {
            throw NSError(domain: "apiary-voice", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "no compatible audio format for the transcriber"])
        }
        transcriber = t
        analyzer = a
        liveText = ""

        try await a.prepareToAnalyze(in: fmt)

        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        input = cont

        // Collect results as they arrive: finals accumulate, the latest
        // volatile is appended for display.
        collector = Task { [weak self] () -> String in
            var finals: [String] = []
            var volatile = ""
            for try await result in t.results {
                let text = String(result.text.characters)
                if result.isFinal { finals.append(text); volatile = "" } else { volatile = text }
                let shown = (finals + [volatile]).joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run { self?.liveText = shown; self?.onPartial?(shown) }
            }
            return finals.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        try await a.start(inputSequence: stream)

        // Shared mic → converter → analyzer input.
        let mic = Mic.shared
        if !mic.isRunning {
            try mic.start()
            ownsMic = true
        }
        guard let micFormat = mic.format else {
            throw NSError(domain: "apiary-voice", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no microphone input available"])
        }
        guard let conv = AVAudioConverter(from: micFormat, to: fmt) else {
            throw NSError(domain: "apiary-voice", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "cannot convert mic audio to the transcriber format"])
        }
        let f = Feeder(converter: conv, format: fmt, input: cont)
        feeder = f
        if withPreroll {
            for b in mic.preroll() { f.feed(b) }
        }
        sinkId = mic.addSink { buffer in f.feed(buffer) } // audio thread
        running = true
        Log.write(String(format: "transcriber: live after %.2fs (preroll=%@)", Date().timeIntervalSince(t0), withPreroll ? "yes" : "no"))
    }

    /// Owns the conversion path used from the audio thread — the
    /// converter, the target format, and the analyzer's input continuation.
    /// Nothing here is touched from the main actor after start.
    final class Feeder: @unchecked Sendable {
        let converter: AVAudioConverter
        let format: AVAudioFormat
        let input: AsyncStream<AnalyzerInput>.Continuation
        private let lock = NSLock()
        init(converter: AVAudioConverter, format: AVAudioFormat, input: AsyncStream<AnalyzerInput>.Continuation) {
            self.converter = converter; self.format = format; self.input = input
        }
        func feed(_ buffer: AVAudioPCMBuffer) {
            lock.lock(); defer { lock.unlock() }
            let ratio = format.sampleRate / buffer.format.sampleRate
            let frames = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            var err: NSError?
            var consumed = false
            converter.convert(to: out, error: &err) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            if err == nil, out.frameLength > 0 {
                input.yield(AnalyzerInput(buffer: out))
            }
        }

        /// AVAudioConverter may retain the final resampling frames. Short
        /// utterances are exactly where dropping that tail can leave Speech
        /// with no usable phrase, so drain it before closing the analyzer's
        /// input sequence.
        func flush() {
            lock.lock(); defer { lock.unlock() }
            for _ in 0..<4 {
                guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { return }
                var err: NSError?
                converter.convert(to: out, error: &err) { _, status in
                    status.pointee = .endOfStream
                    return nil
                }
                guard err == nil, out.frameLength > 0 else { return }
                input.yield(AnalyzerInput(buffer: out))
            }
        }
    }

    /// Stop the mic, finish analysis, return the final transcript. Very
    /// short holds (< 300 ms) are treated as taps and return nil.
    func stop() async -> String? {
        if let id = sinkId { Mic.shared.removeSink(id) }
        sinkId = nil
        if ownsMic { Mic.shared.stop() }
        ownsMic = false
        running = false
        let short = startedAt.map { Date().timeIntervalSince($0) < 0.3 } ?? true
        feeder?.flush()
        input?.finish()
        input = nil
        var final = ""
        if let a = analyzer {
            try? await a.finalizeAndFinishThroughEndOfInput()
        }
        if let c = collector {
            final = (try? await c.value) ?? liveText
        }
        collector = nil
        analyzer = nil
        transcriber = nil
        feeder = nil
        startedAt = nil
        if short { return nil }
        let text = final.isEmpty ? liveText : final
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func requestMicAccess(_ done: @escaping @Sendable (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }
}
