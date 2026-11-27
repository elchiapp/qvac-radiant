import AppKit
import ArgumentParser
import Combine
import DropsiftShared
import Foundation
import SwiftUI

/// Explicit packaged-app QA. The regular workspace and import path run with a
/// fresh library and preference suite. Only already cached selected models load.
struct AppWorkspaceQACheck: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "verify-workspace-ui",
        abstract: "Open the real workspace with isolated synthetic content and a supplied audio fixture.")
    @Option var output: String
    @Option var audio: String
    @Option var backend: String = "native"
    @Option var speechRoute: String = "sdk"
    @Option var speechModel: String = "parakeet"
    @Option var speechAcceleration: String = "metal"

    func run() throws {
        guard output.hasPrefix("/"), audio.hasPrefix("/"),
              let backend = AIBackend(rawValue: backend),
              let route = QVACSpeechSettings.Route(rawValue: speechRoute),
              let speechModel = QVACSpeechSettings.Model(rawValue: speechModel),
              let acceleration = QVACSpeechSettings.Acceleration(rawValue: speechAcceleration),
              FileManager.default.fileExists(atPath: audio) else {
            throw ValidationError("Supply absolute output/audio paths and supported backend/speech settings.")
        }
        let directory = URL(fileURLWithPath: output, isDirectory: true).standardizedFileURL
        guard !FileManager.default.fileExists(atPath: directory.path) else {
            throw ValidationError("Workspace QA requires a new output folder. Existing folders are never reused.")
        }
        try MainActor.assumeIsolated {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            guard session?["CGSSessionScreenIsLocked"] as? Bool != true else {
                throw ValidationError("The remote desktop is locked. Unlock it before interactive workspace QA.")
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let runner = try AppWorkspaceQARunner(directory: directory, audio: URL(fileURLWithPath: audio),
                backend: backend, speech: .init(route: route, model: speechModel, acceleration: acceleration))
            runner.run()
        }
    }
}

@MainActor private final class AppWorkspaceQARunner: NSObject, ObservableObject, NSWindowDelegate {
    let model: AppModel
    let directory: URL
    let audio: URL
    private let suite: String
    private let defaults: UserDefaults
    private let startedAt = Date()
    private var window: NSWindow?
    private var observation: AnyCancellable?
    private var events: [[String: Any]] = []
    private var lastState = ""
    private var milestones = Set<String>()
    private var importStartedAt: Date?
    private var closing = false
    @Published private(set) var phase = "Checking selected cached models…"
    @Published private(set) var importing = false

    init(directory: URL, audio: URL, backend: AIBackend, speech: QVACSpeechSettings) throws {
        self.directory = directory
        self.audio = audio
        suite = "com.elchiapp.dropsift.workspace-qa.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(AIModelCatalog.defaultModel.id, forKey: "dropsift.builtInAI.selectedModel")
        defaults.set(backend.rawValue, forKey: "dropsift.localAI.backend")
        defaults.set(false, forKey: "dropsift.speakers.enabled")
        defaults.set(false, forKey: "dropsift.meetingDetection.enabled")
        defaults.set(try JSONEncoder().encode(speech), forKey: QVACSpeechSettings.defaultsKey)
        var shortcuts = DictationShortcutPreferences()
        shortcuts.dictationEnabled = false
        shortcuts.showAppEnabled = false
        try shortcuts.save(to: defaults)
        model = AppModel(root: directory.appendingPathComponent("Recordings", isDirectory: true),
            readiness: ModelReadiness(provider: SelectedModelProvisioner(allowsDownloads: false)), defaults: defaults)
        super.init()
    }

    func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "QVAC Radiant — Isolated workspace QA"
        window.minSize = NSSize(width: 980, height: 760)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: AppWorkspaceQASurface(runner: self, model: model))
        self.window = window
        observation = model.objectWillChange.sink { [weak self] in
            Task { @MainActor [weak self] in
                await Task.yield()
                self?.recordState()
            }
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        model.startServices()
        recordState()
        app.run()
        defaults.removePersistentDomain(forName: suite)
    }

    func startImport() {
        guard model.canUseWorkspace, !importing else { return }
        importing = true
        phase = "Importing synthetic audio…"
        importStartedAt = Date()
        events.append(event("import-requested"))
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let item = try await model.importAudioFile(audio)
                events.append(event("import-returned", extra: ["recordingID": item.id,
                    "section": model.section.rawValue, "selected": model.selectedTimelineItemID ?? "",
                    "transcriptAvailable": item.isTranscribed]))
                phase = "Saved in Timeline; transcription runs through the normal app pipeline."
                await Task.yield()
                recordState()
                capture("after-import")
            } catch {
                phase = "Import failed: \(error.localizedDescription)"
                events.append(event("import-failed", extra: ["error": error.localizedDescription]))
                writeReceipt()
            }
            importing = false
        }
    }

    func show(_ section: AppModel.Section) { model.section = section; recordState() }

    func populateOrganizer() {
        guard model.canUseWorkspace else { return }
        if model.tasks.isEmpty {
            model.createTask()
            if let id = model.selectedTaskID, var task = model.tasks.first(where: { $0.id == id }) {
                task.title = "Send the synthetic launch checklist"
                task.description = "Nonprivate QA fixture."
                model.saveTask(task)
            }
        }
        if model.entities(of: .person).isEmpty {
            model.createEntity(kind: .person)
            if let id = model.selectedEntityID, var entity = model.entities.first(where: { $0.id == id }) {
                entity.name = "Alex Example"
                entity.summary = "Synthetic project contact."
                model.saveEntity(entity)
            }
        }
        events.append(event("organizer-fixtures-created"))
        recordState()
    }

    func capture(_ name: String = "manual") {
        guard let content = window?.contentView else { return }
        content.layoutSubtreeIfNeeded()
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let filename = String(format: "%03d-%@.png", events.count, name)
        do {
            try bitmap.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(filename))
            events.append(event("snapshot", extra: ["path": filename, "section": model.section.rawValue,
                "width": content.bounds.width, "height": content.bounds.height]))
            writeReceipt()
        } catch { phase = "Snapshot failed: \(error.localizedDescription)" }
    }

    private func recordState() {
        guard !closing else { return }
        let recording = model.selectedRecording
        let state = [model.section.rawValue, "\(model.canUseWorkspace)", model.selectedTimelineItemID ?? "",
            model.transcriptionStatus ?? "", "\(recording?.segmentCount ?? -1)", "\(model.modelReadiness.phase)"].joined(separator: "|")
        guard state != lastState else { return }
        lastState = state
        var details: [String: Any] = ["section": model.section.rawValue, "selected": model.selectedTimelineItemID ?? "",
            "canUseWorkspace": model.canUseWorkspace, "readiness": "\(model.modelReadiness.phase)",
            "transcriptionStatus": model.transcriptionStatus ?? "", "segmentCount": recording?.segmentCount ?? 0]
        if let recording { details["recordingID"] = recording.id; details["transcriptAvailable"] = recording.isTranscribed }
        events.append(event("state", extra: details))
        if model.canUseWorkspace, milestones.insert("ready").inserted {
            phase = "Ready from selected cached models. Click Start import."
            capture("ready")
        }
        if let recording, importStartedAt != nil {
            if !recording.isTranscribed, milestones.insert("pending-detail").inserted {
                capture("pending-detail")
            } else if recording.isTranscribed, milestones.insert("transcript-complete").inserted {
                phase = "Transcript complete: \(recording.segmentCount) segments."
                capture("transcript-complete")
            }
        }
        writeReceipt()
    }

    private func event(_ kind: String, extra: [String: Any] = [:]) -> [String: Any] {
        var value = extra
        value["kind"] = kind
        value["at"] = ISO8601DateFormatter().string(from: Date())
        value["elapsedSeconds"] = Date().timeIntervalSince(startedAt)
        if let importStartedAt { value["secondsAfterImport"] = Date().timeIntervalSince(importStartedAt) }
        return value
    }

    private func writeReceipt() {
        let value: [String: Any] = ["command": "verify-workspace-ui", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "development",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "local", "bundleID": Bundle.main.bundleIdentifier ?? "unbundled",
            "library": model.root.path, "fixtureAudio": audio.path, "backend": model.aiBackend.rawValue,
            "languageModel": model.selectedModelID, "speechRoute": model.qvacSpeechSettings.route.rawValue,
            "speechModel": model.qvacSpeechSettings.model.rawValue, "speechAcceleration": model.qvacSpeechSettings.acceleration.rawValue,
            "allowsDownloads": false, "microphoneCapture": false, "privateLibraryUsed": false,
            "footage": "Window snapshots; continuous footage must be captured by the QA operator.", "events": events]
        do {
            try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
                .write(to: directory.appendingPathComponent("workspace-ui.json"), options: .atomic)
        } catch { phase = "Evidence write failed: \(error.localizedDescription)" }
    }

    func close() { window?.performClose(nil) }
    func windowWillClose(_ notification: Notification) {
        guard !closing else { return }
        closing = true
        events.append(event("closed"))
        writeReceipt()
        observation = nil
        model.shutdown()
        Task { @MainActor in
            await model.finishShutdown()
            NSApplication.shared.stop(nil)
            if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                NSApplication.shared.postEvent(event, atStart: false)
            }
        }
    }
}

private struct AppWorkspaceQASurface: View {
    @ObservedObject var runner: AppWorkspaceQARunner
    @ObservedObject var model: AppModel
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Start import") { runner.startImport() }
                    .disabled(!model.canUseWorkspace || runner.importing)
                Button("Tasks") { runner.show(.tasks) }.disabled(!model.canUseWorkspace)
                Button("People") { runner.show(.people) }.disabled(!model.canUseWorkspace)
                Button("Ask") { runner.show(.chats) }.disabled(!model.canUseWorkspace)
                Button("Populate organizer") { runner.populateOrganizer() }.disabled(!model.canUseWorkspace)
                Button("Snapshot") { runner.capture() }
                Spacer()
                Button("Close QA") { runner.close() }
            }.padding(10)
            Text(runner.phase).font(.caption).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.bottom, 8)
            Divider()
            DropsiftRootView(model: model)
        }
    }
}
