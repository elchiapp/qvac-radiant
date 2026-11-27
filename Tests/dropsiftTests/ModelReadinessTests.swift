import Foundation
import AppKit
import DropsiftShared
import SwiftUI
import Testing
@testable import dropsift

actor SyntheticModelProvisioner: SelectedModelProvisioning {
    var calls: [RequiredLocalModel] = []
    var failKind: RequiredLocalModel.Kind?
    var held = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var cached = Set<String>()
    var downloads: [String] = []
    init(held: Bool = false, failKind: RequiredLocalModel.Kind? = nil) { self.held = held; self.failKind = failKind }
    func provision(_ requirement: RequiredLocalModel, progress: @escaping @Sendable (ModelDownloadProgress, String) -> Void) async throws {
        calls.append(requirement)
        progress(.init(fraction: 1), "100% bytes is not usable-model verification")
        if held { await withCheckedContinuation { waiting.append($0) } }
        try Task.checkCancellation()
        if requirement.kind == failKind { throw ModelReadinessError.verificationFailed(requirement.id) }
        if !cached.contains(requirement.id) { downloads.append(requirement.id); cached.insert(requirement.id) }
    }
    func pause() {}
    func release() { held = false; for item in waiting { item.resume() }; waiting.removeAll() }
    func clearFailure() { failKind = nil }
    func callCount() -> Int { calls.count }
    func downloaded() -> [String] { downloads }
    func seed(_ setup: SelectedModelSetup) { cached = Set(setup.requirements.map(\.id)) }
}

@MainActor func readinessTestSetup(backend: AIBackend = .native, modelID: String? = nil, diarization: Bool = true) -> SelectedModelSetup {
    .init(backend: backend, language: AIModelCatalog.plan(for: AIModelCatalog.model(id: modelID), device: .current),
        speech: .init(), diarization: diarization)
}

@MainActor func waitForReadiness(_ predicate: () -> Bool) async throws {
    for _ in 0..<300 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
    throw CocoaError(.executableRuntimeMismatch, userInfo: [NSLocalizedDescriptionKey: "Synthetic readiness timed out"])
}

@MainActor func syntheticReadyState() async throws -> ModelReadiness {
    let state = ModelReadiness(provider: SyntheticModelProvisioner())
    state.select(readinessTestSetup())
    try await waitForReadiness { state.isReady }
    return state
}

@Test @MainActor func selectedRequirementsIncludeOnlyActiveBackendAndEnabledDependencies() {
    let native = readinessTestSetup()
    #expect(native.language.model.id == AIModelCatalog.defaultModel.id)
    #expect(native.requirements.map(\.kind) == [.language, .speech, .diarization])
    let qvac = readinessTestSetup(backend: .qvac, diarization: false)
    #expect(qvac.requirements.map(\.kind) == [.language, .speech, .ocr])
    #expect(qvac.requirements.allSatisfy { $0.setup.backend == .qvac })
}

@Test @MainActor func firstStartupEagerlyProvisionsDefaultTwoBWithoutWaitingForUse() async throws {
    let provider = SyntheticModelProvisioner(held: true)
    let state = ModelReadiness(provider: provider)
    #expect(!state.isReady)
    state.select(readinessTestSetup())
    try await waitForReadiness { state.isPreparing }
    #expect(!state.isReady) // Even a 100% progress event cannot unlock the app.
    await provider.release()
    try await waitForReadiness { state.isReady }
    let calls = await provider.calls
    #expect(calls.map(\.kind) == [.language, .speech, .diarization])
    #expect(calls.first?.setup.language.model.id == AIModelCatalog.defaultModel.id)
}

@Test @MainActor func completeCachedStartupNeedsNoDownloadAndUseCannotRequestAnotherModel() async throws {
    let setup = readinessTestSetup(backend: .qvac)
    let provider = SyntheticModelProvisioner()
    await provider.seed(setup)
    let state = ModelReadiness(provider: provider)
    state.select(setup)
    try await waitForReadiness { state.isReady }
    #expect(await provider.downloaded() == [])
    let before = await provider.callCount()
    for _ in 0..<5 { #expect(state.isReady); await Task.yield() }
    #expect(await provider.callCount() == before)
    // Only an explicit selection starts the new graph.
    state.select(readinessTestSetup(backend: .qvac, modelID: AIModelCatalog.models[1].id))
    #expect(!state.isReady)
    try await waitForReadiness { state.isReady }
    #expect(await provider.downloaded().count == 1)
}

@Test @MainActor func failedAndPausedPreparationNeverUnlockTheWorkspace() async throws {
    let provider = SyntheticModelProvisioner(failKind: .speech)
    let state = ModelReadiness(provider: provider)
    state.select(readinessTestSetup())
    try await waitForReadiness { if case .failed = state.phase { true } else { false } }
    #expect(!state.isReady)
    #expect(state.rows.first?.verified == true)
    #expect(state.rows.dropFirst().allSatisfy { !$0.verified })
    state.pause()
    #expect(!state.isReady && state.phase == .paused)
    await provider.clearFailure()
    state.resume()
    try await waitForReadiness { state.isReady }
}

@Test @MainActor func staleCompletionCannotUnlockAnExplicitNewSelection() async throws {
    let provider = SyntheticModelProvisioner(held: true)
    let state = ModelReadiness(provider: provider)
    state.select(readinessTestSetup())
    await Task.yield()
    state.select(readinessTestSetup(backend: .qvac), start: false)
    await provider.release()
    try await Task.sleep(for: .milliseconds(30))
    #expect(!state.isReady)
    #expect(state.selection?.backend == .qvac)
    #expect(state.rows.allSatisfy { !$0.verified })
}

@Test @MainActor func recordDictationAskImportsAndNavigationCannotBypassModelSetup() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("readiness-gate-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let recordings = root.appendingPathComponent("Recordings")
    let model = AppModel(root: recordings, libraryLoader: LibrarySnapshotLoader(
        root: recordings, knowledgeRoot: root.appendingPathComponent("Items"), migrateLegacyRecordings: false),
        readiness: ModelReadiness(provider: SyntheticModelProvisioner()))
    await model.loadInitialLibrary()
    #expect(model.hasLoadedInitialLibrary && !model.canUseWorkspace)
    model.startRecording()
    model.dictation.start()
    model.createThread()
    model.createNote()
    model.ingestDroppedFiles([root.appendingPathComponent("not-a-fixture.txt")])
    model.chatDraft = "A synthetic question"
    model.sendChatMessage()
    model.section = .timeline // Presentation is still the gate, not Timeline.
    #expect(!model.canUseWorkspace)
    #expect(!model.isRecording && !model.dictation.isCapturing)
    #expect(model.threads.isEmpty && model.knowledgeItems.isEmpty && model.ingestionState == nil)
    #expect(model.chatDraft == "A synthetic question")
    #expect(model.dictation.failure?.contains("selected-model") == true)
}

@Test func localInventoryDetectsMissingAndChangedSelectedArtifacts() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("model-inventory-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("selected-model.bin")
    try Data("validated synthetic data".utf8).write(to: file)
    let inventory = try LocalModelInventory(directory: root)
    #expect(inventory.isCurrent)
    try Data("truncated".utf8).write(to: file)
    #expect(!inventory.isCurrent)
    let current = try LocalModelInventory(directory: root)
    try FileManager.default.removeItem(at: file)
    #expect(!current.isCurrent)
}

@Test @MainActor func appStartupBeginsSelectedProvisioningBeforeCloudLibraryHydration() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("startup-model-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let provider = SyntheticModelProvisioner(held: true)
    let readiness = ModelReadiness(provider: provider)
    let recordings = root.appendingPathComponent("Recordings"), items = root.appendingPathComponent("Items")
    let loader = LibrarySnapshotLoader(root: recordings, knowledgeRoot: items, initialRead: {
        #expect(!Thread.isMainThread)
        Thread.sleep(forTimeInterval: 0.3)
        return try LibrarySnapshotLoader.readInitialLibrary(root: recordings, knowledgeRoot: items, migrateLegacyRecordings: false)
    })
    let model = AppModel(root: recordings, libraryLoader: loader, readiness: readiness)
    model.startServices()
    for _ in 0..<100 { if await provider.callCount() > 0 { break }; try await Task.sleep(for: .milliseconds(2)) }
    #expect(await provider.callCount() == 1)
    #expect(!model.hasLoadedInitialLibrary)
    #expect(!model.canUseWorkspace)
    #expect(readiness.selection == model.selectedModelSetup)
    model.shutdown()
    await provider.release()
    try await Task.sleep(for: .milliseconds(320))
    #expect(!model.hasLoadedInitialLibrary)
}

private actor ReadinessSyntheticSpeech: TranscriptionEngine {
    nonisolated let name = "selected-synthetic"
    nonisolated let model = "selected-synthetic"
    var calls = 0
    let fails: Bool
    init(fails: Bool = false) { self.fails = fails }
    func prepare() {}
    func transcribe(_ url: URL) throws -> [TranscriptSegment] {
        calls += 1
        if fails { throw QVACRuntime.RuntimeError.requestTimedOut("synthetic selected engine") }
        return [.init(start: 0, end: 1, text: "Selected model ready")]
    }
    func release() {}
}

private func readinessRecording() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ready-transcription-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try DictationRecorder.manifest(started: Date(), ended: Date(), duration: 1).write(to: dir)
    try Data("synthetic audio".utf8).write(to: dir.appendingPathComponent("mic.caf"))
    try Data().write(to: dir.appendingPathComponent(".dictation"))
    return dir
}

@Test @MainActor func queuedTranscriptionWaitsForVerifiedReadinessThenUsesTheSelectedEngine() async throws {
    let dir = try readinessRecording()
    defer { try? FileManager.default.removeItem(at: dir) }
    let engine = ReadinessSyntheticSpeech()
    let coordinator = TranscriptionCoordinator(engineFactory: { _ in engine }, sendsNotifications: false,
        runsConfiguredHooks: false, requiresReadiness: true)
    let task = Task { try await coordinator.transcribeDictation(dir) }
    try await Task.sleep(for: .milliseconds(25))
    #expect(await engine.calls == 0)
    await coordinator.setModelsReady(true)
    let result = try await task.value
    #expect(result.engine == "selected-synthetic")
    #expect(await engine.calls == 1)
}

@Test func unavailableSelectedQVACNeverUsesANativeFallbackEvenIfOneCouldBeCached() async throws {
    let dir = try readinessRecording()
    defer { try? FileManager.default.removeItem(at: dir) }
    let engine = ReadinessSyntheticSpeech(fails: true)
    let coordinator = TranscriptionCoordinator(engineFactory: { backend in
        #expect(backend == .qvac, "An available native cache is not permission to change the selected backend")
        return engine
    }, sendsNotifications: false, runsConfiguredHooks: false, requiresReadiness: true)
    await coordinator.configureBackend(.qvac)
    await coordinator.setModelsReady(true)
    await #expect(throws: ModelReadinessError.self) { try await coordinator.transcribeDictation(dir) }
    #expect(await engine.calls == 1)
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("transcript.json").path))
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.caf").path))
}

@Test @MainActor func unsupportedComputeSelectionIsPreservedAndDoesNotProvisionAnAlternative() async throws {
    let provider = SyntheticModelProvisioner()
    let readiness = ModelReadiness(provider: provider)
    let base = readinessTestSetup(backend: .qvac)
    let setup = SelectedModelSetup(backend: base.backend, language: base.language,
        speech: .init(route: .sdk, model: .transcribepsy, acceleration: .coreml), diarization: true)
    readiness.select(setup)
    await Task.yield()
    #expect(!readiness.isReady)
    #expect(readiness.selection?.speech.acceleration == .coreml)
    #expect(await provider.callCount() == 0)
}

@Test("Render actual selected-model onboarding", .enabled(if: ProcessInfo.processInfo.environment["DROPSIFT_READINESS_PREVIEWS"] != nil))
@MainActor func renderSelectedModelSetupGate() async throws {
    let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["DROPSIFT_READINESS_PREVIEWS"]))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let provider = SyntheticModelProvisioner(held: true)
    let readiness = ModelReadiness(provider: provider)
    let model = AppModel(root: root.appendingPathComponent("synthetic/Recordings"), readiness: readiness)
    readiness.select(model.selectedModelSetup)
    try await Task.sleep(for: .milliseconds(20))
    for (name, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
        let host = NSHostingView(rootView: ModelSetupView(model: model, readiness: readiness)
            .frame(width: 900, height: 780).tint(AppPalette.accent).environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: 900, height: 780)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("selected-model-setup-\(name).png"))
    }
    readiness.shutdown()
    await provider.release()
}
