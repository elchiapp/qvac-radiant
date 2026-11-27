import AppKit
import DropsiftShared
import SwiftUI
import Testing
import Vision
@testable import dropsift

private final class WorkspacePreferences {
    let name = "radiant-workspace-tests-\(UUID())"
    let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: name)! }
    deinit { defaults.removePersistentDomain(forName: name) }
}

@Test @MainActor func injectedWorkspacePreferencesKeepModelAndShortcutSelectionsIsolated() async throws {
    let first = WorkspacePreferences()
    let second = WorkspacePreferences()
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-preferences-\(UUID())")
    defer { try? FileManager.default.removeItem(at: base) }
    first.defaults.set(AIModelCatalog.defaultModel.id, forKey: "dropsift.builtInAI.selectedModel")
    first.defaults.set("qvac", forKey: "dropsift.localAI.backend")
    let speech = QVACSpeechSettings(route: .fabricDirect, model: .transcribepsy, acceleration: .cpu)
    first.defaults.set(try JSONEncoder().encode(speech), forKey: QVACSpeechSettings.defaultsKey)
    let model = AppModel(root: base.appendingPathComponent("Recordings"), defaults: first.defaults)
    let other = AppModel(root: base.appendingPathComponent("OtherRecordings"), defaults: second.defaults)
    #expect(model.aiBackend == .qvac && model.qvacSpeechSettings == speech)
    #expect(other.aiBackend == .native && other.selectedModelID == AIModelCatalog.defaultModel.id)
    #expect(!model.meetingDetectionEnabled && !other.meetingDetectionEnabled)
    var shortcut = model.globalShortcuts.preferences
    shortcut.dictationEnabled = false
    model.globalShortcuts.set(shortcut)
    #expect(DictationShortcutPreferences.load(from: first.defaults).dictationEnabled == false)
    #expect(DictationShortcutPreferences.load(from: second.defaults).dictationEnabled == true)
    await model.loadInitialLibrary()
    #expect(model.hasLoadedInitialLibrary)
    #expect(model.recordings.isEmpty && model.threads.isEmpty && model.tasks.isEmpty)
    #expect(second.defaults.object(forKey: "dropsift.presentation.knownSourceIDs") == nil)
}

@Test @MainActor
func stoppedRecordingAppearsImmediatelyBeforeTranscriptionOrLibraryRefresh() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-stop-\(UUID())")
    let preferences = WorkspacePreferences()
    let model = AppModel(root: directory.deletingLastPathComponent(), defaults: preferences.defaults)
    model.section = .capture
    model.timelineSearch = "unrelated search"
    model.timelineFilters = [.note]
    let manifest = RecordingManifest(started: "2026-10-21T12:00:00Z", ended: "2026-10-21T12:01:00Z",
        durationSeconds: 60, files: ["mic": "mic.caf", "system": "system.caf"])
    let stopped = RecordingItem.stoppedCapture(in: directory, manifest: manifest,
        title: "Synthetic launch notes", notes: "Send the checklist.", previous: nil)
    model.showStoppedRecording(stopped)

    #expect(model.section == .timeline)
    #expect(model.selectedRecording?.id == stopped.id)
    #expect(model.selectedTimelineItem?.id == "recording:\(stopped.id)")
    #expect(model.filteredTimelineItems.map(\.id) == ["recording:\(stopped.id)"])
    #expect(model.selectedRecording?.transcript == nil)
    #expect(model.selectedRecording?.durationSeconds == 60)
    #expect(model.selectedRecording?.title == "Synthetic launch notes")
    #expect(!FileManager.default.fileExists(atPath: directory.path), "Publication must not read or write a library fixture")

    // A passive refresh may have started before Stop. It cannot erase the row.
    #expect(model.recordingSnapshotAfterRefresh([]).map(\.id) == [stopped.id])
    #expect(model.recordingSnapshotAfterRefresh([stopped]).map(\.id) == [stopped.id])
    // Once disk has acknowledged it, an ordinary later deletion is respected.
    #expect(model.recordingSnapshotAfterRefresh([]).isEmpty)
}

@Test @MainActor
func resumedStopPreservesExistingTextAndRejectsStaleDuration() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-resume-\(UUID())")
    let preferences = WorkspacePreferences()
    let model = AppModel(root: directory.deletingLastPathComponent(), defaults: preferences.defaults)
    let transcript = TranscriptDocument(engine: "synthetic", model: "none", createdAt: "", segments: [
        .init(speaker: "me", startMs: 0, endMs: 30_000, text: "Keep the existing transcript while the new part processes.")
    ])
    let prior = RecordingItem(id: directory.lastPathComponent, directory: directory, title: "Synthetic resumed meeting",
        startedAt: Date(timeIntervalSince1970: 1_000), endedAt: Date(timeIntervalSince1970: 1_030),
        durationSeconds: 30, micURL: directory.appendingPathComponent("mic.caf"), systemURL: nil,
        transcript: transcript, notes: "Original notes", speakerNames: ["me": "Alex"])
    let manifest = RecordingManifest(started: "1970-01-01T00:16:40Z", ended: "1970-01-01T00:18:40Z",
        durationSeconds: 90, files: ["mic": "mic.caf"])
    let stopped = RecordingItem.stoppedCapture(in: directory, manifest: manifest,
        title: "", notes: "Updated notes", previous: prior)
    model.showStoppedRecording(stopped)
    #expect(stopped.title == prior.title)
    #expect(stopped.transcript?.segments.first?.text == transcript.segments.first?.text)
    #expect(stopped.speakerName(for: "me") == "Alex")
    #expect(stopped.notes == "Updated notes")
    #expect(model.recordingSnapshotAfterRefresh([prior]).first?.durationSeconds == 90)
    #expect(model.recordingSnapshotAfterRefresh([stopped]).first?.durationSeconds == 90)
}

@Test("Workspace headers stay top-aligned and Ask welcome is centered", .enabled(if: ProcessInfo.processInfo.environment["DROPSIFT_WORKSPACE_LAYOUT_QA"] == "1"))
@MainActor func workspaceHeaderAndWelcomeGeometry() async throws {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    application.finishLaunching()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-layout-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let output = ProcessInfo.processInfo.environment["DROPSIFT_WORKSPACE_PREVIEWS"].map { URL(fileURLWithPath: $0) }
    if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
    var results: [[String: Any]] = []
    let preferences = WorkspacePreferences()

    for (width, height) in [(900.0, 680.0), (1200.0, 800.0), (1600.0, 1000.0)] {
        for state in ["loading", "empty", "populated"] {
            let fixture = LibraryStartupSnapshot(
                tasks: state == "populated" ? [.init(title: "Send the synthetic launch checklist")] : [],
                entities: state == "populated" ? [.init(kind: .person, name: "Alex Example", summary: "Synthetic project contact")] : []
            )
            let model = AppModel(root: root.appendingPathComponent("Recordings"), libraryLoader: LibrarySnapshotLoader(
                root: root.appendingPathComponent("Recordings"), knowledgeRoot: root.appendingPathComponent("Items"),
                initialRead: { fixture }
            ), defaults: preferences.defaults)
            if state != "loading" { await model.loadInitialLibrary() }
            for (name, view, heading) in [
                ("tasks", AnyView(TasksView(model: model)), "Tasks"),
                ("people", AnyView(SemanticEntitiesView(model: model, kind: .person)), "People")
            ] {
                let key = "\(name)-\(state)-\(Int(width))x\(Int(height))"
                let rendered = await workspaceHost(view, width: width, height: height)
                defer { rendered.window.close() }
                let host = rendered.host
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output { try bitmap.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent(key + ".png")) }
                let frame = try workspaceTextBounds(heading, bitmap: bitmap, width: width, height: height)
                let top = height - frame.maxY
                #expect(top >= 0 && top < 60, "\(key): list title must stay at the top")
                results.append(["case": key, "headerTop": top, "headerFrame": NSStringFromRect(frame)])
                await Task.yield()
            }
        }

        let model = AppModel(root: root.appendingPathComponent("Recordings"), defaults: preferences.defaults)
        for scope in [ChatScope.all, .recording("synthetic-no-knowledge")] {
            let thread = ChatThread(title: "Synthetic conversation", scope: scope)
            let key = "ask-empty-\(scope.kind.rawValue)-\(Int(width))x\(Int(height))"
            let rendered = await workspaceHost(AnyView(ChatDetailView(model: model, thread: thread)), width: width, height: height)
            defer { rendered.window.close() }
            let host = rendered.host
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let output { try bitmap.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent(key + ".png")) }
            let frame = try workspaceTextBounds("Ask anything", bitmap: bitmap, width: width, height: height)
            #expect(abs(frame.midX - width / 2) < 5, "\(key): welcome title must be horizontally centered")
            let top = height - frame.maxY
            #expect(top > height * 0.25 && top < height * 0.65, "\(key): welcome belongs near the center of the message pane")
            results.append(["case": key, "welcomeTop": top, "centerOffset": frame.midX - width / 2])
            await Task.yield()
        }
    }
    if let output {
        try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("workspace-geometry.json"))
    }
}

@MainActor private struct WorkspaceRenderedHost {
    let host: NSView
    let window: NSWindow
}

@MainActor private func workspaceHost(_ view: AnyView, width: Double, height: Double) async -> WorkspaceRenderedHost {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
        styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: view.frame(width: width, height: height).background(Color.white).environment(\.colorScheme, .light))
    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
    window.contentView = host
    // Native split panes need an AppKit window and one event-loop layout pass.
    // The window is never ordered front, so this cannot change focused apps.
    try? await Task.sleep(for: .milliseconds(100))
    host.layoutSubtreeIfNeeded()
    return WorkspaceRenderedHost(host: host, window: window)
}

private func workspaceTextBounds(_ text: String, bitmap: NSBitmapImageRep, width: Double, height: Double) throws -> CGRect {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["en-US"]
    request.usesLanguageCorrection = false
    request.usesCPUOnly = true
    try VNImageRequestHandler(cgImage: #require(bitmap.cgImage), options: [:]).perform([request])
    let match = try #require(request.results?.first { $0.topCandidates(1).first?.string == text }, "Rendered text missing: \(text)")
    let box = match.boundingBox
    return CGRect(x: box.minX * width, y: box.minY * height, width: box.width * width, height: box.height * height)
}
