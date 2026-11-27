import DropsiftShared
import Foundation

/// Post-recording pipeline: a serial queue of session folders to transcribe.
/// mic.caf → "me", system.caf → "them"; each track's segments are shifted by
/// its start offset, merged by timestamp, and written as transcript.json
/// (canonical) plus transcript.md (readable). The filesystem is the queue —
/// `resumePending()` rescans at launch, so a crash or quit mid-transcription
/// just retries on next run. Failures append to the session's transcribe.log
/// and never block later jobs.
actor TranscriptionCoordinator {
    private enum TranscriptionOutcome {
        case completed(TranscriptDocument)
        case completedAndRetry(TranscriptDocument)
    }

    enum Status: Sendable {
        case idle
        case preparingModel(session: String, detail: String, progress: Double)
        case transcribing(session: String, queued: Int)
        case transcribingProgress(session: String, detail: String, progress: Double)
        case diarizing(session: String, queued: Int)
        case completed(session: String)
        case failed(session: String)
        case modelSetupRequired(session: String, detail: String)
    }

    private var queue: [URL] = []
    private var regenerationSessions = Set<URL>()
    private var draining = false
    private var activeSession: URL?
    private var engine: TranscriptionEngine?
    private var engineBackend: AIBackend?
    private var speechSettings = QVACSpeechSettings()
    private var engineSpeechSettings: QVACSpeechSettings?
    private var diarizerSpeechSettings: QVACSpeechSettings?
    private var diarizer: (any SpeakerDiarization)?
    private var diarizerBackend: AIBackend?
    private var aiBackend: AIBackend = .native
    private var lastFailure: String?
    private var statusHandler: (@Sendable (Status) -> Void)?
    private var willBeginWorkHandler: (@Sendable () async -> Void)?
    private var dictationRequests: [URL: CheckedContinuation<TranscriptDocument, any Error>] = [:]
    private let engineFactory: (@Sendable (AIBackend) -> any TranscriptionEngine)?
    private let automaticTranscriptionOverride: Bool?
    private let nativeEngineOverride: String?
    private let sendsNotifications: Bool
    private let runsConfiguredHooks: Bool
    private var modelsAreReady: Bool
    private var speakerDetectionEnabled: Bool

    init(
        engineFactory: (@Sendable (AIBackend) -> any TranscriptionEngine)? = nil,
        automaticTranscriptionOverride: Bool? = nil,
        sendsNotifications: Bool = true, runsConfiguredHooks: Bool = true,
        requiresReadiness: Bool = false,
        speakerDetectionOverride: Bool? = nil,
        nativeEngineOverride: String? = nil
    ) {
        self.engineFactory = engineFactory
        self.automaticTranscriptionOverride = automaticTranscriptionOverride
        self.nativeEngineOverride = nativeEngineOverride
        self.sendsNotifications = sendsNotifications
        self.runsConfiguredHooks = runsConfiguredHooks
        self.modelsAreReady = !requiresReadiness
        self.speakerDetectionEnabled = speakerDetectionOverride ?? Config.diarizationEnabled()
    }

    func setModelsReady(_ ready: Bool) {
        modelsAreReady = ready
        if ready { drainIfIdle() }
    }
    func configureSpeakerDetection(_ enabled: Bool) { speakerDetectionEnabled = enabled }

    private var automaticTranscriptionEnabled: Bool { automaticTranscriptionOverride ?? Config.transcriptionEnabled() }

    /// Explicit dictation always transcribes, even when automatic meeting
    /// transcription is disabled. Join a job already noticed by the watcher.
    /// This one-shot request is in memory: relaunch/regenerate never copies text.
    func transcribeDictation(_ directory: URL) async throws -> TranscriptDocument {
        let target = directory.standardizedFileURL
        guard dictationRequests[target] == nil else { throw DictationError.alreadyRecording }
        // The filesystem watcher may finish a very short dictation before the
        // UI joins it. Reuse that committed result, not a second inference run.
        if activeSession?.standardizedFileURL != target,
           !FileManager.default.fileExists(atPath: directory.appendingPathComponent(".transcription-pending").path),
           let data = try? Data(contentsOf: directory.appendingPathComponent("transcript.json")),
           let document = try? JSONDecoder().decode(TranscriptDocument.self, from: data) {
            return document
        }
        return try await withCheckedThrowingContinuation { continuation in
            dictationRequests[target] = continuation
            if activeSession?.standardizedFileURL != target {
                queue.removeAll { $0.standardizedFileURL == target }
                queue.insert(directory, at: 0)
            }
            drainIfIdle()
        }
    }

    func setStatusHandler(_ handler: @escaping @Sendable (Status) -> Void) {
        statusHandler = handler
    }

    func setWillBeginWorkHandler(
        _ handler: @escaping @Sendable () async -> Void
    ) {
        willBeginWorkHandler = handler
    }

    func configureBackend(_ backend: AIBackend) async {
        aiBackend = backend
        guard activeSession == nil else { return }
        if engineBackend != backend {
            await engine?.release()
            engine = nil
            engineBackend = nil
        }
        if diarizerBackend != backend {
            await diarizer?.release()
            diarizer = nil
            diarizerBackend = nil
        }
    }

    func configureSpeechSettings(_ settings: QVACSpeechSettings) async {
        speechSettings = settings.validated
        // Capture each job's selection. Never tear down an active model.
        guard activeSession == nil else { return }
        let resetEngine = engineBackend == .qvac && engineSpeechSettings != speechSettings
        let resetDiarizer = diarizerBackend == .qvac && diarizerSpeechSettings != speechSettings
        let previousEngine = resetEngine ? engine : nil
        let previousDiarizer = resetDiarizer ? diarizer : nil
        // Detach both caches before either await. A new job can enter the
        // actor while old models unload; do not touch its new cache afterward.
        if resetEngine {
            engine = nil
            engineBackend = nil
            engineSpeechSettings = nil
        }
        if resetDiarizer {
            diarizer = nil
            diarizerBackend = nil
            diarizerSpeechSettings = nil
        }
        await previousEngine?.release()
        await previousDiarizer?.release()
    }

    /// Queue a finished session. With transcription disabled in config, the
    /// on_stop hook still fires — it just gets an untranscribed folder.
    func enqueue(_ sessionDir: URL) {
        guard automaticTranscriptionEnabled || FileManager.default.fileExists(
            atPath: sessionDir.appendingPathComponent(".dictation").path
        ) else {
            runHook(for: sessionDir)
            return
        }
        queue.removeAll { $0.standardizedFileURL == sessionDir.standardizedFileURL }
        queue.append(sessionDir)
        drainIfIdle()
    }

    /// Re-run transcription without deleting the current transcript. The
    /// pending marker makes the request crash-resumable; the existing JSON and
    /// Markdown remain readable until a complete replacement is written.
    func regenerate(_ sessionDir: URL) throws {
        guard automaticTranscriptionEnabled || FileManager.default.fileExists(
            atPath: sessionDir.appendingPathComponent(".dictation").path
        ) else {
            throw TranscriptionRegeneration.Error.transcriptionDisabled
        }
        try TranscriptionRegeneration.markPending(in: sessionDir)
        let target = sessionDir.standardizedFileURL
        regenerationSessions.insert(target)
        let isAlreadyScheduled = activeSession?.standardizedFileURL == target
            || queue.contains { $0.standardizedFileURL == target }
        guard !isAlreadyScheduled else { return }
        log(
            sessionDir,
            "regeneration requested; preserving current transcript until replacement is ready"
        )
        queue.append(sessionDir)
        drainIfIdle()
    }

    /// Splitting rewrites existing audio and transcript files, so unlike
    /// append-only Resume it still requires exclusive access to the directory.
    func prepareForExclusiveMutation(_ sessionDir: URL) -> Bool {
        let target = sessionDir.standardizedFileURL
        guard activeSession?.standardizedFileURL != target else { return false }
        queue.removeAll { $0.standardizedFileURL == target }
        return true
    }

    /// Scan the recordings root for sessions that finished (meta.json exists)
    /// but were never transcribed. Folder names sort chronologically, so
    /// oldest-first is a name sort.
    @discardableResult
    func resumePending(root: URL) -> Bool {
        let automaticTranscription = automaticTranscriptionEnabled
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ) else { return false }

        let fm = FileManager.default
        let pending = entries
            .filter {
                (automaticTranscription || fm.fileExists(atPath: $0.appendingPathComponent(".dictation").path))
                    && fm.fileExists(atPath: $0.appendingPathComponent("meta.json").path)
                    && (
                        !fm.fileExists(
                            atPath: $0.appendingPathComponent("transcript.json").path
                        )
                            || fm.fileExists(
                                atPath: $0.appendingPathComponent(
                                    ".transcription-pending"
                                ).path
                            )
                    )
                    && !fm.fileExists(
                        atPath: $0.appendingPathComponent(".recording-active").path
                    )
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for dir in pending where fm.fileExists(
            atPath: dir.appendingPathComponent("transcript.json").path
        ) && fm.fileExists(
            atPath: dir.appendingPathComponent(".transcription-pending").path
        ) {
            regenerationSessions.insert(dir.standardizedFileURL)
        }
        for dir in pending where !queue.contains(dir)
            && activeSession?.standardizedFileURL != dir.standardizedFileURL {
            queue.append(dir)
        }
        if !pending.isEmpty {
            FileHandle.standardError.write(Data(
                "resuming \(pending.count) untranscribed session(s)\n".utf8
            ))
        }
        drainIfIdle()
        return !pending.isEmpty
    }

    // MARK: -

    private func drainIfIdle() {
        guard modelsAreReady, !draining, !queue.isEmpty else { return }
        draining = true
        lastFailure = nil
        Task { await drain() }
    }

    private func drain() async {
        if !queue.isEmpty {
            await willBeginWorkHandler?()
        }
        while modelsAreReady, !queue.isEmpty {
            let dir = queue.removeFirst()
            let target = dir.standardizedFileURL
            let isRegeneration = regenerationSessions.contains(target)
            activeSession = dir
            publish(.transcribing(session: dir.lastPathComponent, queued: queue.count))
            do {
                switch try await transcribe(dir) {
                case .completed(let document):
                    try? FileManager.default.removeItem(
                        at: dir.appendingPathComponent(".transcription-pending")
                    )
                    regenerationSessions.remove(target)
                    publishCompletedCheckpoint(
                        dir,
                        regenerated: isRegeneration,
                        shouldNotify: true
                    )
                    dictationRequests.removeValue(forKey: target)?.resume(returning: document)
                case .completedAndRetry:
                    log(
                        dir,
                        "published checkpoint transcript; recording manifest "
                            + "changed, so retrying with all tracks"
                    )
                    publishCompletedCheckpoint(
                        dir,
                        regenerated: isRegeneration,
                        shouldNotify: false
                    )
                    queue.removeAll {
                        $0.standardizedFileURL == dir.standardizedFileURL
                    }
                    queue.append(dir)
                }
            } catch {
                log(dir, "transcription failed: \(error)")
                lastFailure = dir.lastPathComponent
                let message = TranscriptionNotificationCopy.failed(
                    recordingTitle: notificationTitle(for: dir),
                    regenerated: isRegeneration
                )
                if sendsNotifications && dictationRequests[target] == nil && !DictationOutbox.contains(dir) {
                    notifyUser(title: message.title, body: message.body)
                }
                dictationRequests.removeValue(forKey: target)?.resume(throwing: error)
                if ModelReadinessError.requiresSetup(error) {
                    modelsAreReady = false
                    publish(.modelSetupRequired(session: dir.lastPathComponent, detail: ModelReadinessError.display(error)))
                }
                // Report EACH failed job, not just the last failure in a batch.
                publish(.failed(session: dir.lastPathComponent))
            }
            activeSession = nil
        }
        await engine?.release()
        engine = nil
        engineBackend = nil
        await diarizer?.release()
        diarizer = nil
        diarizerBackend = nil
        publish(lastFailure.map { .failed(session: $0) } ?? .idle)
        draining = false
        // An enqueue that landed between the loop exiting and the release
        // finishing would otherwise sit until the next enqueue.
        drainIfIdle()
    }

    private func transcribe(_ dir: URL) async throws -> TranscriptionOutcome {
        let manifestSnapshot = try SessionMeta.read(from: dir)
        let isDictation = FileManager.default.fileExists(atPath: dir.appendingPathComponent(".dictation").path)
        let selectedBackend = aiBackend
        let selectedSpeechSettings = speechSettings
        let engine = try await preparedEngine(
            session: dir.lastPathComponent,
            backend: selectedBackend,
            speechSettings: selectedSpeechSettings
        )
        publish(.transcribing(session: dir.lastPathComponent, queued: queue.count))

        var merged: [TranscriptDocument.Segment] = []
        var detectedRemoteSpeakers: Set<String> = []
        var usedDiarization = false
        var completedTracks = 0
        for track in manifestSnapshot.tracks {
            let audio = dir.appendingPathComponent(track.file)
            guard FileManager.default.fileExists(atPath: audio.path) else {
                if isDictation { throw DictationError.noAudio }
                log(dir, "skipping missing track \(track.file)")
                continue
            }
            log(dir, "transcribing \(track.file) (\(engine.name))")
            // One bad track (empty, truncated) shouldn't cost us the other's
            // transcript — log it and keep going.
            let segments: [TranscriptSegment]
            do {
                segments = try await engine.transcribe(audio)
            } catch {
                if ModelReadinessError.requiresSetup(error) { throw error }
                if selectedBackend == .qvac {
                    throw ModelReadinessError.verificationFailed("\(engine.model): \(error.localizedDescription)")
                }
                if isDictation { throw error }
                log(dir, "skipping \(track.file): \(error)")
                continue
            }
            completedTracks += 1

            var speakerTurns: [DetectedSpeakerTurn] = []
            if track.speaker == "them", speakerDetectionEnabled {
                publish(.diarizing(session: dir.lastPathComponent, queued: queue.count))
                log(dir, "diarizing \(track.file) (\(Config.diarizationEngine()))")
                do {
                    let diarizer = try await preparedDiarizer(
                        backend: selectedBackend,
                        speechSettings: selectedSpeechSettings
                    )
                    speakerTurns = try await diarizer.diarize(audio)
                    detectedRemoteSpeakers.formUnion(speakerTurns.map(\.speaker))
                    usedDiarization = !speakerTurns.isEmpty
                    log(
                        dir,
                        "diarization found \(detectedRemoteSpeakers.count) remote speaker(s)"
                    )
                } catch {
                    // Enabled speaker detection is a selected requirement.
                    // Never substitute another backend or silently omit it.
                    throw ModelReadinessError.verificationFailed("Speaker detection: \(error.localizedDescription)")
                }
            }

            let offset = TimeInterval(track.offsetMs) / 1000
            merged += segments.map {
                let speaker = track.speaker == "them"
                    ? SpeakerAssignment.speaker(
                        for: $0,
                        turns: speakerTurns,
                        fallback: track.speaker
                    )
                    : track.speaker
                return TranscriptDocument.Segment(
                    speaker: speaker,
                    startMs: Int(($0.start + offset) * 1000),
                    endMs: Int(($0.end + offset) * 1000),
                    text: $0.text
                )
            }
        }
        merged.sort { $0.startMs < $1.startMs }
        if isDictation && completedTracks == 0 { throw DictationError.noAudio }
        let segmentCountBeforeDeduplication = merged.count
        merged = TranscriptEchoDeduplicator.removeEchoes(from: merged)
        let removedEchoes = segmentCountBeforeDeduplication - merged.count
        if removedEchoes > 0 {
            log(
                dir,
                "removed \(removedEchoes) duplicate mic echo segment(s)"
            )
        }

        let transcript = TranscriptDocument(
            engine: engine.name,
            model: engine.model,
            createdAt: ISO8601DateFormatter().string(from: Date()),
            segments: merged,
            languageCode: TranscriptLanguageDetector.detect(in: merged),
            diarization: usedDiarization
                ? TranscriptDocument.DiarizationInfo(
                    engine: preparedDiarizerName(for: selectedBackend),
                    model: preparedDiarizerModel(for: selectedBackend),
                    track: "system",
                    speakerCount: detectedRemoteSpeakers.count
                )
                : nil
        )

        let manifestChanged = try SessionMeta.read(from: dir) != manifestSnapshot

        try ContentPresentationStore.invalidate(in: dir)
        try RecordingSummaryStore.invalidate(in: dir)
        let title = try RecordingLibrary.refreshGeneratedTitle(
            in: dir,
            transcript: transcript
        )
        try transcript.write(
            to: dir,
            title: title
        )
        log(dir, "done — \(merged.count) segments")
        return manifestChanged ? .completedAndRetry(transcript) : .completed(transcript)
    }

    private func publishCompletedCheckpoint(
        _ dir: URL,
        regenerated: Bool,
        shouldNotify: Bool
    ) {
        if shouldNotify && sendsNotifications && dictationRequests[dir.standardizedFileURL] == nil
            && !DictationOutbox.contains(dir) {
            let message = TranscriptionNotificationCopy.completed(
                recordingTitle: notificationTitle(for: dir),
                regenerated: regenerated
            )
            notifyUser(title: message.title, body: message.body)
        }
        runHook(for: dir)
        publish(.completed(session: dir.lastPathComponent))
    }

    private func notificationTitle(for dir: URL) -> String {
        RecordingItem.load(from: dir)?.title ?? "Recording \(dir.lastPathComponent)"
    }

    private func preparedEngine(
        session: String,
        backend: AIBackend,
        speechSettings: QVACSpeechSettings
    ) async throws -> TranscriptionEngine {
        if let engine, engineBackend == backend,
           backend != .qvac || engineSpeechSettings == speechSettings {
            try await engine.prepare()
            return engine
        }
        await engine?.release()
        self.engine = nil
        engineBackend = nil
        if let engineFactory {
            let engine = engineFactory(backend)
            try await engine.prepare()
            self.engine = engine
            engineBackend = backend
            engineSpeechSettings = speechSettings
            return engine
        }
        if backend == .qvac {
            let engine = QVACTranscriptionEngine(
                settings: speechSettings,
                onPerformance: { metric in await SpeechPerformanceLog.shared.append(metric) },
                onPreparationProgress: { [weak self] progress, detail in
                    Task {
                        await self?.publish(.preparingModel(
                            session: session,
                            detail: detail,
                            progress: progress
                        ))
                    }
                },
                onTranscriptionProgress: { [weak self] progress, detail in
                    Task {
                        await self?.publish(.transcribingProgress(
                            session: session,
                            detail: detail,
                            progress: progress
                        ))
                    }
                }
            )
            try await engine.prepare()
            self.engine = engine
            engineBackend = backend
            engineSpeechSettings = speechSettings
            return engine
        }
        let configured = nativeEngineOverride ?? Config.transcriptionEngine()
        guard configured == "parakeet" else { throw ModelReadinessError.missingLocalModel("Unsupported selected native engine: \(configured)") }
        let engine = ParakeetEngine { [weak self] progress, detail in
            Task {
                await self?.publish(.preparingModel(
                    session: session,
                    detail: detail,
                    progress: progress
                ))
            }
        }
        try await engine.prepare()
        self.engine = engine
        engineBackend = backend
        return engine
    }

    private func preparedDiarizerName(for backend: AIBackend) -> String {
        backend == .qvac ? "qvac-sortformer" : "offline-vbx"
    }

    private func preparedDiarizerModel(for backend: AIBackend) -> String {
        backend == .qvac
            ? "parakeet-sortformer-4spk-v2.1-q8_0"
            : "pyannote-community-1-wespeaker-vbx-coreml"
    }

    private func preparedDiarizer(
        backend: AIBackend,
        speechSettings: QVACSpeechSettings
    ) async throws -> any SpeakerDiarization {
        if let diarizer, diarizerBackend == backend,
           backend != .qvac || diarizerSpeechSettings == speechSettings {
            try await diarizer.prepare()
            return diarizer
        }
        await diarizer?.release()
        diarizer = nil
        diarizerBackend = nil
        if backend == .qvac {
            let diarizer = QVACSpeakerDiarizationEngine(settings: speechSettings)
            try await diarizer.prepare()
            self.diarizer = diarizer
            diarizerBackend = backend
            diarizerSpeechSettings = speechSettings
            return diarizer
        }
        let configured = Config.diarizationEngine()
        guard configured == preparedDiarizerName(for: backend) else {
            throw ModelReadinessError.missingLocalModel("Unsupported selected native speaker engine: \(configured)")
        }
        let diarizer = SpeakerDiarizationEngine()
        try await diarizer.prepare()
        self.diarizer = diarizer
        diarizerBackend = backend
        return diarizer
    }

    /// Fires the configured on_stop shell command with the session directory
    /// as its sole argument, after the transcript exists (or immediately after
    /// recording when transcription is disabled).
    private func runHook(for dir: URL) {
        guard runsConfiguredHooks, !DictationOutbox.contains(dir) else { return }
        guard let cmd = Config.onStop() else { return }
        let task = Process()
        task.launchPath = "/bin/sh"
        task.arguments = ["-c", "\(cmd) \"$0\"", dir.path]
        do {
            try task.run()
        } catch {
            log(dir, "on_stop hook failed to launch: \(error)")
        }
    }

    private func log(_ dir: URL, _ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        let url = dir.appendingPathComponent("transcribe.log")
        if let handle = FileHandle(forWritingAtPath: url.path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    private func publish(_ status: Status) {
        statusHandler?(status)
    }
}

enum TranscriptionRegeneration {
    enum Error: LocalizedError {
        case transcriptionDisabled
        case noAudio

        var errorDescription: String? {
            switch self {
            case .transcriptionDisabled:
                "Transcription is disabled in QVAC Radiant’s configuration."
            case .noAudio:
                "This recording has no available audio tracks to transcribe."
            }
        }
    }

    static func markPending(in sessionDir: URL) throws {
        let manifest = try SessionMeta.read(from: sessionDir)
        let hasAudio = manifest.tracks.contains { track in
            FileManager.default.fileExists(
                atPath: sessionDir.appendingPathComponent(track.file).path
            )
        }
        guard hasAudio else { throw Error.noAudio }
        try Data().write(
            to: sessionDir.appendingPathComponent(".transcription-pending"),
            options: .atomic
        )
    }
}

/// The slice of meta.json the coordinator needs: which files exist, who they
/// represent, and how far each track started after the earliest one.
struct SessionMeta: Equatable {
    struct Track: Equatable {
        let file: String
        let speaker: String
        let offsetMs: Int
    }

    let tracks: [Track]

    enum MetaError: Error, CustomStringConvertible {
        case unreadable(URL)

        var description: String {
            switch self {
            case .unreadable(let url): return "can't parse \(url.path)"
            }
        }
    }

    static func read(from dir: URL) throws -> SessionMeta {
        let url = dir.appendingPathComponent("meta.json")
        guard let manifest = RecordingManifest.read(from: dir) else {
            throw MetaError.unreadable(url)
        }
        return SessionMeta(
            tracks: manifest.transcriptionTracks.map {
                Track(
                    file: $0.file,
                    speaker: $0.speaker,
                    offsetMs: $0.offsetMs
                )
            }
        )
    }
}
