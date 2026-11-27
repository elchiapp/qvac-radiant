import AppKit
import Combine
import DropsiftShared
import Foundation
import UniformTypeIdentifiers

enum ChatRetrievalPolicy {
    static func excerptLimit(
        contextTokens: Int,
        query: String
    ) -> Int {
        isBroadSummaryQuery(query)
            ? min(32, max(16, contextTokens / 8_192))
            : min(16, max(10, contextTokens / 16_384))
    }

    static func characterBudget(
        contextTokens: Int,
        query: String
    ) -> Int {
        let broad = isBroadSummaryQuery(query)
        let ceiling = broad ? 64_000 : 32_000
        return min(
            ceiling,
            max(16_000, contextTokens / (broad ? 4 : 8))
        )
    }

    static let responseTokenLimit = 1_024

    private static func isBroadSummaryQuery(_ query: String) -> Bool {
        let value = query.lowercased()
        return [
            "summarize", "summarise", "summary", "entire", "full meeting",
            "everything", "all action items",
        ].contains { value.contains($0) }
    }
}

@MainActor
final class AppModel: ObservableObject {
    enum Section: String, CaseIterable, Identifiable {
        case capture
        case timeline
        case tasks
        case people
        case places
        case events
        case organizations
        case projects
        case topics
        case chats

        var id: String { rawValue }
    }

    struct IngestionState: Equatable {
        let completed: Int
        let total: Int
        let currentName: String

        var progress: Double {
            total == 0 ? 0 : Double(completed) / Double(total)
        }
    }

    enum ChatPipelineStage: Equatable {
        case idle
        case retrieving
        case preparingAI
        case readingSources
        case generating
    }

    struct TranscriptJump: Equatable {
        let recordingID: String
        let startMs: Int
        let token = UUID()
    }

    struct KnowledgeJump: Equatable {
        let itemID: UUID
        let page: Int?
        let token = UUID()
    }

    private struct SemanticSourceContent: Sendable {
        let sourceID: String
        let revision: String
        let title: String
        let text: String
        let presentationRevision: String
        let presentationKind: String
        let directory: URL
        let speakerLabels: [String]
        let reference: SharedSemanticSourceReference
    }

    private struct ThreadTitleRequest: Sendable {
        let threadID: UUID
        let reportsErrors: Bool
        let expectedTitle: String
    }

    enum DeletionRequest: Identifiable, Equatable {
        case thread(id: UUID, title: String)
        case recording(id: String, title: String)
        case knowledge(id: UUID, title: String)
        case threads(ids: Set<UUID>, count: Int)
        case timelineItems(
            recordingIDs: Set<String>,
            knowledgeIDs: Set<UUID>,
            count: Int
        )

        var id: String {
            switch self {
            case .thread(let id, _): "thread-\(id)"
            case .recording(let id, _): "recording-\(id)"
            case .knowledge(let id, _): "knowledge-\(id)"
            case .threads(let ids, _):
                "threads-" + ids.map(\.uuidString).sorted().joined(separator: "-")
            case .timelineItems(let recordingIDs, let knowledgeIDs, _):
                "timeline-"
                    + recordingIDs.sorted().joined(separator: "-")
                    + knowledgeIDs.map(\.uuidString).sorted().joined(separator: "-")
            }
        }

        var confirmationTitle: String {
            switch self {
            case .thread: "Delete this conversation?"
            case .recording: "Move this recording to Trash?"
            case .knowledge: "Move this item to Trash?"
            case .threads(_, let count): "Delete \(count) conversations?"
            case .timelineItems(_, _, let count):
                "Move \(count) items to Trash?"
            }
        }

        var actionTitle: String {
            switch self {
            case .thread: "Delete Conversation"
            case .recording, .knowledge: "Move to Trash"
            case .threads: "Delete Conversations"
            case .timelineItems: "Move Items to Trash"
            }
        }

        var message: String {
            switch self {
            case .thread(_, let title):
                "“\(title)” and its messages will be permanently deleted. This cannot be undone."
            case .recording(_, let title):
                "“\(title)” and its audio, transcript, and notes will move to the macOS Trash."
            case .knowledge(_, let title):
                "“\(title)” and its imported file, extracted text, and notes will move to the macOS Trash."
            case .threads(_, let count):
                "\(count) conversations and their messages will be permanently deleted. This cannot be undone."
            case .timelineItems(_, _, let count):
                "\(count) selected items and their files will move to the macOS Trash."
            }
        }
    }

    @Published var section: Section = .capture
    @Published private(set) var isLoadingLibrary = true
    @Published private(set) var hasLoadedInitialLibrary = false
    @Published private(set) var libraryLoadError: String?
    @Published var recordings: [RecordingItem]
    @Published var selectedRecordingID: String?
    @Published var knowledgeItems: [KnowledgeItem]
    @Published var selectedTimelineItemID: String?
    @Published var timelineSearch = ""
    @Published var timelineFilters = Set(TimelineItemKind.allCases)
    @Published var ingestionState: IngestionState?
    @Published var tasks: [SharedTask]
    @Published var entities: [SharedSemanticEntity]
    @Published var selectedTaskID: UUID?
    @Published var selectedEntityID: UUID?
    @Published private(set) var semanticReviews: [SharedSemanticReview]
    @Published var semanticProcessingLabel: String?
    @Published private(set) var semanticProcessingSourceID: String?

    @Published var threads: [ChatThread]
    @Published var selectedThreadID: UUID?
    @Published var chatDraft = ""
    @Published var chatStage: ChatPipelineStage = .idle
    @Published private(set) var chatContextStatus: String?
    @Published var chatError: String?
    @Published private(set) var regeneratingThreadID: UUID?
    @Published private(set) var metadataGenerationItemID: String?
    @Published private(set) var summaryGenerationItemID: String?
    @Published var transcriptJump: TranscriptJump?
    @Published var knowledgeJump: KnowledgeJump?
    @Published var modelDeletionRequest: BuiltInModel?

    @Published var isRecording = false
    @Published private(set) var isPreparingRecording = false
    @Published private(set) var recordingSessionID: String?
    @Published var recordingElapsed = "0:00"
    @Published var liveRecordingTitle = ""
    @Published var liveNotes = ""
    @Published private(set) var microphoneAudioLevels = Array(
        repeating: Float.zero,
        count: 14
    )
    @Published private(set) var systemAudioLevels = Array(
        repeating: Float.zero,
        count: 14
    )
    @Published private(set) var splittingRecordingID: String?
    @Published var transcriptionStatus: String?
    @Published private(set) var transcriptionProcessingID: String?
    @Published var appError: String?
    @Published var deletionRequest: DeletionRequest?

    @Published var aiStatus: BuiltInAIState
    @Published private(set) var aiDownloadIsStalled = false
    @Published private(set) var aiDownloadIsPaused: Bool
    @Published private(set) var aiDownloadProgress = 0.0
    @Published private(set) var aiDownloadCompletedBytes: Int64 = 0
    @Published private(set) var aiDownloadTotalBytes: Int64 = 0
    @Published private(set) var aiDownloadBytesPerSecond = 0.0
    @Published var aiBackend: AIBackend
    @Published private(set) var qvacSpeechSettings: QVACSpeechSettings
    @Published var selectedModelID: String
    @Published var selectedModelPlan: BuiltInModelPlan
    @Published var showingSettings = false
    @Published var showingModelRecommendation = false
    @Published var meetingDetectionEnabled: Bool

    let root: URL
    let knowledgeRoot: URL
    let deviceProfile: DeviceProfile
    let dictation: DictationController
    let globalShortcuts: GlobalShortcutController
    let modelReadiness: ModelReadiness
    private var readinessObservation: AnyCancellable?
    private var readyActivationTask: Task<Void, Never>?
    private var modelSetupTask: Task<Void, Never>?
    private var servicesRequested = false
    private var setupIsShuttingDown = false
    @Published private(set) var boundModelSetup: SelectedModelSetup?
    @Published private(set) var speakerDetectionEnabled: Bool
    var canUseWorkspace: Bool {
        hasLoadedInitialLibrary && modelReadiness.isReady && modelReadiness.selection == selectedModelSetup
            && (!servicesRequested || boundModelSetup == selectedModelSetup)
    }
    var canChangeModelSelection: Bool {
        !isAnswering && !isRecording && !dictation.isCapturing
            && transcriptionProcessingID == nil && ingestionState == nil
    }
    var selectedModelSetup: SelectedModelSetup {
        .init(backend: aiBackend, language: selectedModelPlan,
            speech: qvacSpeechSettings, diarization: speakerDetectionEnabled)
    }

    @discardableResult
    private func requireWorkspaceReady() -> Bool {
        guard canUseWorkspace else {
            appError = hasLoadedInitialLibrary ? ModelReadinessError.requiredModelsUnavailable.localizedDescription : "Your library is still loading."
            return false
        }
        return true
    }

    var onRecordingStateChange: ((Bool, String?) -> Void)?
    var onTranscriptionStateChange: ((String?) -> Void)?
    var onMeetingDetected: ((DetectedMeeting) -> Void)?
    var onMeetingEnded: ((DetectedMeeting) -> Void)?

    private let transcription: TranscriptionCoordinator
    private let meetingDetector = MeetingDetector()
    private let llm: LocalAIEngine
    private let chatStore: ChatStore
    private let semanticStore: SharedSemanticStore
    private let preferences: UserDefaults
    private let legacyPreferences: UserDefaults?
    private var session: RecordingSession?
    private var ticker: Timer?
    private var recordingStartedAt: Date?
    private var recordingElapsedBaseSeconds = 0
    private var titleSaveTask: Task<Void, Never>?
    private var notesSaveTask: Task<Void, Never>?
    private var knowledgeSaveTasks: [UUID: Task<Void, Never>] = [:]
    private var libraryChangeMonitor: LibraryChangeMonitor?
    private let libraryLoader: LibrarySnapshotLoader
    private var initialLibraryTask: Task<Void, Never>?
    private var startupServicesTask: Task<Void, Never>?
    private var servicesStarted = false
    private var initialAssetIdentities: [String: String] = [:]
    private var libraryLoadTask: Task<Void, Never>?
    private var libraryRefreshQueued = false
    private var queuedRefreshGeneratesTitles = false
    private var stoppedRecordingsAwaitingRefresh: [String: RecordingItem] = [:]
    private var outboxDictationSessionIDs = Set<String>()
    private var aiPreparationTask: Task<Void, Never>?
    private var aiPreparationID: UUID?
    private var aiDownloadStallTask: Task<Void, Never>?
    private var semanticAnalysisTask: Task<Void, Never>?
    private var requestedSemanticSourceIDs: [String] = []
    private var requestedPresentationSourceIDs: [String] = []
    private var requestedSummarySourceIDs: [String] = []
    private var automaticPresentationSourceIDs: [String] = []
    private var automaticSummarySourceIDs: [String] = []
    private var automaticSemanticSourceIDs: [String] = []
    private var knownPresentationSourceIDs = Set<String>()
    private var requestedThreadTitles: [ThreadTitleRequest] = []
    private var failedPresentationKeys = Set<String>()
    private var microphoneLevelUpdatedAt: Date?
    private var systemLevelUpdatedAt: Date?
    private var aiDownloadSpeedSample: (bytes: Int64, date: Date)?
    private var aiDownloadSmoothedSpeed = 0.0

    private static let selectedModelKey = "dropsift.builtInAI.selectedModel"
    private static let selectedBackendKey = "dropsift.localAI.backend"
    private static let recommendationKey = "dropsift.builtInAI.recommendationHandled"
    private static let legacySelectedModelKey = "quill.builtInAI.selectedModel"
    private static let legacyRecommendationKey = "quill.builtInAI.recommendationHandled"
    private static let meetingDetectionKey = "dropsift.meetingDetection.enabled"
    private static let pendingModelDownloadKey = "dropsift.builtInAI.pendingModelDownload"
    private static let pausedModelDownloadKey = "dropsift.builtInAI.pausedModelDownload"
    private static let pausedModelDownloadProgressKey =
        "dropsift.builtInAI.pausedModelDownloadProgress"
    private static let pausedModelDownloadCompletedBytesKey =
        "dropsift.builtInAI.pausedModelDownloadCompletedBytes"
    private static let pausedModelDownloadTotalBytesKey =
        "dropsift.builtInAI.pausedModelDownloadTotalBytes"
    private static let knownPresentationSourceIDsKey =
        "dropsift.presentation.knownSourceIDs"
    private static let automaticPresentationSourceIDsKey =
        "dropsift.presentation.pendingSourceIDs"
    private static let automaticSummarySourceIDsKey =
        "dropsift.summary.pendingSourceIDs"
    private static let automaticSemanticSourceIDsKey =
        "dropsift.semantics.pendingSourceIDs"
    private static let legacyDefaults = UserDefaults(suiteName: "com.digimata.quill")
    private static let audioLevelHistoryCount = 14
    private static var emptyAudioLevels: [Float] {
        Array(repeating: 0, count: audioLevelHistoryCount)
    }

    init(
        root: URL,
        libraryLoader: LibrarySnapshotLoader? = nil,
        readiness: ModelReadiness? = nil,
        defaults: UserDefaults = .standard
    ) {
        let preferences = defaults
        let legacyPreferences = defaults === UserDefaults.standard ? Self.legacyDefaults : nil
        self.preferences = preferences
        self.legacyPreferences = legacyPreferences
        transcription = TranscriptionCoordinator(
            automaticTranscriptionOverride: defaults === UserDefaults.standard ? nil : true,
            sendsNotifications: defaults === UserDefaults.standard,
            runsConfiguredHooks: defaults === UserDefaults.standard,
            requiresReadiness: true,
            speakerDetectionOverride: defaults === UserDefaults.standard ? nil : false,
            nativeEngineOverride: defaults === UserDefaults.standard ? nil : "parakeet"
        )
        let profile = DeviceProfile.current
        let storedModelID = preferences.string(forKey: Self.selectedModelKey)
            ?? preferences.string(forKey: Self.legacySelectedModelKey)
            ?? legacyPreferences?.string(forKey: Self.legacySelectedModelKey)
        let selectedModel = AIModelCatalog.model(id: storedModelID)
        let modelPlan = AIModelCatalog.plan(for: selectedModel, device: profile)
        let storedBackend = preferences.string(
            forKey: Self.selectedBackendKey
        )
        let selectedBackend = AIBackend(rawValue: storedBackend ?? "") ?? .native
        let pausedDownloadSignature = preferences.string(
            forKey: Self.pausedModelDownloadKey
        )
        let selectedDownloadSignature = Self.modelDownloadSignature(
            modelID: selectedModel.id,
            backend: selectedBackend
        )
        let selectedDownloadIsPaused =
            pausedDownloadSignature == selectedDownloadSignature

        self.root = root
        modelReadiness = readiness ?? ModelReadiness()
        dictation = DictationController(
            root: root, outputs: .load(from: defaults), defaults: defaults,
            outboxRoot: defaults === UserDefaults.standard ? DictationOutbox.root
                : root.deletingLastPathComponent().appendingPathComponent("DictationOutbox", isDirectory: true)
        )
        globalShortcuts = GlobalShortcutController(preferences: .load(from: defaults), defaults: defaults)
        knowledgeRoot = root.deletingLastPathComponent().appendingPathComponent(
            "Items",
            isDirectory: true
        )
        deviceProfile = profile
        selectedModelID = storedModelID ?? selectedModel.id
        selectedModelPlan = modelPlan
        aiBackend = selectedBackend
        qvacSpeechSettings = QVACSpeechSettings.load(from: defaults)
        speakerDetectionEnabled = preferences.object(forKey: "dropsift.speakers.enabled") as? Bool
            ?? (defaults === UserDefaults.standard ? Config.diarizationEnabled() : false)
        aiDownloadIsPaused = selectedDownloadIsPaused
        if selectedDownloadIsPaused {
            aiDownloadProgress = preferences.double(
                forKey: Self.pausedModelDownloadProgressKey
            )
            aiDownloadCompletedBytes = Int64(
                preferences.double(
                    forKey: Self.pausedModelDownloadCompletedBytesKey
                )
            )
            aiDownloadTotalBytes = Int64(
                preferences.double(
                    forKey: Self.pausedModelDownloadTotalBytesKey
                )
            )
        }
        llm = LocalAIEngine(
            cacheRoot: Config.modelCacheRoot,
            plan: modelPlan,
            backend: selectedBackend
        )
        chatStore = ChatStore(directory: root.deletingLastPathComponent().appendingPathComponent(
            "Threads",
            isDirectory: true
        ))
        semanticStore = SharedSemanticStore(
            root: root.deletingLastPathComponent()
        )
        aiStatus = selectedBackend == .native
            && BuiltInLLMEngine.hasCachedModel(
                selectedModel,
                in: Config.modelCacheRoot
            )
                ? .downloaded
                : .notDownloaded
        meetingDetectionEnabled = preferences.object(
            forKey: Self.meetingDetectionKey
        ) as? Bool ?? (defaults === UserDefaults.standard)

        // Construct a usable workspace without opening any library content.
        // Data(contentsOf:) can wait for iCloud hydration before AppKit runs.
        recordings = []
        knowledgeItems = []
        tasks = []
        entities = []
        semanticReviews = []
        threads = []
        self.libraryLoader = libraryLoader ?? LibrarySnapshotLoader(
            root: root, knowledgeRoot: knowledgeRoot,
            migrateLegacyRecordings: defaults === UserDefaults.standard
        )
        dictation.canStart = { [weak self] in self?.canUseWorkspace == true }
        modelReadiness.onReady = { [weak self] in self?.activateReadyServices() }
        modelReadiness.onBlocked = { [weak self] in
            guard let self else { return }
            self.boundModelSetup = nil
            self.semanticAnalysisTask?.cancel()
            self.semanticAnalysisTask = nil
            Task { await self.transcription.setModelsReady(false) }
        }
        readinessObservation = modelReadiness.objectWillChange.receive(on: RunLoop.main).sink { [weak self] in
            self?.objectWillChange.send()
        }
    }

    func loadInitialLibrary() async {
        guard !hasLoadedInitialLibrary else { return }
        if let initialLibraryTask {
            await initialLibraryTask.value
            return
        }
        isLoadingLibrary = true
        libraryLoadError = nil
        let loader = libraryLoader
        let task = Task { [weak self] in
            do {
                let snapshot = try await loader.loadInitialLibrary()
                guard let self, !Task.isCancelled else { return }
                recordings = snapshot.recordings
                knowledgeItems = snapshot.knowledgeItems
                tasks = snapshot.tasks
                entities = snapshot.entities
                semanticReviews = snapshot.reviews
                threads = snapshot.threads
                initialAssetIdentities = snapshot.assetIdentities
                selectedRecordingID = recordings.first?.id
                selectedTaskID = tasks.first?.id
                selectedEntityID = entities.first?.id
                selectedThreadID = threads.first?.id
                selectedTimelineItemID = timelineItems.first?.id
                restoreAutomaticProcessingQueues()
                hasLoadedInitialLibrary = true
                isLoadingLibrary = false
            } catch {
                guard let self, !Task.isCancelled else { return }
                libraryLoadError = "Couldn’t load your library: \(error.localizedDescription)"
                isLoadingLibrary = false
            }
        }
        initialLibraryTask = task
        await task.value
        initialLibraryTask = nil
        if servicesRequested { activateReadyServices() }
    }

    var timelineItems: [TimelineItem] {
        (
            recordings.map(TimelineItem.recording)
                + knowledgeItems.map(TimelineItem.knowledge)
        )
        .sorted { $0.date > $1.date }
    }

    var filteredTimelineItems: [TimelineItem] {
        let query = timelineSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        return timelineItems.filter { item in
            timelineFilters.contains(item.kind)
                && (
                    query.isEmpty
                        || item.title.localizedCaseInsensitiveContains(query)
                        || item.listDescription.localizedCaseInsensitiveContains(query)
                )
        }
    }

    var selectedRecording: RecordingItem? {
        recordings.first { $0.id == selectedRecordingID }
    }

    var selectedKnowledgeItem: KnowledgeItem? {
        guard let selectedTimelineItemID,
              selectedTimelineItemID.hasPrefix("knowledge:"),
              let id = UUID(uuidString: String(selectedTimelineItemID.dropFirst(10)))
        else { return nil }
        return knowledgeItems.first { $0.id == id }
    }

    var selectedTimelineItem: TimelineItem? {
        timelineItems.first { $0.id == selectedTimelineItemID }
    }

    var selectedThread: ChatThread? {
        threads.first { $0.id == selectedThreadID }
    }

    var isAnswering: Bool {
        chatStage != .idle
    }

    var selectedModel: String {
        aiBackend == .qvac
            ? "\(selectedModelPlan.model.name) · QVAC GGUF 4-bit"
            : selectedModelPlan.model.displayName
    }

    var modelCacheRoot: URL {
        aiBackend == .qvac
            ? Config.qvacCacheRoot.appendingPathComponent(
                "Models",
                isDirectory: true
            )
            : Config.modelCacheRoot
    }

    var recommendedModelPlan: BuiltInModelPlan {
        AIModelCatalog.recommendation(for: deviceProfile)
    }

    var modelPlans: [BuiltInModelPlan] {
        AIModelCatalog.models.map {
            AIModelCatalog.plan(for: $0, device: deviceProfile)
        }
    }

    var modelMemoryPolicyLabel: String {
        "Models may use up to \(recommendedModelPlan.budgetLabel) — 50% of unified memory."
    }

    var isAITransitioning: Bool {
        guard modelReadiness.isReady else { return false }
        return switch aiStatus {
        case .downloading where aiDownloadIsStalled:
            false
        case .downloading, .loading:
            true
        case .notDownloaded, .downloaded, .ready, .failed:
            false
        }
    }

    var storageLabel: String {
        root.path.contains("Mobile Documents/com~apple~CloudDocs")
            ? "iCloud Drive"
            : "On this Mac"
    }

    func startServices() {
        guard !servicesRequested else { return }
        servicesRequested = true
        prepareSelectedModels()
        startupServicesTask = Task { [weak self] in
            guard let self else { return }
            await transcription.setStatusHandler { [weak self] status in
                Task { @MainActor in self?.apply(status) }
            }
            await transcription.setWillBeginWorkHandler { [weak self] in await self?.prepareForTranscription() }
            await llm.setStateHandler { [weak self] update in
                Task { @MainActor in self?.applyAIState(update) }
            }
            await loadInitialLibrary()
            startupServicesTask = nil
            guard hasLoadedInitialLibrary, !Task.isCancelled else { return }
            activateReadyServices()
        }
    }

    func retryModelSetup() {
        clearPausedModelDownload()
        prepareSelectedModels()
    }

    private func prepareSelectedModels() {
        guard !setupIsShuttingDown else { return }
        boundModelSetup = nil
        if preferences === UserDefaults.standard, aiBackend == .native && (Config.transcriptionEngine() != "parakeet"
            || (speakerDetectionEnabled && Config.diarizationEngine() != "offline-vbx")) {
            modelReadiness.invalidate("The configured native speech/speaker engine is unsupported. Select supported engines explicitly in the configuration, or choose QVAC in Settings. No alternative was downloaded.")
            return
        }
        guard AIModelCatalog.models.contains(where: { $0.id == selectedModelID }) else {
            modelReadiness.invalidate("The selected model is no longer available: \(selectedModelID). Choose a supported model in Settings.")
            return
        }
        semanticAnalysisTask?.cancel()
        semanticAnalysisTask = nil
        readyActivationTask?.cancel()
        readyActivationTask = nil
        modelSetupTask?.cancel()
        let selection = selectedModelSetup
        modelReadiness.select(selection, start: false)
        modelSetupTask = Task { [weak self] in
            guard let self else { return }
            await transcription.setModelsReady(false)
            await llm.unloadForSetup()
            guard !Task.isCancelled, !setupIsShuttingDown, selectedModelSetup == selection else { return }
            if ModelDownloadResumePolicy.shouldPrepare(backend: selection.backend, resumedTranscription: false,
                isCached: false, pendingModelID: nil, selectedModelID: selection.language.model.id, isPaused: aiDownloadIsPaused) {
                modelReadiness.resume()
            } else { modelReadiness.pause() }
        }
    }

    private func activateReadyServices() {
        guard servicesRequested, hasLoadedInitialLibrary, modelReadiness.isReady,
              modelReadiness.selection == selectedModelSetup, !setupIsShuttingDown, readyActivationTask == nil else { return }
        let selection = selectedModelSetup
        readyActivationTask = Task { [weak self] in
            guard let self else { return }
            await llm.setBackend(selection.backend)
            await llm.configure(selection.language)
            await transcription.configureBackend(selection.backend)
            await transcription.configureSpeechSettings(selection.speech)
            await transcription.configureSpeakerDetection(selection.diarization)
            guard !Task.isCancelled, modelReadiness.isReady, selectedModelSetup == selection else { return }
            boundModelSetup = selection
            if !servicesStarted { servicesStarted = true; startLoadedServices() }
            await transcription.setModelsReady(true)
            await transcription.resumePending(root: root)
            aiStatus = .downloaded
            scanForSemanticCandidates()
            readyActivationTask = nil
        }
    }

    private func startLoadedServices() {
        if meetingDetectionEnabled {
            Task { [meetingDetector] in
                await meetingDetector.start(
                    onDetected: { [weak self] meeting in
                        guard let self, self.meetingDetectionEnabled
                        else { return }
                        self.onMeetingDetected?(meeting)
                    },
                    onEnded: { [weak self] meeting in
                        guard let self, self.meetingDetectionEnabled
                        else { return }
                        self.onMeetingEnded?(meeting)
                    }
                )
            }
        }
        if libraryChangeMonitor == nil {
            let monitor = LibraryChangeMonitor(
                recordingRoot: root,
                knowledgeRoot: knowledgeRoot
            ) { [weak self, transcription, root] changes in
                guard let self else { return }
                if changes.content { self.refreshLibrary() }
                if changes.semantics {
                    self.refreshSemantics()
                    self.scanForSemanticCandidates()
                }
                if changes.pendingTranscription {
                    Task { await transcription.resumePending(root: root) }
                }
            }
            libraryChangeMonitor = monitor
            monitor.start(initialAssetIdentities: initialAssetIdentities)
            initialAssetIdentities.removeAll()
        }
        // Cover changes arriving between the initial read and watcher setup.
        // This is a single background refresh, not an idle polling timer.
        refreshLibrary()
        scanForSemanticCandidates()
    }

    func shutdown() {
        setupIsShuttingDown = true
        modelReadiness.shutdown()
        modelSetupTask?.cancel()
        readyActivationTask?.cancel()
        globalShortcuts.stop()
        if isRecording {
            stopRecording()
        }
        isPreparingRecording = false
        Task { [meetingDetector] in await meetingDetector.stop() }
        libraryChangeMonitor?.stop()
        libraryChangeMonitor = nil
        startupServicesTask?.cancel()
        startupServicesTask = nil
        initialLibraryTask?.cancel()
        initialLibraryTask = nil
        libraryLoadTask?.cancel()
        libraryLoadTask = nil
        libraryRefreshQueued = false
        queuedRefreshGeneratesTitles = false
        aiPreparationTask?.cancel()
        aiPreparationTask = nil
        aiPreparationID = nil
        aiDownloadStallTask?.cancel()
        aiDownloadStallTask = nil
        semanticAnalysisTask?.cancel()
        semanticAnalysisTask = nil
        semanticProcessingSourceID = nil
        semanticProcessingLabel = nil
    }

    func finishShutdown() async {
        await dictation.finishShutdown()
        await QVACRuntime.shared.shutdown()
    }

    func transcribeDictation(_ directory: URL) async throws -> String {
        guard canUseWorkspace else { throw ModelReadinessError.requiredModelsUnavailable }
        if directory.deletingLastPathComponent().standardizedFileURL.path != root.standardizedFileURL.path {
            outboxDictationSessionIDs.insert(directory.lastPathComponent)
        } else {
            reloadRecordings() // Refresh content without changing the current app/selection.
        }
        let document = try await transcription.transcribeDictation(directory)
        return document.segments.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func prepareForTranscription() async {
        guard aiBackend == .qvac else { return }
        await llm.suspendForTranscription()
    }

    func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    func startRecording() {
        guard requireWorkspaceReady() else { return }
        guard !isRecording, !isPreparingRecording else { return }
        resetAudioLevels()
        do {
            try beginRecording()
        } catch {
            handleRecordingStartFailure(error)
        }
    }

    func resumeRecording(_ recording: RecordingItem) {
        guard requireWorkspaceReady() else { return }
        guard !isRecording, !isPreparingRecording else { return }
        isPreparingRecording = true
        do {
            try beginRecording(resuming: recording)
        } catch {
            handleRecordingStartFailure(error)
        }
        isPreparingRecording = false
    }

    func stopRecording() {
        guard let session else { return }
        flushLiveRecordingTitle(to: session.dir)
        flushLiveNotes(to: session.dir)
        let manifest = session.stop()
        let directory = session.dir
        let stoppedRecording = RecordingItem.stoppedCapture(
            in: directory,
            manifest: manifest,
            title: liveRecordingTitle,
            notes: liveNotes,
            previous: recordings.first { $0.id == directory.lastPathComponent }
        )
        self.session = nil
        liveRecordingTitle = ""
        liveNotes = ""
        recordingStartedAt = nil
        recordingElapsedBaseSeconds = 0
        recordingSessionID = nil
        ticker?.invalidate()
        ticker = nil
        isRecording = false
        recordingElapsed = "0:00"
        resetAudioLevels()
        onRecordingStateChange?(false, nil)
        showStoppedRecording(stoppedRecording)
        reloadRecordings()
        Task { [transcription] in await transcription.enqueue(directory) }
    }

    /// This is only the in-app meeting flow. Global dictation refreshes content
    /// without changing selection or activating a window in the external app.
    func showStoppedRecording(_ recording: RecordingItem) {
        stoppedRecordingsAwaitingRefresh[recording.id] = recording
        recordings.removeAll { $0.id == recording.id }
        recordings.append(recording)
        recordings.sort { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
        selectedRecordingID = recording.id
        selectedTimelineItemID = "recording:\(recording.id)"
        timelineSearch = ""
        timelineFilters.insert(.recording)
        section = .timeline
    }

    /// A refresh started before Stop must not remove the newly saved row or
    /// briefly restore a resumed recording's old duration.
    func recordingSnapshotAfterRefresh(_ refreshed: [RecordingItem]) -> [RecordingItem] {
        var merged = refreshed
        for (id, stopped) in stoppedRecordingsAwaitingRefresh {
            if let loaded = refreshed.first(where: { $0.id == id }),
               loaded.durationSeconds >= stopped.durationSeconds,
               (loaded.endedAt ?? .distantPast) >= (stopped.endedAt ?? .distantPast) {
                stoppedRecordingsAwaitingRefresh.removeValue(forKey: id)
            } else {
                merged.removeAll { $0.id == id }
                merged.append(stopped)
            }
        }
        return merged.sorted { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
    }

    private func beginRecording(resuming recording: RecordingItem? = nil) throws {
        resetAudioLevels()
        let newSession: RecordingSession
        if let recording {
            newSession = try RecordingSession(resuming: recording) {
                [weak self] source, level in
                Task { @MainActor [weak self] in
                    self?.recordAudioLevel(level, from: source)
                }
            }
        } else {
            newSession = try RecordingSession(root: root) {
                [weak self] source, level in
                Task { @MainActor [weak self] in
                    self?.recordAudioLevel(level, from: source)
                }
            }
        }

        try newSession.start()
        session = newSession
        recordingStartedAt = newSession.startedAt
        recordingElapsedBaseSeconds = newSession.elapsedBaseSeconds
        recordingSessionID = newSession.dir.lastPathComponent
        liveRecordingTitle = recording?.title ?? ""
        liveNotes = recording?.notes ?? ""
        isRecording = true
        recordingElapsed = Self.clock(recordingElapsedBaseSeconds)
        if let recording {
            selectedRecordingID = recording.id
            selectedTimelineItemID = "recording:\(recording.id)"
            section = .timeline
        }
        onRecordingStateChange?(true, recordingElapsed)
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.tickRecording() }
        }
    }

    private func handleRecordingStartFailure(_ error: Error) {
        resetAudioLevels()
        appError = "Couldn’t start recording: \(error)"
        notifyUser(title: "Recording failed", body: error.localizedDescription)
    }

    func reloadRecordings(selecting recordingID: String? = nil) {
        if let recordingID {
            selectedRecordingID = recordingID
            selectedTimelineItemID = "recording:\(recordingID)"
        } else if let selectedTimelineItemID,
                  selectedTimelineItemID.hasPrefix("recording:") {
            // Passive reloads update content only. In particular, do not
            // reinterpret an iCloud/transcription write that briefly hides a
            // directory as a request to navigate somewhere else.
            selectedRecordingID = String(selectedTimelineItemID.dropFirst(10))
        }
        requestLibraryRefresh(refreshGeneratedTitles: true)
    }

    func refreshLibrary() {
        requestLibraryRefresh(refreshGeneratedTitles: false)
    }

    private func requestLibraryRefresh(refreshGeneratedTitles: Bool) {
        guard hasLoadedInitialLibrary else { return }
        guard libraryLoadTask == nil else {
            libraryRefreshQueued = true
            queuedRefreshGeneratesTitles = queuedRefreshGeneratesTitles
                || refreshGeneratedTitles
            return
        }

        let loader = libraryLoader
        libraryLoadTask = Task { [weak self] in
            let snapshot = await loader.load(refreshGeneratedTitles: refreshGeneratedTitles)
            guard let self, !Task.isCancelled else { return }

            libraryLoadTask = nil
            if snapshot.changed { applyLibrarySnapshot(snapshot) }

            if libraryRefreshQueued {
                let generatesTitles = queuedRefreshGeneratesTitles
                libraryRefreshQueued = false
                queuedRefreshGeneratesTitles = false
                requestLibraryRefresh(
                    refreshGeneratedTitles: generatesTitles
                )
            }
        }
    }

    private func applyLibrarySnapshot(_ snapshot: LibrarySnapshot) {
        // Load the complete snapshot before publishing either collection.
        // Publishing half a snapshot used to make SwiftUI reconcile selection
        // against an intermediate timeline and write the previous row back.
        let selectionBeforeRefresh = selectedTimelineItemID
        recordings = recordingSnapshotAfterRefresh(snapshot.recordings)
        knowledgeItems = snapshot.knowledgeItems
        enqueueNewSourceProcessing()
        refreshSemantics()
        selectedTimelineItemID = Self.selectionAfterPassiveRefresh(
            current: selectionBeforeRefresh,
            availableIDs: timelineItems.map(\.id)
        )

        if let selectedTimelineItemID,
           selectedTimelineItemID.hasPrefix("recording:") {
            selectedRecordingID = String(selectedTimelineItemID.dropFirst(10))
        }
        scanForSemanticCandidates()
    }

    nonisolated static func selectionAfterPassiveRefresh(
        current: String?,
        availableIDs _: [String]
    ) -> String? {
        // Availability is content state, not navigation state. iCloud and
        // transcript writes can make an item temporarily unreadable; only a
        // user action or confirmed deletion may change selection.
        current
    }

    func renameSelectedRecording(to title: String) {
        guard let recording = selectedRecording else { return }
        do {
            try RecordingLibrary.saveTitle(title, for: recording)
            if isRecording, recordingSessionID == recording.id {
                liveRecordingTitle = title.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
            }
            reloadRecordings(selecting: recording.id)
        } catch {
            appError = "Couldn’t rename recording: \(error.localizedDescription)"
        }
    }

    func openRecordingsFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    func openKnowledgeFolder() {
        try? FileManager.default.createDirectory(
            at: knowledgeRoot,
            withIntermediateDirectories: true
        )
        NSWorkspace.shared.open(knowledgeRoot)
    }

    func openAudio(_ url: URL?) {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }

    func updateLiveNotes(_ notes: String) {
        liveNotes = notes
        guard let directory = session?.dir else { return }

        notesSaveTask?.cancel()
        notesSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            do {
                try await Task.detached(priority: .utility) {
                    try RecordingLibrary.saveNotes(notes, to: directory)
                }.value
            } catch {
                self?.appError = "Couldn’t save recording notes: \(error.localizedDescription)"
            }
        }
    }

    func updateLiveRecordingTitle(_ title: String) {
        liveRecordingTitle = title
        guard let directory = session?.dir else { return }

        titleSaveTask?.cancel()
        titleSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            guard !title.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty else { return }
            do {
                try RecordingLibrary.saveTitle(title, to: directory)
            } catch {
                self?.appError = "Couldn’t save recording title: \(error.localizedDescription)"
            }
        }
    }

    func createNote() {
        guard requireWorkspaceReady() else { return }
        do {
            let item = try KnowledgeLibrary.createNote(in: knowledgeRoot)
            reloadKnowledge(selecting: item.id)
            section = .timeline
        } catch {
            appError = "Couldn’t create a note: \(error.localizedDescription)"
        }
    }

    func chooseDocuments() {
        guard requireWorkspaceReady() else { return }
        presentOpenPanel(
            title: "Add documents to QVAC Radiant",
            types: documentTypes
        ) { [weak self] urls in
            self?.importKnowledgeFiles(urls, requestedKind: .document)
        }
    }

    func chooseImages() {
        guard requireWorkspaceReady() else { return }
        presentOpenPanel(
            title: "Add images to QVAC Radiant",
            types: [.image]
        ) { [weak self] urls in
            self?.importKnowledgeFiles(urls, requestedKind: .image)
        }
    }

    func chooseAudioRecordings() {
        guard requireWorkspaceReady() else { return }
        presentOpenPanel(
            title: "Add audio recordings to QVAC Radiant",
            types: [.audio]
        ) { [weak self] urls in
            self?.importAudioFiles(urls)
        }
    }

    func ingestDroppedFiles(_ urls: [URL]) {
        guard requireWorkspaceReady() else { return }
        guard !urls.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            var lastSelection: String?
            for (index, url) in urls.enumerated() {
                guard canUseWorkspace else { break }
                ingestionState = IngestionState(
                    completed: index,
                    total: urls.count,
                    currentName: url.lastPathComponent
                )
                do {
                    let type = contentType(for: url)
                    if type?.conforms(to: .audio) == true {
                        let item = try await importAudioFile(url)
                        lastSelection = "recording:\(item.id)"
                    } else {
                        let kind: KnowledgeItemKind =
                            type?.conforms(to: .image) == true ? .image : .document
                        let item = try await importKnowledgeFile(
                            url,
                            requestedKind: kind
                        )
                        lastSelection = "knowledge:\(item.id.uuidString)"
                        reloadKnowledge(selecting: item.id)
                    }
                } catch {
                    appError = "Couldn’t add \(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
            ingestionState = nil
            if let lastSelection {
                selectedTimelineItemID = lastSelection
                selectTimelineItem(lastSelection)
                section = .timeline
            }
        }
    }

    func renameKnowledgeItem(_ itemID: UUID, to title: String) {
        guard let item = knowledgeItems.first(where: { $0.id == itemID }) else { return }
        do {
            try KnowledgeLibrary.saveTitle(title, for: item)
            reloadKnowledge(selecting: itemID)
        } catch {
            appError = "Couldn’t rename this item: \(error.localizedDescription)"
        }
    }

    func updateKnowledgeContent(_ content: String, itemID: UUID) {
        guard let item = knowledgeItems.first(where: { $0.id == itemID }) else { return }
        scheduleKnowledgeSave(itemID: itemID) { try KnowledgeLibrary.saveContent(content, for: item) }
    }

    func updateKnowledgeNotes(_ notes: String, itemID: UUID) {
        guard let item = knowledgeItems.first(where: { $0.id == itemID }) else { return }
        scheduleKnowledgeSave(itemID: itemID) {
            try KnowledgeLibrary.saveAdditionalNotes(notes, for: item)
        }
    }

    func updateRecordingNotes(_ notes: String, recordingID: String) {
        guard let recording = recordings.first(where: { $0.id == recordingID }) else { return }
        notesSaveTask?.cancel()
        notesSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do {
                try await Task.detached(priority: .utility) {
                    try RecordingLibrary.saveNotes(
                        notes,
                        to: recording.directory
                    )
                }.value
                self?.reloadRecordings()
            } catch {
                self?.appError = "Couldn’t save recording notes: \(error.localizedDescription)"
            }
        }
    }

    func updateSpeakerNames(
        _ names: [String: String],
        recordingID: String
    ) {
        guard let recording = recordings.first(where: { $0.id == recordingID })
        else { return }
        do {
            try RecordingLibrary.saveSpeakerNames(names, for: recording)
            reloadRecordings(selecting: recordingID)
        } catch {
            appError = "Couldn’t save speaker names: \(error.localizedDescription)"
        }
    }

    func updateTranscriptCorrection(
        source: String,
        replacement: String,
        recordingID: String
    ) {
        guard let recording = recordings.first(where: { $0.id == recordingID })
        else { return }
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty, !replacement.isEmpty else {
            appError = "Enter both the transcript term and its correct form."
            return
        }

        let sourceID = "recording:\(recordingID)"
        let hadPresentation = ContentPresentationStore.load(
            from: recording.directory
        ) != nil
        let hadSummary = RecordingSummaryStore.load(
            from: recording.directory
        ) != nil
        do {
            try RecordingLibrary.saveCorrection(
                source: source,
                replacement: replacement,
                for: recording
            )
            try? semanticStore.resetProcessing(sourceID: sourceID)
            reloadRecordings(selecting: recordingID)
            if hadPresentation {
                requestedPresentationSourceIDs.removeAll { $0 == sourceID }
                requestedPresentationSourceIDs.insert(sourceID, at: 0)
            }
            if hadSummary {
                requestedSummarySourceIDs.removeAll { $0 == sourceID }
                requestedSummarySourceIDs.insert(sourceID, at: 0)
            }
            refreshSemantics()
            scanForSemanticCandidates()
        } catch {
            appError = "Couldn’t save this terminology correction: "
                + error.localizedDescription
        }
    }

    func splitRecording(
        _ recording: RecordingItem,
        before segment: TranscriptDocument.Segment
    ) {
        guard splittingRecordingID == nil, !isRecording else { return }
        splittingRecordingID = recording.id
        Task { [weak self, transcription] in
            guard let self else { return }
            let canEdit = await transcription.prepareForExclusiveMutation(
                recording.directory
            )
            guard canEdit else {
                splittingRecordingID = nil
                appError = "This recording is still being transcribed. Wait for it to finish, then split it."
                return
            }
            do {
                let newItem = try await RecordingLibrary.splitTranscript(
                    recording,
                    at: segment.startMs
                )
                try? semanticStore.resetProcessing(
                    sourceID: "recording:\(recording.id)"
                )
                reloadRecordings(selecting: newItem.id)
                refreshSemantics()
                scanForSemanticCandidates()
            } catch {
                appError = "Couldn’t split this recording: "
                    + error.localizedDescription
            }
            splittingRecordingID = nil
        }
    }

    func createTask() {
        guard requireWorkspaceReady() else { return }
        do {
            let task = try semanticStore.createTask()
            refreshSemantics()
            selectedTaskID = task.id
            section = .tasks
        } catch {
            appError = "Couldn’t create the task: \(error.localizedDescription)"
        }
    }

    func saveTask(_ task: SharedTask) {
        do {
            try semanticStore.saveTask(task)
            refreshSemantics()
            selectedTaskID = task.id
        } catch {
            appError = "Couldn’t save the task: \(error.localizedDescription)"
        }
    }

    func toggleTaskCompletion(_ task: SharedTask) {
        var updated = task
        updated.isCompleted.toggle()
        saveTask(updated)
    }

    func deleteTask(_ task: SharedTask) {
        do {
            try semanticStore.deleteTask(task.id)
            refreshSemantics()
            if selectedTaskID == task.id {
                selectedTaskID = tasks.first?.id
            }
        } catch {
            appError = "Couldn’t delete the task: \(error.localizedDescription)"
        }
    }

    func setTaskCompletion(_ taskIDs: Set<UUID>, completed: Bool) {
        do {
            for var task in tasks where taskIDs.contains(task.id) {
                task.isCompleted = completed
                try semanticStore.saveTask(task)
            }
            refreshSemantics()
        } catch {
            appError = "Couldn’t update the selected tasks: \(error.localizedDescription)"
        }
    }

    func deleteTasks(_ taskIDs: Set<UUID>) {
        do {
            for id in taskIDs {
                try semanticStore.deleteTask(id)
            }
            refreshSemantics()
        } catch {
            appError = "Couldn’t delete the selected tasks: \(error.localizedDescription)"
        }
    }

    func createEntity(kind: SharedSemanticEntityKind) {
        guard requireWorkspaceReady() else { return }
        let entity = SharedSemanticEntity(
            kind: kind,
            name: "New \(kind.singularName.lowercased())"
        )
        do {
            try semanticStore.saveEntity(entity)
            refreshSemantics()
            selectedEntityID = entity.id
            section = Self.section(for: kind)
        } catch {
            appError = "Couldn’t create the \(kind.singularName.lowercased()): "
                + error.localizedDescription
        }
    }

    func saveEntity(_ entity: SharedSemanticEntity) {
        do {
            try semanticStore.saveEntity(entity)
            refreshSemantics()
            selectedEntityID = entity.id
        } catch {
            appError = "Couldn’t save this item: \(error.localizedDescription)"
        }
    }

    func deleteEntity(_ entity: SharedSemanticEntity) {
        do {
            try semanticStore.deleteEntity(entity.id)
            refreshSemantics()
            if selectedEntityID == entity.id {
                selectedEntityID = entities.first {
                    $0.kind == entity.kind
                }?.id
            }
        } catch {
            appError = "Couldn’t delete this item: \(error.localizedDescription)"
        }
    }

    func deleteEntities(_ entityIDs: Set<UUID>) {
        do {
            for id in entityIDs {
                try semanticStore.deleteEntity(id)
            }
            refreshSemantics()
        } catch {
            appError = "Couldn’t delete the selected items: \(error.localizedDescription)"
        }
    }

    func entities(of kind: SharedSemanticEntityKind) -> [SharedSemanticEntity] {
        entities.filter { $0.kind == kind }
    }

    func semanticReview(for sourceID: String) -> SharedSemanticReview? {
        semanticReviews.first { $0.sourceID == sourceID }
    }

    func requestSemanticExtraction(for sourceID: String) {
        guard requireWorkspaceReady() else { return }
        guard semanticSources().contains(where: { $0.sourceID == sourceID })
        else {
            appError = "There isn’t enough text in this item to extract tasks or details yet."
            return
        }
        if !requestedSemanticSourceIDs.contains(sourceID) {
            requestedSemanticSourceIDs.append(sourceID)
        }
        automaticSemanticSourceIDs.removeAll { $0 == sourceID }
        persistAutomaticProcessingQueues()
        scanForSemanticCandidates()
    }

    func acceptSemanticReview(
        _ review: SharedSemanticReview,
        selectedCandidateIDs: Set<UUID>
    ) {
        do {
            try semanticStore.acceptReview(
                review,
                selectedCandidateIDs: selectedCandidateIDs
            )
            refreshSemantics()
        } catch {
            appError = "Couldn’t add these findings: \(error.localizedDescription)"
        }
    }

    func dismissSemanticReview(_ review: SharedSemanticReview) {
        do {
            try semanticStore.dismissReview(review)
            refreshSemantics()
        } catch {
            appError = "Couldn’t dismiss these findings: \(error.localizedDescription)"
        }
    }

    func openSemanticSource(_ source: SharedSemanticSourceReference) {
        section = .timeline
        selectTimelineItem(source.itemID)
        if source.itemID.hasPrefix("recording:"),
           let startMs = source.startMs {
            transcriptJump = TranscriptJump(
                recordingID: String(source.itemID.dropFirst(10)),
                startMs: startMs
            )
        } else if source.itemID.hasPrefix("knowledge:"),
                  let id = UUID(
                    uuidString: String(source.itemID.dropFirst(10))
                  ) {
            knowledgeJump = KnowledgeJump(itemID: id, page: source.page)
        }
    }

    func toggleTimelineFilter(_ kind: TimelineItemKind) {
        if timelineFilters.contains(kind) {
            timelineFilters.remove(kind)
        } else {
            timelineFilters.insert(kind)
        }
    }

    func selectTimelineItem(_ id: String?) {
        selectedTimelineItemID = id
        guard let id else { return }
        if id.hasPrefix("recording:") {
            selectedRecordingID = String(id.dropFirst(10))
        }
    }

    func setMeetingDetectionEnabled(_ enabled: Bool) {
        meetingDetectionEnabled = enabled
        preferences.set(enabled, forKey: Self.meetingDetectionKey)
        Task { [meetingDetector] in
            if enabled {
                await meetingDetector.start(
                    onDetected: { [weak self] meeting in
                        guard let self, self.meetingDetectionEnabled
                        else { return }
                        self.onMeetingDetected?(meeting)
                    },
                    onEnded: { [weak self] meeting in
                        guard let self, self.meetingDetectionEnabled
                        else { return }
                        self.onMeetingEnded?(meeting)
                    }
                )
            } else {
                await meetingDetector.stop()
            }
        }
    }

    func createThread(scope: ChatScope = .all) {
        // Never save an empty temporary thread list over an unhydrated library.
        guard requireWorkspaceReady() else { return }
        let thread = ChatThread(scope: scope)
        threads.insert(thread, at: 0)
        selectedThreadID = thread.id
        section = .chats
        persistThreads()
    }

    func setScope(_ scope: ChatScope, for threadID: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == threadID }) else { return }
        threads[index].scope = scope
        threads[index].updatedAt = Date()
        persistThreads()
    }

    func renameThread(_ threadID: UUID, to title: String) {
        guard let index = threads.firstIndex(where: { $0.id == threadID }) else { return }
        let sanitizedTitle = title.replacingOccurrences(of: "\n", with: " ")
        guard threads[index].title != sanitizedTitle else { return }
        threads[index].title = sanitizedTitle
        threads[index].titleIsManual = true
        threads[index].updatedAt = Date()
        requestedThreadTitles.removeAll { $0.threadID == threadID }
        persistThreads()
    }

    func regenerateThreadTitle(_ threadID: UUID) {
        guard requireWorkspaceReady() else { return }
        guard let thread = threads.first(where: { $0.id == threadID }) else { return }
        requestedThreadTitles.removeAll { $0.threadID == threadID }
        requestedThreadTitles.insert(
            ThreadTitleRequest(
                threadID: threadID,
                reportsErrors: true,
                expectedTitle: thread.title
            ),
            at: 0
        )
        scanForSemanticCandidates()
    }

    func regeneratePresentation(for item: TimelineItem) {
        guard requireWorkspaceReady() else { return }
        failedPresentationKeys = failedPresentationKeys.filter {
            !$0.hasPrefix(item.id + "|")
        }
        automaticPresentationSourceIDs.removeAll { $0 == item.id }
        persistAutomaticProcessingQueues()
        requestedPresentationSourceIDs.removeAll { $0 == item.id }
        requestedPresentationSourceIDs.insert(item.id, at: 0)
        scanForSemanticCandidates()
    }

    func regenerateSummary(for recording: RecordingItem) {
        regenerateSummary(for: .recording(recording))
    }

    func regenerateSummary(for item: TimelineItem) {
        guard requireWorkspaceReady() else { return }
        let sourceID = item.id
        automaticSummarySourceIDs.removeAll { $0 == sourceID }
        persistAutomaticProcessingQueues()
        requestedSummarySourceIDs.removeAll { $0 == sourceID }
        requestedSummarySourceIDs.insert(sourceID, at: 0)
        scanForSemanticCandidates()
    }

    func regenerateTranscript(for recording: RecordingItem) {
        guard requireWorkspaceReady() else { return }
        Task { [weak self, transcription] in
            do {
                try await transcription.regenerate(recording.directory)
            } catch {
                self?.appError = "Couldn’t regenerate this transcript: "
                    + error.localizedDescription
            }
        }
    }

    func requestDeleteThread(_ thread: ChatThread) {
        deletionRequest = .thread(id: thread.id, title: thread.title)
    }

    func requestDeleteRecording(_ recording: RecordingItem) {
        deletionRequest = .recording(id: recording.id, title: recording.title)
    }

    func requestDeleteKnowledgeItem(_ item: KnowledgeItem) {
        deletionRequest = .knowledge(id: item.id, title: item.title)
    }

    func requestDeleteThreads(_ ids: Set<UUID>) {
        let existing = ids.intersection(Set(threads.map(\.id)))
        guard !existing.isEmpty else { return }
        deletionRequest = .threads(ids: existing, count: existing.count)
    }

    func requestDeleteTimelineItems(_ ids: Set<String>) {
        let recordings = Set(
            self.recordings
                .filter { ids.contains("recording:\($0.id)") }
                .map(\.id)
        )
        let knowledge = Set(
            knowledgeItems
                .filter { ids.contains("knowledge:\($0.id.uuidString)") }
                .map(\.id)
        )
        let count = recordings.count + knowledge.count
        guard count > 0 else { return }
        if let activeID = recordingSessionID, recordings.contains(activeID) {
            appError = "Stop the active recording before moving it to Trash."
            return
        }
        deletionRequest = .timelineItems(
            recordingIDs: recordings,
            knowledgeIDs: knowledge,
            count: count
        )
    }

    func cancelDeletion() {
        deletionRequest = nil
    }

    func confirmDeletion(_ request: DeletionRequest) {
        deletionRequest = nil
        switch request {
        case .thread(let id, _):
            deleteThread(id)
        case .recording(let id, _):
            moveRecordingToTrash(id)
        case .knowledge(let id, _):
            moveKnowledgeToTrash(id)
        case .threads(let ids, _):
            deleteThreads(ids)
        case .timelineItems(let recordingIDs, let knowledgeIDs, _):
            moveTimelineItemsToTrash(
                recordingIDs: recordingIDs,
                knowledgeIDs: knowledgeIDs
            )
        }
    }

    func openSource(_ source: ChatSource) {
        guard requireWorkspaceReady() else { return }
        if let itemID = source.knowledgeItemID {
            selectedTimelineItemID = "knowledge:\(itemID.uuidString)"
            knowledgeJump = KnowledgeJump(itemID: itemID, page: source.page)
            section = .timeline
            return
        }
        selectedRecordingID = source.recordingID
        selectedTimelineItemID = "recording:\(source.recordingID)"
        transcriptJump = TranscriptJump(
            recordingID: source.recordingID,
            startMs: source.startMs
        )
        section = .timeline
    }

    func sendChatMessage() {
        guard requireWorkspaceReady() else { return }
        let question = chatDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isAnswering else { return }
        if selectedThreadID == nil {
            createThread()
        }
        guard let threadID = selectedThreadID,
              let index = threads.firstIndex(where: { $0.id == threadID })
        else { return }

        chatDraft = ""
        chatError = nil
        chatContextStatus = nil
        let userMessage = ChatMessage(role: .user, content: question)
        threads[index].messages.append(userMessage)
        threads[index].updatedAt = Date()
        if threads[index].messages.count == 1,
           !threads[index].titleIsManual {
            threads[index].title = Self.threadTitle(from: question)
        }
        let scope = threads[index].scope
        let conversation = threads[index].messages
        let retrievalQuery = conversation
            .filter { $0.role == .user }
            .suffix(3)
            .map(\.content)
            .joined(separator: "\n")
        let recordingsSnapshot = recordings
        let knowledgeSnapshot = knowledgeItems
        let retrievalLimit = ChatRetrievalPolicy.excerptLimit(
            contextTokens: selectedModelPlan.contextTokens,
            query: retrievalQuery
        )
        let retrievalCharacterBudget = ChatRetrievalPolicy.characterBudget(
            contextTokens: selectedModelPlan.contextTokens,
            query: retrievalQuery
        )
        persistThreads()
        chatStage = .retrieving
        // Interactive questions preempt automatic titles, summaries, and
        // semantic extraction. Background work resumes when chat is idle.
        semanticAnalysisTask?.cancel()
        semanticAnalysisTask = nil
        semanticProcessingLabel = nil
        semanticProcessingSourceID = nil

        Task { [weak self, llm] in
            guard let self else { return }
            var streamingResponseID: UUID?
            do {
                let retrieval = await Task.detached(priority: .userInitiated) {
                    let effectiveScope = TranscriptRetriever.resolvedScope(
                        query: retrievalQuery,
                        recordings: recordingsSnapshot,
                        requestedScope: scope
                    )
                    let transcripts = TranscriptRetriever.retrieve(
                        query: retrievalQuery,
                        recordings: recordingsSnapshot,
                        scope: effectiveScope,
                        limit: retrievalLimit,
                        characterBudget: retrievalCharacterBudget
                    )
                    let knowledge = effectiveScope.kind == .allRecordings
                        ? KnowledgeRetriever.retrieve(
                            query: retrievalQuery,
                            items: knowledgeSnapshot,
                            limit: retrievalLimit,
                            characterBudget: retrievalCharacterBudget
                        )
                        : []
                    let chunks = RetrievedContext.interleave(
                        transcripts: transcripts,
                        knowledge: knowledge,
                        limit: retrievalLimit,
                        characterBudget: retrievalCharacterBudget
                    )
                    return (chunks: chunks, scope: effectiveScope)
                }.value
                if retrieval.scope != scope,
                   let currentIndex = threads.firstIndex(where: { $0.id == threadID }),
                   threads[currentIndex].scope == scope {
                    threads[currentIndex].scope = retrieval.scope
                    threads[currentIndex].updatedAt = Date()
                    persistThreads()
                }
                let contextCharacters = retrieval.chunks.reduce(0) {
                    $0 + $1.text.count + $1.title.count + $1.locator.count
                }
                let approximateTokens = max(1, contextCharacters / 4)
                chatContextStatus = retrieval.chunks.isEmpty
                    ? "No relevant local sources found. Starting the model…"
                    : "Using \(retrieval.chunks.count) relevant source\(retrieval.chunks.count == 1 ? "" : "s") · ~\(approximateTokens.formatted()) context tokens…"
                chatStage = .preparingAI
                try await llm.prepare()
                chatStage = .readingSources
                let responseID = UUID()
                streamingResponseID = responseID
                guard let responseThreadIndex = threads.firstIndex(
                    where: { $0.id == threadID }
                ) else {
                    chatStage = .idle
                    chatContextStatus = nil
                    return
                }
                threads[responseThreadIndex].messages.append(
                    ChatMessage(
                        id: responseID,
                        role: .assistant,
                        content: ""
                    )
                )

                let stream = try await llm.stream(
                    systemPrompt: Self.systemPrompt(
                        chunks: retrieval.chunks,
                        scope: retrieval.scope
                    ),
                    messages: conversation,
                    maxTokens: ChatRetrievalPolicy.responseTokenLimit
                )
                var streamedAnswer = ""
                for try await chunk in stream {
                    if !chunk.isEmpty {
                        chatStage = .generating
                        chatContextStatus = nil
                    }
                    streamedAnswer += chunk
                    guard let currentIndex = threads.firstIndex(
                        where: { $0.id == threadID }
                    ),
                    let messageIndex = threads[currentIndex].messages.firstIndex(
                        where: { $0.id == responseID }
                    ) else {
                        continue
                    }
                    threads[currentIndex].messages[messageIndex].content = streamedAnswer
                }

                let answer = BuiltInLLMEngine.clean(streamedAnswer)
                guard !answer.isEmpty else {
                    throw BuiltInLLMEngine.EngineError.emptyResponse
                }
                guard let currentIndex = threads.firstIndex(where: { $0.id == threadID }) else {
                    chatStage = .idle
                    chatContextStatus = nil
                    return
                }
                guard let messageIndex = threads[currentIndex].messages.firstIndex(
                    where: { $0.id == responseID }
                ) else {
                    chatStage = .idle
                    chatContextStatus = nil
                    return
                }
                threads[currentIndex].messages[messageIndex].content = answer
                threads[currentIndex].messages[messageIndex].sources = Self.citedSources(
                    answer: answer,
                    chunks: retrieval.chunks
                )
                let shouldGenerateConversationTitle = threads[currentIndex]
                    .messages
                    .filter { $0.role == .user }
                    .count == 1
                threads[currentIndex].updatedAt = Date()
                threads.sort { $0.updatedAt > $1.updatedAt }
                persistThreads()
                chatStage = .idle
                chatContextStatus = nil
                if shouldGenerateConversationTitle,
                   !threads[currentIndex].titleIsManual,
                   !requestedThreadTitles.contains(where: {
                       $0.threadID == threadID
                   }) {
                    requestedThreadTitles.append(
                        ThreadTitleRequest(
                            threadID: threadID,
                            reportsErrors: false,
                            expectedTitle: threads[currentIndex].title
                        )
                    )
                }
                scanForSemanticCandidates()
            } catch {
                if let streamingResponseID,
                   let currentIndex = threads.firstIndex(where: { $0.id == threadID }),
                   let messageIndex = threads[currentIndex].messages.firstIndex(
                       where: { $0.id == streamingResponseID }
                   ) {
                    if threads[currentIndex].messages[messageIndex].content.isEmpty {
                        threads[currentIndex].messages.remove(at: messageIndex)
                    } else {
                        threads[currentIndex].updatedAt = Date()
                        persistThreads()
                    }
                }
                chatError = localAIErrorDescription(error)
                chatStage = .idle
                chatContextStatus = nil
                aiStatus = .failed(localAIErrorDescription(error))
                scanForSemanticCandidates()
            }
        }
    }

    func prepareBuiltInAI(
        expectedModelID: String? = nil,
        expectedBackend: AIBackend? = nil
    ) async {
        guard canUseWorkspace else { return }
        let requestedModelID = expectedModelID ?? selectedModelID
        let requestedBackend = expectedBackend ?? aiBackend
        do {
            try await llm.prepare()
        } catch {
            let cocoaError = error as NSError
            guard !(error is CancellationError),
                  !(cocoaError.domain == NSURLErrorDomain
                    && cocoaError.code == NSURLErrorCancelled)
            else { return }
            guard requestedModelID == selectedModelID,
                  requestedBackend == aiBackend
            else { return }
            aiStatus = .failed(localAIErrorDescription(error))
            if ModelReadinessError.requiresSetup(error) { modelReadiness.invalidate(ModelReadinessError.display(error)) }
        }
    }

    func downloadBuiltInAI() {
        retryModelSetup()
    }

    func restartBuiltInAIDownload() {
        retryModelSetup()
    }

    func pauseBuiltInAIDownload() {
        modelReadiness.pause()
        Task { await transcription.setModelsReady(false) }
        aiPreparationTask?.cancel()
        aiPreparationTask = nil
        aiPreparationID = nil
        aiDownloadStallTask?.cancel()
        aiDownloadStallTask = nil
        aiDownloadIsStalled = false
        aiDownloadBytesPerSecond = 0
        aiDownloadSpeedSample = nil
        aiDownloadSmoothedSpeed = 0
        preferences.removeObject(forKey: Self.pendingModelDownloadKey)
        aiDownloadIsPaused = true
        preferences.set(
            Self.modelDownloadSignature(
                modelID: selectedModelID,
                backend: aiBackend
            ),
            forKey: Self.pausedModelDownloadKey
        )
        preferences.set(
            aiDownloadProgress,
            forKey: Self.pausedModelDownloadProgressKey
        )
        preferences.set(
            Double(aiDownloadCompletedBytes),
            forKey: Self.pausedModelDownloadCompletedBytesKey
        )
        preferences.set(
            Double(aiDownloadTotalBytes),
            forKey: Self.pausedModelDownloadTotalBytesKey
        )
        Task { [llm] in
            await llm.pausePreparation()
        }
    }

    func selectModel(_ modelID: String, downloadAndUse: Bool = true) {
        guard canChangeModelSelection else { return }
        guard let model = AIModelCatalog.models.first(where: { $0.id == modelID }) else {
            modelReadiness.invalidate("The selected language model is unavailable: \(modelID). Choose another model explicitly.")
            return
        }
        let newPlan = AIModelCatalog.plan(for: model, device: deviceProfile)
        guard newPlan.fitsMemoryBudget,
              deviceProfile.totalMemoryBytes >= model.minimumDeviceMemoryBytes
        else {
            appError = "\(model.name) does not fit QVAC Radiant’s 50% memory safety limit on this Mac."
            return
        }

        aiPreparationTask?.cancel()
        aiPreparationTask = nil
        aiPreparationID = nil
        aiDownloadStallTask?.cancel()
        aiDownloadStallTask = nil
        aiDownloadIsStalled = false
        clearPausedModelDownload()
        aiDownloadProgress = 0
        resetDownloadTelemetry()

        selectedModelID = model.id
        selectedModelPlan = newPlan
        preferences.set(model.id, forKey: Self.selectedModelKey)
        if downloadAndUse {
            preferences.set(
                model.id,
                forKey: Self.pendingModelDownloadKey
            )
        }
        markRecommendationHandled()

        let cached = BuiltInLLMEngine.hasCachedModel(
            model,
            in: Config.modelCacheRoot
        )
        aiStatus = aiBackend == .native && cached ? .downloaded : .notDownloaded
        prepareSelectedModels()
    }

    func selectQVACSpeechSettings(_ value: QVACSpeechSettings) {
        guard canChangeModelSelection else { return }
        let settings = value.validated
        guard settings != qvacSpeechSettings else { return }
        qvacSpeechSettings = settings
        if let data = try? JSONEncoder().encode(settings) {
            preferences.set(data, forKey: QVACSpeechSettings.defaultsKey)
        }
        clearPausedModelDownload()
        prepareSelectedModels()
    }

    func selectAIBackend(_ backend: AIBackend) {
        guard backend != aiBackend, canChangeModelSelection else { return }
        aiPreparationTask?.cancel()
        aiPreparationTask = nil
        aiPreparationID = nil
        aiDownloadStallTask?.cancel()
        aiDownloadStallTask = nil
        aiDownloadIsStalled = false
        clearPausedModelDownload()
        aiDownloadProgress = 0
        resetDownloadTelemetry()
        aiBackend = backend
        preferences.set(backend.rawValue, forKey: Self.selectedBackendKey)
        aiStatus = backend == .native
            && BuiltInLLMEngine.hasCachedModel(
                selectedModelPlan.model,
                in: Config.modelCacheRoot
            )
                ? .downloaded
                : .notDownloaded

        prepareSelectedModels()
    }

    func selectSpeakerDetection(_ enabled: Bool) {
        guard canChangeModelSelection else { return }
        speakerDetectionEnabled = enabled
        preferences.set(enabled, forKey: "dropsift.speakers.enabled")
        clearPausedModelDownload()
        prepareSelectedModels()
    }

    private func beginBuiltInAIPreparation(restarting: Bool) {
        clearPausedModelDownload()
        aiDownloadBytesPerSecond = 0
        aiDownloadSpeedSample = nil
        aiDownloadSmoothedSpeed = 0
        preferences.set(
            selectedModelPlan.model.id,
            forKey: Self.pendingModelDownloadKey
        )
        aiDownloadIsStalled = false
        aiDownloadStallTask?.cancel()
        aiDownloadStallTask = nil
        aiPreparationTask?.cancel()
        aiPreparationID = nil

        let requestedModelID = selectedModelID
        let requestedBackend = aiBackend
        let preparationID = UUID()
        aiPreparationID = preparationID
        aiPreparationTask = Task { [weak self, llm] in
            if restarting {
                await llm.cancelPreparation()
            }
            guard let self,
                  !Task.isCancelled,
                  self.selectedModelID == requestedModelID,
                  self.aiBackend == requestedBackend,
                  self.aiPreparationID == preparationID
            else { return }
            await self.prepareBuiltInAI(
                expectedModelID: requestedModelID,
                expectedBackend: requestedBackend
            )
            if self.aiPreparationID == preparationID {
                self.aiPreparationTask = nil
                self.aiPreparationID = nil
            }
        }
    }

    func applyAIState(_ update: LocalAIEngine.StateUpdate) {
        guard update.backend == aiBackend,
              update.modelID == selectedModelID
        else { return }
        let state = update.state
        let priorProgress = aiDownloadProgress
        aiStatus = state
        if case .failed(let detail) = state, detail.contains("[MODEL_SETUP_REQUIRED]") {
            modelReadiness.invalidate(detail.replacingOccurrences(of: "[MODEL_SETUP_REQUIRED] ", with: ""))
            Task { await transcription.setModelsReady(false) }
        }

        switch state {
        case .downloading(let progress):
            let madeProgress = progress.fraction > priorProgress + 0.000_001
            aiDownloadProgress = max(aiDownloadProgress, progress.fraction)
            updateDownloadTelemetry(progress)
            if madeProgress || aiDownloadStallTask == nil {
                aiDownloadIsStalled = false
                scheduleDownloadStallCheck(progress: progress.fraction)
            }
        case .ready:
            aiDownloadStallTask?.cancel()
            aiDownloadStallTask = nil
            aiDownloadIsStalled = false
            aiDownloadProgress = 1
            aiDownloadBytesPerSecond = 0
            aiDownloadSpeedSample = nil
            preferences.removeObject(
                forKey: Self.pendingModelDownloadKey
            )
            clearPausedModelDownload()
            scanForSemanticCandidates()
        case .notDownloaded, .downloaded, .loading, .failed:
            aiDownloadStallTask?.cancel()
            aiDownloadStallTask = nil
            aiDownloadIsStalled = false
            aiDownloadBytesPerSecond = 0
            aiDownloadSpeedSample = nil
            if case .notDownloaded = state {
                if !aiDownloadIsPaused {
                    aiDownloadProgress = 0
                }
            }
        }
    }

    private func scheduleDownloadStallCheck(progress: Double) {
        aiDownloadStallTask?.cancel()
        aiDownloadStallTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard let self, !Task.isCancelled else { return }
            guard case .downloading(let currentProgress) = self.aiStatus,
                  abs(currentProgress.fraction - progress) < 0.000_001
            else { return }

            self.aiDownloadIsStalled = true
            self.aiDownloadBytesPerSecond = 0
            self.aiDownloadStallTask = nil
        }
    }

    private func updateDownloadTelemetry(_ progress: ModelDownloadProgress) {
        aiDownloadCompletedBytes = progress.completedBytes
        aiDownloadTotalBytes = progress.totalBytes
        guard progress.completedBytes > 0 else { return }

        let now = Date()
        guard let sample = aiDownloadSpeedSample else {
            aiDownloadSpeedSample = (progress.completedBytes, now)
            return
        }
        let elapsed = now.timeIntervalSince(sample.date)
        guard elapsed >= 0.35 else { return }
        let addedBytes = progress.completedBytes - sample.bytes
        aiDownloadSpeedSample = (progress.completedBytes, now)
        guard addedBytes >= 0 else {
            aiDownloadSmoothedSpeed = 0
            aiDownloadBytesPerSecond = 0
            return
        }
        let currentSpeed = Double(addedBytes) / elapsed
        aiDownloadSmoothedSpeed = aiDownloadSmoothedSpeed > 0
            ? aiDownloadSmoothedSpeed * 0.65 + currentSpeed * 0.35
            : currentSpeed
        aiDownloadBytesPerSecond = aiDownloadSmoothedSpeed
    }

    private func resetDownloadTelemetry() {
        aiDownloadCompletedBytes = 0
        aiDownloadTotalBytes = 0
        aiDownloadBytesPerSecond = 0
        aiDownloadSpeedSample = nil
        aiDownloadSmoothedSpeed = 0
    }

    func keepSelectedModel() {
        markRecommendationHandled()
        showingModelRecommendation = false
    }

    private func clearPausedModelDownload() {
        aiDownloadIsPaused = false
        preferences.removeObject(forKey: Self.pausedModelDownloadKey)
        preferences.removeObject(
            forKey: Self.pausedModelDownloadProgressKey
        )
        preferences.removeObject(
            forKey: Self.pausedModelDownloadCompletedBytesKey
        )
        preferences.removeObject(
            forKey: Self.pausedModelDownloadTotalBytesKey
        )
    }

    private static func modelDownloadSignature(
        modelID: String,
        backend: AIBackend
    ) -> String {
        backend.rawValue + "|" + modelID
    }

    func useRecommendedModel() {
        let recommendation = recommendedModelPlan
        markRecommendationHandled()
        showingModelRecommendation = false
        selectModel(recommendation.model.id)
    }

    func reviewModelChoices() {
        markRecommendationHandled()
        showingModelRecommendation = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.showingSettings = true
        }
    }

    func isModelCached(_ model: BuiltInModel) -> Bool {
        if aiBackend == .qvac {
            return model.id == selectedModelID && modelReadiness.rows.contains {
                $0.requirement.kind == .language && $0.verified
            }
        }
        return BuiltInLLMEngine.hasCachedModel(model, in: Config.modelCacheRoot)
    }

    func requestDeleteModel(_ model: BuiltInModel) {
        guard isModelCached(model) else { return }
        modelDeletionRequest = model
    }

    func cancelModelDeletion() {
        modelDeletionRequest = nil
    }

    func confirmModelDeletion(_ model: BuiltInModel) {
        guard aiBackend == .native, canChangeModelSelection else { return }
        modelDeletionRequest = nil
        let directory = BuiltInLLMEngine.modelCacheDirectory(
            for: model,
            in: Config.modelCacheRoot
        )
        guard FileManager.default.fileExists(atPath: directory.path) else {
            if model.id == selectedModelID {
                aiStatus = .notDownloaded
            }
            return
        }

        let deletingSelectedModel = model.id == selectedModelID
        if deletingSelectedModel {
            modelReadiness.invalidate("The selected language model is being removed. Retry selected-model setup or explicitly choose another model.")
            aiPreparationTask?.cancel()
            aiPreparationTask = nil
            aiPreparationID = nil
            aiDownloadStallTask?.cancel()
            aiDownloadStallTask = nil
            aiDownloadIsStalled = false
            preferences.removeObject(
                forKey: Self.pendingModelDownloadKey
            )
        }

        Task { [weak self, llm] in
            if deletingSelectedModel {
                await llm.unloadModel(model.id)
            }
            guard let self else { return }
            NSWorkspace.shared.recycle([directory]) { [weak self] _, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error {
                        self.appError =
                            "Couldn’t move \(model.name) to Trash: \(error.localizedDescription)"
                        if deletingSelectedModel {
                            self.aiStatus = .downloaded
                        }
                        return
                    }
                    if deletingSelectedModel {
                        self.aiStatus = .notDownloaded
                    }
                    self.objectWillChange.send()
                }
            }
        }
    }

    func openModelFolder() {
        try? FileManager.default.createDirectory(
            at: modelCacheRoot,
            withIntermediateDirectories: true
        )
        NSWorkspace.shared.open(modelCacheRoot)
    }

    private var shouldOfferModelRecommendation: Bool {
        guard aiBackend == .native else { return false }
        let recommendation = recommendedModelPlan
        guard recommendation.model.id != selectedModelID else { return false }
        return (
            preferences.string(forKey: Self.recommendationKey)
                ?? preferences.string(forKey: Self.legacyRecommendationKey)
                ?? legacyPreferences?.string(forKey: Self.legacyRecommendationKey)
        )
            != recommendationSignature
    }

    private var recommendationSignature: String {
        "v2:\(recommendedModelPlan.model.id):\(deviceProfile.totalMemoryBytes)"
    }

    private func markRecommendationHandled() {
        preferences.set(
            recommendationSignature,
            forKey: Self.recommendationKey
        )
    }

    private var documentTypes: [UTType] {
        let extensions = ["pdf", "txt", "md", "rtf", "rtfd", "html", "htm", "csv", "json", "xml", "doc", "docx"]
        return extensions.compactMap { UTType(filenameExtension: $0) }
    }

    private func contentType(for url: URL) -> UTType? {
        UTType(filenameExtension: url.pathExtension)
    }

    private func presentOpenPanel(
        title: String,
        types: [UTType],
        completion: @escaping ([URL]) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = "Add"
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        completion(panel.urls)
    }

    private func importKnowledgeFiles(
        _ urls: [URL],
        requestedKind: KnowledgeItemKind
    ) {
        guard requireWorkspaceReady() else { return }
        guard !urls.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            var lastID: UUID?
            for (index, url) in urls.enumerated() {
                guard canUseWorkspace else { break }
                ingestionState = IngestionState(
                    completed: index,
                    total: urls.count,
                    currentName: url.lastPathComponent
                )
                do {
                    let item = try await importKnowledgeFile(
                        url,
                        requestedKind: requestedKind
                    )
                    lastID = item.id
                    reloadKnowledge(selecting: item.id)
                } catch {
                    appError = "Couldn’t add \(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
            ingestionState = nil
            if let lastID {
                reloadKnowledge(selecting: lastID)
                section = .timeline
            }
        }
    }

    private func importKnowledgeFile(
        _ url: URL,
        requestedKind: KnowledgeItemKind
    ) async throws -> KnowledgeItem {
        guard canUseWorkspace else { throw ModelReadinessError.requiredModelsUnavailable }
        let resolvedKind: KnowledgeItemKind = contentType(for: url)?
            .conforms(to: .image) == true ? .image : requestedKind
        let extractedBlocks: [KnowledgeBlock]?
        if aiBackend == .qvac, resolvedKind == .image {
            do {
                extractedBlocks = try await QVACImageExtractor.shared.extract(from: url)
            } catch {
                if ModelReadinessError.requiresSetup(error) { modelReadiness.invalidate(ModelReadinessError.display(error)) }
                throw error
            }
        } else {
            extractedBlocks = nil
        }
        let root = knowledgeRoot
        return try await Task.detached(priority: .userInitiated) {
            try KnowledgeLibrary.importFile(
                url,
                as: resolvedKind,
                into: root,
                extractedBlocks: extractedBlocks
            )
        }.value
    }

    private func importAudioFiles(_ urls: [URL]) {
        guard requireWorkspaceReady() else { return }
        guard !urls.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            var lastRecordingID: String?
            for (index, url) in urls.enumerated() {
                guard canUseWorkspace else { break }
                ingestionState = IngestionState(
                    completed: index,
                    total: urls.count,
                    currentName: url.lastPathComponent
                )
                do {
                    let item = try await importAudioFile(url)
                    lastRecordingID = item.id
                } catch {
                    appError = "Couldn’t add \(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
            ingestionState = nil
            if let lastRecordingID {
                reloadRecordings(selecting: lastRecordingID)
                section = .timeline
            }
        }
    }

    /// The same import entry point backs the picker, drops, and isolated GUI QA.
    /// It returns as soon as saved audio is visible in Timeline; ASR is queued.
    @discardableResult
    func importAudioFile(_ url: URL) async throws -> RecordingItem {
        guard canUseWorkspace else { throw ModelReadinessError.requiredModelsUnavailable }
        let directory = try await RecordingLibrary.importAudio(from: url, to: root)
        let item = try await Task.detached(priority: .userInitiated) {
            guard let item = RecordingItem.load(from: directory) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return item
        }.value
        showStoppedRecording(item)
        reloadRecordings()
        await transcription.enqueue(directory)
        return item
    }

    private func reloadKnowledge(selecting itemID: UUID? = nil) {
        if let itemID {
            selectedTimelineItemID = "knowledge:\(itemID.uuidString)"
        }
        requestLibraryRefresh(refreshGeneratedTitles: true)
    }

    private func refreshSemantics() {
        tasks = semanticStore.loadTasks()
        entities = semanticStore.loadEntities()
        semanticReviews = semanticStore.loadPendingReviews()
        if selectedTaskID == nil || !tasks.contains(where: { $0.id == selectedTaskID }) {
            selectedTaskID = tasks.first?.id
        }
        if let selectedEntityID,
           !entities.contains(where: { $0.id == selectedEntityID }) {
            self.selectedEntityID = nil
        }
    }

    private func scanForSemanticCandidates() {
        guard canUseWorkspace, semanticAnalysisTask == nil, chatStage == .idle else { return }

        if let request = requestedThreadTitles.first {
            requestedThreadTitles.removeFirst()
            guard let thread = threads.first(where: {
                $0.id == request.threadID
            }), !thread.messages.isEmpty else {
                scanForSemanticCandidates()
                return
            }

            regeneratingThreadID = thread.id
            let engine = llm
            let conversation = Self.titlePrompt(for: thread)
            semanticAnalysisTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let response = try await engine.complete(
                        systemPrompt: ContentPresentationGenerator
                            .conversationTitleSystemPrompt,
                        messages: [
                            ChatMessage(role: .user, content: conversation),
                        ],
                        maxTokens: 128
                    )
                    try Task.checkCancellation()
                    guard let title = ContentPresentationGenerator.cleanTitle(
                        response
                    ) else {
                        throw CocoaError(.formatting)
                    }
                    if let index = threads.firstIndex(where: {
                        $0.id == request.threadID
                    }),
                       threads[index].title == request.expectedTitle,
                       request.reportsErrors || !threads[index].titleIsManual {
                        threads[index].title = title
                        threads[index].titleIsManual = false
                        threads[index].updatedAt = Date()
                        persistThreads()
                    }
                } catch {
                    if request.reportsErrors, !(error is CancellationError) {
                        chatError = "Couldn’t generate a conversation title: "
                            + error.localizedDescription
                    }
                }
                regeneratingThreadID = nil
                semanticAnalysisTask = nil
                scanForSemanticCandidates()
            }
            return
        }

        guard !requestedSemanticSourceIDs.isEmpty
                || !requestedPresentationSourceIDs.isEmpty
                || !requestedSummarySourceIDs.isEmpty
                || !automaticPresentationSourceIDs.isEmpty
                || !automaticSummarySourceIDs.isEmpty
                || !automaticSemanticSourceIDs.isEmpty
        else { return }
        let sources = semanticSources()
        let manuallyRequestedSource = requestedSemanticSourceIDs
            .compactMap { requestedID in
                sources.first { $0.sourceID == requestedID }
            }
            .first
        if let manuallyRequestedSource {
            requestedSemanticSourceIDs.removeAll {
                $0 == manuallyRequestedSource.sourceID
            }
            do {
                try semanticStore.resetProcessing(
                    sourceID: manuallyRequestedSource.sourceID
                )
                refreshSemantics()
            } catch {
                appError = "Couldn’t re-extract this item: "
                    + error.localizedDescription
                scanForSemanticCandidates()
                return
            }
        }
        let manuallyRequestedPresentation = requestedPresentationSourceIDs
            .compactMap { requestedID in
                sources.first { $0.sourceID == requestedID }
            }
            .first
        if let manuallyRequestedPresentation {
            requestedPresentationSourceIDs.removeAll {
                $0 == manuallyRequestedPresentation.sourceID
            }
        }
        let manuallyRequestedSummary = requestedSummarySourceIDs
            .compactMap { requestedID in
                sources.first { $0.sourceID == requestedID }
            }
            .first
        if let manuallyRequestedSummary {
            requestedSummarySourceIDs.removeAll {
                $0 == manuallyRequestedSummary.sourceID
            }
        }
        let pendingKeys = Set(
            semanticStore.loadPendingReviews().map {
                $0.sourceID + "|" + $0.sourceRevision
            }
        )
        removeCompletedAutomaticSemanticRequests(
            from: sources,
            pendingKeys: pendingKeys
        )
        let automaticSemanticSource = automaticSemanticSourceIDs.compactMap {
            requestedID in
            sources.first { source in
                source.sourceID == requestedID
                    && !source.text.trimmingCharacters(
                        in: .whitespacesAndNewlines
                    ).isEmpty
                    && !semanticStore.isProcessed(
                        sourceID: source.sourceID,
                        revision: source.revision
                    )
                    && !pendingKeys.contains(
                        source.sourceID + "|" + source.revision
                    )
            }
        }.first
        let semanticSource = manuallyRequestedSource
            ?? automaticSemanticSource
        let modelIsCached = canUseWorkspace
        removeCompletedAutomaticPresentationRequests(from: sources)
        removeCompletedAutomaticSummaryRequests(from: sources)
        let automaticPresentationSource = modelIsCached
            ? automaticPresentationSourceIDs.compactMap { requestedID in
                sources.first { source in
                    source.sourceID == requestedID
                        && !source.text.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        ).isEmpty
                        && !failedPresentationKeys.contains(
                            source.sourceID + "|" + source.presentationRevision
                        )
                        && !ContentPresentationStore.isCurrent(
                            in: source.directory,
                            revision: source.presentationRevision
                        )
                }
            }.first
            : nil
        let automaticSummarySource = modelIsCached
            ? automaticSummarySourceIDs.compactMap { requestedID in
                sources.first { source in
                    source.sourceID == requestedID
                        && !source.text.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        ).isEmpty
                        && !RecordingSummaryStore.isCurrent(
                            in: source.directory,
                            revision: source.presentationRevision
                        )
                }
            }.first
            : nil
        let source = manuallyRequestedPresentation
            ?? manuallyRequestedSummary
            ?? manuallyRequestedSource
            ?? automaticPresentationSource
            ?? automaticSummarySource
            ?? semanticSource
        guard let source else {
            refreshSemantics()
            return
        }

        let presentationWasRequested = manuallyRequestedPresentation?.sourceID
            == source.sourceID
        let presentationWasQueued = automaticPresentationSource?.sourceID
            == source.sourceID
        let summaryWasRequested = manuallyRequestedSummary?.sourceID
            == source.sourceID
        let summaryWasQueued = automaticSummarySource?.sourceID
            == source.sourceID
        let semanticsWereQueued = automaticSemanticSource?.sourceID
            == source.sourceID
        let needsPresentation = presentationWasRequested
            || presentationWasQueued
        let needsSummary = summaryWasRequested || summaryWasQueued
        let needsSemantics = semanticSource?.sourceID == source.sourceID
        semanticProcessingLabel = if needsPresentation {
            "Writing title and description for \(source.title)…"
        } else if needsSummary {
            "Summarizing \(source.title)…"
        } else {
            "Organizing \(source.title)…"
        }
        semanticProcessingSourceID = source.sourceID
        metadataGenerationItemID = needsPresentation ? source.sourceID : nil
        summaryGenerationItemID = needsSummary ? source.sourceID : nil
        let store = semanticStore
        let engine = llm
        let modelName = aiBackend == .qvac
            ? "\(selectedModelPlan.model.name) · QVAC"
            : selectedModelPlan.model.name
        semanticAnalysisTask = Task { [weak self] in
            guard let self else { return }
            var presentationSaved = false
            if needsPresentation {
                do {
                    let response = try await engine.complete(
                        systemPrompt: ContentPresentationGenerator.systemPrompt,
                        messages: [
                            ChatMessage(
                                role: .user,
                                content: ContentPresentationGenerator.userPrompt(
                                    kind: source.presentationKind,
                                    currentTitle: source.title,
                                    text: source.text,
                                )
                            ),
                        ],
                        maxTokens: 512,
                        responseFormat: .presentation
                    )
                    try Task.checkCancellation()
                    guard let presentation = ContentPresentationGenerator.parse(
                        response,
                        sourceRevision: source.presentationRevision,
                        model: modelName
                    ) else {
                        throw LocalModelOutputError.unreadableStructuredResponse
                    }
                    if source.sourceID.hasPrefix("recording:") {
                        try RecordingLibrary.saveGeneratedPresentation(
                            presentation,
                            in: source.directory,
                            replacingManualTitle: presentationWasRequested
                        )
                    } else {
                        try KnowledgeLibrary.saveGeneratedPresentation(
                            presentation,
                            in: source.directory,
                            replacingManualTitle: presentationWasRequested
                        )
                    }
                    presentationSaved = true
                } catch {
                    failedPresentationKeys.insert(
                        source.sourceID + "|" + source.presentationRevision
                    )
                    if presentationWasRequested, !(error is CancellationError) {
                        appError = "Couldn’t generate this item’s title and description: "
                            + error.localizedDescription
                    }
                }
            }

            var summarySaved = false
            if needsSummary, !Task.isCancelled {
                do {
                    let response = try await engine.complete(
                        systemPrompt: ContentSummaryGenerator.systemPrompt(
                            kind: source.presentationKind
                        ),
                        messages: [
                            ChatMessage(
                                role: .user,
                                content: ContentSummaryGenerator.userPrompt(
                                    title: source.title,
                                    kind: source.presentationKind,
                                    text: source.text,
                                    detectedSpeakers: source.speakerLabels,
                                    characterLimit: min(
                                        240_000,
                                        max(
                                            32_000,
                                            selectedModelPlan.contextTokens - 8_192
                                        )
                                    )
                                )
                            ),
                        ],
                        maxTokens: 1_536,
                        responseFormat: .summary
                    )
                    try Task.checkCancellation()
                    guard let summary = ContentSummaryGenerator.parse(
                        response,
                        detectedSpeakers: source.speakerLabels,
                        sourceRevision: source.presentationRevision,
                        model: modelName
                    ) else {
                        throw LocalModelOutputError.unreadableStructuredResponse
                    }
                    try RecordingSummaryStore.save(
                        summary,
                        to: source.directory
                    )
                    summarySaved = true
                } catch {
                    if summaryWasRequested, !(error is CancellationError) {
                        appError = "Couldn’t generate this item’s summary: "
                            + error.localizedDescription
                    }
                }
            }

            if needsSemantics, !Task.isCancelled {
                var candidates: [SharedSemanticCandidate] = []
                if modelIsCached {
                    do {
                        let response = try await engine.complete(
                            systemPrompt: SharedSemanticExtraction.systemPrompt,
                            messages: [
                                ChatMessage(
                                    role: .user,
                                    content: SharedSemanticExtraction.userPrompt(
                                        text: source.text,
                                        sourceTitle: source.title
                                    )
                                ),
                            ]
                        )
                        candidates = SharedSemanticExtraction.parse(
                            response,
                            source: source.reference
                        )
                    } catch {
                        candidates = []
                    }
                }
                if candidates.isEmpty {
                    candidates = SharedSemanticExtraction.heuristicCandidates(
                        in: source.text,
                        source: source.reference
                    )
                }
                let review = SharedSemanticReview(
                    sourceID: source.sourceID,
                    sourceRevision: source.revision,
                    sourceTitle: source.title,
                    source: source.reference,
                    candidates: candidates
                )
                do {
                    _ = try store.enqueueReview(review)
                } catch {
                    self.appError = "Couldn’t save extracted findings: "
                        + error.localizedDescription
                }
            }
            self.semanticProcessingLabel = nil
            self.semanticProcessingSourceID = nil
            self.metadataGenerationItemID = nil
            self.summaryGenerationItemID = nil
            self.semanticAnalysisTask = nil
            if presentationWasQueued {
                self.automaticPresentationSourceIDs.removeAll {
                    $0 == source.sourceID
                }
            }
            if semanticsWereQueued {
                self.automaticSemanticSourceIDs.removeAll {
                    $0 == source.sourceID
                }
            }
            if summaryWasQueued,
               self.semanticSources().first(where: {
                   $0.sourceID == source.sourceID
               })?.presentationRevision == source.presentationRevision {
                self.automaticSummarySourceIDs.removeAll {
                    $0 == source.sourceID
                }
            }
            if presentationWasQueued || summaryWasQueued || semanticsWereQueued {
                self.persistAutomaticProcessingQueues()
            }
            if presentationSaved || summarySaved {
                self.refreshLibrary()
            }
            self.refreshSemantics()
            self.scanForSemanticCandidates()
        }
    }

    private func semanticSources() -> [SemanticSourceContent] {
        let recordingSources = recordings.compactMap {
            recording -> SemanticSourceContent? in
            let transcript = recording.transcript
            let text = (transcript?.segments ?? []).map {
                "\(recording.speakerName(for: $0.speaker)): "
                    + recording.corrected($0.text)
            }
            .joined(separator: "\n")
            let notes = recording.notes.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            let combined = notes.isEmpty
                ? text
                : "Notes:\n\(notes)\n\nTranscript:\n\(text)"
            let rawTranscript = (transcript?.segments ?? [])
                .map { recording.corrected($0.text) }
                .joined(separator: "\n")
            let presentationText = notes.isEmpty
                ? rawTranscript
                : "Notes:\n\(notes)\n\nTranscript:\n\(rawTranscript)"
            let presentationRevision = ContentPresentationStore.revision(
                for: presentationText
            )
            guard !combined.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty else { return nil }
            let first = transcript?.segments.first
            let speakerLabels = Array(
                Set((transcript?.segments ?? []).map {
                    recording.speakerName(for: $0.speaker)
                })
            ).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let itemID = "recording:\(recording.id)"
            return SemanticSourceContent(
                sourceID: itemID,
                revision: presentationRevision,
                title: recording.title,
                text: combined,
                presentationRevision: presentationRevision,
                presentationKind: "recording or meeting transcript",
                directory: recording.directory,
                speakerLabels: speakerLabels,
                reference: SharedSemanticSourceReference(
                    itemID: itemID,
                    title: recording.title,
                    locator: first.map {
                        "Transcript · \(TranscriptDocument.clock($0.startMs))"
                    } ?? "Transcript",
                    excerpt: first.map { recording.corrected($0.text) }
                        ?? recording.preview,
                    startMs: first?.startMs
                )
            )
        }
        let knowledgeSources = knowledgeItems.map {
            item -> SemanticSourceContent in
            let primary = item.kind == .note ? item.content : item.extractedText
            let notes = item.additionalNotes.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            let text = notes.isEmpty
                ? primary
                : "\(primary)\n\nAdditional notes:\n\(notes)"
            let presentationText = item.kind == .note
                ? [item.content, item.additionalNotes].joined(separator: "\n\n")
                : ([item.additionalNotes] + item.blocks.map(\.text))
                    .joined(separator: "\n\n")
            let presentationRevision = ContentPresentationStore.revision(
                for: presentationText
            )
            let itemID = "knowledge:\(item.id.uuidString)"
            return SemanticSourceContent(
                sourceID: itemID,
                revision: presentationRevision,
                title: item.title,
                text: text,
                presentationRevision: presentationRevision,
                presentationKind: item.kind.displayName.lowercased(),
                directory: item.directory,
                speakerLabels: [],
                reference: SharedSemanticSourceReference(
                    itemID: itemID,
                    title: item.title,
                    locator: item.blocks.first?.locator
                        ?? (item.kind == .note ? "Note" : item.kind.displayName),
                    excerpt: item.blocks.first?.text ?? item.preview,
                    page: item.blocks.first?.page
                )
            )
        }
        return recordingSources + knowledgeSources
    }

    private func restoreAutomaticProcessingQueues() {
        let defaults = self.preferences
        let currentIDs = Set(timelineItems.map(\.id))
        let storedKnownIDs = defaults.stringArray(
            forKey: Self.knownPresentationSourceIDsKey
        )
        let storedPendingIDs = defaults.stringArray(
            forKey: Self.automaticPresentationSourceIDsKey
        ) ?? []
        let storedSemanticIDs = defaults.stringArray(
            forKey: Self.automaticSemanticSourceIDsKey
        ) ?? []
        let storedSummaryIDs = defaults.stringArray(
            forKey: Self.automaticSummarySourceIDsKey
        ) ?? []
        let previouslyKnown = storedKnownIDs.map(Set.init)
        let newIDs = Self.newPresentationSourceIDs(
            current: currentIDs,
            previouslyKnown: previouslyKnown
        )

        if let previouslyKnown {
            knownPresentationSourceIDs = previouslyKnown
        } else {
            // The first launch after this behavior ships establishes a
            // baseline. Historical libraries are never silently backfilled.
            knownPresentationSourceIDs = currentIDs
        }
        automaticPresentationSourceIDs = Self.mergedSourceIDs(
            storedPendingIDs,
            Array(newIDs)
        )
        automaticSemanticSourceIDs = Self.mergedSourceIDs(
            storedSemanticIDs,
            Array(newIDs)
        )
        automaticSummarySourceIDs = Self.mergedSourceIDs(
            storedSummaryIDs,
            Array(newIDs)
        )
        knownPresentationSourceIDs.formUnion(currentIDs)
        persistAutomaticProcessingQueues()
    }

    private func enqueueNewSourceProcessing() {
        let currentIDs = Set(timelineItems.map(\.id))
        let newIDs = Self.newPresentationSourceIDs(
            current: currentIDs,
            previouslyKnown: knownPresentationSourceIDs
        )
        guard !newIDs.isEmpty else { return }
        automaticPresentationSourceIDs = Self.mergedSourceIDs(
            automaticPresentationSourceIDs,
            timelineItems.map(\.id).filter { newIDs.contains($0) }
        )
        automaticSemanticSourceIDs = Self.mergedSourceIDs(
            automaticSemanticSourceIDs,
            timelineItems.map(\.id).filter { newIDs.contains($0) }
        )
        automaticSummarySourceIDs = Self.mergedSourceIDs(
            automaticSummarySourceIDs,
            timelineItems.map(\.id).filter {
                newIDs.contains($0)
            }
        )
        knownPresentationSourceIDs.formUnion(currentIDs)
        persistAutomaticProcessingQueues()
    }

    private func removeCompletedAutomaticPresentationRequests(
        from sources: [SemanticSourceContent]
    ) {
        let completedIDs = Set<String>(sources.compactMap { source -> String? in
            ContentPresentationStore.isCurrent(
                in: source.directory,
                revision: source.presentationRevision
            ) ? source.sourceID : nil
        })
        guard automaticPresentationSourceIDs.contains(where: {
            completedIDs.contains($0)
        }) else { return }
        automaticPresentationSourceIDs.removeAll { completedIDs.contains($0) }
        persistAutomaticProcessingQueues()
    }

    private func removeCompletedAutomaticSummaryRequests(
        from sources: [SemanticSourceContent]
    ) {
        let completedIDs = Set<String>(sources.compactMap {
            source -> String? in
            return RecordingSummaryStore.isCurrent(
                in: source.directory,
                revision: source.presentationRevision
            ) ? source.sourceID : nil
        })
        guard automaticSummarySourceIDs.contains(where: {
            completedIDs.contains($0)
        }) else { return }
        automaticSummarySourceIDs.removeAll { completedIDs.contains($0) }
        persistAutomaticProcessingQueues()
    }

    private func removeCompletedAutomaticSemanticRequests(
        from sources: [SemanticSourceContent],
        pendingKeys: Set<String>
    ) {
        let completedIDs = Set(sources.compactMap { source in
            let isComplete = semanticStore.isProcessed(
                sourceID: source.sourceID,
                revision: source.revision
            ) || pendingKeys.contains(source.sourceID + "|" + source.revision)
            return isComplete ? source.sourceID : nil
        })
        guard automaticSemanticSourceIDs.contains(where: {
            completedIDs.contains($0)
        }) else { return }
        automaticSemanticSourceIDs.removeAll { completedIDs.contains($0) }
        persistAutomaticProcessingQueues()
    }

    private func persistAutomaticProcessingQueues() {
        let defaults = self.preferences
        defaults.set(
            knownPresentationSourceIDs.sorted(),
            forKey: Self.knownPresentationSourceIDsKey
        )
        defaults.set(
            automaticPresentationSourceIDs,
            forKey: Self.automaticPresentationSourceIDsKey
        )
        defaults.set(
            automaticSemanticSourceIDs,
            forKey: Self.automaticSemanticSourceIDsKey
        )
        defaults.set(
            automaticSummarySourceIDs,
            forKey: Self.automaticSummarySourceIDsKey
        )
    }

    nonisolated static func newPresentationSourceIDs(
        current: Set<String>,
        previouslyKnown: Set<String>?
    ) -> Set<String> {
        guard let previouslyKnown else { return [] }
        return current.subtracting(previouslyKnown)
    }

    nonisolated private static func mergedSourceIDs(
        _ first: [String],
        _ second: [String]
    ) -> [String] {
        var seen = Set<String>()
        return (first + second).filter { seen.insert($0).inserted }
    }

    private static func section(
        for kind: SharedSemanticEntityKind
    ) -> Section {
        switch kind {
        case .person: .people
        case .place: .places
        case .event: .events
        case .organization: .organizations
        case .project: .projects
        case .topic: .topics
        }
    }

    nonisolated private static func stableTextSignature(
        _ value: String
    ) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }

    private func scheduleKnowledgeSave(
        itemID: UUID,
        action: @escaping @Sendable () throws -> Void
    ) {
        knowledgeSaveTasks[itemID]?.cancel()
        knowledgeSaveTasks[itemID] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            do {
                try await Task.detached(priority: .utility) {
                    try action()
                }.value
                self?.reloadKnowledge()
            } catch {
                self?.appError = "Couldn’t save this item: \(error.localizedDescription)"
            }
        }
    }

    private func persistThreads() {
        do {
            try chatStore.save(threads)
        } catch {
            appError = "Couldn’t save chat history: \(error.localizedDescription)"
        }
    }

    private func deleteThread(_ id: UUID) {
        guard let index = threads.firstIndex(where: { $0.id == id }) else { return }
        let wasSelected = selectedThreadID == id
        threads.remove(at: index)
        if wasSelected {
            selectedThreadID = threads.indices.contains(index)
                ? threads[index].id
                : threads.last?.id
            chatDraft = ""
            chatError = nil
        }
        persistThreads()
    }

    private func deleteThreads(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let selectedWasDeleted = selectedThreadID.map(ids.contains) ?? false
        threads.removeAll { ids.contains($0.id) }
        if selectedWasDeleted {
            selectedThreadID = threads.first?.id
            chatDraft = ""
            chatError = nil
        }
        persistThreads()
    }

    private func moveTimelineItemsToTrash(
        recordingIDs: Set<String>,
        knowledgeIDs: Set<UUID>
    ) {
        let recordingURLs = recordings
            .filter { recordingIDs.contains($0.id) }
            .map(\.directory)
        let knowledgeURLs = knowledgeItems
            .filter { knowledgeIDs.contains($0.id) }
            .map(\.directory)
        let urls = recordingURLs + knowledgeURLs
        guard !urls.isEmpty else { return }

        NSWorkspace.shared.recycle(urls) { [weak self] _, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.appError = "Couldn’t move the selected items to Trash: \(error.localizedDescription)"
                    return
                }
                for id in recordingIDs {
                    self.stoppedRecordingsAwaitingRefresh.removeValue(forKey: id)
                }

                for index in self.threads.indices
                where self.threads[index].scope.recordingID.map(
                    recordingIDs.contains
                ) == true {
                    self.threads[index].scope = .all
                    self.threads[index].updatedAt = Date()
                }
                self.persistThreads()
                let selectedWasDeleted = self.selectedTimelineItemID.map { selected in
                    if selected.hasPrefix("recording:") {
                        return recordingIDs.contains(String(selected.dropFirst(10)))
                    }
                    if selected.hasPrefix("knowledge:") {
                        return UUID(uuidString: String(selected.dropFirst(10)))
                            .map(knowledgeIDs.contains) ?? false
                    }
                    return false
                } ?? false
                if selectedWasDeleted {
                    self.selectedTimelineItemID = self.timelineItems.first {
                        item in
                        switch item {
                        case .recording(let recording):
                            !recordingIDs.contains(recording.id)
                        case .knowledge(let item):
                            !knowledgeIDs.contains(item.id)
                        }
                    }?.id
                    self.selectTimelineItem(self.selectedTimelineItemID)
                }
                self.refreshLibrary()
            }
        }
    }

    private func moveRecordingToTrash(_ id: String) {
        guard let recording = recordings.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.recycle([recording.directory]) { [weak self] _, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.appError = "Couldn’t move the recording to Trash: \(error.localizedDescription)"
                    return
                }
                self.stoppedRecordingsAwaitingRefresh.removeValue(forKey: id)

                for index in self.threads.indices
                where self.threads[index].scope.recordingID == id {
                    self.threads[index].scope = .all
                    self.threads[index].updatedAt = Date()
                }
                self.persistThreads()
                if self.selectedTimelineItemID == "recording:\(id)" {
                    self.selectedTimelineItemID = self.timelineItems.first {
                        $0.id != "recording:\(id)"
                    }?.id
                    self.selectTimelineItem(self.selectedTimelineItemID)
                }
                self.reloadRecordings()
            }
        }
    }

    private func moveKnowledgeToTrash(_ id: UUID) {
        guard let item = knowledgeItems.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.recycle([item.directory]) { [weak self] _, error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    self.appError = "Couldn’t move this item to Trash: \(error.localizedDescription)"
                    return
                }
                if self.selectedTimelineItemID == "knowledge:\(id.uuidString)" {
                    self.selectedTimelineItemID = self.timelineItems.first {
                        $0.id != "knowledge:\(id.uuidString)"
                    }?.id
                }
                self.reloadKnowledge()
            }
        }
    }

    private func flushLiveNotes(to directory: URL) {
        notesSaveTask?.cancel()
        notesSaveTask = nil
        do {
            try RecordingLibrary.saveNotes(liveNotes, to: directory)
        } catch {
            appError = "Couldn’t save recording notes: \(error.localizedDescription)"
        }
    }

    private func flushLiveRecordingTitle(to directory: URL) {
        titleSaveTask?.cancel()
        titleSaveTask = nil
        guard !liveRecordingTitle.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty else { return }
        do {
            try RecordingLibrary.saveTitle(liveRecordingTitle, to: directory)
        } catch {
            appError = "Couldn’t save recording title: \(error.localizedDescription)"
        }
    }

    private func apply(_ status: TranscriptionCoordinator.Status) {
        switch status {
        case .idle:
            transcriptionStatus = nil
            transcriptionProcessingID = nil
            reloadRecordings()
            if aiBackend == .qvac && modelReadiness.isReady {
                Task { [weak self] in
                    guard let self else { return }
                    await self.llm.resumeAfterTranscription()
                    self.scanForSemanticCandidates()
                }
            }
        case .preparingModel(let session, let detail, let progress):
            transcriptionProcessingID = session
            let percent = Int((progress * 100).rounded())
            transcriptionStatus = "\(detail) · \(percent)% · \(session)"
        case .transcribing(let session, let queued):
            transcriptionProcessingID = session
            transcriptionStatus = queued > 0
                ? "Transcribing \(session) · \(queued) queued"
                : "Transcribing \(session)"
        case .transcribingProgress(let session, let detail, let progress):
            transcriptionProcessingID = session
            let percent = Int((progress * 100).rounded())
            transcriptionStatus = "\(detail) · \(percent)% · \(session)"
        case .diarizing(let session, let queued):
            transcriptionProcessingID = session
            transcriptionStatus = queued > 0
                ? "Detecting speakers in \(session) · \(queued) queued"
                : "Detecting speakers in \(session)"
        case .completed(let session):
            transcriptionProcessingID = nil
            transcriptionStatus = "Transcript ready · \(session)"
            if !outboxDictationSessionIDs.contains(session) {
                reloadRecordings()
                scheduleProcessingAfterTranscription(recordingID: session)
            }
        case .failed(let session):
            transcriptionProcessingID = nil
            transcriptionStatus = "Transcription failed · \(session)"
            if !outboxDictationSessionIDs.contains(session) { reloadRecordings() }
        case .modelSetupRequired(_, let detail):
            modelReadiness.invalidate(detail)
            transcriptionStatus = "Selected-model setup required · \(detail)"
            transcriptionProcessingID = nil
        }
        onTranscriptionStateChange?(transcriptionStatus)
    }

    private func scheduleProcessingAfterTranscription(recordingID: String) {
        let sourceID = "recording:\(recordingID)"
        if summaryGenerationItemID == sourceID {
            semanticAnalysisTask?.cancel()
        }
        automaticSummarySourceIDs = Self.summaryQueueAfterTranscription(
            automaticSummarySourceIDs,
            recordingID: recordingID
        )
        automaticPresentationSourceIDs = Self.mergedSourceIDs(
            automaticPresentationSourceIDs,
            [sourceID]
        )
        automaticSemanticSourceIDs = Self.mergedSourceIDs(
            automaticSemanticSourceIDs,
            [sourceID]
        )
        persistAutomaticProcessingQueues()
        scanForSemanticCandidates()
    }

    nonisolated static func summaryQueueAfterTranscription(
        _ existing: [String],
        recordingID: String
    ) -> [String] {
        mergedSourceIDs(existing, ["recording:\(recordingID)"])
    }

    private func tickRecording() {
        guard let recordingStartedAt else { return }
        let seconds = recordingElapsedBaseSeconds
            + Int(Date().timeIntervalSince(recordingStartedAt))
        recordingElapsed = Self.clock(seconds)
        clearStaleAudioLevels()
        onRecordingStateChange?(true, recordingElapsed)
    }

    private func recordAudioLevel(
        _ level: Float,
        from source: RecordingSession.AudioSource
    ) {
        guard isRecording else { return }
        let normalized = min(max(level, 0), 1)
        switch source {
        case .microphone:
            microphoneLevelUpdatedAt = Date()
            microphoneAudioLevels = appending(
                normalized,
                to: microphoneAudioLevels
            )
        case .system:
            systemLevelUpdatedAt = Date()
            systemAudioLevels = appending(normalized, to: systemAudioLevels)
        }
    }

    private func resetAudioLevels() {
        microphoneAudioLevels = Self.emptyAudioLevels
        systemAudioLevels = Self.emptyAudioLevels
        microphoneLevelUpdatedAt = nil
        systemLevelUpdatedAt = nil
    }

    private func appending(_ level: Float, to history: [Float]) -> [Float] {
        Array((history + [level]).suffix(Self.audioLevelHistoryCount))
    }

    private func clearStaleAudioLevels() {
        let cutoff = Date().addingTimeInterval(-0.6)
        if microphoneLevelUpdatedAt.map({ $0 < cutoff }) ?? true {
            microphoneAudioLevels = Self.emptyAudioLevels
        }
        if systemLevelUpdatedAt.map({ $0 < cutoff }) ?? true {
            systemAudioLevels = Self.emptyAudioLevels
        }
    }

    private static func clock(_ totalSeconds: Int) -> String {
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }

    private static func threadTitle(from question: String) -> String {
        let singleLine = question.replacingOccurrences(of: "\n", with: " ")
        return singleLine.count > 48 ? String(singleLine.prefix(48)) + "…" : singleLine
    }

    private static func titlePrompt(for thread: ChatThread) -> String {
        let transcript = thread.messages.suffix(12).map { message in
            let role = message.role == .user ? "USER" : "DROPSIFT"
            return "\(role): \(message.content)"
        }
        .joined(separator: "\n\n")
        return String(transcript.prefix(16_000))
    }

    private static func systemPrompt(
        chunks: [RetrievedContext],
        scope: ChatScope
    ) -> String {
        let context = chunks.enumerated().map { index, chunk in
            """
            [\(index + 1)] \(chunk.title) · \(chunk.locator)
            \(chunk.text)
            """
        }.joined(separator: "\n\n---\n\n")
        let scopeDescription = scope.kind == .allRecordings
            ? "the user’s complete QVAC Radiant knowledge library"
            : "the selected QVAC Radiant recording"

        return """
        You are QVAC Radiant, a private local knowledge assistant. Answer questions about \(scopeDescription).
        Use only the source excerpts below for claims about the user's knowledge. If the excerpts
        do not contain the answer, say that clearly. Cite grounded claims inline as [1], [2], and
        so on, matching the numbered excerpts. Be concise, synthesize across source types when
        useful, and distinguish the user's notes from extracted document, image, and transcript text.

        SOURCE EXCERPTS
        \(context.isEmpty ? "(No indexed excerpts are available in this scope.)" : context)
        """
    }

    private static func citedSources(
        answer: String,
        chunks: [RetrievedContext]
    ) -> [ChatSource] {
        let allSources = chunks.enumerated().map {
            $0.element.source(number: $0.offset + 1)
        }
        let cited = allSources.filter { answer.contains("[\($0.number)]") }
        return cited.isEmpty ? Array(allSources.prefix(4)) : cited
    }
}
