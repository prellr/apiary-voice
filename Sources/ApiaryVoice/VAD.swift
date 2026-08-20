// Silero VAD v5 (via FluidAudio's CoreML port, ~2 MB on the Neural Engine)
// deciding turns for open-mic mode: "speech started" and "speech ended"
// events from a continuous mic stream. No key, no big model — the mic is
// always on, but nothing leaves the Mac and nothing is transcribed until
// the VAD says a human is talking.

@preconcurrency import AVFoundation
import FluidAudio
import Foundation

@MainActor
final class VAD {
    enum Event { case speechStart, speechEnd }
    var onEvent: ((Event) -> Void)?
    var onProbability: ((Float) -> Void)?

    private var manager: VadManager?
    private var sinkId: UUID?
    private var chunker: Chunker?
    private var consumer: Task<Void, Never>?
    private(set) var isActive = false

    /// Mic → 16 kHz mono float → 2048-sample (128 ms) chunks, on the audio
    /// thread; chunks are handed to the async VAD consumer via a stream.
    final class Chunker: @unchecked Sendable {
        let converter: AVAudioConverter
        let format: AVAudioFormat
        let out: AsyncStream<[Float]>.Continuation
        private var pending: [Float] = []
        private let lock = NSLock()
        private var reported = 0
        private var chunks = 0
        init(converter: AVAudioConverter, format: AVAudioFormat, out: AsyncStream<[Float]>.Continuation) {
            self.converter = converter; self.format = format; self.out = out
        }
        func feed(_ buffer: AVAudioPCMBuffer) {
            let ratio = format.sampleRate / buffer.format.sampleRate
            let frames = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
            guard let conv = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            var err: NSError?
            var consumed = false
            converter.convert(to: conv, error: &err) { _, status in
                if consumed { status.pointee = .noDataNow; return nil }
                consumed = true; status.pointee = .haveData; return buffer
            }
            guard err == nil, conv.frameLength > 0, let ch = conv.floatChannelData?[0] else {
                if reported < 3 { reported += 1; Log.write("vad: convert failed: \(err?.localizedDescription ?? "no frames") in=\(buffer.format)") }
                return
            }
            lock.lock()
            pending.append(contentsOf: UnsafeBufferPointer(start: ch, count: Int(conv.frameLength)))
            while pending.count >= 2048 {
                let chunk = Array(pending[0..<2048])
                pending.removeFirst(2048)
                chunks += 1
                if chunks == 1 { Log.write("vad: first chunk reached the model") }
                out.yield(chunk)
            }
            lock.unlock()
        }
    }

    func start(minSilence: Double = 0.4) async throws {
        if isActive { return }
        if manager == nil {
            Log.write("vad: loading VadManager (first use downloads the CoreML model)")
            manager = try await VadManager(config: VadConfig(defaultThreshold: 0.6))
            Log.write("vad: VadManager ready")
        }
        let mic = Mic.shared
        try mic.start()
        Log.write("vad: mic started fmt=\(String(describing: mic.format))")
        guard let micFormat = mic.format,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let conv = AVAudioConverter(from: micFormat, to: target)
        else {
            throw NSError(domain: "apiary-voice", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "cannot convert mic audio for the VAD"])
        }
        let (stream, cont) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let ch = Chunker(converter: conv, format: target, out: cont)
        chunker = ch
        sinkId = mic.addSink { buffer in ch.feed(buffer) }
        isActive = true

        let mgr = manager!
        consumer = Task { [weak self] in
            var state = await mgr.makeStreamState()
            var seg = VadSegmentationConfig.default
            seg.minSpeechDuration = 0.18
            seg.minSilenceDuration = minSilence
            for await chunk in stream {
                if Task.isCancelled { break }
                guard let result = try? await mgr.processStreamingChunk(chunk, state: state, config: seg,
                                                                        returnSeconds: true, timeResolution: 2)
                else { continue }
                state = result.state
                let p = result.probability
                let ev = result.event
                await MainActor.run {
                    self?.onProbability?(p)
                    if let e = ev {
                        self?.onEvent?(e.kind == .speechStart ? .speechStart : .speechEnd)
                    }
                }
            }
        }
    }

    func stop() {
        consumer?.cancel(); consumer = nil
        chunker?.out.finish()
        chunker = nil
        if let id = sinkId { Mic.shared.removeSink(id) }
        sinkId = nil
        isActive = false
    }
}
