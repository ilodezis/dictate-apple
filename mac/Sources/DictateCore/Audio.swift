import AVFoundation
import Foundation

public func rms<C: Collection>(_ samples: C) -> Float where C.Element == Float {
    guard !samples.isEmpty else { return 0 }
    return (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
}

/// Cuts silence off both ends, keeping a short margin: the Whisper family hallucinates on silence.
/// The threshold sits 12 dB over the take's own noise floor (never above the fixed one), so a quiet microphone
/// or a quietly finished phrase keeps its words. A take that never gets past `minPeak` is silence.
/// The same rule as `Audio.TrimSilence` in the Windows client.
public func trimSilence(
    _ samples: [Float], sampleRate: Double, threshold: Float = 0.012, marginMs: Int = 120, minPeak: Float = 0.003
) -> ArraySlice<Float> {
    let window = max(1, Int(sampleRate) / 100)  // 10 ms
    let count = samples.count / window
    let levels = (0..<count).map { rms(samples[($0 * window)..<(($0 + 1) * window)]) }
    guard let peak = levels.max(), peak >= minPeak else { return [] }
    let floor = levels.sorted()[count / 10]
    let threshold = min(threshold, max(floor * 4, 0.002))
    guard let first = levels.firstIndex(where: { $0 > threshold }), let last = levels.lastIndex(where: { $0 > threshold })
    else { return samples[...] }  // no quieter stretch to tell speech from: keep it all
    let margin = max(1, marginMs * Int(sampleRate) / 1000 / window)
    return samples[(max(0, first - margin) * window)..<(min(count, last + 1 + margin) * window)]
}

public enum Speech {
    /// The voiced part of a take, encoded for the worker; nil when less than `minSeconds` of it is left,
    /// a slip of the finger or a take with nothing said. Slow on a long take: call it off the main thread.
    public static func prepare(_ samples: [Float], sampleRate: Double, minSeconds: Double) -> Upload? {
        let voiced = trimSilence(samples, sampleRate: sampleRate)
        guard Double(voiced.count) / sampleRate >= minSeconds else { return nil }
        return Upload.encode(voiced, sampleRate: sampleRate)
    }
}

/// One take, encoded for the worker. Its extension names the format there and in the failed-take store.
public struct Upload: Equatable, Sendable {
    public let data: Data
    public let ext: String

    public init(data: Data, ext: String) {
        self.data = data
        self.ext = ext
    }

    public var filename: String { "voice.\(ext)" }
    public var contentType: String { Upload.contentType(ext) }

    /// Extensions a take may be stored under: older builds saved m4a.
    public static let extensions = ["flac", "wav", "m4a"]

    public static func contentType(_ ext: String) -> String {
        switch ext.lowercased() {
        case "flac": "audio/flac"
        case "wav": "audio/wav"
        default: "audio/mp4"
        }
    }

    /// Speech goes out as 16 kHz FLAC: lossless, so the model hears the take as recorded, at about half
    /// the size of wav (Apple ships no mp3 encoder for a smaller lossy option). Wav if FLAC fails.
    public static let sampleRate: Double = 16_000

    public static func encode(_ samples: ArraySlice<Float>, sampleRate: Double) -> Upload {
        let speech = resample(samples, from: sampleRate, to: Upload.sampleRate)
        if let data = try? Upload.flac(speech, sampleRate: Upload.sampleRate) { return Upload(data: data, ext: "flac") }
        return Upload(data: wav(speech, sampleRate: Int(Upload.sampleRate)), ext: "wav")
    }

    static func flac(_ samples: [Float], sampleRate: Double) throws -> Data {
        guard !samples.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        let url = FileManager.default.temporaryDirectory.appending(path: "dictate-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
                           AVEncoderBitDepthHintKey: 16])
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))
            else { throw CocoaError(.fileWriteUnknown) }
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            try file.write(from: buffer)
        }  // the file is closed when it goes out of scope
        return try Data(contentsOf: url)
    }
}

/// Mono 16-bit PCM wav.
public func wav(_ samples: [Float], sampleRate: Int) -> Data {
    var data = Data(capacity: 44 + samples.count * 2)
    func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    data.append(contentsOf: Array("RIFF".utf8)); put(UInt32(36 + samples.count * 2))
    data.append(contentsOf: Array("WAVEfmt ".utf8)); put(UInt32(16)); put(UInt16(1)); put(UInt16(1))
    put(UInt32(sampleRate)); put(UInt32(sampleRate * 2)); put(UInt16(2)); put(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); put(UInt32(samples.count * 2))
    for s in samples { put(Int16((max(-1, min(1, s)) * 32767).rounded())) }
    return data
}

/// Downsamples by averaging each output sample's span of input: enough low-pass for speech recognition.
public func resample(_ samples: ArraySlice<Float>, from: Double, to: Double) -> [Float] {
    guard from > to, !samples.isEmpty else { return Array(samples) }
    let input = Array(samples), ratio = from / to
    let count = Int(Double(input.count) / ratio)
    return (0..<count).map { i in
        let lo = Int(Double(i) * ratio), hi = max(lo + 1, min(input.count, Int(Double(i + 1) * ratio)))
        return input[lo..<hi].reduce(0, +) / Float(hi - lo)
    }
}

/// One file field as multipart/form-data, the shape the worker reads with `request.formData()`.
public func multipartBody(boundary: String, field: String, filename: String, contentType: String, data: Data) -> Data {
    var body = Data(
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"; filename=\"\(filename)\"\r\nContent-Type: \(contentType)\r\n\r\n".utf8
    )
    body.append(data)
    body.append(Data("\r\n--\(boundary)--\r\n".utf8))
    return body
}
