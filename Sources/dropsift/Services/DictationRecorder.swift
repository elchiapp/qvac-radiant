import AVFoundation
import Foundation

/// All File Provider and audio setup work stays off the main actor. Audio is
/// streamed to CAF in the existing library, never held until transcription.
protocol DictationCapturing: Sendable {
    func start(in root: URL) async throws -> URL
    func stop() async throws -> URL?
}

protocol DictationMicrophone: Sendable {
    func start(writingTo url: URL) throws
    func stop()
}

extension MicRecorder: DictationMicrophone {}

actor DictationRecorder: DictationCapturing {
    private let mic: any DictationMicrophone
    private var directory: URL?
    private var startedAt: Date?

    // Dictation needs no system-track echo cancellation. Do not engage a
    // duplex voice unit or duck playback while another meeting is running.
    init(mic: any DictationMicrophone = MicRecorder(voiceProcessing: false)) { self.mic = mic }

    func start(in root: URL) throws -> URL {
        guard directory == nil else { throw DictationError.alreadyRecording }
        let started = Date()
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy.MM.dd-HHmmss"
        let dir = root.appendingPathComponent(
            "\(format.string(from: started))-dictation-\(UUID().uuidString.prefix(8))", isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Persist the manifest BEFORE capture. A crash still leaves a valid
        // microphone-only recording that the normal pending queue can recover.
        try Data().write(to: dir.appendingPathComponent(".recording-active"), options: .atomic)
        try Data().write(to: dir.appendingPathComponent(".dictation"), options: .atomic)
        try Self.manifest(started: started, ended: nil, duration: 0).write(to: dir)
        directory = dir
        startedAt = started
        do {
            try mic.start(writingTo: dir.appendingPathComponent("mic.caf"))
            return dir
        } catch {
            mic.stop()
            // Keep even partial audio. Do not turn a failed start into data loss.
            try? finishManifest(in: dir, started: started)
            directory = nil
            startedAt = nil
            throw error
        }
    }

    func stop() throws -> URL? {
        guard let directory, let startedAt else { return nil }
        mic.stop()
        // If a cloud write fails, keep the active directory so Stop can retry.
        try finishManifest(in: directory, started: startedAt)
        self.directory = nil
        self.startedAt = nil
        return directory
    }

    private func finishManifest(in directory: URL, started: Date) throws {
        let ended = Date()
        try Self.manifest(started: started, ended: ended,
            duration: max(0, Int(ended.timeIntervalSince(started).rounded(.up)))).write(to: directory)
        try Data().write(to: directory.appendingPathComponent(".transcription-pending"), options: .atomic)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(".recording-active"))
    }

    static func manifest(started: Date, ended: Date?, duration: Int) -> RecordingManifest {
        let iso = ISO8601DateFormatter()
        return RecordingManifest(started: iso.string(from: started),
            ended: ended.map { iso.string(from: $0) }, durationSeconds: duration,
            files: ["mic": "mic.caf"], startOffsetMs: ["mic": 0],
            tracks: [.init(file: "mic.caf", speaker: "me", offsetMs: 0)],
            imported: nil, resumeCount: 0)
    }

    /// Called only by startup's existing background loader. No clipboard
    /// replay after a crash or relaunch. Never touch a meeting's manifest.
    static func recoverManifest(in directory: URL) {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(".dictation").path),
              var manifest = RecordingManifest.read(from: directory), manifest.ended == nil,
              let audio = try? AVAudioFile(forReading: directory.appendingPathComponent("mic.caf")),
              audio.processingFormat.sampleRate > 0 else { return }
        let duration = Double(audio.length) / audio.processingFormat.sampleRate
        manifest.durationSeconds = Int(duration.rounded(.up))
        if let started = manifest.started.flatMap({ ISO8601DateFormatter().date(from: $0) }) {
            manifest.ended = ISO8601DateFormatter().string(from: started.addingTimeInterval(duration))
        }
        try? manifest.write(to: directory)
    }
}

enum DictationError: LocalizedError {
    case alreadyRecording, microphoneDenied, noSpeech, noAudio, transcriptionFailed

    var errorDescription: String? {
        switch self {
        case .alreadyRecording: "A dictation session is already active."
        case .microphoneDenied: "Allow Microphone access for QVAC Radiant in System Settings → Privacy & Security."
        case .noSpeech: "No speech was detected. The audio is saved. The clipboard was not changed."
        case .noAudio: "The microphone returned no audio. The recording is saved for inspection."
        case .transcriptionFailed: "Transcription failed. The audio is saved. Retry from Timeline → Actions → Regenerate transcript."
        }
    }
}

/// Newer dictation owns clipboard delivery. Old/retried/recovered jobs must
/// never replace the latest session's text or replay private text at launch.
struct DictationClipboardDelivery {
    private(set) var latestRequest: UUID?
    private var delivered = Set<UUID>()

    mutating func request(_ id: UUID) { latestRequest = id; delivered.removeAll() }

    mutating func take(_ id: UUID, text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id == latestRequest, !trimmed.isEmpty, !delivered.contains(id) else { return nil }
        delivered.insert(id)
        return trimmed
    }
}
