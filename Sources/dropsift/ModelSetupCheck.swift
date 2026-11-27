import ArgumentParser
import CoreFoundation
import Foundation
import AppKit
import DropsiftShared

/// Explicit, headless acceptance. Never opens a library, records a microphone,
/// changes preferences, runs hooks, or copies to the system clipboard.
struct ModelSetupCheck: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "verify-models",
        abstract: "Verify the selected default 2B/speech model setup with a supplied synthetic audio file.")
    @Option var backend: String = "native"
    @Option var audio: String
    @Option var output: String
    @Option var speechRoute: String = "sdk"
    @Flag var prepareSelected = false
    @Flag var skipSpeakers = false

    func run() throws {
        guard let selectedBackend = AIBackend(rawValue: backend), output.hasPrefix("/"), audio.hasPrefix("/") else {
            throw ValidationError("Use native/qvac and absolute synthetic audio/output paths.")
        }
        try MainActor.assumeIsolated {
            var failure: (any Error)?
            let port = Port()
            RunLoop.current.add(port, forMode: .default)
            Task { @MainActor in
                do { try await runCheck(backend: selectedBackend) }
                catch { failure = error }
                CFRunLoopStop(CFRunLoopGetMain())
            }
            CFRunLoopRun()
            port.invalidate()
            if let failure { throw failure }
        }
    }

    @MainActor private func runCheck(backend: AIBackend) async throws {
        let root = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let route = QVACSpeechSettings.Route(rawValue: speechRoute) else { throw ValidationError("Use sdk or fabricDirect") }
        let setup = SelectedModelSetup(backend: backend,
            language: AIModelCatalog.plan(for: AIModelCatalog.defaultModel, device: .current),
            speech: QVACSpeechSettings(route: route), diarization: !skipSpeakers)
        let provisioner = SelectedModelProvisioner(allowsDownloads: prepareSelected)
        var evidence: [String: Any] = ["backend": backend.rawValue, "modelID": setup.language.model.id,
            "allowsProvisioningDownloads": prepareSelected, "runtimeAllowsDownloads": false,
            "syntheticAudio": audio, "startedAt": ISO8601DateFormatter().string(from: Date())]
        evidence["speechRoute"] = route.rawValue
        evidence["nativeModelSnapshot"] = CachedModelSnapshot.resolve(modelID: setup.language.model.id, revision: "main", in: Config.modelCacheRoot)?.path
        let started = Date()
        func checkpoint(_ phase: String) throws {
            evidence["phase"] = phase
            evidence["elapsedSeconds"] = Date().timeIntervalSince(started)
            try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
                .write(to: root.appendingPathComponent("result.json"), options: .atomic)
            print("MODEL_CHECK_PHASE=\(phase)")
        }
        do {
            var rows: [[String: Any]] = []
            for requirement in setup.requirements {
                let began = Date()
                print("MODEL_CHECK_PREPARE=\(requirement.title)")
                try await provisioner.provision(requirement) { progress, detail in
                    FileHandle.standardError.write(Data("\(requirement.kind.rawValue): \(Int(progress.fraction * 100))% · \(detail)\n".utf8))
                }
                rows.append(["id": requirement.id, "seconds": Date().timeIntervalSince(began), "usable": true])
                evidence["requirements"] = rows
                try checkpoint("verified \(requirement.kind.rawValue)")
            }
            let before = backend == .qvac ? try await QVACRuntime.shared.request("modelAvailabilityStats").text : nil
            let directory = root.appendingPathComponent("synthetic-dictation")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent("mic." + URL(fileURLWithPath: audio).pathExtension)
            if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: URL(fileURLWithPath: audio), to: target) }
            let duration = try await QVACAudioConverter.duration(of: target)
            try RecordingManifest(started: ISO8601DateFormatter().string(from: Date()), ended: ISO8601DateFormatter().string(from: Date()),
                durationSeconds: Int(duration.rounded(.up)), files: ["mic": target.lastPathComponent], startOffsetMs: nil,
                tracks: [.init(file: target.lastPathComponent, speaker: "me", offsetMs: 0)], imported: true, resumeCount: 0).write(to: directory)
            try Data().write(to: directory.appendingPathComponent(".dictation"), options: .atomic)
            let transcription = TranscriptionCoordinator(sendsNotifications: false, runsConfiguredHooks: false, requiresReadiness: true)
            await transcription.configureBackend(backend)
            await transcription.configureSpeechSettings(setup.speech)
            await transcription.configureSpeakerDetection(setup.diarization)
            await transcription.setModelsReady(true)
            let began = Date()
            let document = try await transcription.transcribeDictation(directory)
            let text = document.segments.map(\.text).joined(separator: " ")
            evidence["transcriptionSeconds"] = Date().timeIntervalSince(began)
            evidence["transcription"] = text
            evidence["segmentCount"] = document.segments.count
            evidence["transcriptEngine"] = document.engine
            guard text.localizedCaseInsensitiveContains("Friday") else { throw ValidationError("Synthetic transcript did not contain Friday: \(text)") }
            try checkpoint("first transcription after readiness")
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 240,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 1000, height: 240).fill()
            ("PROJECT NEBULA\nFRIDAY 1234" as NSString).draw(in: NSRect(x: 25, y: 25, width: 950, height: 190),
                withAttributes: [.font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black])
            NSGraphicsContext.restoreGraphicsState()
            let image = root.appendingPathComponent("synthetic-ocr.png")
            try bitmap.representation(using: .png, properties: [:])!.write(to: image)
            let blocks: [KnowledgeBlock]
            if backend == .qvac { blocks = try await QVACImageExtractor.shared.extract(from: image) }
            else { blocks = try KnowledgeExtractor.extract(from: image, kind: .image) }
            let ocr = blocks.map(\.text).joined(separator: " ")
            evidence["ocr"] = ocr
            guard ocr.localizedCaseInsensitiveContains("Friday") else { throw ValidationError("Synthetic OCR did not recognize Friday: \(ocr)") }
            if backend == .qvac { await QVACImageExtractor.shared.unload() }
            try checkpoint("synthetic image extraction")
            let llm = LocalAIEngine(cacheRoot: Config.modelCacheRoot, plan: setup.language, backend: backend)
            let llmBegan = Date()
            try await llm.prepare()
            let answer = try await llm.complete(systemPrompt: "Use only this synthetic excerpt: Project Nebula ships on Friday. The budget is 1234 euros. Return a short direct answer.",
                messages: [.init(role: .user, content: "When does Project Nebula ship?")], maxTokens: 80)
            evidence["answer"] = answer
            evidence["llmLoadAndInferenceSeconds"] = Date().timeIntervalSince(llmBegan)
            guard answer.localizedCaseInsensitiveContains("Friday") else { throw ValidationError("Synthetic answer was not grounded: \(answer)") }
            let summary = try await llm.complete(systemPrompt: RecordingSummaryGenerator.systemPrompt,
                messages: [.init(role: .user, content: RecordingSummaryGenerator.userPrompt(
                    text: "Alice: Project Nebula will launch on Friday. Bob: We agreed on the 1234 euro budget. Alice: I will email the launch checklist tomorrow.",
                    detectedSpeakers: ["Alice", "Bob"], characterLimit: 8_000))], maxTokens: 1_024, responseFormat: .summary)
            evidence["summaryOutput"] = summary
            let parsed = RecordingSummaryGenerator.parse(summary, detectedSpeakers: ["Alice", "Bob"], sourceRevision: "synthetic", model: setup.language.model.name)
            evidence["summaryParsed"] = parsed != nil
            guard parsed != nil else { throw ValidationError("Selected model returned unreadable summary JSON") }
            await llm.unloadForSetup()
            let after = backend == .qvac ? try await QVACRuntime.shared.request("modelAvailabilityStats").text : nil
            evidence["qvacDownloadStatsBeforeRuntime"] = before
            evidence["qvacDownloadStatsAfterRuntime"] = after
            guard before == after else { throw ValidationError("Runtime unexpectedly requested a model download") }
            evidence["passed"] = true
            try checkpoint("complete")
            await QVACRuntime.shared.shutdown()
        } catch {
            evidence["passed"] = false
            evidence["error"] = ModelReadinessError.display(error)
            try? checkpoint("failed")
            await QVACRuntime.shared.shutdown()
            throw error
        }
    }
}
