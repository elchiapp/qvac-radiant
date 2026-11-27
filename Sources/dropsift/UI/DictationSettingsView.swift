import AppKit
import SwiftUI

struct DictationSettingsView: View {
    @ObservedObject var shortcuts: GlobalShortcutController
    @ObservedObject var dictation: DictationController

    private func edit(_ action: (inout DictationShortcutPreferences) -> Void) {
        var value = shortcuts.preferences
        action(&value)
        shortcuts.set(value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Global dictation & shortcuts", systemImage: "mic.badge.plus")
                .font(.headline)
            Text("Double-tap Command to start, then double-tap again to stop. Choose where the completed transcript goes. Timeline dictation is processed with your selected AI backend.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("Save audio and transcript to Timeline", isOn: outputBinding(\.saveToTimeline))
            Toggle("Insert into the original text field", isOn: outputBinding(\.insertIntoFocusedField))
            Toggle("Copy transcript to clipboard", isOn: outputBinding(\.copyToClipboard))
            Text("Insertion preserves selected text and only runs while the original field, text, and selection remain unchanged. Focus the target before dictating. Without Timeline, audio stays in a local recovery folder until delivery succeeds.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if dictation.isCapturing {
                Text("Destination changes apply to the next dictation.").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            Toggle("Enable dictation shortcut", isOn: Binding(
                get: { shortcuts.preferences.dictationEnabled }, set: { enabled in edit { $0.dictationEnabled = enabled } }
            ))
            shortcutRow("Dictation", shortcut: shortcuts.preferences.dictation) { shortcut in
                edit {
                    $0.dictation = shortcut
                    if shortcut.kind == .doubleCommand { $0.mode = .toggle }
                }
            }
            Picker("Dictation behavior", selection: Binding(get: { shortcuts.preferences.mode }, set: { mode in edit { $0.mode = mode } })) {
                ForEach(DictationShortcutPreferences.Mode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .disabled(shortcuts.preferences.dictation.kind == .doubleCommand)

            Divider()
            Toggle("Enable Open app shortcut", isOn: Binding(
                get: { shortcuts.preferences.showAppEnabled }, set: { enabled in edit { $0.showAppEnabled = enabled } }
            ))
            shortcutRow("Open app", shortcut: shortcuts.preferences.showApp) { shortcut in edit { $0.showApp = shortcut } }
            Text("Double-tap Command means two quick taps of the same Command key, without typing another key. It does not replace Command+C or Command+Tab.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if shortcuts.needsAccessibility || dictation.outputs.insertIntoFocusedField {
                Label(shortcuts.accessibilityGranted ? "Accessibility access is enabled" : "Double-Command and text insertion need Accessibility access", systemImage: shortcuts.accessibilityGranted ? "checkmark.shield" : "lock.shield")
                if !shortcuts.accessibilityGranted {
                    Text("Key combinations and menu-bar recording work without this access. QVAC Radiant does not save keystrokes. Secure input can block the gesture; password fields never receive a transcript.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Allow Accessibility…") { shortcuts.requestAccessibility() }
                        Button("Open Accessibility settings") { shortcuts.openAccessibilitySettings() }
                    }
                }
            }
            if let error = shortcuts.error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button(dictation.isCapturing ? "Stop dictation" : "Try dictation") { dictation.toggle() }
                if !dictation.lastTranscript.isEmpty { Button("Copy last transcript") { dictation.copyLastTranscript() } }
                if dictation.canRetry { Button("Retry dictation") { dictation.retryLastDictation() } }
            }
            if dictation.retainedSessionURL != nil {
                Button("Show saved audio…") { dictation.revealRetainedAudio() }
            }
            Button("Open dictation recovery folder…") { dictation.openOutbox() }
            Text(dictation.status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .accessibilityIdentifier("global-dictation-settings")
        .onAppear { shortcuts.refreshPermission() }
        .onDisappear { shortcuts.setCapturingShortcut(false) }
    }

    private func outputBinding(_ keyPath: WritableKeyPath<DictationOutputPreferences, Bool>) -> Binding<Bool> {
        Binding(get: { dictation.outputs[keyPath: keyPath] }, set: { enabled in
            var updated = dictation.outputs
            updated[keyPath: keyPath] = enabled
            dictation.setOutputs(updated)
        })
    }

    private func shortcutRow(_ title: String, shortcut: GlobalShortcut, onChange: @escaping (GlobalShortcut) -> Void) -> some View {
        HStack {
            Picker(title, selection: Binding(get: { shortcut.kind }, set: { kind in var new = shortcut; new.kind = kind; onChange(new) })) {
                ForEach(GlobalShortcut.Kind.allCases) { Text($0.title).tag($0) }
            }
            if shortcut.kind == .keyCombination {
                ShortcutRecorderButton(shortcut: shortcut, onChange: onChange, onCapture: shortcuts.setCapturingShortcut)
                    .frame(width: 165, height: 28)
            }
        }
    }
}

/// Receives keys only while this explicit recorder is first responder.
/// Suspend global bindings so editing a shortcut cannot start a microphone.
private struct ShortcutRecorderButton: NSViewRepresentable {
    let shortcut: GlobalShortcut
    let onChange: (GlobalShortcut) -> Void
    let onCapture: (Bool) -> Void

    func makeNSView(context: Context) -> ShortcutCaptureButton {
        let button = ShortcutCaptureButton()
        button.bezelStyle = .rounded
        button.target = button
        button.action = #selector(ShortcutCaptureButton.beginCapture)
        return button
    }

    func updateNSView(_ view: ShortcutCaptureButton, context: Context) {
        view.shortcut = shortcut
        view.onChange = onChange
        view.onCapture = onCapture
        if !view.capturing { view.title = shortcut.label + " · Change…" }
    }

    static func dismantleNSView(_ view: ShortcutCaptureButton, coordinator: ()) { view.endCapture() }
}

private final class ShortcutCaptureButton: NSButton {
    var shortcut = GlobalShortcut()
    var onChange: ((GlobalShortcut) -> Void)?
    var onCapture: ((Bool) -> Void)?
    private(set) var capturing = false
    override var acceptsFirstResponder: Bool { true }

    @objc func beginCapture() {
        capturing = true
        onCapture?(true)
        title = "Press shortcut · Esc to stop"
        window?.makeFirstResponder(self)
    }

    func endCapture() {
        guard capturing else { return }
        capturing = false
        onCapture?(false)
        title = shortcut.label + " · Change…"
    }

    override func resignFirstResponder() -> Bool { endCapture(); return super.resignFirstResponder() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard capturing else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard capturing else { super.keyDown(with: event); return }
        if event.keyCode == 53 { endCapture(); return }
        guard !event.isARepeat else { return }
        var modifiers: ShortcutModifiers = []
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        let special: [UInt16: String] = [36: "Return", 48: "Tab", 49: "Space", 51: "Delete", 123: "←", 124: "→", 125: "↓", 126: "↑"]
        let label = special[event.keyCode] ?? event.charactersIgnoringModifiers?.uppercased() ?? "Key \(event.keyCode)"
        let value = GlobalShortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers, keyLabel: label)
        guard value.isValid else { title = "Use ⌘, ⌥, or ⌃ + key"; NSSound.beep(); return }
        endCapture()
        onChange?(value)
    }
}
