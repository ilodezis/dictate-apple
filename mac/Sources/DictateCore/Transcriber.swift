import Foundation
import Security

/// An error whose text goes to the UI as it is.
public struct DictateError: LocalizedError {
    public let errorDescription: String?
    public init(_ message: String) { errorDescription = message }
}

/// The worker answered, but not with what was asked for.
public struct ServerError: LocalizedError, Equatable {
    public let status: Int
    public let detail: String

    public init(status: Int, detail: String = "") {
        self.status = status
        self.detail = detail
    }

    public var errorDescription: String? { detail.isEmpty ? "HTTP \(status)" : "HTTP \(status) \(detail)" }
}

/// What a failed send means for the take.
public enum SendFailure: Equatable {
    /// The network or the worker stumbled, or asked to slow down: the take waits for the next try.
    case retry
    /// The token or the address is wrong: every take would fail alike, so the queue stops until settings change.
    case setup
    /// The worker will never take this audio (unreadable, too big): set aside, so it does not block the rest.
    case rejected

    public init(_ error: Error) {
        guard let server = error as? ServerError else {
            self = .retry  // offline, timed out, cancelled
            return
        }
        switch server.status {
        case 401, 403, 404, 405: self = .setup
        case 408, 429: self = .retry
        case 400..<500: self = .rejected
        default: self = .retry  // 5xx, or a 200 without the expected body
        }
    }
}

/// Sends a request and returns the body with the response. Swapped out in tests.
public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

/// The worker: `POST /v1/dictate` for text, `/v1/vocabulary` for the dictionary.
public struct Transcriber: Sendable {
    public let base: URL
    public let token: String
    let transport: Transport
    let retryDelay: Duration

    public static let urlSession: Transport = { try await URLSession.shared.data(for: $0) }

    public init(base: URL, token: String, transport: @escaping Transport = urlSession, retryDelay: Duration = .seconds(1)) {
        self.base = base
        self.token = token
        self.transport = transport
        self.retryDelay = retryDelay
    }

    private struct Reply: Decodable {
        var text: String?
        var terms: [String]?
        var error: String?
    }

    /// The take's text. One more try after a network error, a 5xx or a 429: most of those pass in a second.
    public func send(_ audio: Upload) async throws -> String {
        do {
            return try await sendOnce(audio)
        } catch let error where SendFailure(error) == .retry && !(error is CancellationError) {
            try await Task.sleep(for: retryDelay)
            return try await sendOnce(audio)
        }
    }

    private func sendOnce(_ audio: Upload) async throws -> String {
        let boundary = "dictate-\(UUID().uuidString)"
        var request = URLRequest(url: Server.endpoint(base, "dictate"), timeoutInterval: 40)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = multipartBody(
            boundary: boundary, field: "audio", filename: audio.filename, contentType: audio.contentType, data: audio.data)
        guard let text = try await call(request).text else { throw ServerError(status: 200, detail: "no text") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// GET lists the dictionary, POST adds a term, DELETE removes one; every call answers with the whole list.
    public func vocabulary(_ method: String, term: String? = nil) async throws -> [String] {
        var request = URLRequest(url: Server.endpoint(base, "vocabulary"), timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let term {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["term": term])
        }
        guard let terms = try await call(request).terms else { throw ServerError(status: 200, detail: "no terms") }
        return terms
    }

    /// Opens the connection while the user is still speaking, so the take does not wait for DNS and TLS.
    /// The worker answers HEAD with 405 before it looks at the token; whatever comes back is ignored.
    public func warmUp() {
        var head = URLRequest(url: Server.endpoint(base, "dictate"), timeoutInterval: 10)
        head.httpMethod = "HEAD"
        let request = head, transport = transport
        Task.detached { _ = try? await transport(request) }
    }

    private func call(_ request: URLRequest) async throws -> Reply {
        let (data, response) = try await transport(request)
        let reply = try? JSONDecoder().decode(Reply.self, from: data)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let reply else { throw ServerError(status: status, detail: reply?.error ?? "") }
        return reply
    }
}

/// DICTATE_TOKEN lives in the keychain, never in a file.
public struct Keychain: Sendable {
    let service: String
    let account: String
    /// When the item can be read; nil keeps the system default.
    let accessible: String?

    public init(service: String, account: String, accessible: CFString? = nil) {
        self.service = service
        self.account = account
        self.accessible = accessible.map { $0 as String }
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public var token: String? {
        var search = query
        search[kSecReturnData as String] = true
        search[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: AnyObject?
        guard SecItemCopyMatching(search as CFDictionary, &found) == errSecSuccess, let data = found as? Data,
            let token = String(data: data, encoding: .utf8), !token.isEmpty
        else { return nil }
        return token
    }

    /// An empty token removes the saved one.
    public func save(_ token: String) {
        SecItemDelete(query as CFDictionary)
        guard !token.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        if let accessible { item[kSecAttrAccessible as String] = accessible }
        SecItemAdd(item as CFDictionary, nil)
    }
}

/// Every take is written here before it goes out and deleted once the worker has answered with its text,
/// so quitting, a crash or the system killing the app mid-send loses nothing. A file being sent is claimed:
/// it is not counted as waiting and a second resend cannot pick it up.
public final class FailedStore: @unchecked Sendable {
    public let directory: URL
    /// Takes the worker refused for good: kept, but out of the queue.
    public var rejectedDirectory: URL { directory.appending(path: "rejected", directoryHint: .isDirectory) }

    private let lock = NSLock()
    private var claimed: Set<String> = []
    private var serial = 0

    public init(directory: URL) {
        self.directory = directory
    }

    /// Saves a take and claims it for the send that follows.
    public func hold(_ audio: Upload) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Milliseconds sort the queue by age; the counter keeps two takes of the same millisecond apart.
        // Claimed before it exists, so a resend listing the folder meanwhile never picks it up.
        let name = lock.withLock {
            serial += 1
            let name = String(format: "%.0f-%ld.", Date().timeIntervalSince1970 * 1000, serial) + audio.ext
            claimed.insert(name)
            return name
        }
        let file = directory.appending(path: name)
        do {
            try audio.data.write(to: file, options: .atomic)
        } catch {
            release(file)
            throw error
        }
        return file
    }

    /// Takes waiting for a resend, oldest first; claimed ones are on their way already.
    public func waiting() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let busy = lock.withLock { claimed }
        return files.filter { Upload.extensions.contains($0.pathExtension) && !busy.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// False when another send has it.
    public func claim(_ file: URL) -> Bool {
        lock.withLock { claimed.insert(file.lastPathComponent).inserted }
    }

    /// Back in the queue.
    public func release(_ file: URL) {
        lock.withLock { _ = claimed.remove(file.lastPathComponent) }
    }

    /// Sent: the audio is no longer needed.
    public func finish(_ file: URL) {
        try? FileManager.default.removeItem(at: file)
        release(file)
    }

    /// Out of the queue, still on disk.
    public func reject(_ file: URL) {
        let target = rejectedDirectory.appending(path: file.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: rejectedDirectory, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: file, to: target)
        } catch {}
        release(file)
    }

    public func load(_ file: URL) throws -> Upload {
        Upload(data: try Data(contentsOf: file), ext: file.pathExtension)
    }

    /// What became of one take.
    public enum Outcome {
        case sent(String)
        /// Not sent; the audio waits in the queue.
        case saved(Error)
        /// The worker refused it for good; the audio is kept aside.
        case rejected(Error)
        /// Not sent, and the disk would not keep it either.
        case lost(Error)
    }

    /// Saves the take, sends it, deletes it once it is through.
    public func deliver(_ audio: Upload, with send: (Upload) async throws -> String) async -> Outcome {
        let file: URL
        do {
            file = try hold(audio)
        } catch let saveError {
            // The disk failed; the take can still get through.
            do { return .sent(try await send(audio)) } catch { return .lost(saveError) }
        }
        do {
            let text = try await send(audio)
            finish(file)
            return .sent(text)
        } catch {
            if SendFailure(error) == .rejected {
                reject(file)
                return .rejected(error)
            }
            release(file)
            return .saved(error)
        }
    }

    /// What a resend did.
    public struct Resent {
        /// Texts of the takes that got through, oldest first.
        public var texts: [String] = []
        public var rejected = 0
        /// Why it stopped before the end of the queue.
        public var stopped: Error?
    }

    /// Sends the queue oldest first. A refused take is set aside and the rest go on; a network or settings
    /// problem stops the run, since the takes after it would fail the same way.
    public func resend(with send: (Upload) async throws -> String) async -> Resent {
        var result = Resent()
        for file in waiting() where claim(file) {
            let audio: Upload
            do {
                audio = try load(file)
            } catch {
                reject(file)
                result.rejected += 1
                continue
            }
            do {
                result.texts.append(try await send(audio))
                finish(file)
            } catch {
                if SendFailure(error) == .rejected {
                    reject(file)
                    result.rejected += 1
                    continue
                }
                release(file)
                result.stopped = error
                break
            }
        }
        return result
    }
}
