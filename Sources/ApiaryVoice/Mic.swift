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
        if !node.isVoiceProcessingEnabled {
            try? node.setVoiceProcessingEnabled(true)
        }
        let fmt = node.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            throw NSError(domain: "apiary-voice", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no microphone input available"])
        }
        format = fmt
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

    /// Realtime-queue tap: copy the buffer (the tap reuses its own) and
    /// hand it to the hub. Nonisolated on purpose — see start().
    nonisolated private static func tapBlock(_ h: Hub) -> AVAudioNodeTapBlock {
        return { buffer, _ in
            guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
            copy.frameLength = buffer.frameLength
            let n = Int(buffer.frameLength)
            for ch in 0..<Int(buffer.format.channelCount) {
                if let src = buffer.floatChannelData?[ch], let dst = copy.floatChannelData?[ch] {
                    dst.update(from: src, count: n)
                } else if let src = buffer.int16ChannelData?[ch], let dst = copy.int16ChannelData?[ch] {
                    dst.update(from: src, count: n)
                }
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
