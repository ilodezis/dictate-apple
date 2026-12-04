import AppKit
import DictateCore

private let escapeKey: UInt16 = 53

extension Modifiers {
    init(_ flags: CGEventFlags) {
        self = []
        if flags.contains(.maskControl) { insert(.control) }
        if flags.contains(.maskAlternate) { insert(.option) }
        if flags.contains(.maskShift) { insert(.shift) }
        if flags.contains(.maskCommand) { insert(.command) }
    }
}

/// Global keyboard tap: drives the dictation gesture and captures a new hotkey for settings.
/// Needs Accessibility, the same permission the ⌘V paste needs.
@MainActor
final class HotkeyMonitor {
    var hotkey: Hotkey {
        didSet { modifierDown = false; comboDown = false }
    }
    var onPress: () -> Void = {}
    var onRelease: () -> Void = {}
    var onOtherKey: () -> Void = {}
    /// The second hotkey: paste the last transcript again. Fires once per press.
    var pasteHotkey: Hotkey? {
        didSet { pasteDown = false }
    }
    var onPaste: () -> Void = {}
    /// Returns true when Esc cancelled a recording and must not reach the app.
    var onEscape: () -> Bool = { false }
    /// Set while settings wait for a new hotkey; receives nil when Esc aborts the capture.
    var onCapture: ((Hotkey?) -> Void)?

    private var tap: CFMachPort?
    private var modifierDown = false
    private var comboDown = false
    private var pasteDown = false
    private var pendingModifier: UInt16?

    init(hotkey: Hotkey) {
        self.hotkey = hotkey
    }

    func install() {
        guard tap == nil else { return }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) },
            callback: { _, type, event, info in
                let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(info!).takeUnretainedValue()
                let swallow = MainActor.assumeIsolated { monitor.handle(type, event) }
                return swallow ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    }

    /// Returns true to swallow the event.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        // The ⌘V this app posts: neither a key typed during the hotkey nor the paste hotkey.
        if event.getIntegerValueField(.eventSourceUserData) == Paster.marker { return false }
        let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        if let onCapture { return capture(type, code, event, onCapture) }

        switch type {
        case .keyDown where isPaste(code, event):
            if !pasteDown {
                pasteDown = true
                onPaste()
            }
            return true  // swallow auto-repeat too
        case .keyUp where pasteDown && code == pasteHotkey?.keyCode:
            pasteDown = false
            return true
        case .flagsChanged where hotkey.isModifierOnly && code == hotkey.keyCode:
            let down = Hotkey.isModifierDown(code, flags: event.flags.rawValue) ?? false
            guard down != modifierDown else { return false }
            modifierDown = down
            if down { onPress() } else { onRelease() }
            return false  // modifiers must pass, or the system loses track of them
        case .keyDown where !hotkey.isModifierOnly && code == hotkey.keyCode
            && (comboDown || Modifiers(event.flags) == hotkey.modifiers):
            if !comboDown {
                comboDown = true
                onPress()
            }
            return true  // swallow auto-repeat too
        case .keyUp where comboDown && code == hotkey.keyCode:
            comboDown = false
            onRelease()
            return true
        case .keyDown:
            if code == escapeKey, onEscape() { return true }
            if modifierDown || comboDown { onOtherKey() }
            return false
        default:
            return false
        }
    }

    private func isPaste(_ code: UInt16, _ event: CGEvent) -> Bool {
        guard let pasteHotkey, code == pasteHotkey.keyCode else { return false }
        return pasteDown || Modifiers(event.flags) == pasteHotkey.modifiers
    }

    private func capture(_ type: CGEventType, _ code: UInt16, _ event: CGEvent, _ done: (Hotkey?) -> Void) -> Bool {
        switch type {
        case .keyDown:
            pendingModifier = nil
            let modifiers = Modifiers(event.flags)
            if code == escapeKey && modifiers.isEmpty {
                done(nil)
                return true
            }
            let label = NSEvent(cgEvent: event)?.characters(byApplyingModifiers: []) ?? ""
            let candidate = Hotkey(keyCode: code, modifiers: modifiers, keyLabel: label)
            if candidate.isAcceptable { done(candidate) }
            return true
        case .flagsChanged:
            // A lone modifier is taken on release, so ⇧ on the way to ⇧Space does not end the capture.
            guard let down = Hotkey.isModifierDown(code, flags: event.flags.rawValue) else { return false }
            if down {
                pendingModifier = code
            } else if pendingModifier == code {
                pendingModifier = nil
                done(Hotkey(keyCode: code))
            }
            return false
        default:
            return true
        }
    }
}
