import Foundation

public struct Modifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let control = Modifiers(rawValue: 1 << 0)
    public static let option = Modifiers(rawValue: 1 << 1)
    public static let shift = Modifiers(rawValue: 1 << 2)
    public static let command = Modifiers(rawValue: 1 << 3)

    var symbols: String {
        [(Modifiers.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { contains($0.0) }.map(\.1).joined()
    }
}

/// What starts dictation: a lone modifier (right ⌘) or a key with modifiers (⇧Space).
public struct Hotkey: Codable, Equatable, Sendable {
    public var keyCode: UInt16
    public var modifiers: Modifiers
    /// The character the key produced when recorded: key codes have no layout-independent name.
    public var keyLabel: String

    public init(keyCode: UInt16, modifiers: Modifiers = [], keyLabel: String = "") {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.keyLabel = keyLabel
    }

    public static let rightCommand = Hotkey(keyCode: 54)
    public static let controlOptionV = Hotkey(keyCode: 9, modifiers: [.control, .option], keyLabel: "v")

    /// The same keys, whatever the layout called them when recorded.
    public func sameKeys(_ other: Hotkey) -> Bool { keyCode == other.keyCode && modifiers == other.modifiers }

    /// "Paste the last one again" needs a key with modifiers: a lone modifier is the dictation gesture's.
    public var isAcceptableForPaste: Bool { !isModifierOnly && isAcceptable }

    /// Lone modifier keys by key code: name string key and the device-dependent event flag set while the key is held.
    private static let modifierKeys: [UInt16: (name: String, flag: UInt64)] = [
        54: ("ModRightCmd", 0x10), 55: ("ModLeftCmd", 0x08),
        61: ("ModRightOpt", 0x40), 58: ("ModLeftOpt", 0x20),
        62: ("ModRightCtrl", 0x2000), 59: ("ModLeftCtrl", 0x01),
        60: ("ModRightShift", 0x04), 56: ("ModLeftShift", 0x02),
        63: ("ModFn", 0x80_0000),
    ]
    private static let functionKeys: [UInt16] = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
    ]
    private static let namedKeys: [UInt16: String] = [
        49: "KeySpace", 36: "KeyReturn", 48: "KeyTab", 51: "KeyDelete", 53: "KeyEsc",
    ]
    private static let arrowKeys: [UInt16: String] = [123: "←", 124: "→", 125: "↓", 126: "↑"]

    public var isModifierOnly: Bool { Self.modifierKeys[keyCode] != nil }

    /// A regular key needs a modifier, or the hotkey would swallow that key in all typing. F-keys are fine alone.
    public var isAcceptable: Bool {
        isModifierOnly || !modifiers.isEmpty || Self.functionKeys.contains(keyCode)
    }

    public var displayName: String {
        if let key = Self.modifierKeys[keyCode] { return tr(key.name) }
        if let index = Self.functionKeys.firstIndex(of: keyCode) { return modifiers.symbols + "F\(index + 1)" }
        return modifiers.symbols + (Self.namedKeys[keyCode].map { tr($0) } ?? Self.arrowKeys[keyCode] ?? keyLabel.uppercased())
    }

    /// Whether a modifier key is held, from raw event flags; nil for keys that are not modifiers.
    public static func isModifierDown(_ keyCode: UInt16, flags: UInt64) -> Bool? {
        modifierKeys[keyCode].map { flags & $0.flag != 0 }
    }
}

public enum GestureAction: Equatable, Sendable {
    case start, stop, cancel
}

/// Hybrid push-to-talk: hold the hotkey to record until release, or tap it to record until the next tap.
public struct Gesture {
    public static let tapThreshold: TimeInterval = 0.3

    private enum State { case idle, held(since: TimeInterval), latched, awaitingRelease }
    private var state = State.idle

    public init() {}

    public var isRecording: Bool {
        switch state {
        case .held, .latched: true
        case .idle, .awaitingRelease: false
        }
    }

    public mutating func press(at time: TimeInterval) -> GestureAction? {
        switch state {
        case .idle:
            state = .held(since: time)
            return .start
        case .latched:
            state = .awaitingRelease
            return .stop
        case .held, .awaitingRelease:
            return nil  // key auto-repeat
        }
    }

    public mutating func release(at time: TimeInterval) -> GestureAction? {
        switch state {
        case .held(let since) where time - since < Self.tapThreshold:
            state = .latched
            return nil
        case .held:
            state = .idle
            return .stop
        case .awaitingRelease:
            state = .idle
            return nil
        case .idle, .latched:
            return nil
        }
    }

    /// Another key while the hotkey is held: the user was typing a shortcut, not dictating.
    public mutating func otherKey() -> GestureAction? {
        guard case .held = state else { return nil }
        state = .awaitingRelease
        return .cancel
    }

    /// Esc while recording.
    public mutating func cancel() -> GestureAction? {
        switch state {
        case .held: state = .awaitingRelease
        case .latched: state = .idle
        case .idle, .awaitingRelease: return nil
        }
        return .cancel
    }
}
