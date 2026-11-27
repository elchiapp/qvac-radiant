import AppKit
import ArgumentParser
@preconcurrency import ApplicationServices
import AVFoundation
import Foundation

/// Explicit QA command. Uses only a supplied nonprivate audio fixture and a
/// separate synthetic text-target process. Never starts a microphone or reads
/// a library/config. Missing OS permissions are reported, never requested.
struct DictationQACheck: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "verify-dictation-ui",
        abstract: "Verify global dictation against an isolated synthetic text target.")
    @Option var output: String
    @Option var audio: String = ""
    @Option var role: String = "driver"

    func run() throws {
        guard output.hasPrefix("/"), ["driver", "target"].contains(role) else {
            throw ValidationError("Use an absolute isolated output path and driver/target role.")
        }
        try MainActor.assumeIsolated {
            let directory = URL(fileURLWithPath: output, isDirectory: true)
            if role == "target" {
                let target = DictationQATextTarget(root: directory)
                try withExtendedLifetime(target) { try target.run() }
                return
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var evidence: [String: Any] = [
                "startedAt": ISO8601DateFormatter().string(from: Date()),
                "bundleID": Bundle.main.bundleIdentifier ?? "unbundled",
                "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "development",
                "fixtureAudio": audio, "microphone": "synthetic fixture only",
                "transcription": "injected synthetic result; production ASR is tested separately",
                "accessibility": AXIsProcessTrusted(), "postEventAccess": CGPreflightPostEventAccess(),
                "footage": "native target snapshots; no continuous video",
            ]
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            let desktopLocked = session?["CGSSessionScreenIsLocked"] as? Bool == true
            evidence["desktopLocked"] = desktopLocked
            func write() throws {
                try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
                    .write(to: directory.appendingPathComponent("dictation-ui.json"), options: .atomic)
            }
            guard !desktopLocked, AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
                evidence["state"] = "blocked-permission"
                evidence["reason"] = desktopLocked
                    ? "The remote desktop is locked. No UI events or permission prompts were sent."
                    : "Accessibility and synthetic event-posting permissions are required. No prompt or bypass was attempted."
                try write()
                return
            }
            guard audio.hasPrefix("/"), FileManager.default.fileExists(atPath: audio) else {
                throw ValidationError("Provide an existing nonprivate audio fixture with --audio.")
            }
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
            Task { @MainActor in
                do {
                    evidence["cases"] = try await Self.exercise(root: directory, audio: URL(fileURLWithPath: audio))
                    evidence["state"] = "passed-with-footage-gap"
                } catch {
                    evidence["state"] = "needs-double-check"
                    evidence["error"] = error.localizedDescription
                }
                evidence["finishedAt"] = ISO8601DateFormatter().string(from: Date())
                try? write()
                app.stop(nil)
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                    modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    app.postEvent(event, atStart: false)
                }
            }
            app.run()
        }
    }

    @MainActor private static func exercise(root: URL, audio: URL) async throws -> [[String: Any]] {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        let process = Process()
        process.executableURL = executable
        process.arguments = ["verify-dictation-ui", "--role", "target", "--output", root.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let target = DictationQATargetBridge(root: root, pid: process.processIdentifier)
        try await target.waitForState { $0["ready"] as? Bool == true && $0["pid"] as? Int32 == process.processIdentifier }
        try await target.command("reset")
        var results: [[String: Any]] = []
        let clipboard = NSPasteboard(name: .init("com.elchiapp.dropsift.dictation-qa.\(UUID())"))
        defer { clipboard.releaseGlobally() }
        let suite = "dictation-ui-qa-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = DictationQATextTarget.initialText
        let phrase = " SYNTHETIC DICTATION"
        let expected = "KEEP SELECTED" + phrase + " text."

        for (name, outputs) in [
            ("timeline-only", DictationOutputPreferences(saveToTimeline: true, insertIntoFocusedField: false, copyToClipboard: false)),
            ("insertion-only", DictationOutputPreferences(saveToTimeline: false, insertIntoFocusedField: true, copyToClipboard: false)),
            ("both-and-clipboard", DictationOutputPreferences(saveToTimeline: true, insertIntoFocusedField: true, copyToClipboard: true)),
        ] {
            let caseRoot = root.appendingPathComponent(name)
            let timeline = caseRoot.appendingPathComponent("timeline")
            let outbox = caseRoot.appendingPathComponent("outbox")
            try await target.command("reset")
            clipboard.clearContents()
            _ = clipboard.setString("UNRELATED NAMED CLIPBOARD", forType: .string)
            let controller = DictationController(root: timeline,
                recorder: DictationRecorder(mic: DictationQAFixtureMicrophone(audio: audio)), outputs: outputs,
                defaults: defaults, outboxRoot: outbox, requestMicrophone: { true },
                writeClipboard: { clipboard.clearContents(); return clipboard.setString($0, forType: .string) },
                sendNotification: { _, _ in })
            controller.canStart = { true }
            controller.onTranscribe = { directory in
                // Check actual save invariants before returning a fixture result.
                guard RecordingManifest.read(from: directory)?.ended != nil,
                      FileManager.default.fileExists(atPath: directory.appendingPathComponent("mic.caf").path),
                      !FileManager.default.fileExists(atPath: directory.appendingPathComponent(".recording-active").path) else {
                    throw ValidationError("Dictation was not safely finalized before transcription.")
                }
                try Data(phrase.utf8).write(to: directory.appendingPathComponent("synthetic-transcript.txt"))
                return phrase
            }
            var preferences = DictationShortcutPreferences()
            preferences.showAppEnabled = false
            let shortcuts = GlobalShortcutController(preferences: preferences, defaults: defaults)
            shortcuts.onDictationPressed = { controller.shortcutPressed(mode: .toggle) }
            shortcuts.start()
            defer { shortcuts.stop() }
            // A real Command+A chord must not arm a modifier-only gesture.
            try await target.commandChord()
            guard !controller.isCapturing else { throw ValidationError("Command+A started recording") }
            try await target.command("reset")
            try await target.doubleCommand()
            try await wait { controller.phase == .recording }
            // Two extra taps in the same burst must not immediately stop.
            try await target.doubleCommand()
            guard controller.phase == .recording else { throw ValidationError("Repeated tap burst stopped recording") }
            try await Task.sleep(for: .milliseconds(750))
            try await target.doubleCommand()
            try await wait { controller.phase == .idle && controller.processingCount == 0 }
            guard controller.failure == nil else { throw ValidationError(controller.failure!) }
            try await Task.sleep(for: .milliseconds(150))
            let state = try target.read()
            guard state["first"] as? String == (outputs.insertIntoFocusedField ? expected : initial),
                  state["second"] as? String == DictationQATextTarget.otherText,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == process.processIdentifier else {
                throw ValidationError("Target text or foreground application changed unexpectedly")
            }
            guard clipboard.string(forType: .string) == (outputs.copyToClipboard ? phrase.trimmingCharacters(in: .whitespaces) : "UNRELATED NAMED CLIPBOARD") else {
                throw ValidationError("Independent clipboard destination failed")
            }
            if !outputs.saveToTimeline {
                let pending = (try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)) ?? []
                guard pending.isEmpty, !FileManager.default.fileExists(atPath: timeline.path) else {
                    throw ValidationError("Delivered insertion-only audio was retained or leaked into Timeline")
                }
            }
            try await target.command("snapshot-\(name)")
            results.append(["name": name, "passed": true, "foregroundPreserved": true,
                "selectionPreserved": true, "shortcut": "doubleCommand", "outputs": outputs.summary,
                "targetSnapshot": "\(name).png"])
            await controller.finishShutdown()
            shortcuts.stop()
            try await Task.sleep(for: .milliseconds(750))
        }

        // Changing focus during transcription must never write into the new field.
        try await target.command("reset")
        let safeTarget = try DictationInsertionTarget.capture()
        try await target.command("other")
        var rejected = false
        do { try safeTarget.insert(phrase) }
        catch DictationInsertionError.targetChanged { rejected = true }
        guard rejected else { throw ValidationError("Changed target was not rejected") }
        let untouched = try target.read()
        guard untouched["first"] as? String == initial,
              untouched["second"] as? String == DictationQATextTarget.otherText else {
            throw ValidationError("Changed-target rejection modified text")
        }
        results.append(["name": "changed-target", "passed": true, "unrelatedTextUntouched": true])
        return results
    }

    @MainActor private static func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<150 { if predicate() { return }; try await Task.sleep(for: .milliseconds(40)) }
        throw ValidationError("Timed out waiting for dictation UI state")
    }
}

private struct DictationQAFixtureMicrophone: DictationMicrophone {
    let audio: URL
    func start(writingTo url: URL) throws {
        let source = try AVAudioFile(forReading: audio)
        let output = try AVAudioFile(forWriting: url, settings: source.processingFormat.settings)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 16_384) else {
            throw ValidationError("Cannot read synthetic audio fixture")
        }
        while source.framePosition < source.length { try source.read(into: buffer); try output.write(from: buffer) }
    }
    func stop() {}
}

@MainActor private struct DictationQATargetBridge {
    let root: URL
    let pid: pid_t
    func read() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("target-state.json"))) as? [String: Any] ?? [:]
    }
    func waitForState(_ check: ([String: Any]) -> Bool) async throws {
        for _ in 0..<100 {
            if let state = try? read(), check(state) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ValidationError("Synthetic text target did not become ready; desktop may be locked")
    }
    func command(_ action: String) async throws {
        let nonce = UUID().uuidString
        try JSONSerialization.data(withJSONObject: ["nonce": nonce, "action": action])
            .write(to: root.appendingPathComponent("target-command.json"), options: .atomic)
        try await waitForState { $0["nonce"] as? String == nonce }
    }
    func post(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, modifier: Bool = false) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw ValidationError("Synthetic target is not frontmost. No event was sent.")
        }
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else {
            throw ValidationError("Cannot construct synthetic keyboard event")
        }
        if modifier { event.type = .flagsChanged }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }
    func commandTap() async throws {
        try post(55, down: true, flags: .maskCommand, modifier: true)
        try await Task.sleep(for: .milliseconds(35))
        try post(55, down: false, flags: [], modifier: true)
        try await Task.sleep(for: .milliseconds(50))
    }
    func doubleCommand() async throws { try await commandTap(); try await commandTap() }
    func commandChord() async throws {
        try post(55, down: true, flags: .maskCommand, modifier: true)
        try post(0, down: true, flags: .maskCommand)
        try post(0, down: false, flags: .maskCommand)
        try post(55, down: false, flags: [], modifier: true)
        try await Task.sleep(for: .milliseconds(100))
    }
}

@MainActor private final class DictationQATextTarget {
    static let initialText = "KEEP SELECTED text."
    static let otherText = "UNRELATED FIELD MUST STAY INTACT"
    let root: URL
    let first = NSTextView(frame: NSRect(x: 20, y: 145, width: 650, height: 100))
    let second = NSTextView(frame: NSRect(x: 20, y: 20, width: 650, height: 100))
    var nonce = ""
    var window: NSWindow?
    var timer: Timer?
    init(root: URL) { self.root = root }

    func run() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 690, height: 275),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Radiant QA · Synthetic external text target"
        window.isReleasedWhenClosed = false
        for view in [first, second] {
            view.isRichText = false
            view.font = .systemFont(ofSize: 20)
            view.setAccessibilityLabel(view === first ? "Original dictation target" : "Unrelated text field")
            window.contentView?.addSubview(view)
        }
        self.window = window
        reset()
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
        app.run()
    }
    private func reset() {
        first.string = Self.initialText
        second.string = Self.otherText
        window?.makeFirstResponder(first)
        first.setSelectedRange(NSRange(location: 5, length: 8))
    }
    private func tick() {
        if let data = try? Data(contentsOf: root.appendingPathComponent("target-command.json")),
           let command = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           let next = command["nonce"], next != nonce {
            nonce = next
            if command["action"] == "reset" { reset(); NSApplication.shared.activate(ignoringOtherApps: true) }
            if command["action"] == "other" { window?.makeFirstResponder(second) }
            if let action = command["action"], action.hasPrefix("snapshot-") {
                let name = String(action.dropFirst("snapshot-".count))
                if let view = window?.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    try? bitmap.representation(using: .png, properties: [:])?.write(to: root.appendingPathComponent(name + ".png"))
                }
            }
        }
        let state: [String: Any] = ["ready": true, "nonce": nonce, "first": first.string, "second": second.string,
            "active": NSApplication.shared.isActive, "pid": ProcessInfo.processInfo.processIdentifier]
        try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys])
            .write(to: root.appendingPathComponent("target-state.json"), options: .atomic)
    }
}
