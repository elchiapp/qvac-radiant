import AVFoundation
import Foundation

actor QVACTranscriptionEngine: TranscriptionEngine {
    nonisolated let name: String
    nonisolated let model: String
    // Bounded batches cap encoder memory and provide progress/cancellation
    // checkpoints. The SDK supplies segment timestamps within each batch.
    nonisolated static let chunkDuration: TimeInterval = 60

    private let runtime: QVACRuntime
    private let settings: QVACSpeechSettings
    private let explicitModelPath: String?
    private let onPerformance: (@Sendable (SpeechPerformanceMetric) async -> Void)?
    private let onPreparationProgress: (@Sendable (Double, String) -> Void)?
    private let onTranscriptionProgress: (@Sendable (Double, String) -> Void)?
    private var prepared = false
    private var preparedGeneration: Int?

    init(
        runtime: QVACRuntime = .shared,
        settings: QVACSpeechSettings = QVACSpeechSettings(),
        explicitModelPath: String? = nil,
        onPerformance: (@Sendable (SpeechPerformanceMetric) async -> Void)? = nil,
        onPreparationProgress: (@Sendable (Double, String) -> Void)? = nil,
        onTranscriptionProgress: (@Sendable (Double, String) -> Void)? = nil
    ) {
        self.runtime = runtime
        self.settings = settings.validated
        self.explicitModelPath = explicitModelPath
        self.onPerformance = onPerformance
        self.name = settings.route == .sdk ? "qvac-\(settings.model.rawValue)" : "qvac-fabric-direct-\(settings.model.rawValue)"
        self.model = settings.model.modelID + "-" + settings.validated.acceleration.rawValue
        self.onPreparationProgress = onPreparationProgress
        self.onTranscriptionProgress = onTranscriptionProgress
    }

    func prepare() async throws {
        let generation = await runtime.currentGeneration()
        guard !prepared || preparedGeneration != generation else { return }
        prepared = false
        preparedGeneration = nil
        onPreparationProgress?(0, "Preparing QVAC \(settings.model.rawValue) speech model")
        let started = ProcessInfo.processInfo.systemUptime
        var params = settings.bridgeParams
        params.speechModelPath = explicitModelPath
        do { _ = try await runtime.request(
            "prepareTranscription",
            params: params,
            onEvent: { [onPreparationProgress] event in
                guard event.type == "progress" else { return }
                onPreparationProgress?(
                    (event.percentage ?? 0) / 100,
                    event.detail ?? "Preparing QVAC Parakeet model"
                )
            }
        ) } catch {
            if error is CancellationError { throw error }
            throw ModelReadinessError.verificationFailed("\(model): \(error.localizedDescription)")
        }
        prepared = true
        preparedGeneration = await runtime.currentGeneration()
        await onPerformance?(SpeechPerformanceMetric(phase: "prepare", settings: settings,
            audioSeconds: 0, wallSeconds: ProcessInfo.processInfo.systemUptime - started, succeeded: true, stats: nil, diagnostics: nil))
        onPreparationProgress?(1, "QVAC \(settings.model.rawValue) model ready")
    }

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        let duration = try await QVACAudioConverter.duration(of: audio)
        guard duration.isFinite, duration > 0 else { return [] }
        try await prepare()
        let chunks = QVACAudioChunkPlan.make(
            duration: duration,
            maximumDuration: Self.chunkDuration
        )
        var transcript: [TranscriptSegment] = []

        for chunk in chunks {
            let baseProgress = chunk.start / max(duration, 1)
            onTranscriptionProgress?(
                baseProgress,
                "QVAC transcribing part \(chunk.index + 1) of \(chunks.count)"
            )
            let converted = try await QVACAudioConverter.convertToPCM(
                audio,
                range: chunk
            )
            defer { try? FileManager.default.removeItem(at: converted) }

            let response = try await transcribeChunk(
                converted,
                chunk: chunk,
                totalDuration: duration,
                totalChunks: chunks.count
            )
            transcript.append(contentsOf: (response.segments ?? []).compactMap {
                segment in
                let text = segment.text.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                guard !text.isEmpty else { return nil }
                return TranscriptSegment(
                    start: chunk.start
                        + TimeInterval(segment.startMs) / 1_000,
                    end: chunk.start
                        + TimeInterval(segment.endMs) / 1_000,
                    text: text
                )
            })
            onTranscriptionProgress?(
                min(1, (chunk.start + chunk.duration) / max(duration, 1)),
                "QVAC transcribed part \(chunk.index + 1) of \(chunks.count)"
            )
        }
        return transcript
    }

    private func transcribeChunk(
        _ audio: URL,
        chunk: QVACAudioChunkPlan.Chunk,
        totalDuration: TimeInterval,
        totalChunks: Int
    ) async throws -> QVACBridgeResponse {
        let started = ProcessInfo.processInfo.systemUptime
        do {
            let response = try await runtime.request(
                "transcribe",
                params: QVACBridgeParams(
                    audioPath: audio.path,
                    audioDurationMs: Int((chunk.duration * 1_000).rounded())
                ),
                timeout: .seconds(75),
                onEvent: { [onTranscriptionProgress] event in
                    guard event.type == "progress" else { return }
                    onTranscriptionProgress?(
                        chunk.start / max(totalDuration, 1),
                        "QVAC transcribing part \(chunk.index + 1) of \(totalChunks)"
                    )
                }
            )
            await onPerformance?(SpeechPerformanceMetric(phase: "normalized-chunk", settings: settings,
                audioSeconds: chunk.duration, wallSeconds: ProcessInfo.processInfo.systemUptime - started, succeeded: true,
                stats: response.stats, diagnostics: response.diagnostics))
            return response
        } catch QVACRuntime.RuntimeError.requestTimedOut {
            await onPerformance?(SpeechPerformanceMetric(phase: "normalized-chunk", settings: settings,
                audioSeconds: chunk.duration, wallSeconds: ProcessInfo.processInfo.systemUptime - started, succeeded: false,
                stats: nil, diagnostics: nil))
            await runtime.restart()
            prepared = false
            preparedGeneration = nil
            throw QVACRuntime.RuntimeError.requestTimedOut("transcription")
        } catch {
            await onPerformance?(SpeechPerformanceMetric(phase: "normalized-chunk", settings: settings,
                audioSeconds: chunk.duration, wallSeconds: ProcessInfo.processInfo.systemUptime - started, succeeded: false,
                stats: nil, diagnostics: nil))
            throw error
        }
    }

    func release() async {
        if prepared {
            _ = try? await runtime.request("unloadTranscription")
        }
        prepared = false
        preparedGeneration = nil
    }
}

enum QVACAudioChunkPlan {
    struct Chunk: Sendable, Equatable {
        let index: Int
        let start: TimeInterval
        let duration: TimeInterval
    }

    static func make(
        duration: TimeInterval,
        maximumDuration: TimeInterval
    ) -> [Chunk] {
        guard duration > 0, maximumDuration > 0 else { return [] }
        var chunks: [Chunk] = []
        var start: TimeInterval = 0
        while start < duration {
            chunks.append(Chunk(
                index: chunks.count,
                start: start,
                duration: min(maximumDuration, duration - start)
            ))
            start += maximumDuration
        }
        return chunks
    }
}

actor QVACSpeakerDiarizationEngine: SpeakerDiarization {
    nonisolated let name = "qvac-sortformer"
    nonisolated let model = "parakeet-sortformer-4spk-v2.1-q8_0"
    nonisolated static let operationTimeout: Duration = .seconds(300)

    private let runtime: QVACRuntime
    private let settings: QVACSpeechSettings
    private var prepared = false
    private var preparedGeneration: Int?

    init(runtime: QVACRuntime = .shared, settings: QVACSpeechSettings = QVACSpeechSettings()) {
        self.runtime = runtime
        self.settings = settings
    }

    func prepare() async throws {
        let generation = await runtime.currentGeneration()
        guard !prepared || preparedGeneration != generation else { return }
        prepared = false
        preparedGeneration = nil
        do { _ = try await runtime.request("prepareDiarization", params: settings.bridgeParams) }
        catch {
            if error is CancellationError { throw error }
            throw ModelReadinessError.verificationFailed("\(model): \(error.localizedDescription)")
        }
        prepared = true
        preparedGeneration = await runtime.currentGeneration()
    }

    func diarize(_ audio: URL) async throws -> [DetectedSpeakerTurn] {
        try await prepare()
        let duration = try await QVACAudioConverter.duration(of: audio)
        let converted = try await QVACAudioConverter.convertToPCM(audio)
        defer { try? FileManager.default.removeItem(at: converted) }
        let response: QVACBridgeResponse
        do {
            response = try await runtime.request(
                "diarize",
                params: QVACBridgeParams(
                    audioPath: converted.path,
                    audioDurationMs: Int((duration * 1000).rounded())
                ),
                timeout: Self.operationTimeout
            )
        } catch QVACRuntime.RuntimeError.requestTimedOut {
            await runtime.restart()
            prepared = false
            preparedGeneration = nil
            throw QVACRuntime.RuntimeError.requestTimedOut("diarization")
        }
        return (response.turns ?? []).map { turn in
            DetectedSpeakerTurn(
                speaker: turn.speaker,
                start: TimeInterval(turn.startMs) / 1_000,
                end: TimeInterval(turn.endMs) / 1_000,
                confidence: turn.confidence
            )
        }
    }

    func release() async {
        if prepared {
            _ = try? await runtime.request("unloadDiarization")
        }
        prepared = false
        preparedGeneration = nil
    }
}

enum QVACAudioConverter {
    enum ConversionError: LocalizedError {
        case unsupported(String)
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .unsupported(let file):
                "QVAC could not convert " + file
                    + " to a supported audio format."
            case .failed(let file):
                "QVAC could not normalize " + file
                    + " to 16 kHz mono audio."
            }
        }
    }

    static func duration(of source: URL) async throws -> TimeInterval {
        let asset = AVURLAsset(url: source)
        return max(0, try await asset.load(.duration).seconds)
    }

    static func convertToPCM(
        _ source: URL,
        range: QVACAudioChunkPlan.Chunk? = nil
    ) async throws -> URL {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("dropsift-qvac-" + UUID().uuidString)
            .appendingPathExtension("raw")
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(
            withMediaType: .audio
        ).first else {
            throw ConversionError.unsupported(source.lastPathComponent)
        }
        let reader = try AVAssetReader(asset: asset)
        if let range {
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: range.start, preferredTimescale: 1_000),
                duration: CMTime(
                    seconds: range.duration,
                    preferredTimescale: 1_000
                )
            )
        }

        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw ConversionError.unsupported(source.lastPathComponent)
        }
        reader.add(output)

        do {
            FileManager.default.createFile(
                atPath: destination.path,
                contents: nil
            )
            let file = try FileHandle(forWritingTo: destination)
            defer { try? file.close() }
            guard reader.startReading() else {
                throw reader.error
                    ?? ConversionError.failed(source.lastPathComponent)
            }
            while let sample = output.copyNextSampleBuffer() {
                guard let buffer = CMSampleBufferGetDataBuffer(sample) else {
                    continue
                }
                let length = CMBlockBufferGetDataLength(buffer)
                var data = Data(count: length)
                let status = data.withUnsafeMutableBytes { bytes in
                    guard let address = bytes.baseAddress else {
                        return kCMBlockBufferBadCustomBlockSourceErr
                    }
                    return CMBlockBufferCopyDataBytes(
                        buffer,
                        atOffset: 0,
                        dataLength: length,
                        destination: address
                    )
                }
                guard status == kCMBlockBufferNoErr else {
                    throw ConversionError.failed(source.lastPathComponent)
                }
                try file.write(contentsOf: data)
            }
            guard reader.status == .completed else {
                throw reader.error
                    ?? ConversionError.failed(source.lastPathComponent)
            }
            return destination
        } catch {
            reader.cancelReading()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }
}
