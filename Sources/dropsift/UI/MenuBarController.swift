import AppKit
import QuartzCore

/// Persistent capture controls, including dictation from another application.
@MainActor
final class MenuBarController {
    private let statusItem: NSStatusItem
    private let stateLabel: NSMenuItem
    private let transcriptionLabel: NSMenuItem
    private let toggleItem: NSMenuItem
    private let dictationItem: NSMenuItem
    private let dictationLabel: NSMenuItem
    private let copyDictationItem: NSMenuItem
    private var meetingRecording = false
    private var dictationRecording = false
    private var workspaceReady = false
    private var recordingPulseTimer: Timer?
    private var pulseDimmed = false

    var onShow: (() -> Void)?
    var onToggle: (() -> Void)?
    var onOpenFolder: (() -> Void)?
    var onQuit: (() -> Void)?
    var onDictate: (() -> Void)?
    var onCopyDictation: (() -> Void)?
    var onSettings: (() -> Void)?

    init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        menu.autoenablesItems = false

        let show = NSMenuItem(
            title: "Open QVAC Radiant",
            action: #selector(showClicked),
            keyEquivalent: ""
        )
        menu.addItem(show)
        menu.addItem(.separator())

        dictationItem = NSMenuItem(title: "Start dictation", action: #selector(dictationClicked), keyEquivalent: "")
        menu.addItem(dictationItem)
        dictationLabel = NSMenuItem(title: "Ready to dictate", action: nil, keyEquivalent: "")
        dictationLabel.isEnabled = false
        menu.addItem(dictationLabel)
        copyDictationItem = NSMenuItem(title: "Copy last dictation transcript", action: #selector(copyDictationClicked), keyEquivalent: "")
        copyDictationItem.isEnabled = false
        menu.addItem(copyDictationItem)
        let settings = NSMenuItem(title: "Dictation & shortcut settings…", action: #selector(settingsClicked), keyEquivalent: "")
        menu.addItem(settings)
        menu.addItem(.separator())

        stateLabel = NSMenuItem(title: "idle", action: nil, keyEquivalent: "")
        stateLabel.isEnabled = false
        menu.addItem(stateLabel)

        transcriptionLabel = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        transcriptionLabel.isEnabled = false
        transcriptionLabel.isHidden = true
        menu.addItem(transcriptionLabel)

        menu.addItem(.separator())

        toggleItem = NSMenuItem(
            title: "Start recording",
            action: #selector(toggleClicked),
            keyEquivalent: "r"
        )
        menu.addItem(toggleItem)

        let openFolder = NSMenuItem(
            title: "Open recordings folder",
            action: #selector(openFolderClicked),
            keyEquivalent: "o"
        )
        menu.addItem(openFolder)

        menu.addItem(.separator())

        let quit = NSMenuItem(
            title: "Quit QVAC Radiant",
            action: #selector(quitClicked),
            keyEquivalent: "q"
        )
        menu.addItem(quit)

        for item in [show, toggleItem, openFolder, quit, dictationItem, copyDictationItem, settings] {
            item.target = self
        }

        statusItem.menu = menu

        if let button = statusItem.button {
            let image = Self.siftImage()
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageLeft
        }
    }

    /// Reflect recording state in the icon tint and menu item titles. The
    /// menu bar shows only the Dropsift mark (red while recording); the elapsed
    /// counter lives in the menu's state label. Call once a second while
    /// recording.
    func update(recording: Bool, elapsed: String?) {
        meetingRecording = recording
        stateLabel.title = recording ? "● recording · \(elapsed ?? "0:00")" : "idle"
        toggleItem.title = recording ? "Stop recording" : "Start recording"
        toggleItem.isEnabled = recording || workspaceReady
        updateIcon()
    }

    func updateDictation(_ dictation: DictationController, shortcuts: GlobalShortcutController) {
        dictationRecording = dictation.isCapturing
        let hint = shortcuts.preferences.dictationEnabled ? " · \(shortcuts.preferences.dictation.label)" : ""
        dictationItem.title = (dictation.isCapturing ? "Stop dictation" : "Start dictation") + hint
        dictationItem.isEnabled = (workspaceReady || dictation.isCapturing) && dictation.phase != .saving
        dictationLabel.title = dictation.isCapturing ? "● Dictating · \(dictation.elapsed)"
            : workspaceReady ? dictation.status : "Finish selected-model setup · Open QVAC Radiant"
        dictationLabel.toolTip = dictation.status
        copyDictationItem.isEnabled = workspaceReady && !dictation.lastTranscript.isEmpty
        updateIcon()
    }

    func updateWorkspaceReady(_ ready: Bool, dictation: DictationController, shortcuts: GlobalShortcutController) {
        workspaceReady = ready
        toggleItem.isEnabled = ready || meetingRecording
        updateDictation(dictation, shortcuts: shortcuts)
    }

    private func updateIcon() {
        let active = meetingRecording || dictationRecording
        let image = dictationRecording
            ? NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Dictation is active")
            : Self.siftImage()
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.toolTip = dictationRecording ? "QVAC Radiant · Dictation active"
            : meetingRecording ? "QVAC Radiant · Meeting recording" : "QVAC Radiant · Dictation & recordings"
        statusItem.button?.contentTintColor = active ? .systemRed : nil
        active ? startRecordingPulse() : stopRecordingPulse()
    }

    /// Show transcription progress/failure as a second status line in the
    /// menu; nil hides it. Independent of recording state — a new recording
    /// can run while the last one transcribes.
    func updateTranscription(_ text: String?) {
        transcriptionLabel.title = text ?? ""
        transcriptionLabel.isHidden = text == nil
    }

    // Inlined funnel-to-point SVG. Keeping it in source means the executable
    // has no separate resource bundle to install alongside it — true
    // single-binary.
    private static let siftSVG = """
    <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" \
    viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" \
    stroke-linecap="round" stroke-linejoin="round">\
    <path d="M3 4h18l-7 8v4l-4 2v-6z"/>\
    <circle cx="12" cy="21" r="1.5"/>\
    </svg>
    """

    private static func siftImage() -> NSImage? {
        guard let data = siftSVG.data(using: .utf8),
              let image = NSImage(data: data)
        else { return nil }
        // Menu-bar status icons are nominally 18pt tall; size the SVG to match.
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    private func startRecordingPulse() {
        guard recordingPulseTimer == nil else { return }
        pulseDimmed = false

        let timer = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let button = self.statusItem.button else { return }
                self.pulseDimmed.toggle()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.38
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    button.animator().alphaValue = self.pulseDimmed ? 0.5 : 1
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingPulseTimer = timer
    }

    private func stopRecordingPulse() {
        recordingPulseTimer?.invalidate()
        recordingPulseTimer = nil
        pulseDimmed = false
        statusItem.button?.alphaValue = 1
    }

    @objc private func showClicked() { onShow?() }
    @objc private func toggleClicked() { onToggle?() }
    @objc private func openFolderClicked() { onOpenFolder?() }
    @objc private func quitClicked() { onQuit?() }
    @objc private func dictationClicked() { onDictate?() }
    @objc private func copyDictationClicked() { onCopyDictation?() }
    @objc private func settingsClicked() { onSettings?() }
}
