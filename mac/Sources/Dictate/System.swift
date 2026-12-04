import AppKit
import DictateCore

/// The worker's address, the token and the takes still to send: what a take needs to go out.
enum Worker {
    /// Builds from this repo talk to the author's worker; the public snapshot blanks it, so those builds ask in Settings.
    static let defaultServer = ""

    /// The address typed in Settings, else the built-in one.
    static var server: String {
        let saved = UserDefaults.standard.string(forKey: "server")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? defaultServer : saved
    }

    static var base: URL? { Server.base(server) }

    /// DICTATE_TOKEN lives in the login keychain, never in a file.
    static let keychain = Keychain(service: "com.ilodezis.dictate", account: "DICTATE_TOKEN")

    static let failed = FailedStore(
        directory: URL.applicationSupportDirectory.appending(path: "Dictate/failed", directoryHint: .isDirectory))

    /// Server and token from settings, or an error that says what is missing.
    static func current() throws -> Transcriber {
        guard let base else { throw DictateError(tr("NoticeNoServer")) }
        guard let token = keychain.token else { throw DictateError(tr("NoticeNoToken")) }
        return Transcriber(base: base, token: token)
    }
}

enum Paster {
    /// Stamped on the ⌘V posted here, so the app's own keyboard tap lets it through: otherwise its V counts
    /// as a key typed during a held hotkey, or as the paste hotkey while ⌃⌥V is still down.
    static let marker: Int64 = 0x4449_4354  // "DICT"

    /// Types the text into the focused field via ⌘V and gives the clipboard back afterwards.
    @MainActor
    static func paste(_ text: String) {
        let board = NSPasteboard.general
        let saved = (board.pasteboardItems ?? []).map { item in
            item.types.reduce(into: [NSPasteboard.PasteboardType: Data]()) { $0[$1] = item.data(forType: $1) }
        }
        board.clearContents()
        board.setString(text, forType: .string)
        let ours = board.changeCount

        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: down)  // V
            event?.flags = .maskCommand
            event?.setIntegerValueField(.eventSourceUserData, value: marker)
            event?.post(tap: .cghidEventTap)
        }

        // The target app reads the clipboard after ⌘V is posted; restoring right away pastes the old contents.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard board.changeCount == ours, !saved.isEmpty else { return }
            board.clearContents()
            board.writeObjects(saved.map { types in
                let item = NSPasteboardItem()
                for (type, data) in types { item.setData(data, forType: type) }
                return item
            })
        }
    }
}
