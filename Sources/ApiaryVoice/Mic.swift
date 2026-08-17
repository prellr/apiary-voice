// One microphone, many listeners. AVAudioEngine allows a single tap per
// input bus, so the mic is a shared source that fans raw buffers out to
// sinks (the transcriber's feeder, the VAD chunker) on the audio thread,
// and keeps a short PRE-ROLL of recent audio so a listener that starts
// late (open-mic: transcriber starts when the VAD says "speech") can be
// handed the syllables it would otherwise have missed.

@preconcurrency import AVFoundation
import Foundation

@MainActor
final class Mic {
    static let shared = Mic()

    private let engine = AVAudioEngine()
    private let hub = Hub()
    private(set) var format: AVAudioFormat?
    var isRunning: Bool { engine.isRunning }

    /// Thread-safe sink registry + pre-roll ring, touched from the audio
    /// thread and the main actor.
    final class Hub: @unchecked Sendable {
        private let lock = NSLock()
        private var sinks: [UUID: @Sendable (AVAudioPCMBuffer) -> Void] = [:]
        private var preroll: [AVAudioPCMBuffer] = []
        private var prerollFrames: AVAudioFrameCount = 0
        var prerollLimitFrames: AVAudioFrameCount = 0

        func add(_ id: UUID, _ sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
            lock.lock(); sinks[id] = sink; lock.unlock()
        }
        func remove(_ id: UUID) { lock.lock(); sinks[id] = nil; lock.unlock() }
        func snapshotPreroll() -> [AVAudioPCMBuffer] { lock.lock(); defer { lock.unlock() }; return preroll }

        func push(_ buffer: AVAudioPCMBuffer) {
            lock.lock()
            let targets = Array(sinks.values)
            if prerollLimitFrames > 0 {
                preroll.append(buffer)
                prerollFrames += buffer.frameLength
                while prerollFrames > prerollLimitFrames, let first = preroll.first {
                    prerollFrames -= first.frameLength
                    preroll.removeFirst()
                }
            }
            lock.unlock()
            for t in targets { t(buffer) }
        }
    }

    /// Start capturing (idempotent). `prerollSeconds` of recent audio is
    /// retained for late listeners.
    func start(prerollSeconds: Double = 1.5) throws {
        if engine.isRunning { return }
        let node = engine.inputNode
        // Apple's voice processing = acoustic echo cancellation + noise
        // suppression on the input. Without it, open-mic mode hears the
        // agent's own reply through the speakers and barges in on itself.
        // Must be set before the engine starts; it changes the tap format.
        // APIARY_VOICE_NO_AEC=1 disables it (debug: lets speaker-played
        // audio reach the mic so the pipeline can be tested without a human).
        let wantAEC = ProcessInfo.processInfo.environment["APIARY_VOICE_NO_AEC"] != "1"
        if wantAEC, !node.isVoiceProcessingEnabled {
            try? node.setVoiceProcessingEnabled(true)
        }
        let fmt = node.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            throw NSError(domain: "apiary-voice", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no microphone input available"])
        }
        // Consumers see mono at the device rate (what the tap emits).
        format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: fmt.sampleRate, channels: 1, interleaved: false)
        hub.prerollLimitFrames = AVAudioFrameCount(prerollSeconds * fmt.sampleRate)
        let h = hub
        node.removeTap(onBus: 0)
        // The tap runs on AVFoundation's realtime queue. Because Mic is
        // @MainActor, a closure written here is inferred main-actor-
        // isolated and TRAPS when called off-actor (dispatch_assert_queue).
        // Hand the tap a nonisolated function that touches only the Hub.
        node.installTap(onBus: 0, bufferSize: 2048, format: fmt, block: Mic.tapBlock(h))
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// Realtime-queue tap: reduce to MONO (channel 0 — on a multi-channel
    /// interface, or after voice processing, that is the voice) at the
    /// device rate, and hand the copy to the hub. Downstream converters
    /// then only resample; AVAudioConverter's N→1 channel mapping was
    /// failing silently on a 9-channel device and starving everyone.
    /// Nonisolated on purpose — see start().
    nonisolated private static func tapBlock(_ h: Hub) -> AVAudioNodeTapBlock {
        return { buffer, _ in
            let n = Int(buffer.frameLength)
            guard n > 0,
                  let monoFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate,
                                              channels: 1, interleaved: false),
                  let copy = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: buffer.frameLength),
                  let dst = copy.floatChannelData?[0]
            else { return }
            copy.frameLength = buffer.frameLength
            if let src = buffer.floatChannelData?[0] {
                dst.update(from: src, count: n)
            } else if let src = buffer.int16ChannelData?[0] {
                for i in 0..<n { dst[i] = Float(src[i]) / 32768.0 }
            } else {
                return
            }
            h.push(copy)
        }
    }

    /// Register a sink; returns a token for `removeSink`.
    func addSink(_ sink: @escaping @Sendable (AVAudioPCMBuffer) -> Void) -> UUID {
        let id = UUID()
        hub.add(id, sink)
        return id
    }
    func removeSink(_ id: UUID) { hub.remove(id) }
    func preroll() -> [AVAudioPCMBuffer] { hub.snapshotPreroll() }
}
