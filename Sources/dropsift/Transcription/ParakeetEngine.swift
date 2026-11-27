import AVFoundation
import CoreML
import FluidAudio
import Foundation

/// Parakeet TDT 0.6B v3 (25 European languages) via FluidAudio's Core ML port. Models
/// download once into FluidAudio's managed cache (~600 MB); after that,
/// transcription runs entirely on-device. Speed depends on hardware, compute
/// policy, audio length, and the selected model components.
actor ParakeetEngine: TranscriptionEngine {
    enum EngineError: Error, CustomStringConvertible {
        case notPrepared
        case unreadableAudio(URL, Error?)

        var description: String {
            switch self {
            case .notPrepared: return "parakeet engine used before prepare()"
            case .unreadableAudio(let url, let e):
                return "unreadable or empty audio \(url.lastPathComponent)"
                    + (e.map { ": \($0)" } ?? "")
            }
        }
    }

    nonisolated let name = "parakeet"
    nonisolated let model = "parakeet-tdt-0.6b-v3-coreml"

    private let onPreparationProgress: (@Sendable (Double, String) -> Void)?
    private let computeUnits: MLComputeUnits?
    private let allowsDownloads: Bool
    private var manager: AsrManager?
    private var inventory: LocalModelInventory?

    init(
        computeUnits: MLComputeUnits? = nil,
        allowsDownloads: Bool = false,
        onPreparationProgress: (@Sendable (Double, String) -> Void)? = nil
    ) {
        self.computeUnits = computeUnits
        self.allowsDownloads = allowsDownloads
        self.onPreparationProgress = onPreparationProgress
    }

    func prepare() async throws {
        if manager != nil {
            guard inventory?.isCurrent == true else { throw ModelReadinessError.missingLocalModel(model) }
            return
        }
        onPreparationProgress?(0, "Preparing multilingual speech model")
        let configuration = computeUnits.map { units in
            let value = MLModelConfiguration()
            value.computeUnits = units
            return value
        }
        if allowsDownloads {
            _ = try await AsrModels.download(version: .v3, progressHandler: { [onPreparationProgress] progress in
                let detail: String
                switch progress.phase {
                case .listing:
                    detail = "Checking multilingual speech model"
                case .downloading(let completed, let total):
                    detail = "Downloading speech model \(completed)/\(total)"
                case .compiling:
                    detail = "Compiling speech model for this Mac"
                }
                onPreparationProgress?(progress.fractionCompleted, detail)
            })
        }
        let directory = AsrModels.defaultCacheDirectory(for: .v3)
        guard AsrModels.modelsExist(at: directory, version: .v3) else {
            throw ModelReadinessError.missingLocalModel(model)
        }
        let models: AsrModels
        do {
            models = try AsrModels.loadLocal(from: directory, version: .v3,
                configuration: configuration, encoderComputeUnits: computeUnits)
        } catch { throw ModelReadinessError.verificationFailed(model) }
        // FluidAudio recommends disabling mel-context for multilingual v3
        // long-form audio to avoid language drift at chunk boundaries.
        let manager = AsrManager(config: ASRConfig(
            melChunkContext: false,
            dualDecodeArbitration: true
        ))
        try await manager.loadModels(models)
        self.manager = manager
        inventory = try LocalModelInventory(directory: directory)
        onPreparationProgress?(1, "Multilingual speech model ready")
    }

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        guard inventory?.isCurrent == true else { throw ModelReadinessError.missingLocalModel(model) }
        guard let manager else { throw EngineError.notPrepared }

        // A track with no frames (recorder died before its first buffer)
        // makes AVFoundation raise an ObjC exception deep inside the
        // resampler — uncatchable from Swift, so it takes the whole daemon
        // down. Check readability up front instead.
        do {
            let probe = try AVAudioFile(forReading: audio)
            guard probe.length > 0 else { throw EngineError.unreadableAudio(audio, nil) }
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.unreadableAudio(audio, error)
        }

        var state = try TdtDecoderState()
        let result = try await manager.transcribe(audio, decoderState: &state)

        let words = buildWordTimings(from: result.tokenTimings ?? [])
        guard !words.isEmpty else {
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty
                ? []
                : [TranscriptSegment(start: 0, end: result.duration, text: text)]
        }
        return Self.segments(from: words)
    }

    func release() async {
        if let manager { await manager.cleanup() }
        manager = nil
    }

    /// Group word timings into readable segments: break on sentence-ending
    /// punctuation (parakeet v3 emits punctuation), a silence gap, or a hard
    /// length cap so a run-on speaker still wraps.
    private static func segments(from words: [WordTiming]) -> [TranscriptSegment] {
        var out: [TranscriptSegment] = []
        var current: [WordTiming] = []

        func flush() {
            guard let first = current.first, let last = current.last else { return }
            out.append(TranscriptSegment(
                start: first.startTime,
                end: last.endTime,
                text: current.map(\.word).joined(separator: " ")
            ))
            current = []
        }

        for word in words {
            if let last = current.last, word.startTime - last.endTime > 1.0 {
                flush()
            }
            current.append(word)
            let endsSentence = word.word.hasSuffix(".")
                || word.word.hasSuffix("?")
                || word.word.hasSuffix("!")
            if endsSentence || current.count >= 60 {
                flush()
            }
        }
        flush()
        return out
    }
}
