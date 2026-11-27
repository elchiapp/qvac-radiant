import AVFoundation
import Foundation
import AppKit
import Carbon
import DropsiftShared
import SwiftUI
import Testing
@testable import dropsift

@Test func dictationPreferencesArePersistentAndRejectConflicts() throws {
    let suite = "dictation-tests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var value = DictationShortcutPreferences()
    #expect(value.dictation.label == "⌘ twice")
    #expect(value.showApp.label == "⌃⇧Space")
    #expect(value.validationError == nil)
    try value.save(to: defaults)
    #expect(DictationShortcutPreferences.load(from: defaults) == value)
    value.mode = .hold
    #expect(value.validationError != nil) // Modifier taps cannot be held.
    value.mode = .toggle
    value.dictation = value.showApp
    #expect(value.validationError != nil) // Two actions cannot claim one gesture.
    value.showAppEnabled = false
    #expect(value.validationError == nil)
    value.dictation = .init(keyCode: 2, modifiers: .shift, keyLabel: "D")
    #expect(value.validationError != nil) // Never bind ordinary typing.
    defaults.set(Data("invalid".utf8), forKey: DictationShortcutPreferences.key)
    #expect(DictationShortcutPreferences.load(from: defaults) == .init())
}

@Test @MainActor func conflictingShortcutEditPreservesPreviousBinding() throws {
    let suite = "dictation-shortcut-tests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let controller = GlobalShortcutController(defaults: defaults)
    var conflicting = controller.preferences
    conflicting.dictation = conflicting.showApp
    controller.set(conflicting)
    #expect(controller.error != nil)
    #expect(controller.preferences == .init())
    #expect(defaults.data(forKey: DictationShortcutPreferences.key) == nil)
}

@Test @MainActor func carbonShortcutDispatchDebouncesAndUnregistersWithoutKeyboardMonitoring() throws {
    // Temporary, highly specific registration. Dispatch events only to this
    // test process. No system keystroke injection, microphone or AX request.
    _ = NSApplication.shared
    var preferences = DictationShortcutPreferences()
    preferences.dictation = GlobalShortcut(keyCode: 80, modifiers: [.command, .option, .control, .shift], keyLabel: "F19")
    preferences.mode = .hold
    preferences.showAppEnabled = false
    let first = GlobalShortcutController(preferences: preferences)
    let second = GlobalShortcutController(preferences: preferences)
    defer { first.stop(); second.stop() }
    var pressed = 0, released = 0
    first.onDictationPressed = { pressed += 1 }
    first.onDictationReleased = { released += 1 }
    first.start()
    try #require(first.error == nil)
    #expect(!first.needsAccessibility)
    func dispatch(_ kind: UInt32) throws {
        var event: EventRef?
        try #require(CreateEvent(nil, OSType(kEventClassKeyboard), kind, 0, 0, &event) == noErr)
        let value = try #require(event)
        defer { ReleaseEvent(value) }
        var id = EventHotKeyID(signature: 0x52514443, id: 1)
        try #require(SetEventParameter(value, EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &id) == noErr)
        try #require(SendEventToEventTarget(value, GetApplicationEventTarget()) == noErr)
    }
    try dispatch(UInt32(kEventHotKeyPressed))
    try dispatch(UInt32(kEventHotKeyPressed))
    try dispatch(UInt32(kEventHotKeyReleased))
    try dispatch(UInt32(kEventHotKeyReleased))
    #expect(pressed == 1 && released == 1)
    second.start()
    #expect(second.error?.contains("unavailable") == true)
    first.stop()
    second.stop()
    second.start()
    #expect(second.error == nil) // The original hotkey was actually released.
}

@Test func doubleCommandRequiresTwoCleanQuickTaps() {
    var gesture = DoubleCommandGesture()
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 1) == false)
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 1.05) == false)
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 1.2) == false)
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 1.25) == true)
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 1.26) == false)
}

@Test func doubleCommandBurstDoesNotImmediatelyStopAndCanToggleAfterPause() {
    var gesture = DoubleCommandGesture()
    func tap(_ time: Double) -> Bool {
        _ = gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: time)
        return gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: time + 0.04)
    }
    #expect(!tap(1))
    #expect(tap(1.15))
    #expect(!tap(1.3))
    #expect(!tap(1.45))
    #expect(!tap(2))
    #expect(tap(2.15))
}

@Test func dictationUpgradeMigratesOnlyUntouchedShortcutDefaults() throws {
    let suite = "dictation-migration-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    try DictationShortcutPreferences.legacyDefaults.save(to: defaults)
    #expect(DictationShortcutPreferences.load(from: defaults).dictation.kind == .doubleCommand)
    var custom = DictationShortcutPreferences.legacyDefaults
    custom.dictation.keyCode = 2
    custom.dictation.keyLabel = "D"
    try custom.save(to: defaults)
    #expect(DictationShortcutPreferences.load(from: defaults) == custom)
}

@Test func dictationDestinationsPersistIndependently() throws {
    let suite = "dictation-output-tests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    for outputs in [
        DictationOutputPreferences(saveToTimeline: true, insertIntoFocusedField: false, copyToClipboard: false),
        DictationOutputPreferences(saveToTimeline: false, insertIntoFocusedField: true, copyToClipboard: false),
        DictationOutputPreferences(saveToTimeline: true, insertIntoFocusedField: true, copyToClipboard: true),
    ] {
        #expect(outputs.isValid)
        try outputs.save(to: defaults)
        #expect(DictationOutputPreferences.load(from: defaults) == outputs)
    }
    #expect(!DictationOutputPreferences(saveToTimeline: false, insertIntoFocusedField: false, copyToClipboard: false).isValid)
}

@Test func safeInsertionRejectsChangedTextOrSelectionAndValidatesUTF16Bounds() {
    let original = "Before 🧠 after"
    let range = CFRange(location: 7, length: 2)
    #expect(DictationInsertionPolicy.canInsert(originalText: original, originalRange: range,
        currentText: original, currentRange: range))
    #expect(!DictationInsertionPolicy.canInsert(originalText: original, originalRange: range,
        currentText: "Someone edited this", currentRange: range))
    #expect(!DictationInsertionPolicy.canInsert(originalText: original, originalRange: range,
        currentText: original, currentRange: CFRange(location: 0, length: 0)))
    #expect(!DictationInsertionPolicy.isValid(range: CFRange(location: -1, length: 0), text: original))
    #expect(!DictationInsertionPolicy.isValid(range: CFRange(location: Int.max, length: 0), text: original))
    #expect(!DictationInsertionPolicy.isValid(range: CFRange(location: 7, length: Int.max), text: original))
    #expect(!DictationInsertionPolicy.isValid(range: CFRange(location: 8, length: 0), text: original))
    #expect(!DictationInsertionPolicy.isValid(range: CFRange(location: 7, length: 1), text: original))
    #expect(DictationInsertionPolicy.isValid(range: CFRange(location: 9, length: 0), text: original))
}

@Test func dictationInsertionSeparatesWordsWithoutReplacingSelectionOrPunctuation() {
    #expect(DictationInsertionPolicy.textForInsertion("hello", originalText: "", range: .init(location: 0, length: 0)) == "hello")
    #expect(DictationInsertionPolicy.textForInsertion("world", originalText: "Hello", range: .init(location: 5, length: 0)) == " world")
    #expect(DictationInsertionPolicy.textForInsertion("world", originalText: "Hello!", range: .init(location: 0, length: 5)) == " world")
    #expect(DictationInsertionPolicy.textForInsertion("hello", originalText: "world", range: .init(location: 0, length: 0)) == "hello ")
    #expect(DictationInsertionPolicy.textForInsertion(", thanks", originalText: "Hello", range: .init(location: 5, length: 0)) == ", thanks")
    #expect(DictationInsertionPolicy.textForInsertion("мир", originalText: "Привет", range: .init(location: 6, length: 0)) == " мир")
    #expect(DictationInsertionPolicy.textForInsertion("世界", originalText: "你好", range: .init(location: 2, length: 0)) == "世界")
}

@Test func doubleCommandDoesNotTriggerOnTypingLongPressOrMixedModifiers() {
    var gesture = DoubleCommandGesture()
    _ = gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 1)
    gesture.reset() // Any keyDown (Cmd+C, Cmd+Tab, etc.) invalidates the gesture.
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 1.1) == false)
    _ = gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 1.2)
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 2) == false)
    _ = gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 2.1)
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 2.2) == false)
    _ = gesture.flagsChanged(keyCode: 56, commandDown: true, otherModifiers: true, at: 2.25)
    _ = gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 2.3)
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 2.4) == false)
    _ = gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 3)
    _ = gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 3.1)
    _ = gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 4)
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 4.1) == false)
}

@Test func doubleCommandRejectsSwitchingSidesAndSimultaneousCommandKeys() {
    var gesture = DoubleCommandGesture()
    _ = gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 1)
    _ = gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 1.1)
    _ = gesture.flagsChanged(keyCode: 54, commandDown: true, otherModifiers: false, at: 1.15)
    #expect(gesture.flagsChanged(keyCode: 54, commandDown: false, otherModifiers: false, at: 1.2) == false)
    _ = gesture.flagsChanged(keyCode: 54, commandDown: true, otherModifiers: false, at: 2)
    _ = gesture.flagsChanged(keyCode: 55, commandDown: true, otherModifiers: false, at: 2.01)
    #expect(gesture.flagsChanged(keyCode: 55, commandDown: false, otherModifiers: false, at: 2.1) == false)
}

@Test func shortcutKeyRepeatAndReleaseAreOneShot() {
    var state = ShortcutPressState()
    #expect(state.press() == true)
    #expect(state.press() == false)
    #expect(state.release() == true)
    #expect(state.release() == false)
    #expect(state.press() == true)
}

@Test func globalDictationErrorsStayVisibleEvenWhenCaptureCannotStart() {
    #expect(DictationHUD.shouldPresent(capturing: false, processingCount: 0, hasFailure: true))
    #expect(DictationHUD.shouldPresent(capturing: true, processingCount: 0, hasFailure: false))
    #expect(DictationHUD.shouldPresent(capturing: false, processingCount: 1, hasFailure: false))
    #expect(!DictationHUD.shouldPresent(capturing: false, processingCount: 0, hasFailure: false))
}

@Test func onlyLatestNonemptyDictationCanWriteClipboardOnce() {
    let old = UUID(), new = UUID()
    var delivery = DictationClipboardDelivery()
    #expect(delivery.take(old, text: "recovered job") == nil)
    delivery.request(old)
    delivery.request(new)
    #expect(delivery.take(old, text: "stale") == nil)
    #expect(delivery.take(new, text: " \n ") == nil)
    #expect(delivery.take(new, text: "  Latest words\n") == "Latest words")
    #expect(delivery.take(new, text: "regenerated") == nil)
}

private func temporaryDictationRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("dictation-tests-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private struct SyntheticDictationMicrophone: DictationMicrophone {
    func start(writingTo url: URL) throws {
        #expect(!Thread.isMainThread)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        buffer.floatChannelData?[0].initialize(repeating: 0, count: 16_000)
        try file.write(from: buffer)
    }
    func stop() {}
}

@Test func dictationPersistsMicrophoneOnlyAudioBeforeTranscription() async throws {
    let root = try temporaryDictationRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = DictationRecorder(mic: SyntheticDictationMicrophone())
    let dir = try await recorder.start(in: root)
    let before = try Data(contentsOf: dir.appendingPathComponent("mic.caf"))
    #expect(!before.isEmpty)
    #expect(RecordingManifest.read(from: dir)?.transcriptionTracks.map(\.speaker) == ["me"])
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".recording-active").path))
    let stopped = try await recorder.stop()
    #expect(stopped == dir)
    #expect(try Data(contentsOf: dir.appendingPathComponent("mic.caf")) == before)
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(".recording-active").path))
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".transcription-pending").path))
    #expect(RecordingManifest.read(from: dir)?.ended != nil)
    let secondStop = try await recorder.stop()
    #expect(secondStop == nil)
}

@Test func interruptedDictationRecoversDurationWithoutTouchingMeetingManifest() async throws {
    let root = try temporaryDictationRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let recorder = DictationRecorder(mic: SyntheticDictationMicrophone())
    let dir = try await recorder.start(in: root)
    let audio = try Data(contentsOf: dir.appendingPathComponent("mic.caf"))
    let meeting = root.appendingPathComponent("meeting")
    try FileManager.default.createDirectory(at: meeting, withIntermediateDirectories: true)
    let meetingBytes = Data("{\"duration_seconds\":200,\"files\":{\"system\":\"system.caf\"}}".utf8)
    try meetingBytes.write(to: meeting.appendingPathComponent("meta.json"))
    // Simulate process loss: recover a complete CAF with an unfinished manifest.
    RecordingSession.clearStaleActiveMarkers(in: root)
    #expect(RecordingManifest.read(from: dir)?.durationSeconds == 1)
    #expect(RecordingManifest.read(from: dir)?.ended != nil)
    #expect(try Data(contentsOf: dir.appendingPathComponent("mic.caf")) == audio)
    #expect(try Data(contentsOf: meeting.appendingPathComponent("meta.json")) == meetingBytes)
}

private actor DictationTestGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !opened { await withCheckedContinuation { waiters.append($0) } } }
    func open() { opened = true; for waiter in waiters { waiter.resume() }; waiters.removeAll() }
}

private actor SyntheticDictationCapture: DictationCapturing {
    var starts = 0
    var stops = 0
    let startGate: DictationTestGate?
    var failStopOnce: Bool
    var activeDirectory: URL?
    var startRoots: [URL] = []
    init(startGate: DictationTestGate? = nil, failStopOnce: Bool = false) {
        self.startGate = startGate; self.failStopOnce = failStopOnce
    }
    func start(in root: URL) async throws -> URL {
        starts += 1
        startRoots.append(root)
        await startGate?.wait()
        let directory = root.appendingPathComponent("synthetic-\(starts)")
        activeDirectory = directory
        return directory
    }
    func stop() throws -> URL? {
        stops += 1
        if failStopOnce { failStopOnce = false; throw CocoaError(.fileWriteNoPermission) }
        return activeDirectory
    }
    func counts() -> (Int, Int) { (starts, stops) }
    func roots() -> [URL] { startRoots }
}

@MainActor private func waitForDictation(_ predicate: () async -> Bool) async throws {
    for _ in 0..<200 {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw CocoaError(.executableRuntimeMismatch, userInfo: [NSLocalizedDescriptionKey: "Synthetic dictation condition timed out"])
}

@Test @MainActor func holdReleaseDuringPermissionDoesNotStartRecordingLater() async throws {
    let gate = DictationTestGate(), capture = SyntheticDictationCapture()
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-dictation"), recorder: capture,
        outputs: .init(), requestMicrophone: { await gate.wait(); return true }, writeClipboard: { _ in Issue.record("Unexpected clipboard write"); return true }, sendNotification: { _, _ in })
    controller.shortcutPressed(mode: .hold)
    controller.shortcutReleased()
    await gate.open()
    try await waitForDictation { controller.phase == .idle }
    let counts = await capture.counts()
    #expect(counts.0 == 0 && counts.1 == 0)
}

@Test @MainActor func holdReleaseDuringCloudStartStopsAsSoonAsAudioStarts() async throws {
    let gate = DictationTestGate()
    // Use one explicit gate shared with the fake recorder.
    let gatedCapture = SyntheticDictationCapture(startGate: gate)
    var clipboard: [String] = []
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-dictation"), recorder: gatedCapture,
        outputs: .init(), requestMicrophone: { true }, writeClipboard: { clipboard.append($0); return true }, sendNotification: { _, _ in })
    controller.onTranscribe = { _ in "A saved synthetic dictation" }
    controller.shortcutPressed(mode: .hold)
    try await waitForDictation { controller.phase == .starting }
    controller.shortcutReleased()
    // Main actor remains responsive while the File Provider is delayed.
    #expect(controller.phase == .starting)
    await gate.open()
    try await waitForDictation { !clipboard.isEmpty }
    let counts = await gatedCapture.counts()
    #expect(counts.0 == 1 && counts.1 == 1)
    #expect(controller.phase == .idle)
}

@Test @MainActor func holdReleaseDoesNotStopMenuStartedDictation() async throws {
    let capture = SyntheticDictationCapture()
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-dictation"), recorder: capture,
        outputs: .init(), requestMicrophone: { true }, writeClipboard: { _ in true }, sendNotification: { _, _ in })
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    controller.shortcutPressed(mode: .hold)
    controller.shortcutReleased()
    #expect(controller.phase == .recording)
    await controller.finishShutdown()
    let counts = await capture.counts()
    #expect(counts.1 == 1)
}

@Test @MainActor func dictationCanRecordAgainWhileOlderTranscriptIsPending() async throws {
    let gate = DictationTestGate(), capture = SyntheticDictationCapture()
    var clipboard: [String] = []
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-dictation"), recorder: capture,
        outputs: .init(), requestMicrophone: { true }, writeClipboard: { clipboard.append($0); return true }, sendNotification: { _, _ in })
    controller.onTranscribe = { dir in
        if dir.lastPathComponent == "synthetic-1" { await gate.wait(); return "Old text" }
        return "New text"
    }
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    controller.stop()
    try await waitForDictation { controller.phase == .idle && controller.processingCount == 1 }
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    controller.stop()
    try await waitForDictation { clipboard == ["New text"] }
    await gate.open()
    try await waitForDictation { controller.processingCount == 0 }
    #expect(clipboard == ["New text"])
    #expect(controller.lastTranscript == "New text")
}

@Test @MainActor func emptyDictationDoesNotReplaceClipboard() async throws {
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-dictation"), recorder: SyntheticDictationCapture(),
        outputs: .init(), requestMicrophone: { true }, writeClipboard: { _ in Issue.record("Empty text must not clear the clipboard"); return true }, sendNotification: { _, _ in })
    controller.onTranscribe = { _ in " \n " }
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    controller.stop()
    try await waitForDictation { controller.failure != nil }
    #expect(controller.failure?.contains("No speech") == true)
}

@Test @MainActor func deniedMicrophoneDoesNotCreateRecording() async throws {
    let capture = SyntheticDictationCapture()
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-dictation"), recorder: capture,
        outputs: .init(), requestMicrophone: { false }, writeClipboard: { _ in false }, sendNotification: { _, _ in })
    controller.start()
    try await waitForDictation { controller.failure != nil }
    let counts = await capture.counts()
    #expect(counts.0 == 0)
    #expect(controller.phase == .idle)
}

@Test @MainActor func insertionOnlyCapturesOriginalTargetBeforePermissionAndNeverUsesTimelineRoot() async throws {
    let capture = SyntheticDictationCapture()
    let root = URL(fileURLWithPath: "/private/tmp/unused-timeline")
    let outbox = URL(fileURLWithPath: "/private/tmp/unused-dictation-outbox")
    let permissionGate = DictationTestGate()
    var events: [String] = []
    var inserted: [String] = []
    let controller = DictationController(root: root, recorder: capture,
        outputs: .init(saveToTimeline: false, insertIntoFocusedField: true, copyToClipboard: false),
        outboxRoot: outbox,
        captureInsertionTarget: {
            events.append("target captured")
            return DictationInsertionTarget { inserted.append($0) }
        },
        requestMicrophone: { await permissionGate.wait(); return true },
        writeClipboard: { _ in Issue.record("Insertion-only must not touch clipboard"); return true },
        sendNotification: { _, _ in })
    controller.onTranscribe = { directory in
        #expect(directory.deletingLastPathComponent().standardizedFileURL.path == outbox.standardizedFileURL.path)
        return "Synthetic target phrase"
    }
    controller.shortcutPressed(mode: .toggle)
    #expect(events == ["target captured"])
    #expect(controller.phase == .requestingPermission)
    await permissionGate.open()
    try await waitForDictation { controller.phase == .recording }
    controller.shortcutPressed(mode: .toggle)
    try await waitForDictation { inserted == ["Synthetic target phrase"] && controller.processingCount == 0 }
    #expect(await capture.roots() == [outbox])
    #expect(controller.lastRecordingID == nil)
    #expect(controller.failure == nil)
}

@Test @MainActor func insertionOnlyWithoutPermissionDoesNotStartMicrophone() async throws {
    let capture = SyntheticDictationCapture()
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-timeline"), recorder: capture,
        outputs: .init(saveToTimeline: false, insertIntoFocusedField: true, copyToClipboard: false),
        captureInsertionTarget: { throw DictationInsertionError.permission },
        requestMicrophone: { Issue.record("Permission must precede capture"); return true },
        sendNotification: { _, _ in })
    controller.start()
    #expect(controller.phase == .idle)
    #expect(controller.failure?.contains("Accessibility") == true)
    #expect(await capture.counts().0 == 0)
}

@Test @MainActor func dictationRechecksReadinessAfterPermissionBeforeOpeningCapture() async throws {
    let capture = SyntheticDictationCapture(), gate = DictationTestGate()
    var ready = true
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-timeline"), recorder: capture,
        outputs: .init(), requestMicrophone: { await gate.wait(); return true },
        writeClipboard: { _ in Issue.record("Unready dictation must not write clipboard"); return false },
        sendNotification: { _, _ in })
    controller.canStart = { ready }
    controller.start()
    ready = false
    await gate.open()
    try await waitForDictation { controller.phase == .idle && controller.failure != nil }
    #expect(await capture.counts().0 == 0)
    #expect(controller.failure?.contains("Selected-model setup changed") == true)
}

@Test @MainActor func activeDictationUsesDestinationSnapshotAndRejectsUnrelatedTarget() async throws {
    let capture = SyntheticDictationCapture()
    let suite = "dictation-snapshot-tests-\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let root = URL(fileURLWithPath: "/private/tmp/unused-timeline")
    var clipboard: [String] = []
    var targetChanged = false
    var inserted: [String] = []
    let controller = DictationController(root: root, recorder: capture,
        outputs: .init(saveToTimeline: true, insertIntoFocusedField: true, copyToClipboard: true), defaults: defaults,
        captureInsertionTarget: {
            DictationInsertionTarget { text in
                if targetChanged { throw DictationInsertionError.targetChanged }
                inserted.append(text)
            }
        }, requestMicrophone: { true }, writeClipboard: { clipboard.append($0); return true },
        sendNotification: { _, _ in })
    controller.onTranscribe = { _ in "Saved words" }
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    controller.setOutputs(.init(saveToTimeline: false, insertIntoFocusedField: false, copyToClipboard: true))
    targetChanged = true
    controller.stop()
    try await waitForDictation { controller.processingCount == 0 && controller.canRetry }
    #expect(clipboard == ["Saved words"])
    #expect(inserted.isEmpty)
    #expect(controller.lastRecordingID == "synthetic-1")
    #expect(controller.failure?.contains("original text field") == true)
    #expect(await capture.roots() == [root])
}

@Test @MainActor func partialDeliveryRetryDoesNotInsertTwice() async throws {
    var insertions: [String] = []
    var clipboardAttempts = 0
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-timeline"), recorder: SyntheticDictationCapture(),
        outputs: .init(saveToTimeline: false, insertIntoFocusedField: true, copyToClipboard: true),
        captureInsertionTarget: { DictationInsertionTarget { insertions.append($0) } },
        requestMicrophone: { true }, writeClipboard: { _ in clipboardAttempts += 1; return clipboardAttempts > 1 },
        sendNotification: { _, _ in })
    controller.onTranscribe = { _ in "Exactly once" }
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    controller.stop()
    try await waitForDictation { controller.canRetry && controller.processingCount == 0 }
    #expect(insertions == ["Exactly once"])
    controller.retryLastDictation()
    try await waitForDictation { controller.processingCount == 0 }
    #expect(insertions == ["Exactly once"])
    #expect(clipboardAttempts == 2)
    #expect(controller.failure == nil)
}

@Test func deliveredOutboxCleanupCannotRemoveTimelineOrUnownedFolder() throws {
    let root = try temporaryDictationRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let outbox = root.appendingPathComponent("outbox")
    let timeline = root.appendingPathComponent("timeline")
    let owned = outbox.appendingPathComponent("2026-dictation-owned")
    let unowned = outbox.appendingPathComponent("unowned")
    for directory in [owned, unowned, timeline] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("retained audio".utf8).write(to: directory.appendingPathComponent("mic.caf"))
    }
    try Data().write(to: owned.appendingPathComponent(".dictation"))
    try DictationOutbox.removeDelivered(timeline, root: outbox)
    try DictationOutbox.removeDelivered(unowned, root: outbox)
    #expect(FileManager.default.fileExists(atPath: timeline.path))
    #expect(FileManager.default.fileExists(atPath: unowned.path))
    try DictationOutbox.removeDelivered(owned, root: outbox)
    #expect(!FileManager.default.fileExists(atPath: owned.path))
}

@Test @MainActor func insertionOnlyFailureRetainsRealAudioOutsideTimelineUntilSuccessfulRetry() async throws {
    let root = try temporaryDictationRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let timeline = root.appendingPathComponent("timeline"), outbox = root.appendingPathComponent("outbox")
    var attempts = 0
    var inserted: [String] = []
    let controller = DictationController(root: timeline, recorder: DictationRecorder(mic: SyntheticDictationMicrophone()),
        outputs: .init(saveToTimeline: false, insertIntoFocusedField: true, copyToClipboard: false), outboxRoot: outbox,
        captureInsertionTarget: { DictationInsertionTarget { inserted.append($0) } },
        requestMicrophone: { true },
        writeClipboard: { _ in Issue.record("Insertion-only must not write clipboard"); return false },
        sendNotification: { _, _ in })
    controller.onTranscribe = { _ in
        attempts += 1
        if attempts == 1 { throw DictationError.transcriptionFailed }
        return "Recovered synthetic audio"
    }
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    controller.stop()
    try await waitForDictation { controller.canRetry && controller.processingCount == 0 }
    let retained = try #require(controller.retainedSessionURL)
    #expect(DictationOutbox.contains(retained, root: outbox))
    #expect(!FileManager.default.fileExists(atPath: timeline.path))
    #expect(try Data(contentsOf: retained.appendingPathComponent("mic.caf")).count > 100)
    #expect(RecordingManifest.read(from: retained)?.ended != nil)
    controller.retryLastDictation()
    try await waitForDictation { controller.processingCount == 0 }
    #expect(inserted == ["Recovered synthetic audio"])
    #expect(!FileManager.default.fileExists(atPath: retained.path))
    #expect(!FileManager.default.fileExists(atPath: timeline.path))
}

@Test @MainActor func dictationSaveFailureCanRetryWithoutLosingCapture() async throws {
    let capture = SyntheticDictationCapture(failStopOnce: true)
    var clipboard = ""
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-dictation"), recorder: capture,
        outputs: .init(), requestMicrophone: { true }, writeClipboard: { clipboard = $0; return true }, sendNotification: { _, _ in })
    controller.onTranscribe = { _ in "Recovered save" }
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    controller.stop()
    try await waitForDictation { controller.failure != nil }
    #expect(controller.phase == .recording)
    controller.stop()
    try await waitForDictation { clipboard == "Recovered save" }
    let counts = await capture.counts()
    #expect(counts.0 == 1 && counts.1 == 2)
}

@Test @MainActor func quitFinalizesAudioWithoutStartingInferenceOrCopying() async throws {
    let capture = SyntheticDictationCapture()
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-dictation"), recorder: capture,
        outputs: .init(), requestMicrophone: { true }, writeClipboard: { _ in Issue.record("Unexpected quit clipboard write"); return true }, sendNotification: { _, _ in })
    controller.onTranscribe = { _ in Issue.record("Inference must not start during quit"); return "" }
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    await controller.finishShutdown()
    let counts = await capture.counts()
    #expect(counts.1 == 1)
    #expect(controller.phase == .idle)
}

@MainActor private final class DictationTestClipboard {
    var allowed = false
    var copied: [String] = []
    func write(_ text: String) -> Bool {
        if allowed { copied.append(text) }
        return allowed
    }
}

@Test @MainActor func clipboardWriteFailureOffersSavedTextForManualRetry() async throws {
    let clipboard = DictationTestClipboard()
    let controller = DictationController(root: URL(fileURLWithPath: "/private/tmp/unused-dictation"), recorder: SyntheticDictationCapture(),
        outputs: .init(), requestMicrophone: { true }, writeClipboard: { clipboard.write($0) }, sendNotification: { _, _ in })
    controller.onTranscribe = { _ in "Saved transcript" }
    controller.start()
    try await waitForDictation { controller.phase == .recording }
    controller.stop()
    try await waitForDictation { controller.failure != nil }
    #expect(controller.lastTranscript == "Saved transcript")
    #expect(controller.status.contains("clipboard could not"))
    clipboard.allowed = true
    controller.copyLastTranscript()
    #expect(clipboard.copied == ["Saved transcript"])
    #expect(controller.failure == nil)
}

@Test("Render dictation controls without microphone, shortcuts or user data", .enabled(if: ProcessInfo.processInfo.environment["DROPSIFT_DICTATION_PREVIEW"] != nil))
@MainActor func renderDictationControlsInBothThemes() async throws {
    let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["DROPSIFT_DICTATION_PREVIEW"]))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let dictation = DictationController(root: root, recorder: SyntheticDictationCapture(),
        requestMicrophone: { true }, writeClipboard: { _ in Issue.record("Render must not copy"); return false }, sendNotification: { _, _ in })
    let shortcuts = GlobalShortcutController(preferences: .init())
    for (name, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
        let view = DictationSettingsView(shortcuts: shortcuts, dictation: dictation)
            .padding(24).frame(width: 760, height: 680, alignment: .topLeading)
            .background(AppPalette.canvas).tint(AppPalette.accent).environment(\.colorScheme, scheme)
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        hosting.frame = NSRect(x: 0, y: 0, width: 760, height: 680)
        hosting.layoutSubtreeIfNeeded()
        let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("dictation-settings-\(name).png"))
    }
    // Exercise the real recording HUD with a fake capture, not an open microphone.
    dictation.start()
    try await waitForDictation { dictation.phase == .recording }
    let hosting = NSHostingView(rootView: DictationHUDView(dictation: dictation))
    hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 110)
    hosting.layoutSubtreeIfNeeded()
    let bitmap = try #require(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
    hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
    try #require(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("dictation-recording-hud.png"))
    await dictation.finishShutdown()
}

private actor SyntheticDictationSpeech: TranscriptionEngine {
    nonisolated let name = "synthetic-dictation"
    nonisolated let model = "no-model"
    private(set) var calls = 0
    func prepare() {}
    func release() {}
    func transcribe(_ audio: URL) throws -> [TranscriptSegment] {
        calls += 1
        if audio.deletingLastPathComponent().lastPathComponent == "failure" { throw DictationError.transcriptionFailed }
        return [.init(start: 0, end: 1, text: "Synthetic recognized words")]
    }
}

private func dictationFixture(in root: URL, name: String) throws -> URL {
    let dir = root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try DictationRecorder.manifest(started: Date(), ended: Date(), duration: 1).write(to: dir)
    try Data("synthetic-audio-bytes".utf8).write(to: dir.appendingPathComponent("mic.caf"))
    try Data().write(to: dir.appendingPathComponent(".dictation"))
    return dir
}

@Test func explicitDictationUsesSelectedBackendEvenWithAutomaticTranscriptionDisabled() async throws {
    let root = try temporaryDictationRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = try dictationFixture(in: root, name: "dictation")
    let audioBefore = try Data(contentsOf: dir.appendingPathComponent("mic.caf"))
    let engine = SyntheticDictationSpeech()
    let coordinator = TranscriptionCoordinator(engineFactory: { backend in
        #expect(backend == .qvac)
        return engine
    }, automaticTranscriptionOverride: false, sendsNotifications: false, runsConfiguredHooks: false)
    await coordinator.configureBackend(.qvac)
    let document = try await coordinator.transcribeDictation(dir)
    #expect(document.segments.map(\.text) == ["Synthetic recognized words"])
    #expect(document.segments.map(\.speaker) == ["me"])
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.md").path))
    #expect(try Data(contentsOf: dir.appendingPathComponent("mic.caf")) == audioBefore)
}

@Test func dictationTranscriptionFailureDoesNotWriteEmptySuccessOrBlockNextJob() async throws {
    let root = try temporaryDictationRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let failed = try dictationFixture(in: root, name: "failure")
    let next = try dictationFixture(in: root, name: "next")
    let engine = SyntheticDictationSpeech()
    let coordinator = TranscriptionCoordinator(engineFactory: { _ in engine },
        sendsNotifications: false, runsConfiguredHooks: false)
    await #expect(throws: DictationError.self) { try await coordinator.transcribeDictation(failed) }
    #expect(!FileManager.default.fileExists(atPath: failed.appendingPathComponent("transcript.json").path))
    #expect(FileManager.default.fileExists(atPath: failed.appendingPathComponent("mic.caf").path))
    let document = try await coordinator.transcribeDictation(next)
    #expect(document.segments.count == 1)
}

@Test @MainActor func savedDictationRecoversWhenAutomaticMeetingTranscriptionIsDisabled() async throws {
    let root = try temporaryDictationRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dictation = try dictationFixture(in: root, name: "dictation")
    let meeting = try dictationFixture(in: root, name: "meeting")
    try FileManager.default.removeItem(at: meeting.appendingPathComponent(".dictation"))
    let engine = SyntheticDictationSpeech()
    let coordinator = TranscriptionCoordinator(engineFactory: { _ in engine },
        automaticTranscriptionOverride: false, sendsNotifications: false, runsConfiguredHooks: false)
    let resumed = await coordinator.resumePending(root: root)
    #expect(resumed)
    try await waitForDictation { FileManager.default.fileExists(atPath: dictation.appendingPathComponent("transcript.json").path) }
    #expect(!FileManager.default.fileExists(atPath: meeting.appendingPathComponent("transcript.json").path))
}

@Test @MainActor func watcherFinishedDictationIsNotTranscribedTwice() async throws {
    let root = try temporaryDictationRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = try dictationFixture(in: root, name: "short-dictation")
    let engine = SyntheticDictationSpeech()
    let coordinator = TranscriptionCoordinator(engineFactory: { _ in engine },
        sendsNotifications: false, runsConfiguredHooks: false)
    await coordinator.enqueue(dir)
    try await waitForDictation {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path)
            && !FileManager.default.fileExists(atPath: dir.appendingPathComponent(".transcription-pending").path)
    }
    let document = try await coordinator.transcribeDictation(dir)
    #expect(document.segments.count == 1)
    let calls = await engine.calls
    #expect(calls == 1)
}
