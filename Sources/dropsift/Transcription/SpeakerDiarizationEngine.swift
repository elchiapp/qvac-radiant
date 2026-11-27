import FluidAudio
import CoreML
import Foundation

struct DetectedSpeakerTurn: Sendable, Equatable {
    let speaker: String
    let start: TimeInterval
    let end: TimeInterval
    let confidence: Float
}

protocol SpeakerDiarization: Sendable {
    var name: String { get }
    var model: String { get }
    func prepare() async throws
    func diarize(_ audio: URL) async throws -> [DetectedSpeakerTurn]
    func release() async
}

/// Batch diarization for completed system-audio tracks. The offline
/// Pyannote/WeSpeaker/VBx pipeline is FluidAudio's highest-quality option for
/// complete meeting files and determines the speaker count automatically.
final class SpeakerDiarizationEngine: SpeakerDiarization, @unchecked Sendable {
    let name = "offline-vbx"
    let model = "pyannote-community-1-wespeaker-vbx-coreml"

    private let config: OfflineDiarizerConfig
    private let allowsDownloads: Bool
    private let onProgress: (@Sendable (Double, String) -> Void)?

    // OfflineDiarizerManager uses read-only Core ML models after preparation
    // but does not declare Sendable. TranscriptionCoordinator is an actor and
    // serializes every call into this wrapper.
    private var manager: OfflineDiarizerManager?
    private var inventory: LocalModelInventory?

    init(
        expectedSpeakerCount: Int? = nil,
        clusteringThreshold: Double? = nil,
        recoverUnassignedSpeech: Bool = false,
        allowsDownloads: Bool = false,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) {
        var config = OfflineDiarizerConfig.default
        if let expectedSpeakerCount {
            config.clustering.numSpeakers = max(1, expectedSpeakerCount)
        }
        if let clusteringThreshold {
            config.clustering.threshold = clusteringThreshold
        }
        if recoverUnassignedSpeech {
            config.zeroVoteReembed = .init(enabled: true, minDurationSeconds: 0.4)
        }
        self.config = config
        self.allowsDownloads = allowsDownloads
        self.onProgress = onProgress
    }

    func prepare() async throws {
        if manager != nil {
            guard inventory?.isCurrent == true else { throw ModelReadinessError.missingLocalModel(model) }
            return
        }
        let manager = OfflineDiarizerManager(config: config)
        let root = OfflineDiarizerModels.defaultModelsDirectory()
        if allowsDownloads {
            try await ModelHub.download(.diarizer, to: root, variant: "offline", progressHandler: { [onProgress] value in
                onProgress?(value.fractionCompleted, "Preparing selected speaker models")
            })
        }
        // Manual loading has no retry-with-redownload or cache deletion path.
        let directory = root.appendingPathComponent(Repo.diarizer.folderName)
        do {
            func load(_ name: String, units: MLComputeUnits = .all) throws -> MLModel {
                let config = MLModelConfiguration(); config.computeUnits = units
                return try MLModel(contentsOf: directory.appendingPathComponent(name), configuration: config)
            }
            let data = try Data(contentsOf: directory.appendingPathComponent(ModelNames.OfflineDiarizer.pldaParameters))
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let tensors = object?["tensors"] as? [String: Any],
                  let psi = tensors["psi"] as? [String: Any],
                  let encoded = psi["data_base64"] as? String,
                  let bytes = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
                  !bytes.isEmpty, bytes.count % MemoryLayout<Float>.size == 0 else { throw ModelReadinessError.verificationFailed(model) }
            let values = bytes.withUnsafeBytes { raw in
                stride(from: 0, to: raw.count, by: 4).map { Double(raw.loadUnaligned(fromByteOffset: $0, as: Float.self)) }
            }
            let models = try OfflineDiarizerModels(
                segmentationModel: load(ModelNames.OfflineDiarizer.segmentationPath),
                fbankModel: load(ModelNames.OfflineDiarizer.fbankPath, units: .cpuOnly),
                embeddingModel: load(ModelNames.OfflineDiarizer.embeddingPath),
                pldaRhoModel: load(ModelNames.OfflineDiarizer.pldaRhoPath),
                pldaPsi: values, compilationDuration: 0)
            manager.initialize(models: models)
        } catch { throw ModelReadinessError.verificationFailed(model) }
        self.manager = manager
        inventory = try LocalModelInventory(directory: directory)
    }

    func diarize(_ audio: URL) async throws -> [DetectedSpeakerTurn] {
        guard inventory?.isCurrent == true else { throw ModelReadinessError.missingLocalModel(model) }
        guard let manager else {
            throw DiarizerError.notInitialized
        }
        let result = try await manager.process(audio)
        let firstAppearance = Dictionary(
            grouping: result.segments,
            by: \.speakerId
        ).mapValues { segments in
            segments.map(\.startTimeSeconds).min() ?? .greatestFiniteMagnitude
        }
        let rawIDs = Set(result.segments.map(\.speakerId)).sorted { lhs, rhs in
            let lhsStart = firstAppearance[lhs] ?? .greatestFiniteMagnitude
            let rhsStart = firstAppearance[rhs] ?? .greatestFiniteMagnitude
            if lhsStart == rhsStart {
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
            return lhsStart < rhsStart
        }
        let labels = Dictionary(
            uniqueKeysWithValues: rawIDs.enumerated().map {
                ($0.element, "speaker_\($0.offset + 1)")
            }
        )

        return result.segments
            .compactMap { segment in
                guard let speaker = labels[segment.speakerId] else { return nil }
                return DetectedSpeakerTurn(
                    speaker: speaker,
                    start: TimeInterval(segment.startTimeSeconds),
                    end: TimeInterval(segment.endTimeSeconds),
                    confidence: segment.qualityScore
                )
            }
            .sorted {
                if $0.start == $1.start { return $0.speaker < $1.speaker }
                return $0.start < $1.start
            }
    }

    func release() async {
        manager = nil
    }
}

enum SpeakerAssignment {
    /// Select the speaker with the greatest time overlap. Parakeet emits
    /// sentence-like segments, while the diarizer emits voice turns, so
    /// overlap duration is more stable than choosing the nearest boundary.
    static func speaker(
        for transcriptSegment: TranscriptSegment,
        turns: [DetectedSpeakerTurn],
        fallback: String = "them",
        maximumFallbackDistance: TimeInterval = 1.5
    ) -> String {
        guard !turns.isEmpty else { return fallback }

        var overlapBySpeaker: [String: TimeInterval] = [:]
        for turn in turns {
            let overlap = max(
                0,
                min(transcriptSegment.end, turn.end)
                    - max(transcriptSegment.start, turn.start)
            )
            if overlap > 0 {
                overlapBySpeaker[turn.speaker, default: 0] += overlap
            }
        }

        if let best = overlapBySpeaker.max(by: {
            if $0.value == $1.value { return $0.key > $1.key }
            return $0.value < $1.value
        }), best.value >= 0.05 {
            return best.key
        }

        let midpoint = (transcriptSegment.start + transcriptSegment.end) / 2
        let nearest = turns.min { lhs, rhs in
            distance(from: midpoint, to: lhs) < distance(from: midpoint, to: rhs)
        }
        if let nearest,
           distance(from: midpoint, to: nearest) <= maximumFallbackDistance {
            return nearest.speaker
        }
        return fallback
    }

    private static func distance(
        from time: TimeInterval,
        to turn: DetectedSpeakerTurn
    ) -> TimeInterval {
        if time < turn.start { return turn.start - time }
        if time > turn.end { return time - turn.end }
        return 0
    }
}
