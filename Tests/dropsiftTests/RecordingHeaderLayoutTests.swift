import AppKit
import DropsiftShared
import SwiftUI
import Testing
@testable import dropsift

@Test("Recording header remains pinned in 60 real rendered states", .enabled(if: ProcessInfo.processInfo.environment["DROPSIFT_RECORDING_LAYOUT_QA"] == "1"))
@MainActor func recordingHeaderStaysAtTopAcrossPendingCompletedAndTabChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("recording-layout-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = AppModel(root: root.appendingPathComponent("Recordings"))
    let directory = root.appendingPathComponent("fixture")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let title = "Synthetic launch planning"
    let text = TranscriptDocument(engine: "synthetic", model: "no-model", createdAt: "", segments: [
        .init(speaker: "me", startMs: 0, endMs: 1_000, text: "Project Nebula launches Friday.")])
    let empty = TranscriptDocument(engine: "synthetic", model: "no-model", createdAt: "", segments: [])
    let states: [(String, TranscriptDocument?)] = [("pending", nil), ("transcribing", nil), ("failed", nil), ("empty", empty), ("completed", text)]
    let output = ProcessInfo.processInfo.environment["DROPSIFT_READINESS_PREVIEWS"].map { URL(fileURLWithPath: $0) }
    if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
    var positions: [String: Double] = [:]
    func textFields(_ view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(textFields)
    }
    for width in [640.0, 960.0] {
        var topPositions: [Double] = []
        for (state, document) in states {
          for showNotes in [false, true] {
            for section in RecordingDetailSection.allCases {
                model.transcriptionStatus = state == "transcribing" ? "Transcribing synthetic recording…"
                    : state == "failed" ? "Selected-model setup required · synthetic failure" : nil
                if state == "completed" {
                    try RecordingSummaryStore.save(.init(overview: "Synthetic launch planning.", participantCount: 1,
                        participants: ["You"], topics: ["Launch"], decisions: ["Ship Friday"], actionItems: ["Send checklist"],
                        sourceRevision: "synthetic", model: "no-model"), to: directory)
                } else { try RecordingSummaryStore.invalidate(in: directory) }
                let recording = RecordingItem(id: "synthetic", directory: directory, title: title,
                    startedAt: Date(timeIntervalSince1970: 1_700_000_000), endedAt: Date(timeIntervalSince1970: 1_700_000_010),
                    durationSeconds: 10, micURL: nil, systemURL: nil, transcript: document,
                    notes: showNotes ? "Synthetic saved notes. Send the launch checklist." : "")
                let view = RecordingDetailView(model: model, recording: recording, initialSection: section)
                    .padding(.top, ProcessInfo.processInfo.environment["DROPSIFT_HEADER_NEGATIVE_CONTROL"] == "1" ? 200 : 0)
                    .frame(width: width, height: 720)
                let host = NSHostingView(rootView: view)
                host.frame = NSRect(x: 0, y: 0, width: width, height: 720)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let field = try #require(textFields(host).first { $0.stringValue == title })
                let rect = host.convert(field.bounds, from: field)
                let top = host.isFlipped ? rect.minY : host.bounds.height - rect.maxY
                try #require(top >= 0 && top < 60, "Header must remain at the top, not at the vertical center")
                topPositions.append(top)
                let key = "recording-\(Int(width))-\(state)-\(section.rawValue)-notes-\(showNotes ? "open" : "closed")"
                positions[key] = top
                if let output {
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent(key + ".png"))
                }
                await Task.yield() // Do not block other main-actor heartbeat tests.
            }
          }
        }
        #expect((topPositions.max() ?? 0) - (topPositions.min() ?? 0) < 2, "Tab/content changes must not move the header")
    }
    if let output {
        try JSONSerialization.data(withJSONObject: positions, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("recording-header-positions.json"))
    }
}
