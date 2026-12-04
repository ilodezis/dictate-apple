import Foundation
import Testing
@testable import DictateCore

/// Counts what a stub transport or sender was asked to do.
private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

private func reply(_ request: URLRequest, _ status: Int, _ body: String) -> (Data, URLResponse) {
    (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
}

private func worker(_ answers: [Int], log: Log) -> Transcriber {
    let base = URL(string: "https://dictate.example")!
    return Transcriber(base: base, token: "t", transport: { request in
        let index = log.all.count
        log.add(request.httpMethod ?? "")
        let status = answers[min(index, answers.count - 1)]
        if status == 0 { throw URLError(.notConnectedToInternet) }
        return reply(request, status, status == 200 ? #"{"text":" hi "}"# : #"{"error":"nope"}"#)
    }, retryDelay: .zero)
}

private let take = Upload(data: Data("audio".utf8), ext: "flac")

private func temporaryStore() -> FailedStore {
    FailedStore(directory: FileManager.default.temporaryDirectory.appending(path: "dictate-tests-\(UUID().uuidString)"))
}

@Suite struct SendTests {
    @Test func failuresByKind() {
        #expect(SendFailure(URLError(.timedOut)) == .retry)
        #expect(SendFailure(ServerError(status: 502)) == .retry)
        #expect(SendFailure(ServerError(status: 429)) == .retry)
        #expect(SendFailure(ServerError(status: 200, detail: "no text")) == .retry)
        #expect(SendFailure(ServerError(status: 401)) == .setup)
        #expect(SendFailure(ServerError(status: 404)) == .setup)  // a wrong address must not throw takes away
        #expect(SendFailure(ServerError(status: 413)) == .rejected)
        #expect(SendFailure(ServerError(status: 422)) == .rejected)
    }

    @Test func retriesOnceAfterAServerHiccup() async throws {
        let log = Log()
        #expect(try await worker([503, 200], log: log).send(take) == "hi")
        #expect(log.all == ["POST", "POST"])
    }

    @Test func retriesOnceAfterANetworkError() async {
        let log = Log()
        await #expect(throws: URLError.self) { try await worker([0], log: log).send(take) }
        #expect(log.all.count == 2)
    }

    @Test func refusalIsNotRetried() async {
        let log = Log()
        await #expect(throws: ServerError(status: 422, detail: "nope")) { try await worker([422], log: log).send(take) }
        let unauthorized = Log()
        await #expect(throws: ServerError.self) { try await worker([401], log: unauthorized).send(take) }
        #expect(log.all.count == 1 && unauthorized.all.count == 1)
    }

    @Test func warmUpSendsHead() async {
        let (methods, sink) = AsyncStream.makeStream(of: String.self)
        let base = URL(string: "https://dictate.example")!
        Transcriber(base: base, token: "t", transport: { request in
            sink.yield("\(request.httpMethod ?? "") \(request.url!.path())")
            return reply(request, 405, "{}")
        }).warmUp()
        var iterator = methods.makeAsyncIterator()
        #expect(await iterator.next() == "HEAD /v1/dictate")
    }
}

@Suite struct FailedStoreTests {
    /// A take is on disk while it is being sent: quitting or a crash mid-send loses nothing.
    @Test func takeIsOnDiskWhileSending() async throws {
        let store = temporaryStore()
        var onDisk = 0
        let outcome = await store.deliver(take) { _ in
            onDisk = try FileManager.default.contentsOfDirectory(atPath: store.directory.path()).count
            #expect(store.waiting().isEmpty)  // claimed: a resend cannot send it twice
            return "text"
        }
        guard case .sent("text") = outcome else { Issue.record("not sent: \(outcome)"); return }
        #expect(onDisk == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path()).isEmpty)
    }

    @Test func failedTakeWaitsForResend() async throws {
        let store = temporaryStore()
        guard case .saved = await store.deliver(take, with: { _ in throw ServerError(status: 503) }) else {
            Issue.record("not saved"); return
        }
        #expect(store.waiting().count == 1)
        #expect(try store.load(store.waiting()[0]) == take)
    }

    @Test func refusedTakeIsSetAside() async throws {
        let store = temporaryStore()
        guard case .rejected = await store.deliver(take, with: { _ in throw ServerError(status: 422) }) else {
            Issue.record("not rejected"); return
        }
        #expect(store.waiting().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.rejectedDirectory.path()).count == 1)
    }

    @Test func resendSkipsARefusedTakeAndGoesOn() async throws {
        let store = temporaryStore()
        for name in ["one", "bad", "three"] {
            try store.release(store.hold(Upload(data: Data(name.utf8), ext: "flac")))
        }
        let result = await store.resend { audio in
            let name = String(decoding: audio.data, as: UTF8.self)
            if name == "bad" { throw ServerError(status: 422) }
            return name
        }
        #expect(result.texts == ["one", "three"])
        #expect(result.rejected == 1 && result.stopped == nil)
        #expect(store.waiting().isEmpty)
    }

    @Test func resendStopsOnAWrongToken() async throws {
        let store = temporaryStore()
        for _ in 0..<3 { try store.release(store.hold(take)) }
        let log = Log()
        let result = await store.resend { _ in
            log.add("send")
            throw ServerError(status: 401)
        }
        #expect(log.all.count == 1)
        #expect(result.stopped != nil && result.texts.isEmpty)
        #expect(store.waiting().count == 3)
    }

    @Test func twoResendsSendEachTakeOnce() async throws {
        let store = temporaryStore()
        for i in 0..<4 { try store.release(store.hold(Upload(data: Data("\(i)".utf8), ext: "flac"))) }
        let log = Log()
        let send: @Sendable (Upload) async throws -> String = { audio in
            log.add(String(decoding: audio.data, as: UTF8.self))
            try await Task.sleep(for: .milliseconds(20))
            return "ok"
        }
        async let first = store.resend(with: send)
        async let second = store.resend(with: send)
        let sent = await first.texts.count + second.texts.count
        #expect(sent == 4)
        #expect(log.all.sorted() == ["0", "1", "2", "3"])
    }
}

@Suite struct TrimTests {
    let rate = 16_000.0
    func tone(_ count: Int, _ amplitude: Float) -> [Float] { (0..<count).map { Float(sin(Double($0) * 0.2)) * amplitude } }
    var hush: [Float] { [Float](repeating: 0, count: 16_000) }

    /// The same cases as win/Tests, with the 120 ms margin of the Apple clients.
    @Test func quietSpeechIsKept() {
        // About -45 dBFS: under the old fixed -38 dBFS threshold, the whole take used to be thrown away.
        #expect(trimSilence(hush + tone(160_000, 0.008) + hush, sampleRate: rate).count == 163_840)
    }

    @Test func quietEndAfterALoudStartIsKept() {
        #expect(trimSilence(hush + tone(16_000, 0.3) + tone(32_000, 0.01) + hush, sampleRate: rate).count == 51_840)
    }

    @Test func noiseUnderTheFixedThresholdIsStillTrimmed() {
        #expect(trimSilence(tone(16_000, 0.012) + tone(16_000, 0.3) + tone(16_000, 0.012), sampleRate: rate).count == 19_840)
    }

    @Test func nothingToSendFromSilenceOrATap() {
        #expect(Speech.prepare(hush, sampleRate: rate, minSeconds: 0.3) == nil)
        #expect(Speech.prepare(hush + tone(1_600, 0.3) + hush, sampleRate: rate, minSeconds: 0.4) == nil)  // 0.1 s and margins
        #expect(Speech.prepare(hush + tone(16_000, 0.3) + hush, sampleRate: rate, minSeconds: 0.4)?.ext == "flac")
    }
}

@Suite struct SessionTests {
    @Test func recordingLimit() {
        let start = Date()
        #expect(!Limits.isOver(since: start, now: start.addingTimeInterval(599)))
        #expect(Limits.isOver(since: start, now: start.addingTimeInterval(600)))
    }

    /// Control Center pulled down and back up is inactive → active: a manual "off" must stay off.
    @Test func onlyComingBackFromTheBackgroundRearms() {
        var gate = ForegroundGate()
        let launch = gate.activated()
        let backFromControlCenter = gate.activated()
        gate.backgrounded()
        let backFromBackground = gate.activated()
        #expect(launch && !backFromControlCenter && backFromBackground)
    }

    @MainActor @Test func takesArePastedInRecordingOrder() async {
        let order = InOrder()
        let pasted = Pasted()
        order.run({
            try? await Task.sleep(for: .milliseconds(150))
            return "long"
        }) { pasted.items.append($0) }
        order.run({ "short" }) { pasted.items.append($0) }
        await order.idle()
        #expect(pasted.items == ["long", "short"])
    }
}

@MainActor
private final class Pasted {
    var items: [String] = []
}
