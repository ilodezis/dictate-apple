import ActivityKit
import AVFoundation
import Observation
import UIKit
import WidgetKit

/// The whole client: the microphone held in the background, dictations, where the text goes.
@Observable
@MainActor
final class Dictation {
    static let shared = Dictation()
    static let historySize = 50
    /// Minutes without a dictation before the microphone is let go; 0 keeps it until turned off.
    static let holdChoices = [0, 5, 10, 30, 60]

    /// Where a dictation's text goes: into the field under the keyboard, or onto the clipboard.
    enum Target { case keyboard, clipboard }

    var phase = Bridge.Phase.off
    var level: Float = 0
    var recordingStarted = Date()
    /// The keyboard opened the app: show how to get back, until the app leaves the screen.
    var openedFromKeyboard = false
    var notice: String?
    var history = UserDefaults.standard.stringArray(forKey: "history") ?? [] {
        didSet { UserDefaults.standard.set(history, forKey: "history") }
    }
    var server = UserDefaults.standard.string(forKey: "server") ?? "" {
        didSet { UserDefaults.standard.set(server.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "server") }
    }
    var holdMinutes = UserDefaults.standard.object(forKey: "holdMinutes") as? Int ?? 0 {
        didSet { UserDefaults.standard.set(holdMinutes, forKey: "holdMinutes") }
    }
    var onboarded = UserDefaults.standard.bool(forKey: "onboarded") {
        didSet { UserDefaults.standard.set(onboarded, forKey: "onboarded") }
    }
    var hasToken = Worker.keychain.token != nil
    var hasMicrophone = AVAudioApplication.shared.recordPermission == .granted
    var keyboardSeen = Bridge.keyboardSeen
    var failedCount = Worker.failed.waiting().count
    var terms: [String] = []

    var hasServer: Bool { server.lowercased().hasPrefix("https://") }

    @ObservationIgnored private let recorder = Recorder()
    @ObservationIgnored private var lastUse = Date()
    @ObservationIgnored private var heartbeat: Timer?
    @ObservationIgnored private var activity: Activity<DictateAttributes>?
    /// The user turned the microphone off: do not turn it back on by itself until the app is opened again.
    @ObservationIgnored private var heldOff = false
    @ObservationIgnored private var resumeAfterInterruption = false
    @ObservationIgnored private var starting: Task<Bool, Never>?
    @ObservationIgnored private var levelPosted = Date.distantPast
    @ObservationIgnored private var gate = ForegroundGate()
    /// Who started the recording, so a take stopped by the length limit goes to them.
    @ObservationIgnored private var recordingTarget = Target.keyboard
    @ObservationIgnored private var resending = false

    private init() {
        // A previous run may have died holding the microphone.
        Bridge.phase = .off
        Bridge.aliveUntil = .distantPast
        // Someone set up before onboarding existed.
        if !onboarded, hasServer, hasToken { onboarded = true }
        recorder.onLevel = { level in MainActor.assumeIsolated { Dictation.shared.heard(level) } }
        recorder.onLost = { error in MainActor.assumeIsolated { Dictation.shared.microphoneLost(error) } }
        Bridge.observe(.start) { MainActor.assumeIsolated { Dictation.shared.startRecording() } }
        Bridge.observe(.stop) { MainActor.assumeIsolated { Dictation.shared.stopRecording(to: .keyboard) } }
        Bridge.observe(.cancel) { MainActor.assumeIsolated { Dictation.shared.cancelRecording() } }
        Bridge.observe(.keyboard) { MainActor.assumeIsolated { Dictation.shared.keyboardSeen = Bridge.keyboardSeen } }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            MainActor.assumeIsolated {
                if type == .began { Dictation.shared.interruptionBegan() } else { Dictation.shared.interruptionEnded() }
            }
        }
        // The old ones are gone with the process that started them.
        for old in Activity<DictateAttributes>.activities {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
        loadVocabulary()
    }

    // MARK: - Microphone

    /// The scene became active. Back from the background the microphone comes on again, even after a manual
    /// "off"; back from a pulled-down Control Center (inactive, never background) a manual "off" stays.
    func activated() async {
        if gate.activated() { await appeared() } else { refresh() }
    }

    func backgrounded() {
        gate.backgrounded()
        openedFromKeyboard = false
    }

    /// The app came to the screen, or setup is done: refresh what setup can see, and have the keyboard ready.
    func appeared() async {
        refresh()
        heldOff = false
        if onboarded, hasMicrophone { await hold() }
    }

    private func refresh() {
        hasToken = Worker.keychain.token != nil
        hasMicrophone = AVAudioApplication.shared.recordPermission == .granted
        keyboardSeen = Bridge.keyboardSeen
    }

    func requestMicrophone() async {
        hasMicrophone = await AVAudioApplication.requestRecordPermission()
        if !hasMicrophone { notice = L("NoticeNoMicrophone") }
    }

    /// Turns the microphone on and keeps it, so the keyboard can dictate. Only works with the app on screen,
    /// or from an audio recording intent (Control Center, Action Button).
    @discardableResult
    func hold() async -> Bool {
        // Opening from the keyboard asks twice at once: the link and the app coming to the screen.
        if let starting { return await starting.value }
        if phase != .off {
            lastUse = Date()
            return true
        }
        let task = Task { await start() }
        starting = task
        let started = await task.value
        starting = nil
        return started
    }

    private func start() async -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else {
            hasMicrophone = false
            notice = L("NoticeNoMicrophone")
            return false
        }
        hasMicrophone = true
        do {
            try recorder.start()
        } catch {
            notice = L("NoticeMicrophoneFailed", error.localizedDescription)
            return false
        }
        notice = nil
        heldOff = false
        lastUse = Date()
        set(.ready)
        heartbeat = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { Dictation.shared.beat() }
        }
        beat()
        return true
    }

    /// The off button, here, on the Live Activity and in Control Center.
    func turnOff() {
        heldOff = true
        resumeAfterInterruption = false
        release()
    }

    private func release() {
        if phase == .recording { stopRecording(to: .clipboard) }
        heartbeat?.invalidate()
        heartbeat = nil
        recorder.stop()
        Bridge.aliveUntil = .distantPast
        set(.off)
    }

    private func beat() {
        if phase == .ready, holdMinutes > 0, Date().timeIntervalSince(lastUse) > Double(holdMinutes * 60) {
            return release()
        }
        // A stopped engine that would not start again has already let the microphone go.
        guard recorder.recover() else { return }
        if phase == .recording, Limits.isOver(since: recordingStarted) {
            stopRecording(to: recordingTarget, capped: true)
        }
        Bridge.aliveUntil = Date().addingTimeInterval(6)
    }

    /// The engine stopped (a route change, the audio system restarting) and would not start again.
    /// What was said so far is sent; the microphone comes back when an interruption ends, if one follows.
    private func microphoneLost(_ error: Error) {
        guard phase != .off else { return }
        resumeAfterInterruption = !heldOff
        release()
        notice = L("NoticeMicrophoneFailed", error.localizedDescription)
        Bridge.report(L("NoticeMicrophoneFailed", error.localizedDescription))
    }

    /// A call or Siri took the microphone. What was said so far is sent; the microphone comes back after, if it can.
    private func interruptionBegan() {
        guard phase != .off else { return }
        resumeAfterInterruption = true
        release()
    }

    private func interruptionEnded() {
        guard resumeAfterInterruption, !heldOff else { return }
        resumeAfterInterruption = false
        Task {
            if await !hold() { notice = L("NoticeInterrupted") }
        }
    }

    /// `dictate://record` from the keyboard when the microphone was off: turn it on and record for it right away.
    func open(_ url: URL) async {
        guard url.scheme == "dictate", url.host() == "record" else { return }
        openedFromKeyboard = true
        guard onboarded, await hold() else { return }
        startRecording()
    }

    // MARK: - Dictation

    /// The Action Button: start, or stop and copy.
    func toggle() async {
        switch phase {
        case .off: if await hold() { startRecording(for: .clipboard) }
        case .ready: startRecording(for: .clipboard)
        case .recording: stopRecording(to: .clipboard)
        case .sending: break
        }
    }

    /// Control Center: microphone on, or off.
    func toggleMicrophone() async {
        if phase == .off { await hold() } else { turnOff() }
    }

    /// Each buffer's level while recording; the keyboard animates with it, a few times a second is enough.
    private func heard(_ level: Float) {
        self.level = level
        guard Date().timeIntervalSince(levelPosted) > 0.066 else { return }
        levelPosted = Date()
        Bridge.postLevel(min(level * 6, 1))
    }

    func startRecording(for target: Target = .keyboard) {
        guard phase == .ready else { return }
        lastUse = Date()
        recordingStarted = Date()
        recordingTarget = target
        level = 0
        recorder.begin()
        set(.recording)
        // The connection opens while the user speaks, not after.
        (try? Worker.current())?.warmUp()
    }

    /// The text goes to whoever stopped the recording: the keyboard types it, anything else copies it.
    func stopRecording(to target: Target, capped: Bool = false) {
        guard phase == .recording else { return }
        let samples = recorder.end()
        let sampleRate = recorder.sampleRate
        lastUse = Date()
        set(.sending)
        Task { await finish(samples, sampleRate: sampleRate, target: target, capped: capped) }
    }

    func cancelRecording() {
        guard phase == .recording else { return }
        _ = recorder.end()
        set(.ready)
    }

    private func finish(_ samples: [Float], sampleRate: Double, target: Target, capped: Bool) async {
        // Trimming and encoding minutes of audio takes a while: off the main thread.
        let audio = await Task.detached(priority: .userInitiated) {
            Speech.prepare(samples, sampleRate: sampleRate, minSeconds: 0.3)
        }.value
        // A tap with nothing said is not a dictation, but the keyboard says so instead of going quiet.
        guard let audio else { return settle(L("NoticeNoSpeech")) }
        let worker: Transcriber
        do {
            worker = try Worker.current()
        } catch {
            // Invariant: a dictation is never lost. The audio waits for "Send again".
            do {
                let file = try Worker.failed.hold(audio)
                Worker.failed.release(file)
                failedCount = Worker.failed.waiting().count
                return settle(L("NoticeSaved", error.localizedDescription), shown: "failed")
            } catch {
                return settle(L("NoticeLost", error.localizedDescription), shown: "failed")
            }
        }
        // The audio is on disk before it goes out and deleted once the text is back, so the system suspending
        // or killing the app mid-send loses nothing; the background task asks for the time to finish.
        let outcome = await inBackground { await Worker.failed.deliver(audio, with: worker.send) }
        failedCount = Worker.failed.waiting().count
        switch outcome {
        case .sent(let text):
            guard !text.isEmpty else { return settle(capped ? L("NoticeLimit") : nil) }
            remember(text)
            switch target {
            case .keyboard: Bridge.deliver(text)
            case .clipboard: UIPasteboard.general.string = text
            }
            settle(capped ? L("NoticeLimit") : nil, shown: target == .clipboard ? "copied" : "done")
        case .saved(let error): settle(L("NoticeSaved", error.localizedDescription), shown: "failed")
        case .rejected(let error): settle(L("NoticeRejected", error.localizedDescription), shown: "failed")
        case .lost(let error): settle(L("NoticeLost", error.localizedDescription), shown: "failed")
        }
    }

    /// Runs `work` with the time iOS grants a suspended app to finish it.
    private func inBackground<T>(_ work: () async -> T) async -> T {
        let task = BackgroundTask()
        task.id = UIApplication.shared.beginBackgroundTask(withName: "dictate.send") {
            MainActor.assumeIsolated { task.end() }
        }
        let result = await work()
        task.end()
        return result
    }

    /// Back to waiting for the next dictation, unless the microphone was turned off meanwhile.
    private func settle(_ problem: String?, shown: String? = nil) {
        if let problem {
            notice = problem
            Bridge.report(problem)
        }
        guard phase == .sending else { return Bridge.post(.state) }
        set(.ready, shown: shown)
        guard shown != nil else { return }
        // The result stays on the Live Activity for a moment, then it is plain "ready" again.
        Task {
            try? await Task.sleep(for: .seconds(shown == "failed" ? 4 : 2))
            if phase == .ready { showActivity(Bridge.Phase.ready.rawValue) }
        }
    }

    private func remember(_ text: String) {
        history.insert(text, at: 0)
        if history.count > Self.historySize { history.removeLast(history.count - Self.historySize) }
    }

    func forget(_ offsets: IndexSet) {
        history.remove(atOffsets: offsets)
    }

    func retryFailed() {
        guard !resending else { return }
        let worker: Transcriber
        do {
            worker = try Worker.current()
        } catch {
            notice = error.localizedDescription
            return
        }
        resending = true
        Task {
            let result = await inBackground { await Worker.failed.resend(with: worker.send) }
            resending = false
            failedCount = Worker.failed.waiting().count
            let texts = result.texts.filter { !$0.isEmpty }
            for text in texts { remember(text) }
            if let last = texts.last { UIPasteboard.general.string = last }
            if let error = result.stopped {
                notice = L("NoticeRetryFailed", error.localizedDescription)
            } else if result.rejected > 0 {
                notice = L("NoticeRetriedRejected", result.rejected)
            } else {
                notice = L(texts.isEmpty ? "NoticeRetriedNoText" : "NoticeRetriedCopied")
            }
        }
    }

    func copy(_ text: String) {
        UIPasteboard.general.string = text
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    func saveToken(_ token: String) {
        Worker.keychain.save(token.trimmingCharacters(in: .whitespacesAndNewlines))
        hasToken = Worker.keychain.token != nil
        loadVocabulary()
    }

    // MARK: - Phase and Live Activity

    private func set(_ new: Bridge.Phase, shown: String? = nil) {
        let switched = (phase == .off) != (new == .off)
        phase = new
        Bridge.phase = new
        Bridge.post(.state)
        if new == .off { endActivity() } else { showActivity(shown ?? new.rawValue) }
        if switched { ControlCenter.shared.reloadControls(ofKind: Bridge.controlKind) }
    }

    private func showActivity(_ shown: String) {
        let state = DictateAttributes.ContentState(phase: shown, since: phase == .recording ? recordingStarted : Date())
        let content = ActivityContent(state: state, staleDate: nil)
        if let activity, activity.activityState == .active {
            Task { await activity.update(content) }
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activity = try? Activity.request(attributes: DictateAttributes(), content: content)
    }

    private func endActivity() {
        guard let activity else { return }
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    // MARK: - Dictionary

    /// Comma-separated words from the field; nil unless there is at least one and every one is a valid term.
    static func parseTerms(_ text: String) -> [String]? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return !parts.isEmpty && parts.allSatisfy(Vocabulary.isTerm) ? parts : nil
    }

    func loadVocabulary() {
        guard let worker = try? Worker.current() else { return }
        Task {
            // Offline: the screen just shows the last list it had.
            if let list = try? await worker.vocabulary("GET") { terms = list }
        }
    }

    func addTerms(_ parts: [String]) {
        Task {
            // One at a time: the worker rewrites the whole list on each call, parallel adds would drop words.
            for term in parts { await changeVocabulary("POST", term) }
        }
    }

    func removeTerm(_ term: String) {
        Task { await changeVocabulary("DELETE", term) }
    }

    private func changeVocabulary(_ method: String, _ term: String) async {
        do {
            terms = try await Worker.current().vocabulary(method, term: term)
            notice = L(method == "DELETE" ? "NoticeTermRemoved" : "NoticeTermAdded", term)
        } catch {
            notice = L("NoticeTermFailed", error.localizedDescription)
        }
    }
}

/// A background task, ended once: by its work finishing or by iOS running out of patience.
@MainActor
private final class BackgroundTask {
    var id = UIBackgroundTaskIdentifier.invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
