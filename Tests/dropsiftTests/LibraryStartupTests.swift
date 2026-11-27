import DropsiftShared
import Foundation
import Testing
@testable import dropsift

/// A synthetic File Provider: block the real read boundary until the test
/// permits hydration. Never touch the user's library or legacy recordings.
private final class SlowStartupRead: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var readOnMain = false
    let release = DispatchSemaphore(value: 0)

    var reads: Int { lock.withLock { count } }
    var usedMainThread: Bool { lock.withLock { readOnMain } }

    func read(root: URL, items: URL) throws -> LibraryStartupSnapshot {
        lock.withLock {
            count += 1
            readOnMain = readOnMain || Thread.isMainThread
        }
        _ = release.wait(timeout: .now() + 2)
        return try LibrarySnapshotLoader.readInitialLibrary(
            root: root, knowledgeRoot: items, migrateLegacyRecordings: false
        )
    }
}

private struct StartupFixture {
    let base: URL
    let recordings: URL
    let items: URL
    let transcript: URL
    let transcriptBytes: Data
    let thread: ChatThread

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        recordings = base.appendingPathComponent("Recordings")
        items = base.appendingPathComponent("Items")
        let call = recordings.appendingPathComponent("synthetic-call")
        try FileManager.default.createDirectory(at: call, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: items, withIntermediateDirectories: true)
        try Data("{\"duration_seconds\":1}".utf8).write(to: call.appendingPathComponent("meta.json"))
        transcript = call.appendingPathComponent("transcript.json")
        transcriptBytes = try JSONEncoder().encode(TranscriptDocument(
            engine: "synthetic", model: "no-model", createdAt: "", segments: [
                .init(speaker: "me", startMs: 0, endMs: 1000, text: "Synthetic cloud fixture")
            ]
        ))
        try transcriptBytes.write(to: transcript)
        _ = try KnowledgeLibrary.createNote(in: items)
        thread = ChatThread(title: "Saved synthetic conversation", scope: .all)
        try ChatStore(directory: base.appendingPathComponent("Threads")).save([thread])
    }
}

@Test @MainActor
func slowCloudStartupKeepsMainActorResponsiveAndPreservesLibrary() async throws {
    let fixture = try StartupFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let slow = SlowStartupRead()
    defer { slow.release.signal() }
    let loader = LibrarySnapshotLoader(
        root: fixture.recordings, knowledgeRoot: fixture.items,
        initialRead: { try slow.read(root: fixture.recordings, items: fixture.items) }
    )
    let started = ContinuousClock.now
    let model = AppModel(root: fixture.recordings, libraryLoader: loader)
    let initialization = started.duration(to: .now)
    #expect(initialization < .milliseconds(500))
    #expect(slow.reads == 0)
    #expect(model.isLoadingLibrary)
    #expect(!model.hasLoadedInitialLibrary)

    let loading = Task { await model.loadInitialLibrary() }
    for _ in 0..<100 {
        if slow.reads > 0 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(slow.reads == 1)
    #expect(!slow.usedMainThread)
    #expect(model.isLoadingLibrary)
    // A second caller must join the same read rather than opening another file.
    let joined = Task { await model.loadInitialLibrary() }
    let heartbeatStart = ContinuousClock.now
    var heartbeats = 0
    for _ in 0..<5 {
        try await Task.sleep(for: .milliseconds(20))
        heartbeats += 1
        #expect(model.isLoadingLibrary)
    }
    #expect(heartbeats == 5)
    #expect(heartbeatStart.duration(to: .now) < .milliseconds(750))
    model.section = .timeline
    model.showingSettings = true
    #expect(model.section == .timeline)
    #expect(model.showingSettings)
    model.createThread()
    let store = ChatStore(directory: fixture.base.appendingPathComponent("Threads"))
    #expect(store.load().map(\.id) == [fixture.thread.id])

    slow.release.signal()
    await loading.value
    await joined.value
    #expect(slow.reads == 1)
    #expect(model.hasLoadedInitialLibrary)
    #expect(!model.isLoadingLibrary)
    #expect(model.libraryLoadError == nil)
    #expect(model.recordings.map(\.id) == ["synthetic-call"])
    #expect(model.recordings.first?.transcript?.segments.first?.text == "Synthetic cloud fixture")
    #expect(model.knowledgeItems.count == 1)
    #expect(model.threads.map(\.id) == [fixture.thread.id])
    #expect(try Data(contentsOf: fixture.transcript) == fixture.transcriptBytes)
    print("Synthetic slow cloud startup: model initialization \(initialization); heartbeat loop \(heartbeatStart.duration(to: .now)); read used main thread: \(slow.usedMainThread)")
}

private final class RetryingStartupRead: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0

    func read(root: URL, items: URL) throws -> LibraryStartupSnapshot {
        let attempt = lock.withLock { attempts += 1; return attempts }
        if attempt == 1 { throw CocoaError(.fileReadNoPermission) }
        return try LibrarySnapshotLoader.readInitialLibrary(
            root: root, knowledgeRoot: items, migrateLegacyRecordings: false
        )
    }
}

@Test @MainActor
func cloudStartupFailureCanRetryWithoutPublishingAnEmptyReadyLibrary() async throws {
    let fixture = try StartupFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let retry = RetryingStartupRead()
    let model = AppModel(root: fixture.recordings, libraryLoader: LibrarySnapshotLoader(
        root: fixture.recordings, knowledgeRoot: fixture.items,
        initialRead: { try retry.read(root: fixture.recordings, items: fixture.items) }
    ))
    await model.loadInitialLibrary()
    #expect(!model.hasLoadedInitialLibrary)
    #expect(!model.isLoadingLibrary)
    #expect(model.libraryLoadError != nil)
    model.createThread()
    #expect(ChatStore(directory: fixture.base.appendingPathComponent("Threads")).load().count == 1)
    await model.loadInitialLibrary()
    #expect(model.hasLoadedInitialLibrary)
    #expect(model.libraryLoadError == nil)
    #expect(model.threads.map(\.id) == [fixture.thread.id])
}

@Test @MainActor
func closingDuringCloudStartupDoesNotPublishTheLateRead() async throws {
    let fixture = try StartupFixture()
    defer { try? FileManager.default.removeItem(at: fixture.base) }
    let slow = SlowStartupRead()
    defer { slow.release.signal() }
    let model = AppModel(root: fixture.recordings, libraryLoader: LibrarySnapshotLoader(
        root: fixture.recordings, knowledgeRoot: fixture.items,
        initialRead: { try slow.read(root: fixture.recordings, items: fixture.items) }
    ))
    let loading = Task { await model.loadInitialLibrary() }
    for _ in 0..<100 {
        if slow.reads > 0 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(slow.reads == 1)
    model.shutdown()
    slow.release.signal()
    await loading.value
    #expect(!model.hasLoadedInitialLibrary)
    #expect(model.threads.isEmpty)
    #expect(try Data(contentsOf: fixture.transcript) == fixture.transcriptBytes)
}
