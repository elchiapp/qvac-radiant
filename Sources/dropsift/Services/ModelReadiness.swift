import Combine
import Foundation

struct SelectedModelSetup: Equatable, Sendable {
    let backend: AIBackend
    let language: BuiltInModelPlan
    let speech: QVACSpeechSettings
    let diarization: Bool

    var requirements: [RequiredLocalModel] {
        var result = [RequiredLocalModel(kind: .language, setup: self)]
        result.append(.init(kind: .speech, setup: self))
        if diarization { result.append(.init(kind: .diarization, setup: self)) }
        if backend == .qvac { result.append(.init(kind: .ocr, setup: self)) }
        return result
    }
}

struct RequiredLocalModel: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable { case language, speech, diarization, ocr }
    let kind: Kind
    let setup: SelectedModelSetup
    var id: String {
        switch kind {
        case .language: "\(setup.backend.rawValue):language:\(setup.language.model.id):\(setup.language.contextTokens)"
        case .speech: setup.backend == .native ? "native:parakeet-v3" : "qvac:speech:\(setup.speech.route.rawValue):\(setup.speech.model.rawValue):\(setup.speech.acceleration.rawValue)"
        case .diarization: setup.backend == .native ? "native:offline-vbx" : "qvac:sortformer:\(setup.speech.route.rawValue):\(setup.speech.acceleration.rawValue)"
        case .ocr: "qvac:ocr-latin-craft"
        }
    }
    var title: String {
        switch kind {
        case .language: setup.language.model.name + (setup.backend == .qvac ? " · QVAC" : " · MLX")
        case .speech: setup.backend == .native ? "Parakeet TDT v3 · Core ML" : "\(setup.speech.model.title) · \(setup.speech.route.title) · \(setup.speech.acceleration.title)"
        case .diarization: setup.backend == .native ? "Speaker detection · Pyannote / WeSpeaker / VBx" : "Speaker detection · QVAC Sortformer"
        case .ocr: "Image text · QVAC Latin + CRAFT detector"
        }
    }
}

enum ModelReadinessError: LocalizedError {
    case requiredModelsUnavailable
    case missingLocalModel(String)
    case verificationFailed(String)
    var errorDescription: String? {
        switch self {
        case .requiredModelsUnavailable: "Finish selected-model setup before using QVAC Radiant. Open Settings to review progress or change the selection."
        case .missingLocalModel(let name): "[MODEL_SETUP_REQUIRED] \(name) is not complete locally. Open model setup and retry. No model was downloaded during this action."
        case .verificationFailed(let name): "[MODEL_SETUP_REQUIRED] \(name) did not pass local verification. Retry setup or choose another model."
        }
    }
    static func requiresSetup(_ error: any Error) -> Bool {
        error is ModelReadinessError || error.localizedDescription.contains("[MODEL_SETUP_REQUIRED]")
    }
    static func display(_ error: any Error) -> String {
        error.localizedDescription.replacingOccurrences(of: "[MODEL_SETUP_REQUIRED] ", with: "")
    }
}

protocol SelectedModelProvisioning: Sendable {
    /// Must verify actual local loading, not just a progress percentage or marker.
    /// Download permission exists only within this explicit provisioning call.
    func provision(_ requirement: RequiredLocalModel, progress: @escaping @Sendable (ModelDownloadProgress, String) -> Void) async throws
    func pause() async
}

@MainActor final class ModelReadiness: ObservableObject {
    enum Phase: Equatable { case waiting, preparing, ready, paused, failed(String) }
    struct Row: Identifiable, Equatable {
        let requirement: RequiredLocalModel
        var progress = ModelDownloadProgress(fraction: 0)
        var detail = "Waiting"
        var verified = false
        var bytesPerSecond = 0.0
        var sampleDate: Date?
        var sampleBytes: Int64 = 0
        var id: String { requirement.id }
    }
    @Published private(set) var phase: Phase = .waiting
    @Published private(set) var rows: [Row] = []
    private(set) var selection: SelectedModelSetup?
    var onReady: (() -> Void)?
    var onBlocked: (() -> Void)?
    private let provider: any SelectedModelProvisioning
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var shuttingDown = false
    private var pauseTask: Task<Void, Never>?

    init(provider: any SelectedModelProvisioning = SelectedModelProvisioner()) { self.provider = provider }
    var isReady: Bool { phase == .ready && !rows.isEmpty && rows.allSatisfy(\.verified) }
    var isPreparing: Bool { phase == .preparing }

    /// Called only at startup or after an explicit selection/retry/resume.
    /// Selection invalidation is synchronous, before any actor await.
    func select(_ setup: SelectedModelSetup, start: Bool = true) {
        task?.cancel()
        pauseTask = Task { await provider.pause() }
        generation = UUID()
        selection = setup
        rows = setup.requirements.map { Row(requirement: $0) }
        phase = .waiting
        onBlocked?()
        if start { resume() }
    }

    func resume() {
        guard !shuttingDown, let selection else { return }
        if selection.backend == .qvac, let error = selection.speech.validationError {
            invalidate(error)
            return
        }
        task?.cancel()
        generation = UUID()
        let token = generation
        rows = selection.requirements.map { Row(requirement: $0) }
        phase = .preparing
        let provider = provider
        let paused = pauseTask
        task = Task { [weak self] in
            do {
                await paused?.value
                try Task.checkCancellation()
                for requirement in selection.requirements {
                    try Task.checkCancellation()
                    try await provider.provision(requirement) { [weak self] progress, detail in
                        Task { @MainActor in
                            guard let self, self.generation == token,
                                  let index = self.rows.firstIndex(where: { $0.id == requirement.id }),
                                  !self.rows[index].verified else { return }
                            self.rows[index].progress = progress
                            self.rows[index].detail = progress.fraction >= 1 ? "Verifying local files and initialization…" : detail
                            let now = Date()
                            if let sampled = self.rows[index].sampleDate {
                                let elapsed = now.timeIntervalSince(sampled)
                                if elapsed >= 0.3 {
                                    let delta = progress.completedBytes - self.rows[index].sampleBytes
                                    if delta >= 0 { self.rows[index].bytesPerSecond = Double(delta) / elapsed }
                                    self.rows[index].sampleDate = now
                                    self.rows[index].sampleBytes = progress.completedBytes
                                }
                            } else {
                                self.rows[index].sampleDate = now
                                self.rows[index].sampleBytes = progress.completedBytes
                            }
                        }
                    }
                    try Task.checkCancellation()
                    guard let self, self.generation == token else { return }
                    if let index = self.rows.firstIndex(where: { $0.id == requirement.id }) {
                        self.rows[index].verified = true
                        self.rows[index].progress = .init(fraction: 1)
                        self.rows[index].detail = "Verified locally · ready"
                        self.rows[index].bytesPerSecond = 0
                    }
                }
                guard let self, self.generation == token, self.selection == selection else { return }
                self.phase = .ready
                self.task = nil
                self.onReady?()
            } catch {
                guard let self, self.generation == token else { return }
                self.task = nil
                self.phase = error is CancellationError ? .paused : .failed(localAIErrorDescription(error))
            }
        }
    }

    func pause() {
        task?.cancel()
        task = nil
        generation = UUID()
        phase = .paused
        onBlocked?()
        pauseTask = Task { await provider.pause() }
    }

    func invalidate(_ message: String) {
        task?.cancel()
        task = nil
        generation = UUID()
        phase = .failed(message)
        onBlocked?()
        for index in rows.indices { rows[index].verified = false }
    }

    func shutdown() { shuttingDown = true; pause() }
}
