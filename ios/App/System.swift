import AVFoundation
import Foundation
import Security

/// The microphone, kept running for the whole session: iOS lets a backgrounded app go on recording,
/// never start. Samples are kept only between `begin` and `end`, at 16 kHz whatever the input runs at,
/// so a route change in the middle of a take cannot mix two sample rates.
final class Recorder {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var capturing = false
    /// Between `start` and `stop`: the engine is meant to be running.
    private var running = false
    private var tapRate: Double = 0
    let sampleRate = Upload.sampleRate
    /// Called on the main thread with each buffer's level while capturing.
    var onLevel: ((Float) -> Void)?
    /// Called on the main thread when the engine stopped and would not start again.
    var onLost: ((Error) -> Void)?

    init() {
        // Headphones in or out, AirPods connecting: the engine stops itself and has to be started again,
        // or the keyboard would go on showing "ready" over a dead microphone.
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.recover() }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.recover() }
    }

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        // mixWithOthers: music and podcasts keep playing while the session waits. allowBluetoothA2DP: they keep
        // playing in AirPods too instead of moving to the speaker. Not the Bluetooth (HFP) microphone: it would
        // drop the AirPods to call quality for as long as the microphone is held.
        try session.setCategory(
            .playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)
        try attach()
        running = true
    }

    func stop() {
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Starts the engine again after a route or format change; false when it would not, after `onLost`.
    @discardableResult
    func recover() -> Bool {
        guard running else { return true }
        if engine.isRunning, engine.inputNode.outputFormat(forBus: 0).sampleRate == tapRate { return true }
        engine.stop()
        do {
            try attach()
            return true
        } catch {
            running = false
            engine.inputNode.removeTap(onBus: 0)
            onLost?(error)
            return false
        }
    }

    /// The tap in the input's current format, and the engine running.
    private func attach() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictateError(L("NoticeNoMicrophone")) }
        let rate = format.sampleRate
        tapRate = rate
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.consume(buffer, rate: rate)
        }
        engine.prepare()
        try engine.start()
    }

    func begin() {
        lock.withLock {
            samples.removeAll(keepingCapacity: true)
            capturing = true
        }
    }

    func end() -> [Float] {
        lock.withLock {
            capturing = false
            defer { samples = [] }
            return samples
        }
    }

    private func consume(_ buffer: AVAudioPCMBuffer, rate: Double) {
        // Most buffers arrive while the microphone just waits: nothing to copy then.
        guard lock.withLock({ capturing }), let channels = buffer.floatChannelData else { return }
        let input = UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength))
        let chunk = resample(ArraySlice(input), from: rate, to: sampleRate)
        let kept = lock.withLock {
            if capturing { samples.append(contentsOf: chunk) }
            return capturing
        }
        guard kept, let onLevel else { return }
        let level = rms(input)
        DispatchQueue.main.async { onLevel(level) }
    }
}

/// The worker's address and token from settings, and the takes still to send.
enum Worker {
    /// The token stays in the app's keychain: the keyboard never talks to the worker.
    /// Readable after the first unlock, so the Action Button works on a locked phone.
    static let keychain = Keychain(service: "dictate", account: "token", accessible: kSecAttrAccessibleAfterFirstUnlock)

    static let failed = FailedStore(
        directory: URL.applicationSupportDirectory.appending(path: "failed", directoryHint: .isDirectory))

    /// Server and token from settings, or an error that says what is missing.
    static func current() throws -> Transcriber {
        guard let base = Server.base(UserDefaults.standard.string(forKey: "server") ?? "") else {
            throw DictateError(L("NoticeNoServer"))
        }
        guard let token = keychain.token else { throw DictateError(L("NoticeNoToken")) }
        return Transcriber(base: base, token: token)
    }
}
