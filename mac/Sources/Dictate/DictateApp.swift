import AppKit
import DictateCore
import SwiftUI

@main
struct DictateApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(systemName: model.menuIcon)
        }
        Settings {
            SettingsView(model: model)
        }
        Window(tr("DictionaryTitle"), id: "dictionary") {
            DictionaryView(model: model)
        }
        .windowResizability(.contentSize)
    }
}

private struct MenuContent: View {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(model.statusLine)
        if !model.hasAccessibility {
            Button(tr("MenuGrantAccessibility")) { model.openPrivacyPane("Privacy_Accessibility") }
        }
        if !model.hasServer {
            Button(tr("MenuEnterServer"), action: showSettings)
        } else if !model.hasToken {
            Button(tr("MenuEnterToken"), action: showSettings)
        }
        if !model.history.isEmpty {
            Divider()
            Section(tr("MenuRecent")) {
                ForEach(Array(model.history.prefix(Self.shown).enumerated()), id: \.offset) { _, text in
                    Button(Self.preview(text)) { model.copy(text) }
                }
                if model.history.count > Self.shown {
                    Menu(tr("MenuOlder", model.history.count - Self.shown)) {
                        ForEach(Array(model.history.dropFirst(Self.shown).enumerated()), id: \.offset) { _, text in
                            Button(Self.preview(text)) { model.copy(text) }
                        }
                    }
                }
            }
        }
        if model.hasServer && model.hasToken {
            Divider()
            Button(tr("MenuAddCopied")) { model.addCopiedTerm() }
            Button(tr("MenuDictionary", model.terms.count)) {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "dictionary")
            }
        }
        if model.failedCount > 0 {
            Divider()
            Button(tr("MenuRetry", model.failedCount)) { model.retryFailed() }
        }
        Divider()
        Button(tr("MenuSettings"), action: showSettings).keyboardShortcut(",")
        Button(tr("MenuQuit")) { NSApp.terminate(nil) }.keyboardShortcut("q")
    }

    private func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }

    private static let shown = 10

    private static func preview(_ text: String) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count > 60 ? String(line.prefix(60)) + "…" : line
    }
}

private struct DictionaryView: View {
    let model: AppModel
    @State private var input = ""

    private var parsed: [String]? { AppModel.parseTerms(input) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("AddWordHint")).foregroundStyle(.secondary)
            HStack {
                TextField("", text: $input).onSubmit(add)
                Button(tr("ButtonAdd"), action: add).disabled(parsed == nil)
            }
            List {
                ForEach(model.terms, id: \.self) { term in
                    HStack {
                        Text(term)
                        Spacer()
                        Button { model.removeTerm(term) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .help(tr("ButtonRemove"))
                    }
                }
            }
            .frame(height: 240)
        }
        .padding(16)
        .frame(width: 400)
        .onAppear {
            input = model.copiedTerm ?? ""
            model.loadVocabulary()
        }
    }

    private func add() {
        guard let parts = parsed else { return }
        model.addTerms(parts)
        input = ""
    }
}

private struct SettingsView: View {
    let model: AppModel
    @State private var server = UserDefaults.standard.string(forKey: "server") ?? ""
    @State private var token = ""

    var body: some View {
        Form {
            Section {
                LabeledContent(tr("SettingsHotkey")) {
                    Button(model.capturing == .dictation ? tr("SettingsCapture") : model.hotkey.displayName) {
                        model.toggleCapture(.dictation)
                    }
                    .disabled(!model.hasAccessibility)
                }
            } footer: {
                Text(tr("SettingsHint"))
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent(tr("SettingsPasteHotkey")) {
                    Button(model.capturing == .paste ? tr("SettingsCapture") : model.pasteHotkey.displayName) {
                        model.toggleCapture(.paste)
                    }
                    .disabled(!model.hasAccessibility)
                }
            } footer: {
                Text(tr("SettingsPasteHint"))
                    .foregroundStyle(.secondary)
            }
            Section {
                TextField(tr("SettingsServer"), text: $server, prompt: Text(Worker.defaultServer.isEmpty ? "https://…" : Worker.defaultServer))
                    .onSubmit(saveServer)
                Button(tr("SettingsServerSave"), action: saveServer)
                    .disabled(!server.isEmpty && Server.base(server) == nil)
            } footer: {
                if !model.hasServer {
                    Text(tr("NoticeNoServer")).foregroundStyle(.secondary)
                }
            }
            Section {
                SecureField(tr("SettingsToken"), text: $token, prompt: Text(model.hasToken ? tr("SettingsTokenSaved") : "DICTATE_TOKEN"))
                    .onSubmit(saveToken)
                Button(tr("SettingsTokenSave"), action: saveToken)
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Section {
                Toggle(tr("SettingsAutostart"), isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                permission(tr("SettingsMicrophone"), granted: model.hasMicrophone, pane: "Privacy_Microphone")
                permission(tr("SettingsAccessibility"), granted: model.hasAccessibility, pane: "Privacy_Accessibility")
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .onDisappear { model.capturing = nil }
    }

    private func saveServer() {
        guard server.isEmpty || Server.base(server) != nil else { return }
        model.saveServer(server)
    }

    private func saveToken() {
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.saveToken(token)
        token = ""
    }

    private func permission(_ title: String, granted: Bool, pane: String) -> some View {
        LabeledContent(title) {
            if granted {
                Text(tr("SettingsGranted")).foregroundStyle(.secondary)
            } else {
                Button(tr("SettingsGrant")) { model.openPrivacyPane(pane) }
            }
        }
    }
}

/// Floating capsule at the bottom of the screen while recording, sending, or reporting a result.
@MainActor
final class Pill {
    private let panel: NSPanel

    init(model: AppModel) {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 48),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = NSHostingView(rootView: PillView(model: model))
    }

    func show() {
        if let area = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.midX - panel.frame.width / 2, y: area.minY + 24))
        }
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }
}

private struct PillView: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            switch model.phase {
            case .recording:
                Circle().fill(.red).frame(width: 8, height: 8)
                LevelMeter(level: model.level)
                Text(model.recordingStarted, style: .timer).monospacedDigit()
            case .sending:
                Spinner()
                Text(tr("StatusSending"))
            case .notice(let message):
                Text(message).lineLimit(1).truncationMode(.tail)
            case .idle:
                EmptyView()
            }
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .frame(height: 34)
        .background(Capsule().fill(.black.opacity(0.82)))
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A turning arc, redrawn every display frame: the system spinner steps its spokes and looks choppy.
private struct Spinner: View {
    var body: some View {
        TimelineView(.animation) { context in
            Circle().trim(from: 0, to: 0.75)
                .stroke(.white, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360))
        }
        .frame(width: 12, height: 12)
    }
}

private struct LevelMeter: View {
    let level: Float
    private let weights: [CGFloat] = [0.45, 0.75, 1, 0.75, 0.45]

    var body: some View {
        // Speech sits roughly between -50 and -10 dBFS.
        let db = 20 * log10(max(Double(level), 1e-5))
        let loudness = CGFloat(min(max((db + 50) / 40, 0), 1))
        HStack(spacing: 2) {
            ForEach(weights.indices, id: \.self) { index in
                Capsule().fill(.white).frame(width: 3, height: 4 + 14 * loudness * weights[index])
            }
        }
        .frame(height: 18)
        .animation(.easeOut(duration: 0.08), value: loudness)
    }
}
