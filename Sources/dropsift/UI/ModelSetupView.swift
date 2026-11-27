import SwiftUI
import DropsiftShared

struct ModelSetupView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var readiness: ModelReadiness
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Label("Prepare your selected models", systemImage: "internaldrive.badge.checkmark")
                    .font(.title2.weight(.semibold))
                Text("QVAC Radiant downloads and verifies your selected models before you use the workspace. Only an explicit model or backend selection changes this list. Models do not stay loaded in memory after this check.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(readiness.rows) { row in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text(row.requirement.title).font(.headline)
                            Spacer()
                            if row.verified { Image(systemName: "checkmark.circle.fill").foregroundStyle(AppPalette.success) }
                        }
                        ProgressView(value: row.progress.fraction)
                        Text(row.detail).font(.caption).foregroundStyle(.secondary)
                        if row.progress.totalBytes > 0 {
                            Text(ModelDownloadTelemetry.label(completedBytes: row.progress.completedBytes,
                                totalBytes: row.progress.totalBytes, bytesPerSecond: row.bytesPerSecond))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .padding(14).background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 12))
                }
                if case .failed(let message) = readiness.phase {
                    Label(message.replacingOccurrences(of: "[MODEL_SETUP_REQUIRED] ", with: ""), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(AppPalette.warning).textSelection(.enabled)
                }
                if case .paused = readiness.phase {
                    Text("Downloads paused. Downloaded parts stay on disk. Resume setup to use the app.")
                }
                if let error = model.libraryLoadError {
                    Text(error).foregroundStyle(AppPalette.warning)
                    Button("Retry library loading") { Task { await model.loadInitialLibrary() } }
                } else if !model.hasLoadedInitialLibrary {
                    HStack { ProgressView().controlSize(.small); Text("Loading your library in the background…") }
                } else if readiness.isReady && !model.canUseWorkspace {
                    HStack { ProgressView().controlSize(.small); Text("Connecting the verified selected engines…") }
                }
                HStack {
                    if readiness.isPreparing { Button("Pause downloads") { model.pauseBuiltInAIDownload() } }
                    else if !readiness.isReady { Button("Retry / resume selected setup") { model.retryModelSetup() }.buttonStyle(.borderedProminent) }
                    Button("Change models / settings…") { model.showingSettings = true }
                }
                Text("Capture, imports, Timeline, Ask, and global dictation unlock only when the library and every selected requirement are ready. A complete cached setup works offline.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(32).frame(maxWidth: 780).frame(maxWidth: .infinity, alignment: .top)
        }
        .background(AppPalette.canvas)
        .accessibilityIdentifier("selected-model-setup-gate")
    }
}
