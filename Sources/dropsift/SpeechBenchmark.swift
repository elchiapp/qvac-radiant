import AppKit
import ArgumentParser
import CoreFoundation
import CoreML
import DropsiftShared
import Foundation

/// Opt-in, nonprivate acceptance harness inside the shipped executable. Every
/// result passes through the same session queue, normalization, chunking,
/// transcript persistence, and engine adapters as recorded audio. The injected
/// adapter observes timings only; it does not replace inference.
struct SpeechBenchmark: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "benchmark-speech",
        abstract: "Run reference-backed, isolated speech acceptance through the app recording pipeline.")
    @Option var manifest: String
    @Option var output: String
    @Option var cache: String
    @Option var backend: String = "qvac"
    @Option var speechRoute: String = "sdk"
    @Option var speechModel: String = "parakeet"
    @Option var acceleration: String = "metal"
    @Option var nativeCompute: String = "default"
    @Option var repeats: Int = 3
    @Flag var prepareSelected = false
    @Flag var visible = false
    @Flag(help: "Wait for Start/Close clicks so a recording can include the full isolated UI case.")
    var interactive = false

    func run() throws {
        guard [manifest, output, cache].allSatisfy({ $0.hasPrefix("/") }),
              (1...10).contains(repeats), let backend = AIBackend(rawValue: backend),
              let route = QVACSpeechSettings.Route(rawValue: speechRoute),
              let model = QVACSpeechSettings.Model(rawValue: speechModel),
              let acceleration = QVACSpeechSettings.Acceleration(rawValue: acceleration),
              ["default", "cpu", "gpu", "ane"].contains(nativeCompute)
        else { throw ValidationError("Use absolute isolated paths and supported explicit engine selections.") }
        let settings = QVACSpeechSettings(route: route, model: model, acceleration: acceleration)
        if backend == .qvac, let error = settings.validationError { throw ValidationError(error) }
        try MainActor.assumeIsolated {
            var failure: (any Error)?
            let port = Port()
            RunLoop.current.add(port, forMode: .default)
            let display = visible || interactive ? SpeechBenchmarkDisplay() : nil
            Task { @MainActor in
                do {
                    if interactive, await display?.waitForAction(title: "Start benchmark") != true { throw CancellationError() }
                    try await execute(backend: backend, settings: settings, display: display)
                    display?.update("Benchmark complete", detail: "Result and synthetic transcripts saved to:\n\(output)\n\nThis window exercised the app's production recording queue. It did not capture microphone audio.")
                }
                catch { failure = error; display?.update("Failed", detail: error.localizedDescription) }
                if interactive, display?.window.isVisible == true { _ = await display?.waitForAction(title: "Close benchmark") }
                if display != nil {
                    NSApplication.shared.stop(nil)
                    // Wake nextEvent after stop so the normal AppKit event
                    // loop exits even when no keyboard/mouse event is pending.
                    if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                        modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                        subtype: 0, data1: 0, data2: 0) { NSApplication.shared.postEvent(event, atStart: true) }
                } else { CFRunLoopStop(CFRunLoopGetMain()) }
            }
            if display != nil { NSApplication.shared.run() }
            else { CFRunLoopRun() }
            display?.close()
            port.invalidate()
            if let failure { throw failure }
        }
    }

    @MainActor private func execute(backend: AIBackend, settings: QVACSpeechSettings,
                                    display: SpeechBenchmarkDisplay?) async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: output, isDirectory: true)
        guard !fm.fileExists(atPath: root.appendingPathComponent("result.json").path) else {
            throw ValidationError("Refusing to replace an existing benchmark result.")
        }
        let samples = try JSONDecoder().decode(SpeechBenchmarkManifest.self,
            from: Data(contentsOf: URL(fileURLWithPath: manifest))).samples
        guard !samples.isEmpty, samples.allSatisfy({ $0.path.hasPrefix("/") && !$0.reference.isEmpty }) else {
            throw ValidationError("Each fixture requires an absolute audio path and reference text.")
        }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let runtime = QVACRuntime(cacheRoot: URL(fileURLWithPath: cache, isDirectory: true))
        let timeline = SpeechBenchmarkTimeline()
        let recorder = SpeechBenchmarkEvidence(timeline: timeline)
        let units: MLComputeUnits? = switch nativeCompute {
        case "cpu": .cpuOnly
        case "gpu": .cpuAndGPU
        case "ane": .cpuAndNeuralEngine
        default: nil
        }
        let raw: any TranscriptionEngine = backend == .native
            ? ParakeetEngine(computeUnits: units)
            : QVACTranscriptionEngine(runtime: runtime, settings: settings,
                onPerformance: { metric in await recorder.append(metric) })
        let measured = SpeechBenchmarkEngine(engine: raw, evidence: recorder)
        var report: [String: Any] = [
            "startedAt": ISO8601DateFormatter().string(from: Date()),
            "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "development",
            "appBuild": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "development",
            "executable": Bundle.main.executableURL?.path ?? CommandLine.arguments[0],
            "hardware": DeviceProfile.current.summary,
            "operatingSystem": ProcessInfo.processInfo.operatingSystemVersionString,
            "pipeline": "packaged app → TranscriptionCoordinator → real production engine → transcript.json/md",
            "backend": backend.rawValue, "route": settings.route.rawValue,
            "model": raw.model, "acceleration": backend == .native ? nativeCompute : settings.acceleration.rawValue,
            "npuHardwareVerified": false, "audioSource": "supplied nonprivate reference fixtures",
            "diarization": false, "microphoneUsed": false, "runtimeAllowsDownloads": false,
            "prepareSelected": prepareSelected, "repeats": repeats,
            "timingDefinition": "Queue-ready service latency includes model prepare, audio normalization, ASR, transcript persistence. Queue wait is reported separately. First pipeline job is cold; later jobs reuse the live model in the production queue.",
            "coverageLimit": "Synthetic/reference speech; not a population accuracy estimate or a microphone/hotkey interaction test. Core ML eligibility does not prove physical ANE execution."
        ]
        func writeReport() throws {
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                .write(to: root.appendingPathComponent("result.json"), options: .atomic)
        }
        do {
            display?.update("Verifying selected speech model", detail: raw.model)
            let provisionStart = ProcessInfo.processInfo.systemUptime
            if backend == .qvac {
                var params = settings.bridgeParams
                params.allowDownloads = prepareSelected
                _ = try await runtime.request("prepareTranscription", params: params)
                _ = try await runtime.request("unloadTranscription")
            } else {
                let verifier = ParakeetEngine(computeUnits: units, allowsDownloads: prepareSelected)
                try await verifier.prepare()
                await verifier.release()
            }
            report["readinessVerificationSeconds"] = ProcessInfo.processInfo.systemUptime - provisionStart
            report["qvacRuntimeVersion"] = backend == .qvac ? try await runtime.request("ping").text : nil
            let downloadBefore = backend == .qvac ? try await runtime.request("modelAvailabilityStats").text : nil
            report["downloadsBeforeRuntime"] = downloadBefore
            // Reset runtime to measure genuine process/model load separately
            // from the cache verification above. OS disk caches remain warm.
            if backend == .qvac { await runtime.shutdown() }
            let coordinator = TranscriptionCoordinator(engineFactory: { _ in measured },
                automaticTranscriptionOverride: true, sendsNotifications: false,
                runsConfiguredHooks: false, requiresReadiness: true, speakerDetectionOverride: false)
            await coordinator.configureBackend(backend)
            await coordinator.configureSpeechSettings(settings)
            await coordinator.configureSpeakerDetection(false)
            await coordinator.setStatusHandler { status in
                timeline.status(status)
                Task {
                    await MainActor.run { display?.status(status) }
                }
            }
            var jobs: [(sample: SpeechBenchmarkManifest.Sample, run: Int, directory: URL)] = []
            for run in 1...repeats {
                // Rotate sample order, so the first item is not always the one
                // receiving the cold model-load cost in comparative reruns.
                let offset = (run - 1) % samples.count
                for sample in Array(samples[offset...]) + Array(samples[..<offset]) {
                    let directory = root.appendingPathComponent("sessions/\(run)-\(sample.id)")
                    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                    let source = URL(fileURLWithPath: sample.path)
                    let target = directory.appendingPathComponent("mic." + source.pathExtension)
                    try fm.copyItem(at: source, to: target)
                    let duration = try await QVACAudioConverter.duration(of: target)
                    let timestamp = ISO8601DateFormatter().string(from: Date())
                    try RecordingManifest(started: timestamp, ended: timestamp,
                        durationSeconds: Int(duration.rounded(.up)), files: ["mic": target.lastPathComponent], startOffsetMs: nil,
                        tracks: [.init(file: target.lastPathComponent, speaker: "me", offsetMs: 0)], imported: true, resumeCount: 0).write(to: directory)
                    try Data().write(to: directory.appendingPathComponent(".dictation"))
                    jobs.append((sample, run, directory))
                    await coordinator.enqueue(directory)
                }
            }
            // All sessions are queued while readiness is false. The production
            // drain retains its real model until the batch ends.
            let enqueued = ProcessInfo.processInfo.systemUptime
            await coordinator.setModelsReady(true)
            var rows: [[String: Any]] = []
            for job in jobs {
                do {
                    let result = try await coordinator.transcribeDictation(job.directory)
                    let completed = ProcessInfo.processInfo.systemUptime
                    let text = result.segments.map(\.text).joined(separator: " ")
                    let duration = try await QVACAudioConverter.duration(of: URL(fileURLWithPath: job.sample.path))
                    let timing = await recorder.timing(for: job.directory.lastPathComponent)
                    let error = SpeechAccuracy.score(reference: job.sample.reference, hypothesis: text)
                    rows.append(["sampleID": job.sample.id, "run": job.run, "condition": job.sample.condition,
                        "audioSeconds": duration, "text": text, "reference": job.sample.reference,
                        "wer": error.wer, "cer": error.cer, "wordEdits": error.wordEdits,
                        "referenceWords": error.referenceWords, "characterEdits": error.characterEdits,
                        "referenceCharacters": error.referenceCharacters, "engine": result.engine,
                        "model": result.model, "segments": result.segments.count,
                        "pipelineSeconds": timing.serviceSeconds, "prepareSeconds": timing.prepareSeconds,
                        "transcribeSeconds": timing.transcribeSeconds, "coldModel": timing.cold,
                        "queueToObservedSeconds": completed - enqueued,
                        "realTimeFactor": timing.serviceSeconds / duration,
                        "transcript": job.directory.appendingPathComponent("transcript.json").path])
                    display?.update("Completed \(rows.count) / \(jobs.count)", detail: "\(job.sample.id) · \(String(format: "%.2f", timing.serviceSeconds)) s\n\n\(text)")
                } catch {
                    rows.append(["sampleID": job.sample.id, "run": job.run, "error": error.localizedDescription])
                    // A readiness failure pauses the production queue. Preserve
                    // the first failure instead of waiting forever on later jobs.
                    report["runs"] = rows
                    try writeReport()
                    if ModelReadinessError.requiresSetup(error) { throw error }
                }
                report["runs"] = rows
                try writeReport()
            }
            let finalStats = backend == .qvac ? try await runtime.request("modelAvailabilityStats").text : nil
            report["downloadsAfterRuntime"] = finalStats
            if let finalStats,
               let data = finalStats.data(using: .utf8),
               let stats = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let downloads = stats["downloadRequests"] as? Int, downloads != 0 {
                throw ValidationError("Runtime made a model download request after readiness.")
            }
            let metrics = await recorder.metrics
            report["engineMetrics"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(metrics))
            let actualRoutes = Set(metrics.compactMap { $0.diagnostics?.selectedBackend })
            let routingMatched = backend == .native || actualRoutes == [settings.acceleration.rawValue]
            report["requestedRoutingMatchedDiagnostics"] = routingMatched
            report["finishedAt"] = ISO8601DateFormatter().string(from: Date())
            report["passed"] = routingMatched && rows.count == jobs.count && rows.allSatisfy { $0["error"] == nil }
            if !routingMatched { report["error"] = "Requested \(settings.acceleration.rawValue), but per-call diagnostics reported \(actualRoutes.sorted().joined(separator: ", "))." }
            try writeReport()
            await measured.release()
            await runtime.shutdown()
        } catch {
            report["error"] = error.localizedDescription
            report["passed"] = false
            try? writeReport()
            await measured.release()
            await runtime.shutdown()
            throw error
        }
    }
}

struct SpeechBenchmarkManifest: Decodable {
    struct Sample: Decodable, Sendable {
        let id: String
        let path: String
        let reference: String
        let condition: String
    }
    let samples: [Sample]
}

enum SpeechAccuracy {
    struct Score { let wer: Double; let cer: Double; let wordEdits: Int; let referenceWords: Int; let characterEdits: Int; let referenceCharacters: Int }
    static func normalized(_ text: String) -> String {
        text.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : " " }
            .joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    static func distance<T: Equatable>(_ reference: [T], _ hypothesis: [T]) -> Int {
        var previous = Array(0...hypothesis.count)
        for (index, token) in reference.enumerated() {
            var current = [index + 1]
            for (position, other) in hypothesis.enumerated() {
                current.append(min(current[position] + 1, previous[position + 1] + 1,
                                   previous[position] + (token == other ? 0 : 1)))
            }
            previous = current
        }
        return previous[hypothesis.count]
    }
    static func score(reference: String, hypothesis: String) -> Score {
        let expected = normalized(reference), actual = normalized(hypothesis)
        let words = expected.split(separator: " "), found = actual.split(separator: " ")
        let chars = Array(expected.filter { !$0.isWhitespace }), actualChars = Array(actual.filter { !$0.isWhitespace })
        let wordEdits = distance(words, found), charEdits = distance(chars, actualChars)
        return Score(wer: Double(wordEdits) / Double(max(1, words.count)), cer: Double(charEdits) / Double(max(1, chars.count)),
                     wordEdits: wordEdits, referenceWords: words.count, characterEdits: charEdits, referenceCharacters: chars.count)
    }
}

private actor SpeechBenchmarkEvidence {
    struct Timing { var serviceSeconds = 0.0; var prepareSeconds = 0.0; var transcribeSeconds = 0.0; var cold = false }
    var metrics: [SpeechPerformanceMetric] = []
    var entries: [String: Timing] = [:]
    let timeline: SpeechBenchmarkTimeline
    init(timeline: SpeechBenchmarkTimeline) { self.timeline = timeline }
    var pendingPrepare = 0.0
    var prepared = false
    func append(_ metric: SpeechPerformanceMetric) { metrics.append(metric) }
    func prepare(_ seconds: Double) { pendingPrepare += seconds }
    func begin(_ file: URL) {
        let id = file.deletingLastPathComponent().lastPathComponent
        entries[id] = Timing(prepareSeconds: pendingPrepare, cold: !prepared)
        pendingPrepare = 0
        prepared = true
    }
    func transcribed(_ file: URL, seconds: Double) { entries[file.deletingLastPathComponent().lastPathComponent]?.transcribeSeconds = seconds }
    func timing(for session: String) -> Timing {
        var result = entries[session] ?? Timing()
        result.serviceSeconds = timeline.seconds(for: session)
        return result
    }
}

private final class SpeechBenchmarkTimeline: @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [String: Double] = [:]
    private var durations: [String: Double] = [:]
    func status(_ status: TranscriptionCoordinator.Status) {
        lock.lock(); defer { lock.unlock() }
        switch status {
        case .transcribing(let session, _): if starts[session] == nil { starts[session] = ProcessInfo.processInfo.systemUptime }
        case .completed(let session):
            if let start = starts[session] { durations[session] = ProcessInfo.processInfo.systemUptime - start }
        default: break
        }
    }
    func seconds(for session: String) -> Double {
        lock.lock(); defer { lock.unlock() }
        return durations[session] ?? 0
    }
}

private actor SpeechBenchmarkEngine: TranscriptionEngine {
    nonisolated let name: String
    nonisolated let model: String
    let engine: any TranscriptionEngine
    let evidence: SpeechBenchmarkEvidence
    init(engine: any TranscriptionEngine, evidence: SpeechBenchmarkEvidence) {
        self.engine = engine; self.evidence = evidence; name = engine.name; model = engine.model
    }
    func prepare() async throws {
        let start = ProcessInfo.processInfo.systemUptime
        try await engine.prepare()
        await evidence.prepare(ProcessInfo.processInfo.systemUptime - start)
    }
    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        await evidence.begin(audio)
        let start = ProcessInfo.processInfo.systemUptime
        let segments = try await engine.transcribe(audio)
        await evidence.transcribed(audio, seconds: ProcessInfo.processInfo.systemUptime - start)
        return segments
    }
    func release() async { await engine.release() }
}

@MainActor private final class SpeechBenchmarkDisplay: NSObject, NSWindowDelegate {
    let window: NSWindow
    let heading = NSTextField(labelWithString: "QVAC Radiant · Speech acceptance")
    let detail = NSTextView()
    let action = NSButton(title: "Start benchmark", target: nil, action: nil)
    private var continuation: CheckedContinuation<Bool, Never>?
    override init() {
        NSApplication.shared.setActivationPolicy(.regular)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 600),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.delegate = self
        window.title = "QVAC Radiant — isolated speech acceptance"
        heading.font = .systemFont(ofSize: 22, weight: .semibold)
        heading.frame = NSRect(x: 28, y: 534, width: 824, height: 38)
        heading.autoresizingMask = [.width, .minYMargin]
        detail.isEditable = false; detail.font = .systemFont(ofSize: 16)
        detail.frame = NSRect(x: 28, y: 80, width: 824, height: 428)
        detail.autoresizingMask = [.width, .height]
        window.contentView?.addSubview(heading); window.contentView?.addSubview(detail)
        action.frame = NSRect(x: 28, y: 22, width: 210, height: 38)
        action.bezelStyle = .rounded
        action.target = self; action.action = #selector(advance)
        action.isHidden = true
        window.contentView?.addSubview(action)
        detail.string = "Isolated acceptance: public reference audio, selected cached models, production recording queue.\n\nNo microphone, user recordings, or user preferences are used."
        window.center(); window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }
    func waitForAction(title: String) async -> Bool {
        action.title = title; action.isHidden = false
        return await withCheckedContinuation { continuation = $0 }
    }
    @objc private func advance() {
        action.isHidden = true
        let pending = continuation; continuation = nil
        pending?.resume(returning: true)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let pending = continuation; continuation = nil
        pending?.resume(returning: false)
        return true
    }
    func update(_ title: String, detail: String) { heading.stringValue = title; self.detail.string = detail }
    func status(_ status: TranscriptionCoordinator.Status) {
        if case .transcribing(let session, _) = status { update("Transcribing \(session)", detail: "Production recording pipeline. Synthetic reference audio only.") }
    }
    func close() { window.orderOut(nil) }
}
