import AppKit
import AVFoundation
import Combine

@MainActor
final class DictationController: ObservableObject {
    enum Phase: Equatable { case idle, requestingPermission, starting, recording, saving }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed = "0:00"
    @Published private(set) var status = "Ready to dictate"
    @Published private(set) var processingCount = 0
    @Published private(set) var lastTranscript = ""
    @Published private(set) var lastRecordingID: String?
    @Published private(set) var failure: String?
    @Published private(set) var outputs: DictationOutputPreferences
    @Published private(set) var canRetry = false
    @Published private(set) var retainedSessionURL: URL?
    var onTranscribe: ((URL) async throws -> String)?
    var onOpenRecording: ((String) -> Void)?
    var canStart: (() -> Bool)?

    private let root: URL
    private let outboxRoot: URL
    private let defaults: UserDefaults
    private let captureInsertionTarget: @MainActor () throws -> DictationInsertionTarget
    private let recorder: any DictationCapturing
    private let requestMicrophone: @Sendable () async -> Bool
    private let writeClipboard: @MainActor (String) -> Bool
    private let sendNotification: @MainActor (String, String) -> Void
    private var captureTask: Task<Void, Never>?
    private var stopRequested = false
    private var shuttingDown = false
    private var heldShortcutOwnsCapture = false
    private struct Session {
        let id: UUID
        let outputs: DictationOutputPreferences
        let target: DictationInsertionTarget?
        let targetError: String?
        var directory: URL?
        var inserted = false
        var copied = false
    }
    private var activeSession: Session?
    private var retrySession: Session?
    private var latestProcessingID: String?
    private var clipboardDelivery = DictationClipboardDelivery()
    private var timer: Timer?
    private var startedAt: Date?

    init(
        root: URL, recorder: any DictationCapturing = DictationRecorder(),
        outputs: DictationOutputPreferences? = nil, defaults: UserDefaults = .standard,
        outboxRoot: URL = DictationOutbox.root,
        captureInsertionTarget: @escaping @MainActor () throws -> DictationInsertionTarget = DictationInsertionTarget.capture,
        requestMicrophone: @escaping @Sendable () async -> Bool = DictationController.microphonePermission,
        writeClipboard: @escaping @MainActor (String) -> Bool = DictationController.systemClipboard,
        sendNotification: @escaping @MainActor (String, String) -> Void = { notifyUser(title: $0, body: $1) }
    ) {
        self.root = root
        self.outboxRoot = outboxRoot
        self.outputs = outputs ?? .load(from: defaults)
        self.defaults = defaults
        self.captureInsertionTarget = captureInsertionTarget
        self.recorder = recorder
        self.requestMicrophone = requestMicrophone
        self.writeClipboard = writeClipboard
        self.sendNotification = sendNotification
    }

    var isCapturing: Bool { phase != .idle }
    var canStop: Bool { [.requestingPermission, .starting, .recording].contains(phase) }

    func setOutputs(_ value: DictationOutputPreferences) {
        guard value.isValid else { report("Choose at least one dictation destination."); return }
        do { try value.save(to: defaults); outputs = value; failure = nil }
        catch { report("Couldn’t save dictation destinations: \(error.localizedDescription)") }
    }

    func shortcutPressed(mode: DictationShortcutPreferences.Mode) {
        if mode == .toggle { toggle(); return }
        guard !isCapturing else { return }
        heldShortcutOwnsCapture = true
        start()
    }

    func shortcutReleased() {
        guard heldShortcutOwnsCapture else { return }
        heldShortcutOwnsCapture = false
        stop()
    }

    func toggle() { isCapturing ? stop() : start() }

    func start() {
        guard !shuttingDown, !isCapturing else { return }
        guard canStart?() ?? true else {
            report("Finish library and selected-model setup before dictation. Open QVAC Radiant → Settings to review progress.")
            return
        }
        failure = nil
        guard outputs.isValid else { report("Choose at least one dictation destination."); return }
        var target: DictationInsertionTarget?
        var targetError: String?
        if outputs.insertIntoFocusedField {
            do { target = try captureInsertionTarget() }
            catch {
                // Both destinations may still save audio. Insertion-only must
                // have a usable target before it opens the microphone.
                guard outputs.saveToTimeline || outputs.copyToClipboard else { report(error.localizedDescription); return }
                targetError = error.localizedDescription
            }
        }
        activeSession = Session(id: UUID(), outputs: outputs, target: target, targetError: targetError)
        canRetry = false
        retrySession = nil
        stopRequested = false
        phase = .requestingPermission
        status = "Checking microphone permission…"
        captureTask = Task { [weak self] in
            guard let self else { return }
            let granted = await requestMicrophone()
            guard granted else { phase = .idle; report(DictationError.microphoneDenied.localizedDescription); return }
            guard !stopRequested, !shuttingDown else { phase = .idle; status = "Ready to dictate"; return }
            guard canStart?() ?? true else {
                phase = .idle
                report("Selected-model setup changed. Finish setup before dictation.")
                return
            }
            phase = .starting
            status = "Starting microphone…"
            guard let session = activeSession else { phase = .idle; return }
            clipboardDelivery.request(session.id)
            do {
                let directory = try await recorder.start(in: session.outputs.saveToTimeline ? root : outboxRoot)
                activeSession?.directory = directory
                lastRecordingID = session.outputs.saveToTimeline ? directory.lastPathComponent : nil
                startedAt = Date()
                elapsed = "0:00"
                phase = .recording
                status = "Listening · \(session.outputs.summary)"
                if stopRequested || shuttingDown { await finishCapture() }
                else { startTimer() }
            } catch { phase = .idle; report("Couldn’t start dictation: \(error.localizedDescription)") }
        }
    }

    func stop() {
        stopRequested = true // Includes release while permission/start is pending.
        guard phase == .recording else { return }
        phase = .saving
        timer?.invalidate()
        timer = nil
        status = "Saving dictation…"
        captureTask = Task { [weak self] in await self?.finishCapture() }
    }

    func finishShutdown() async {
        shuttingDown = true
        stop()
        await captureTask?.value
    }

    func copyLastTranscript() {
        guard !lastTranscript.isEmpty else { return }
        if copy(lastTranscript) { failure = nil; status = "Last transcript copied" }
    }

    func openLastRecording() {
        if let lastRecordingID { onOpenRecording?(lastRecordingID) }
    }

    func revealRetainedAudio() {
        if let retainedSessionURL { NSWorkspace.shared.activateFileViewerSelecting([retainedSessionURL]) }
    }

    func openOutbox() {
        let directory = outboxRoot
        Task {
            do {
                try await Task.detached {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                }.value
                NSWorkspace.shared.open(directory)
            } catch { report("Couldn’t open dictation recovery: \(error.localizedDescription)") }
        }
    }

    func retryLastDictation() {
        guard !isCapturing, canRetry, let session = retrySession, canStart?() ?? true else { return }
        canRetry = false
        retrySession = nil
        failure = nil
        clipboardDelivery.request(session.id)
        transcribe(session)
    }

    func updateTranscriptionStatus(_ text: String?) {
        guard !isCapturing, processingCount > 0, let text, let latestProcessingID,
              text.contains(latestProcessingID), !text.hasPrefix("Transcript ready") else { return }
        status = text.replacingOccurrences(of: latestProcessingID, with: "dictation")
    }

    private func finishCapture() async {
        timer?.invalidate()
        timer = nil
        phase = .saving
        do {
            guard let directory = try await recorder.stop() else { phase = .idle; return }
            phase = .idle
            startedAt = nil
            guard var session = activeSession else { return }
            activeSession = nil
            session.directory = directory
            retainedSessionURL = directory
            guard !shuttingDown else { return }
            transcribe(session)
        } catch {
            // The actor retained the stopped recording. Stop retries the save.
            phase = .recording
            report("Couldn’t finish saving dictation. Audio is retained. Press Stop to retry. \(error.localizedDescription)")
        }
    }

    private func transcribe(_ captured: Session) {
        guard let directory = captured.directory, let onTranscribe else { return }
        processingCount += 1
        latestProcessingID = directory.lastPathComponent
        status = "Audio saved · waiting for transcription…"
        Task { [weak self] in
            guard let self else { return }
            var session = captured
            defer { processingCount -= 1 }
            do {
                let text = try await onTranscribe(directory).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !shuttingDown, clipboardDelivery.latestRequest == session.id else { return }
                guard !text.isEmpty else { throw DictationError.noSpeech }
                lastTranscript = text
                var problems: [String] = []
                if session.outputs.insertIntoFocusedField, !session.inserted {
                    if let target = session.target {
                        do { try target.insert(text); session.inserted = true }
                        catch { problems.append(error.localizedDescription) }
                    } else { problems.append(session.targetError ?? DictationInsertionError.noEditableTarget.localizedDescription) }
                }
                if session.outputs.copyToClipboard, !session.copied {
                    session.copied = writeClipboard(text)
                    if !session.copied { problems.append("The clipboard could not be updated. Use Copy last transcript.") }
                }
                guard problems.isEmpty else {
                    retrySession = session
                    canRetry = true
                    report(problems.joined(separator: " ") + " Audio and transcript are retained.")
                    return
                }
                failure = nil
                status = "Transcript ready · \(session.outputs.summary)"
                if !session.outputs.saveToTimeline {
                    let localRoot = outboxRoot
                    do {
                        try await Task.detached { try DictationOutbox.removeDelivered(directory, root: localRoot) }.value
                        if retainedSessionURL == directory { retainedSessionURL = nil }
                    } catch { status += " · temporary audio retained" }
                }
                sendNotification("Dictation ready", "Delivered to \(session.outputs.summary).")
            } catch {
                if !shuttingDown, clipboardDelivery.latestRequest == session.id {
                    retainedSessionURL = directory
                    retrySession = session
                    canRetry = true
                    report("\(error.localizedDescription) Audio is retained. Retry dictation or open the saved audio.")
                }
            }
        }
    }

    @discardableResult
    private func copy(_ text: String) -> Bool {
        if !writeClipboard(text) {
            report("The transcript is saved, but the clipboard could not be updated. Use Copy last transcript.")
            return false
        }
        return true
    }

    private func report(_ message: String) {
        failure = message
        status = message
        if !shuttingDown { sendNotification("Dictation needs attention", message) }
    }

    private func startTimer() {
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let startedAt = self.startedAt else { return }
                let seconds = max(0, Int(Date().timeIntervalSince(startedAt)))
                self.elapsed = String(format: "%d:%02d", seconds / 60, seconds % 60)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    nonisolated private static func microphonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }

    private static func systemClipboard(_ text: String) -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }
}
