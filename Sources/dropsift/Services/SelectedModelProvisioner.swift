import Foundation

/// Only this coordinator opts into downloads. Workers use local-only loaders.
/// Requirements are processed serially and unloaded after local load validation.
actor SelectedModelProvisioner: SelectedModelProvisioning {
    private var language: BuiltInLLMEngine?
    private let allowsDownloads: Bool
    init(allowsDownloads: Bool = true) { self.allowsDownloads = allowsDownloads }

    func provision(_ requirement: RequiredLocalModel,
        progress: @escaping @Sendable (ModelDownloadProgress, String) -> Void) async throws {
        try Task.checkCancellation()
        progress(.init(fraction: 0), "Checking local files and usability…")
        let setup = requirement.setup
        if setup.backend == .native {
            switch requirement.kind {
            case .language:
                let engine = BuiltInLLMEngine(cacheRoot: Config.modelCacheRoot, plan: setup.language, allowsDownloads: allowsDownloads)
                language = engine
                await engine.setStateHandler { _, state in
                    switch state {
                    case .downloading(let value): progress(value, "Downloading selected language model")
                    case .loading: progress(.init(fraction: 1), "Verifying local language model…")
                    default: break
                    }
                }
                do {
                    try await engine.prepare()
                    try Task.checkCancellation()
                    await engine.unloadModel(setup.language.model.id)
                    language = nil
                } catch {
                    await engine.cancelPreparation()
                    await engine.unloadModel(setup.language.model.id)
                    language = nil
                    throw error
                }
            case .speech:
                let engine = ParakeetEngine(allowsDownloads: allowsDownloads) { fraction, detail in progress(.init(fraction: fraction), detail) }
                do { try await engine.prepare(); await engine.release(); try Task.checkCancellation() }
                catch { await engine.release(); throw error }
            case .diarization:
                let local = SpeakerDiarizationEngine()
                do { try await local.prepare(); await local.release(); return }
                catch {
                    await local.release()
                    try Task.checkCancellation()
                    if !allowsDownloads { throw error }
                }
                let engine = SpeakerDiarizationEngine(allowsDownloads: true) { fraction, detail in progress(.init(fraction: fraction), detail) }
                do { try await engine.prepare(); await engine.release(); try Task.checkCancellation() }
                catch { await engine.release(); throw error }
            case .ocr: break // Native Vision requires no separately downloaded model.
            }
        } else {
            let method: String
            let unload: String
            var params = setup.speech.bridgeParams
            params.modelID = setup.language.model.id
            params.contextTokens = setup.language.contextTokens
            params.allowDownloads = allowsDownloads
            switch requirement.kind {
            case .language: method = "prepareLLM"; unload = "unloadLLM"
            case .speech: method = "prepareTranscription"; unload = "unloadTranscription"
            case .diarization: method = "prepareDiarization"; unload = "unloadDiarization"
            case .ocr: method = "prepareOCR"; unload = "unloadOCR"
            }
            do {
                _ = try await QVACRuntime.shared.request(method, params: params, onEvent: { event in
                    if event.type == "progress" {
                        progress(.init(fraction: (event.percentage ?? 0) / 100,
                            completedBytes: event.downloaded ?? 0, totalBytes: event.total ?? 0), event.detail ?? "Preparing selected model")
                    }
                })
                try Task.checkCancellation()
                _ = try await QVACRuntime.shared.request(unload)
            } catch {
                // Restart is bounded; partial registry/HTTP blocks remain on disk.
                await QVACRuntime.shared.restart()
                throw error
            }
        }
        try Task.checkCancellation()
        progress(.init(fraction: 1), "Verified locally")
    }

    func pause() async {
        await language?.cancelPreparation()
        // Interrupt a QVAC transfer without clearing its cache.
        await QVACRuntime.shared.restart()
    }
}
