import AppKit
import SwiftUI

/// Non-activating feedback. Dictation never steals focus from the target app.
@MainActor
final class DictationHUD {
    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?
    private var wasActive = false

    func update(_ dictation: DictationController) {
        let active = dictation.isCapturing || dictation.processingCount > 0
        let present = Self.shouldPresent(capturing: dictation.isCapturing,
            processingCount: dictation.processingCount, hasFailure: dictation.failure != nil)
        guard present || wasActive else { return }
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 110),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.isMovableByWindowBackground = true
            panel.contentView = NSHostingView(rootView: DictationHUDView(dictation: dictation))
            self.panel = panel
        }
        dismissal?.cancel()
        if present {
            if panel?.isVisible != true, let frame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
                panel?.setFrameOrigin(NSPoint(x: frame.midX - 210, y: frame.minY + 35))
            }
            panel?.orderFrontRegardless()
        }
        if !active {
            dismissal = Task { [weak self] in
                try? await Task.sleep(for: .seconds(dictation.failure == nil ? 4 : 9))
                guard !Task.isCancelled else { return }
                self?.panel?.orderOut(nil)
            }
        }
        wasActive = active
    }

    nonisolated static func shouldPresent(capturing: Bool, processingCount: Int, hasFailure: Bool) -> Bool {
        capturing || processingCount > 0 || hasFailure
    }

    func close() { dismissal?.cancel(); panel?.orderOut(nil); panel = nil }
}

struct DictationHUDView: View {
    @ObservedObject var dictation: DictationController
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: dictation.isCapturing ? "mic.fill" : "waveform")
                .font(.title2).foregroundStyle(dictation.isCapturing ? Color.red : Color.accentColor)
            VStack(alignment: .leading, spacing: 5) {
                Text(dictation.isCapturing ? "Dictation · \(dictation.elapsed)" : "QVAC Radiant dictation").font(.headline)
                Text(dictation.status).font(.caption).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if dictation.canStop { Button("Stop") { dictation.stop() }.controlSize(.small) }
            else if dictation.processingCount > 0 { ProgressView().controlSize(.small) }
            else if dictation.canRetry { Button("Retry") { dictation.retryLastDictation() }.controlSize(.small) }
            else if !dictation.lastTranscript.isEmpty { Button("Copy") { dictation.copyLastTranscript() }.controlSize(.small) }
            else if dictation.lastRecordingID != nil { Button("Open") { dictation.openLastRecording() }.controlSize(.small) }
        }
        .padding(18).frame(width: 420).frame(minHeight: 110)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .accessibilityIdentifier("dictation-hud")
    }
}
