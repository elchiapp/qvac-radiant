import AppKit
import DropsiftShared
import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("QVAC Radiant settings")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {

                    DesktopAppearanceSettings()

                    Divider()

                    Button("Review selected-model setup") { dismiss() }
                    if !model.modelReadiness.isReady {
                        Text("Normal app use is locked until all selected models are verified. You can change the model/backend here while setup runs.")
                            .font(.caption).foregroundStyle(.secondary)
                    }

                    DictationSettingsView(shortcuts: model.globalShortcuts, dictation: model.dictation)

                    Divider()

                    VStack(alignment: .leading, spacing: 5) {
                        Label(model.deviceProfile.summary, systemImage: "memorychip")
                            .font(.body.weight(.semibold))
                        Text(
                            model.aiBackend == .qvac
                                ? "QVAC model selection is limited to \(model.recommendedModelPlan.budgetLabel), leaving at least 50% of unified memory available."
                                : "MLX is hard-limited to \(model.recommendedModelPlan.budgetLabel), leaving at least 50% of unified memory available."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Divider()

                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "video.badge.checkmark")
                            .font(.title3)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Meeting detection")
                                .font(.headline)
                            Text(
                                "Watch locally for known meeting apps or browsers using microphone input, then ask before recording. QVAC Radiant never starts automatically."
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { model.meetingDetectionEnabled },
                                set: { model.setMeetingDetectionEnabled($0) }
                            )
                        )
                        .labelsHidden()
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("AI backend")
                            .font(.headline)
                        Picker(
                            "AI backend",
                            selection: Binding(
                                get: { model.aiBackend },
                                set: { model.selectAIBackend($0) }
                            )
                        ) {
                            ForEach(AIBackend.allCases) { backend in
                                Text(backend.name).tag(backend)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(!model.canChangeModelSelection)
                        Text(model.aiBackend.shortDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Toggle("Speaker detection", isOn: Binding(get: { model.speakerDetectionEnabled }, set: { model.selectSpeakerDetection($0) }))
                        Text("When enabled, the selected backend’s speaker models must finish setup before recording.")
                            .font(.caption).foregroundStyle(.secondary)
                        if model.aiBackend == .qvac {
                            Picker("Speech route", selection: Binding(
                                get: { model.qvacSpeechSettings.route },
                                set: { var value = model.qvacSpeechSettings; value.route = $0; model.selectQVACSpeechSettings(value) }
                            )) {
                                ForEach(QVACSpeechSettings.Route.allCases) { Text($0.title).tag($0) }
                            }
                            .accessibilityIdentifier("qvac-speech-route")
                            Picker("Speech model", selection: Binding(
                                get: { model.qvacSpeechSettings.model },
                                set: { var value = model.qvacSpeechSettings; value.model = $0; model.selectQVACSpeechSettings(value) }
                            )) {
                                ForEach(QVACSpeechSettings.Model.allCases) { Text($0.title).tag($0) }
                            }
                            .accessibilityIdentifier("qvac-speech-model")
                            Picker("Speech acceleration", selection: Binding(
                                get: { model.qvacSpeechSettings.acceleration },
                                set: { var value = model.qvacSpeechSettings; value.acceleration = $0; model.selectQVACSpeechSettings(value) }
                            )) {
                                ForEach(QVACSpeechSettings.Acceleration.allCases) { acceleration in
                                    if model.qvacSpeechSettings.model == .parakeet || acceleration != .coreml {
                                        Text(acceleration.title).tag(acceleration)
                                    }
                                }
                            }
                            .accessibilityIdentifier("qvac-speech-acceleration")
                            Text("Changes apply to the next transcription. Direct uses the Fabric Speech native addon; model downloads, LLM and OCR stay SDK-managed. Core ML permits CPU/ANE encoder execution, not a guarantee of NPU use. Speaker diarization uses CPU for CPU-only, otherwise Metal. TranscribePsy Core ML is not available in this addon.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(
                                "Experimental: review transcripts carefully. Native transcription is recommended for important long recordings."
                            )
                            .font(.caption)
                            .foregroundStyle(AppPalette.warning)
                            Text("Review quiet or noisy recordings. These speech models can produce invented text when no speech is present.")
                                .font(.caption)
                                .foregroundStyle(AppPalette.warning)
                            Button("Show speech performance logs") {
                                let directory = model.qvacSpeechSettings.performanceDirectory
                                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(directory)
                            }
                            Text("Local timing and backend metadata only. No audio or transcript text. Logs update when speech work completes; there is no idle polling.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(
                                model.aiBackend == .qvac
                                    ? "QVAC local AI"
                                    : "Apple-native local AI"
                            )
                            .font(.headline)
                            Text(
                                model.aiBackend == .qvac
                                    ? "Managed in-app QVAC runtime · GGUF · context up to 262K tokens"
                                    : "In-process Apple MLX · native context up to 262K tokens"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        status
                    }

                    ForEach(model.modelPlans, id: \.model.id) { plan in
                        Divider()
                        modelRow(plan)
                    }

                    Divider()

                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Model storage")
                                .font(.caption.weight(.semibold))
                            Text(model.modelCacheRoot.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("Show model files") { model.openModelFolder() }
                    }

                    Divider()

                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Knowledge library · \(model.storageLabel)")
                                .font(.caption.weight(.semibold))
                            Text(model.root.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("Open in Finder") { model.openRecordingsFolder() }
                    }

                    Divider()

                    HStack {
                        Text("QVAC Radiant version")
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text(versionLabel)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    HStack {
                        Button("Getting started") { AppDocument.betaGuide.open() }
                        Button("Privacy & data") { AppDocument.privacy.open() }
                        Button("Open-source licenses") { AppDocument.notices.open() }
                    }
                    .font(.caption)
                }
                .padding(24)
            }
            .frame(maxHeight: Self.scrollHeight(screenHeight: NSScreen.main?.visibleFrame.height ?? 900))
        }
        .frame(width: 740)
        .confirmationDialog(
            model.modelDeletionRequest.map {
                "Delete \($0.name)?"
            } ?? "Delete downloaded model?",
            isPresented: modelDeletionConfirmationPresented,
            titleVisibility: .visible,
            presenting: model.modelDeletionRequest
        ) { requestedModel in
            Button("Move Model to Trash", role: .destructive) {
                model.confirmModelDeletion(requestedModel)
            }
            Button("Cancel", role: .cancel) {
                model.cancelModelDeletion()
            }
        } message: { requestedModel in
            Text(
                "\(requestedModel.name)’s downloaded files (\(requestedModel.downloadLabel)) will be moved to the macOS Trash. "
                    + (requestedModel.id == model.selectedModelID
                        ? "QVAC Radiant will unload it first. "
                        : "")
                    + "Your recordings, notes, and conversations will not be affected."
            )
        }
    }

    nonisolated static func scrollHeight(screenHeight: CGFloat) -> CGFloat {
        max(240, min(660, screenHeight - 170))
    }

    private var versionLabel: String {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "Development"
        let build = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String
        return build.map { "\(version) (\($0))" } ?? version
    }

    private var status: some View {
        HStack(spacing: 7) {
            if case .loading = model.aiStatus {
                ProgressView()
                    .controlSize(.small)
            } else {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
            }
            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func modelRow(_ plan: BuiltInModelPlan) -> some View {
        let selected = plan.model.id == model.selectedModelID
        let recommended = plan.model.id == model.recommendedModelPlan.model.id
        let cached = model.aiBackend == .native
            && model.isModelCached(plan.model)
        let compatible = plan.fitsMemoryBudget
            && model.deviceProfile.totalMemoryBytes
                >= plan.model.minimumDeviceMemoryBytes

        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .font(.title3)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(plan.model.name)
                        .font(.body.weight(.semibold))
                    Text(plan.model.parameterLabel)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    if plan.model.id == AIModelCatalog.defaultModel.id {
                        Text("Default")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    if recommended {
                        Text("Recommended")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tint)
                    }
                    if cached {
                        Text("Downloaded")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(AppPalette.success)
                    }
                }

                Text(plan.model.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Text(
                    compatible
                        ? model.aiBackend == .qvac
                            ? "QVAC GGUF download · \(plan.contextLabel) context · 50% memory ceiling"
                            : "\(plan.model.downloadLabel) download · \(plan.contextLabel) context · ~\(plan.memoryLabel) memory"
                        : "Unavailable under the 50% memory safety limit"
                )
                .font(.caption2.monospacedDigit())
                .foregroundStyle(compatible ? Color.secondary : Color.red)

                if selected, case .downloading(let fraction) = model.aiStatus {
                    ProgressView(value: fraction.fraction) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                model.aiDownloadIsStalled
                                    ? "Download stalled at \(Self.percent(fraction.fraction))"
                                    : "Downloading · \(Self.percent(fraction.fraction))"
                            )
                            .foregroundStyle(
                                model.aiDownloadIsStalled
                                    ? Color.red
                                    : Color.secondary
                            )
                            Text(downloadTelemetryLabel)
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption2.monospacedDigit())
                    }
                    .frame(width: 300)
                } else if selected, model.aiDownloadIsPaused {
                    ProgressView(value: model.aiDownloadProgress) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                "Download paused at "
                                    + Self.percent(model.aiDownloadProgress)
                            )
                            Text(downloadTelemetryLabel)
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .frame(width: 300)
                } else if selected, case .loading = model.aiStatus {
                    HStack(spacing: 7) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading model into unified memory…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            HStack(spacing: 8) {
                if selected {
                    selectedModelAction
                } else {
                    Button(cached ? "Load & use" : "Download & use") {
                        model.selectModel(plan.model.id)
                    }
                    .disabled(
                        !compatible
                            || model.isAITransitioning
                            || model.isAnswering
                    )
                }

                if cached && model.aiBackend == .native {
                    Button("Delete", role: .destructive) {
                        model.requestDeleteModel(plan.model)
                    }
                    .disabled(
                        model.isAnswering
                            || (selected && model.isAITransitioning)
                    )
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var selectedModelAction: some View {
        if model.modelReadiness.isPreparing {
            Button("Pause setup") { model.pauseBuiltInAIDownload() }
        } else if model.modelReadiness.isReady {
            Label("Verified locally", systemImage: "checkmark.circle")
                .font(.caption).foregroundStyle(AppPalette.success)
        } else {
          switch model.aiStatus {
        case .notDownloaded:
            Button(model.aiDownloadIsPaused ? "Resume download" : "Download") {
                model.downloadBuiltInAI()
            }
                .buttonStyle(.borderedProminent)
                .tint(AppPalette.action)
        case .downloaded:
            Button("Verify setup") { model.downloadBuiltInAI() }
                .buttonStyle(.borderedProminent)
                .tint(AppPalette.action)
        case .failed:
            Button("Retry") { model.downloadBuiltInAI() }
                .buttonStyle(.borderedProminent)
                .tint(AppPalette.action)
        case .ready:
            Label("In use", systemImage: "checkmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppPalette.success)
        case .downloading:
            if model.aiDownloadIsStalled {
                Button("Resume download") {
                    model.restartBuiltInAIDownload()
                }
                .buttonStyle(.borderedProminent)
                .tint(AppPalette.action)
            } else {
                Button("Pause") {
                    model.pauseBuiltInAIDownload()
                }
            }
        case .loading:
            Button("Stop loading") {
                model.pauseBuiltInAIDownload()
            }
        }
        }
    }

    private var statusColor: Color {
        switch model.aiStatus {
        case .notDownloaded, .downloaded: .secondary
        case .downloading, .loading: AppPalette.warning
        case .ready: AppPalette.success
        case .failed: .red
        }
    }

    private var statusText: String {
        switch model.aiStatus {
        case .notDownloaded:
            model.aiDownloadIsPaused ? "Download paused" : "Not downloaded"
        case .downloaded:
            "Downloaded · not loaded"
        case .downloading(let progress):
            model.aiDownloadIsStalled
                ? "Download stalled · \(Self.percent(progress.fraction))"
                : "Downloading \(model.selectedModelPlan.model.name) · \(Self.percent(progress.fraction))"
        case .loading:
            "Loading \(model.selectedModelPlan.model.name)…"
        case .ready:
            "\(model.selectedModelPlan.model.name) ready"
        case .failed(let message):
            message
        }
    }

    private static func percent(_ fraction: Double) -> String {
        let percentage = max(0, min(100, fraction * 100))
        return percentage < 10
            ? String(format: "%.1f%%", percentage)
            : String(format: "%.0f%%", percentage)
    }

    private var downloadTelemetryLabel: String {
        ModelDownloadTelemetry.label(
            completedBytes: model.aiDownloadCompletedBytes,
            totalBytes: model.aiDownloadTotalBytes,
            bytesPerSecond: model.aiDownloadIsPaused
                ? nil
                : model.aiDownloadBytesPerSecond
        )
    }

    private var modelDeletionConfirmationPresented: Binding<Bool> {
        Binding(
            get: { model.modelDeletionRequest != nil },
            set: { if !$0 { model.cancelModelDeletion() } }
        )
    }
}

struct ModelRecommendationView: View {
    @ObservedObject var model: AppModel

    private var recommendation: BuiltInModelPlan {
        model.recommendedModelPlan
    }

    private var selectedModelName: String {
        model.selectedModelPlan.model.name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(systemName: "memorychip.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text("This Mac can run a stronger model")
                        .font(.title2.weight(.semibold))
                    Text(model.deviceProfile.summary)
                        .foregroundStyle(.secondary)
                }
            }

            Text(ModelRecommendationCopy.message(
                selectedModelName: selectedModelName,
                recommendedModelName: recommendation.model.name
            ))

            HStack(spacing: 12) {
                metric(
                    title: "Recommended",
                    value: recommendation.model.parameterLabel
                )
                metric(
                    title: "Context window",
                    value: recommendation.contextLabel
                )
                metric(
                    title: "Estimated model memory",
                    value: "\(recommendation.memoryLabel) / \(recommendation.budgetLabel)"
                )
            }

            Text(
                "The \(recommendation.budgetLabel) ceiling is enforced by MLX and leaves at least half of unified memory available to macOS and your other apps. The model only downloads if you choose it."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Button("Review all models") { model.reviewModelChoices() }
                Spacer()
                Button(ModelRecommendationCopy.keepButtonTitle(
                    selectedModelName: selectedModelName
                )) {
                    model.keepSelectedModel()
                }
                Button("Use \(recommendation.model.name)") {
                    model.useRecommendedModel()
                }
                .buttonStyle(.borderedProminent)
                .tint(AppPalette.action)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
        .frame(width: 680)
        .interactiveDismissDisabled()
    }

    private func metric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body.weight(.semibold))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    }
}

enum ModelRecommendationCopy {
    static func message(
        selectedModelName: String,
        recommendedModelName: String
    ) -> String {
        "QVAC Radiant is currently using \(selectedModelName). Based on this Mac, the recommended option is \(recommendedModelName)."
    }

    static func keepButtonTitle(selectedModelName: String) -> String {
        "Keep \(selectedModelName)"
    }
}
