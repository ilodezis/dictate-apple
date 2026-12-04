import AppKit
import AVFoundation
import DictateCore
import Observation
import ServiceManagement

@Observable
@MainActor
final class AppModel {
    enum Phase: Equatable {
        case idle, recording, sending
        case notice(String)
    }

    /// Which hotkey settings are waiting for.
    enum Capture { case dictation, paste }

    static let historySize = 50

    var phase = Phase.idle {
        didSet { updatePill() }
    }
    var level: Float = 0
    var recordingStarted = Date()
    var history = UserDefaults.standard.stringArray(forKey: "history") ?? [] {
        didSet { UserDefaults.standard.set(history, forKey: "history") }
    }
    var hotkey: Hotkey {
        didSet {
            monitor.hotkey = hotkey
            gesture = Gesture()
            UserDefaults.standard.set(try? JSONEncoder().encode(hotkey), forKey: "hotkey")
        }
    }
    var pasteHotkey: Hotkey {
        didSet {
            monitor.pasteHotkey = pasteHotkey
            UserDefaults.standard.set(try? JSONEncoder().encode(pasteHotkey), forKey: "pasteHotkey")
        }
    }
    var capturing: Capture? {
        didSet { monitor.onCapture = capturing == nil ? nil : { [unowned self] in captured($0) } }
    }
    var hasToken = Worker.keychain.token != nil
    var hasServer = Worker.base != nil
    var hasAccessibility = false
    var hasMicrophone = false
    var failedCount = Worker.failed.waiting().count
    var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// The worker's dictionary.
    var terms: [String] = []

    /// One recording: how far it has been cut and the pieces already on their way.
    private final class Take {
        var cut = 0
        var pieces: [Task<String?, Never>] = []
        /// Stopped by the length limit, not by the user.
        var capped = false
    }

    /// What one take came to.
    private enum Done: Sendable {
        case text(String)
        case notice(String)
    }

    @ObservationIgnored private var gesture = Gesture()
    @ObservationIgnored private let recorder = Recorder()
    @ObservationIgnored private let monitor: HotkeyMonitor
    @ObservationIgnored private var pill: Pill!
    @ObservationIgnored private var take: Take?  // being recorded
    @ObservationIgnored private var tail: Take?  // let go, still recording its last few hundred ms
    @ObservationIgnored private var cutter: Timer?  // looks for a pause to send a long take's piece
    @ObservationIgnored private let deliveries = InOrder()  // pastes takes in the order they were recorded
    @ObservationIgnored private var resending = false

    init() {
        let decoder = JSONDecoder()
        let saved = UserDefaults.standard.data(forKey: "hotkey").flatMap { try? decoder.decode(Hotkey.self, from: $0) }
        let dictation = saved ?? .rightCommand
        let savedPaste = UserDefaults.standard.data(forKey: "pasteHotkey").flatMap { try? decoder.decode(Hotkey.self, from: $0) }
        let paste = savedPaste.flatMap { $0.isAcceptableForPaste && !$0.sameKeys(dictation) ? $0 : nil } ?? .controlOptionV
        hotkey = dictation
        pasteHotkey = paste
        monitor = HotkeyMonitor(hotkey: dictation)
        monitor.pasteHotkey = paste
        pill = Pill(model: self)

        monitor.onPress = { [unowned self] in perform(gesture.press(at: ProcessInfo.processInfo.systemUptime)) }
        monitor.onRelease = { [unowned self] in perform(gesture.release(at: ProcessInfo.processInfo.systemUptime)) }
        monitor.onOtherKey = { [unowned self] in perform(gesture.otherKey()) }
        monitor.onEscape = { [unowned self] in
            let action = gesture.cancel()
            perform(action)
            return action != nil
        }
        monitor.onPaste = { [unowned self] in pasteLast() }
        // Waiting for a new hotkey swallows every key; once the user is in another app, they are typing there.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.capturing != nil { self?.capturing = nil }
            }
        }

        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        refresh()
        loadVocabulary()
        // Permissions change in System Settings without telling the app.
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    var menuIcon: String {
        switch phase {
        case .recording: "mic.fill"
        case .sending: "waveform"
        case .idle, .notice: hasServer && hasToken && hasAccessibility ? "mic" : "mic.slash"
        }
    }

    var statusLine: String {
        switch phase {
        case .recording: tr("StatusRecording")
        case .sending: tr("StatusSending")
        case .idle, .notice: tr("StatusHotkey", hotkey.displayName)
        }
    }

    /// Saves the worker address; an empty one falls back to the built-in address.
    func saveServer(_ text: String) {
        UserDefaults.standard.set(text.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "server")
        hasServer = Worker.base != nil
        loadVocabulary()
    }

    func saveToken(_ token: String) {
        Worker.keychain.save(token.trimmingCharacters(in: .whitespacesAndNewlines))
        hasToken = Worker.keychain.token != nil
        loadVocabulary()
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func toggleCapture(_ target: Capture) {
        capturing = capturing == target ? nil : target
    }

    func openPrivacyPane(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            settle(.notice(tr("NoticeAutostart", error.localizedDescription)))
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func retryFailed() {
        guard !resending else { return }
        let worker: Transcriber
        do { worker = try Worker.current() } catch { return settle(.notice(error.localizedDescription)) }
        resending = true
        settle(.sending)
        Task {
            let result = await Worker.failed.resend(with: worker.send)
            resending = false
            failedCount = Worker.failed.waiting().count
            let texts = result.texts.filter { !$0.isEmpty }
            for text in texts { remember(text) }
            if let last = texts.last { copy(last) }
            if let error = result.stopped { return settle(.notice(tr("NoticeRetryFailed", error.localizedDescription))) }
            if result.rejected > 0 { return settle(.notice(tr("NoticeRetriedRejected", result.rejected))) }
            settle(.notice(tr(texts.isEmpty ? "NoticeRetriedNoText" : "NoticeRetriedCopied")))
        }
    }

    // MARK: - Dictionary

    /// The clipboard, read only on this click: no polling, so macOS has no reason to ask about pasteboard access.
    func addCopiedTerm() {
        let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text, Vocabulary.isTerm(text) else { return settle(.notice(tr("NoticeCopyTermFirst"))) }
        changeVocabulary("POST", text)
    }

    /// The clipboard as a candidate for the dictionary field; read only when the window opens.
    var copiedTerm: String? {
        let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text, Vocabulary.isTerm(text), !terms.contains(text) else { return nil }
        return text
    }

    /// Comma-separated words from the field; nil unless there is at least one and every one is a valid term.
    static func parseTerms(_ text: String) -> [String]? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return !parts.isEmpty && parts.allSatisfy(Vocabulary.isTerm) ? parts : nil
    }

    func addTerms(_ parts: [String]) {
        let worker: Transcriber
        do { worker = try Worker.current() } catch { return settle(.notice(error.localizedDescription)) }
        Task {
            // One at a time: the worker rewrites the whole list on each call, parallel adds would drop words.
            for term in parts { await changeVocabulary("POST", term, worker: worker) }
        }
    }

    func removeTerm(_ term: String) {
        changeVocabulary("DELETE", term)
    }

    func loadVocabulary() {
        guard let worker = try? Worker.current() else { return }
        Task {
            // Offline: the window just shows the last list it had.
            if let list = try? await worker.vocabulary("GET") {
                terms = list
            }
        }
    }

    private func changeVocabulary(_ method: String, _ term: String) {
        let worker: Transcriber
        do { worker = try Worker.current() } catch { return settle(.notice(error.localizedDescription)) }
        Task { await changeVocabulary(method, term, worker: worker) }
    }

    private func changeVocabulary(_ method: String, _ term: String, worker: Transcriber) async {
        do {
            terms = try await worker.vocabulary(method, term: term)
            settle(.notice(tr(method == "DELETE" ? "NoticeTermRemoved" : "NoticeTermAdded", term)))
        } catch {
            settle(.notice(tr("NoticeDictionaryFailed", error.localizedDescription)))
        }
    }

    // MARK: - Dictation

    private func perform(_ action: GestureAction?) {
        switch action {
        case .start: startRecording()
        case .stop: finishRecording()
        case .cancel:
            _ = recorder.stop()
            stopCutter()
            take = nil
            if phase == .recording { phase = .idle }
        case nil: break
        }
    }

    private func startRecording() {
        guard hasServer, hasToken, hasMicrophone else {
            gesture = Gesture()
            return settle(.notice(tr(!hasServer ? "NoticeNoServer" : hasToken ? "NoticeNoMicrophoneAccess" : "NoticeNoToken")))
        }
        // Pressed again while the last take was still catching its tail: finish that one now, or it is lost.
        if tail != nil { completeTake() }
        do {
            try recorder.start { [weak self] rms in Task { @MainActor in self?.level = rms } }
        } catch {
            gesture = Gesture()
            return settle(.notice(tr("NoticeMicrophone", error.localizedDescription)))
        }
        take = Take()
        cutter = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        level = 0
        phase = .recording
        // The connection opens while the user speaks, not after.
        (try? Worker.current())?.warmUp()
    }

    private func finishRecording() {
        guard phase == .recording else {
            _ = recorder.stop()
            return
        }
        stopCutter()
        let mine = take ?? Take()
        tail = mine
        take = nil
        phase = .sending
        // The key goes up together with the last syllable, and the input still holds a few ms of it.
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            if tail === mine { completeTake() }
        }
    }

    private func completeTake() {
        guard let done = tail else { return }
        tail = nil
        let samples = recorder.stop()
        let sampleRate = recorder.sampleRate
        // Takes are transcribed side by side but pasted in the order they were recorded.
        deliveries.run({ [unowned self] in await transcript(done, samples, sampleRate: sampleRate) }) { [unowned self] result in
            failedCount = Worker.failed.waiting().count
            switch result {
            case .text(let text): insert(text, capped: done.capped)
            case .notice(let message): settle(.notice(message))
            }
        }
    }

    private func transcript(_ done: Take, _ samples: [Float], sampleRate: Double) async -> Done {
        if !done.pieces.isEmpty, let worker = try? Worker.current() {
            let rest = samples.count > done.cut ? Array(samples[done.cut...]) : []
            var texts: [String?] = []
            for piece in done.pieces + [Self.transcribe(rest, sampleRate: sampleRate, worker: worker)] {
                texts.append(await piece.value)
            }
            if texts.allSatisfy({ $0 != nil }) { return .text(Chunks.join(texts.compactMap { $0 })) }
            // A piece did not get through: the whole take goes the usual way, which keeps it if sending fails again.
        }
        // Trimming and encoding minutes of audio takes a while: off the main thread, where the hotkey tap runs.
        let audio = await Task.detached(priority: .userInitiated) {
            Speech.prepare(samples, sampleRate: sampleRate, minSeconds: 0.4)
        }.value
        guard let audio else { return .notice(tr("NoticeNoSpeech")) }
        let worker: Transcriber
        do {
            worker = try Worker.current()
        } catch {
            // Settings changed mid-take: keep the audio for a resend.
            do {
                let file = try Worker.failed.hold(audio)
                Worker.failed.release(file)
                return .notice(tr("NoticeSaved", error.localizedDescription))
            } catch {
                return .notice(tr("NoticeNotSaved", error.localizedDescription))
            }
        }
        switch await Worker.failed.deliver(audio, with: worker.send) {
        case .sent(let text): return .text(text)
        case .saved(let error): return .notice(tr("NoticeSaved", error.localizedDescription))
        case .rejected(let error): return .notice(tr("NoticeRejected", error.localizedDescription))
        case .lost(let error): return .notice(tr("NoticeNotSaved", error.localizedDescription))
        }
    }

    private func tick() {
        guard phase == .recording else { return }
        if Limits.isOver(since: recordingStarted) {
            // Ten minutes: the take goes out as it is, and the hotkey starts afresh.
            take?.capped = true
            gesture = Gesture()
            return finishRecording()
        }
        cutPiece()
    }

    /// Sends the take so far up to its first pause past `Chunks.minSeconds`, while recording goes on.
    private func cutPiece() {
        guard phase == .recording, let take, let worker = try? Worker.current() else { return }
        let segment = recorder.peek(from: take.cut)
        guard let cut = Chunks.findCut(segment, sampleRate: recorder.sampleRate) else { return }
        take.pieces.append(Self.transcribe(Array(segment[..<cut]), sampleRate: recorder.sampleRate, worker: worker))
        take.cut += cut
    }

    private func stopCutter() {
        cutter?.invalidate()
        cutter = nil
    }

    /// One piece of a long take: its text, or nil when it did not get through. Encoded off the main thread.
    nonisolated private static func transcribe(_ piece: [Float], sampleRate: Double, worker: Transcriber) -> Task<String?, Never> {
        Task.detached {
            guard let audio = Speech.prepare(piece, sampleRate: sampleRate, minSeconds: 0.4) else { return "" }
            return try? await worker.send(audio)
        }
    }

    private func insert(_ text: String, capped: Bool = false) {
        guard !text.isEmpty else { return settle(.notice(tr("NoticeEmpty"))) }
        remember(text)
        if hasAccessibility {
            Paster.paste(text)
            settle(capped ? .notice(tr("NoticeLimit")) : .idle)
        } else {
            copy(text)
            settle(.notice(tr("NoticeCopiedNoPaste")))
        }
    }

    private func pasteLast() {
        guard phase != .recording else { return }
        guard let text = history.first else { return settle(.notice(tr("NoticeNothingToPaste"))) }
        Task {
            // ⌘V posted while ⌃⌥ are still held can reach the app as ⌃⌥⌘V, which pastes nothing.
            let held: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
            for _ in 0..<100 {
                if CGEventSource.flagsState(.combinedSessionState).intersection(held).isEmpty { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            Paster.paste(text)
        }
    }

    private func remember(_ text: String) {
        history = Array(([text] + history).prefix(Self.historySize))
    }

    private func captured(_ new: Hotkey?) {
        if let new {
            switch capturing {
            case .dictation where !new.sameKeys(pasteHotkey):
                hotkey = new
            case .paste where new.isAcceptableForPaste && !new.sameKeys(hotkey):
                pasteHotkey = new
            default:
                break  // taken by the other hotkey, or a lone modifier for pasting
            }
        }
        capturing = nil
    }

    /// Shows a result unless a newer recording has already taken over.
    private func settle(_ next: Phase) {
        guard phase != .recording else { return }
        phase = next
        guard case .notice = next else { return }
        Task {
            try? await Task.sleep(for: .seconds(3))
            if phase == next { phase = .idle }
        }
    }

    private func updatePill() {
        switch phase {
        case .idle:
            pill.hide()
        case .recording:
            recordingStarted = .now
            // A lone-modifier hotkey also fires on every shortcut typed with it; don't flash the pill for those.
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                if phase == .recording { pill.show() }
            }
        case .sending, .notice:
            pill.show()
        }
    }

    private func refresh() {
        let accessibility = AXIsProcessTrusted()
        if hasAccessibility != accessibility { hasAccessibility = accessibility }
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if hasMicrophone != microphone { hasMicrophone = microphone }
        let token = Worker.keychain.token != nil
        if hasToken != token { hasToken = token }
        if accessibility { monitor.install() }
    }
}
