import Foundation
import Testing
@testable import DictateCore

@Suite struct GestureTests {
    @Test func holdRecordsUntilRelease() {
        var gesture = Gesture()
        #expect(gesture.press(at: 0) == .start)
        #expect(gesture.press(at: 0.5) == nil)  // auto-repeat
        #expect(gesture.release(at: 1.2) == .stop)
        #expect(!gesture.isRecording)
    }

    @Test func tapLatchesUntilNextTap() {
        var gesture = Gesture()
        #expect(gesture.press(at: 0) == .start)
        #expect(gesture.release(at: 0.1) == nil)
        #expect(gesture.isRecording)
        #expect(gesture.otherKey() == nil)  // typing while latched keeps recording
        #expect(gesture.press(at: 5) == .stop)
        #expect(gesture.release(at: 5.1) == nil)
        #expect(gesture.press(at: 6) == .start)
    }

    @Test func otherKeyDuringHoldCancels() {
        var gesture = Gesture()
        _ = gesture.press(at: 0)
        #expect(gesture.otherKey() == .cancel)
        #expect(gesture.release(at: 0.05) == nil)  // must not latch after a shortcut
        #expect(!gesture.isRecording)
        #expect(gesture.press(at: 1) == .start)
    }

    @Test func escapeCancels() {
        var gesture = Gesture()
        _ = gesture.press(at: 0)
        _ = gesture.release(at: 0.1)
        #expect(gesture.cancel() == .cancel)
        #expect(!gesture.isRecording)
        #expect(gesture.cancel() == nil)
        #expect(gesture.press(at: 1) == .start)
    }
}

@Suite struct ServerTests {
    @Test func acceptsOnlyHttpsWithAHost() {
        #expect(Server.base("https://dictate.example")?.absoluteString == "https://dictate.example")
        #expect(Server.base("  https://dictate.example/ \n") != nil)
        #expect(Server.base("http://dictate.example") == nil)  // the token must not travel in clear text
        #expect(Server.base("dictate.example") == nil)
        #expect(Server.base("https://") == nil)
        #expect(Server.base("") == nil)
    }

    @Test func routesSitUnderV1() throws {
        let plain = try #require(Server.base("https://dictate.example"))
        let slashed = try #require(Server.base("https://dictate.example/"))
        #expect(Server.endpoint(plain, "dictate").absoluteString == "https://dictate.example/v1/dictate")
        #expect(Server.endpoint(slashed, "vocabulary").absoluteString == "https://dictate.example/v1/vocabulary")
    }
}

@Suite struct HotkeyTests {
    @Test func acceptance() {
        #expect(Hotkey.rightCommand.isAcceptable)
        #expect(Hotkey(keyCode: 49, modifiers: .shift, keyLabel: " ").isAcceptable)
        #expect(!Hotkey(keyCode: 49).isAcceptable)  // bare Space would eat every space typed
        #expect(!Hotkey(keyCode: 0, keyLabel: "a").isAcceptable)
        #expect(Hotkey(keyCode: 96).isAcceptable)
    }

    /// The only test that swaps the strings bundle, so parallel tests never see a half-switched language.
    @Test func namesInEnglishAndRussian() throws {
        let shiftSpace = Hotkey(keyCode: 49, modifiers: .shift, keyLabel: " ")
        let saved = stringsBundle
        defer { stringsBundle = saved }

        stringsBundle = try language("en")
        #expect(Hotkey.rightCommand.displayName == "right ⌘")
        #expect(shiftSpace.displayName == "⇧Space")
        #expect(Hotkey(keyCode: 96).displayName == "F5")
        #expect(Hotkey(keyCode: 40, modifiers: [.control, .option], keyLabel: "k").displayName == "⌃⌥K")
        #expect(Hotkey(keyCode: 126, modifiers: .command).displayName == "⌘↑")
        #expect(tr("MenuRetry", 3) == "Resend unsent (3)")
        #expect(Hotkey.controlOptionV.displayName == "⌃⌥V")
        #expect(tr("MenuOlder", 40) == "Older (40)")

        stringsBundle = try language("ru")
        #expect(Hotkey.rightCommand.displayName == "правый ⌘")
        #expect(shiftSpace.displayName == "⇧Пробел")
        #expect(tr("StatusHotkey", "правый ⌘") == "Хоткей: правый ⌘")
        #expect(tr("NoticeTermAdded", "Homelab") == "В словаре: Homelab")
    }

    private func language(_ code: String) throws -> Bundle {
        let path = try #require(Bundle.module.path(forResource: code, ofType: "lproj"))
        return try #require(Bundle(path: path))
    }

    @Test func everyStringIsTranslated() throws {
        func keys(_ language: String) throws -> Set<String> {
            let path = try #require(Bundle.module.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: language))
            return Set(try #require(NSDictionary(contentsOfFile: path) as? [String: String]).keys)
        }
        #expect(try keys("en") == keys("ru"))
    }

    @Test func modifierStateComesFromDeviceFlags() {
        #expect(Hotkey.isModifierDown(54, flags: 0x10_0010) == true)  // right ⌘
        #expect(Hotkey.isModifierDown(54, flags: 0x10_0008) == false)  // only left ⌘
        #expect(Hotkey.isModifierDown(49, flags: 0) == nil)
    }

    @Test func survivesPersistence() throws {
        let hotkey = Hotkey(keyCode: 49, modifiers: [.shift, .command], keyLabel: " ")
        #expect(try JSONDecoder().decode(Hotkey.self, from: JSONEncoder().encode(hotkey)) == hotkey)
    }
}

@Suite struct AudioTests {
    @Test func trimKeepsSpeechWithMargins() {
        let silence = [Float](repeating: 0, count: 16_000)
        let tone = (0..<8_000).map { Float(sin(Double($0) * 0.2)) * 0.3 }
        let trimmed = trimSilence(silence + tone + silence, sampleRate: 16_000)
        #expect(trimmed.count == 11_840)  // 0.5 s of tone + 120 ms on each side
    }

    @Test func silenceTrimsToNothing() {
        #expect(trimSilence([Float](repeating: 0.001, count: 16_000), sampleRate: 16_000).isEmpty)
    }

    @Test func multipartWrapsFileField() {
        let body = multipartBody(
            boundary: "B", field: "audio", filename: "voice.m4a", contentType: "audio/mp4", data: Data("xyz".utf8))
        #expect(
            String(decoding: body, as: UTF8.self)
                == "--B\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"voice.m4a\"\r\nContent-Type: audio/mp4\r\n\r\nxyz\r\n--B--\r\n"
        )
    }
}

/// The same cases as win/Tests, so both clients cut long takes alike.
@Suite struct ChunkTests {
    let rate = 16_000.0
    func tone(_ seconds: Double) -> [Float] { (0..<Int(seconds * rate)).map { Float(sin(Double($0) * 0.2)) * 0.3 } }
    func hush(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * rate)) }

    @Test func cutsInTheFirstPausePastTwentySeconds() {
        // The pause starts at 25 s and is confirmed 0.5 s in: the cut sits 0.25 s into it.
        #expect(Chunks.findCut(tone(25) + hush(1) + tone(5), sampleRate: rate) == 404_000)
        #expect(Chunks.findCut(tone(5) + hush(1) + tone(20) + hush(1) + tone(3), sampleRate: rate) == 420_000)
    }

    @Test func leavesAloneWhatIsNotALongPausedTake() {
        #expect(Chunks.findCut(tone(25) + hush(0.3) + tone(5), sampleRate: rate) == nil)  // a breath
        #expect(Chunks.findCut(tone(40), sampleRate: rate) == nil)
        #expect(Chunks.findCut(tone(10) + hush(1), sampleRate: rate) == nil)
        #expect(Chunks.findCut(hush(30), sampleRate: rate) == nil)  // a muted mic
    }

    @Test func joinsPiecesWithOneSpace() {
        #expect(Chunks.join(["Первая часть.", "", "Вторая."]) == "Первая часть. Вторая.")
    }
}

@Suite struct VocabularyTests {
    @Test func terms() {
        #expect(Vocabulary.isTerm(" Homelab "))
        #expect(Vocabulary.isTerm("999.md"))
        #expect(Vocabulary.isTerm("Ворчестер"))
        #expect(!Vocabulary.isTerm(nil))
        #expect(!Vocabulary.isTerm("  "))
        #expect(!Vocabulary.isTerm("a, b"))
        #expect(!Vocabulary.isTerm("two\nlines"))
        #expect(!Vocabulary.isTerm(String(repeating: "x", count: 61)))
    }

    @Test func pasteHotkey() {
        #expect(Hotkey.controlOptionV.isAcceptableForPaste)
        #expect(!Hotkey.rightCommand.isAcceptableForPaste)
        #expect(!Hotkey(keyCode: 9, keyLabel: "v").isAcceptableForPaste)
        #expect(Hotkey(keyCode: 96).isAcceptableForPaste)  // F5
        #expect(Hotkey(keyCode: 9, modifiers: [.control, .option], keyLabel: "м").sameKeys(.controlOptionV))
    }
}

@Suite struct UploadTests {
    @Test func downsamplesByAveraging() {
        let out = resample([1, 2, 3, 4, 5, 6][...], from: 48_000, to: 16_000)
        #expect(out == [2, 5])
        #expect(resample([1, 2][...], from: 16_000, to: 16_000) == [1, 2])
        #expect(resample(ArraySlice(repeating: 0, count: 44_100), from: 44_100, to: 16_000).count == 16_000)
    }

    @Test func writesMono16BitWav() {
        let data = wav([0, 1, -1], sampleRate: 16_000)
        #expect(data.count == 44 + 6)
        #expect(data.prefix(4) == Data("RIFF".utf8))
        #expect(data[8..<16] == Data("WAVEfmt ".utf8))
        #expect(data[24..<28] == Data([0x80, 0x3E, 0, 0]))  // 16 000 Hz
        #expect(data.suffix(6) == Data([0, 0, 0xFF, 0x7F, 0x01, 0x80]))
    }

    /// MAI-Transcribe rejects m4a: a real take must leave as FLAC, at a fraction of the wav size.
    @Test func encodesSpeechAsFlac() {
        let rate = 48_000.0
        let take = (0..<Int(rate * 3)).map { Float(sin(Double($0) * 2 * .pi * 220 / rate) * 0.3) }
        let upload = Upload.encode(take[...], sampleRate: rate)
        #expect(upload.ext == "flac")
        #expect(upload.filename == "voice.flac" && upload.contentType == "audio/flac")
        #expect(upload.data.prefix(4) == Data("fLaC".utf8))
        #expect(upload.data.count < wav(resample(take[...], from: rate, to: 16_000), sampleRate: 16_000).count)
    }

    @Test func contentTypeFollowsExtension() {
        #expect(Upload.contentType("wav") == "audio/wav")
        #expect(Upload.contentType("m4a") == "audio/mp4")  // takes saved by older builds
        #expect(Upload.extensions.contains("m4a"))
    }
}
