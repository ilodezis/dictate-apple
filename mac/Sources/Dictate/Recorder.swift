import AVFoundation
import DictateCore

/// Microphone capture into memory. A fresh engine per take survives input switches (AirPods in and out).
final class Recorder {
    private var engine: AVAudioEngine?
    private var samples: [Float] = []
    private let lock = NSLock()
    private(set) var sampleRate: Double = 48_000

    func start(onLevel: @escaping @Sendable (Float) -> Void) throws {
        _ = stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictateError(tr("ErrorNoMicrophone")) }
        sampleRate = format.sampleRate
        lock.withLock { samples.removeAll(keepingCapacity: true) }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self, let channel = buffer.floatChannelData?[0] else { return }
            let chunk = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            self.lock.withLock { self.samples.append(contentsOf: chunk) }
            onLevel(rms(chunk))
        }
        try engine.start()
        self.engine = engine
    }

    /// Stops capture and returns everything recorded; empty if nothing was running.
    func stop() -> [Float] {
        guard let engine else { return [] }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        return lock.withLock { samples }
    }

    /// What the running take holds from a sample on, without stopping it.
    func peek(from start: Int) -> [Float] {
        lock.withLock { start < samples.count ? Array(samples[start...]) : [] }
    }
}
