import PhotonStackAppCore
import PhotonStackProcessing
import Foundation
import SwiftUI

struct InspectorPanel: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var page: WorkspaceInspectorPage
    var isFinishing: Bool
    var consoleRequest: UUID? = nil
    var comparisonAvailable = false
    var onComparisonHoldChanged: (Bool) -> Void = { _ in }
    @State private var storageFailure: String?
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var visiblePage: WorkspaceInspectorPage { page.canonical }

    var body: some View {
        VStack(spacing: 0) {
            Picker(chinese ? "检查器" : "Inspector", selection: visiblePageBinding) {
                ForEach(WorkspaceInspectorPage.visiblePages, id: \.self) { page in
                    Text(page.title(chinese: chinese)).tag(page)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("workspace.inspector.pages")
            .padding(12)
            Divider()

            GeometryReader { viewport in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        switch visiblePage {
                        case .processing, .tools:
                            processingContent
                        case .information, .assets, .project:
                            informationContent
                        case .history:
                            historyContent
                        }
                    }
                    // A vertical inspector has one available column width.
                    // Keep native controls' ideal widths from widening the
                    // scroll document and centering it under the divider.
                    .frame(width: max(0, viewport.size.width - 24), alignment: .leading)
                    .padding(12)
                }
                .scrollContentBackground(.hidden)
            }

            if visiblePage == .information, let storageFailure {
                StatusBanner(kind: .error, message: storageFailure, chinese: chinese,
                             onDismiss: { self.storageFailure = nil },
                             detailsIdentifier: "workspace.storage.error-details")
                    .accessibilityIdentifier("workspace.storage.error")
                    .padding(12)
            }

            if visiblePage == .history { Divider() }
            // Keep this view's identity stable when changing tabs. Its command
            // draft and detached-window ownership must survive page selection.
            StatusConsole(model: model, isVisible: visiblePage == .history, consoleRequest: consoleRequest)

            Divider()
            WorkspaceInspectorActions(model: model, comparisonAvailable: comparisonAvailable,
                                      onComparisonHoldChanged: onComparisonHoldChanged)
        }
        .background(PhotonStackTheme.chrome)
        .onChange(of: model.project.id) { _, _ in storageFailure = nil }
    }

    private var visiblePageBinding: Binding<WorkspaceInspectorPage> {
        Binding(get: { page.canonical }, set: { page = $0.canonical })
    }

    @ViewBuilder private var processingContent: some View {
        if isFinishing {
            AdjustmentsInspectorSection(model: model, parameters: processingParametersBinding)
        } else if model.usesMosaicWorkflow {
            InspectorSection(id: "mosaic.current", title: chinese ? "拼接参数" : "Mosaic parameters", chinese: chinese) {
                MosaicSection(model: model, parameters: processingParametersBinding)
            }
        } else {
            InspectorSection(id: "workflow", title: model.localized(.inspectorWorkflowGroup), chinese: chinese,
                             summary: workflowSummary) {
                DeepSkyWorkflowOverview(model: model)
                Button(chinese ? "调整当前图像…" : "Edit current image…") {
                    NotificationCenter.default.post(name: .photonStackOpenFinishing, object: nil)
                }
                .buttonStyle(.bordered)
                .disabled(!model.canProcessCurrentInput || model.hasActiveProcessing)
                .help(model.hasActiveProcessing ? (chinese ? "任务进行中" : "A task is running")
                    : !model.canProcessCurrentInput ? (chinese ? "请先选择可读取的图像" : "Select an available image first")
                    : (chinese ? "直接调整单张照片或堆栈成片" : "Edit a single photo or stacked image"))
            }
        }

        InspectorSection(id: "registration", title: model.localized(.registrationSection), chinese: chinese,
                         initiallyExpanded: false) {
            RegistrationSection(model: model)
        }
        // The active mosaic parameters already expose this tool above. Mount
        // one instance so local panel/preview state cannot diverge between copies.
        if isFinishing || !model.usesMosaicWorkflow {
            InspectorSection(id: "mosaic", title: chinese ? "拼接" : "Mosaic", chinese: chinese,
                             initiallyExpanded: false) {
                MosaicSection(model: model, parameters: processingParametersBinding)
            }
        }
        InspectorSection(id: "workspace", title: model.localized(.inspectorWorkspaceGroup), chinese: chinese,
                         summary: workspaceSummary, initiallyExpanded: false) {
            ProcessingWorkspaceSection(model: model)
        }
        InspectorSection(id: "batch", title: model.localized(.inspectorBatchGroup), chinese: chinese,
                         summary: "\(model.batchQueue.count) \(model.localized(.tasksSection))", initiallyExpanded: false) {
            BatchQueueSection(model: model)
        }
    }

    private var informationContent: some View {
        Group {
            InspectorSection(id: "asset", title: model.localized(.inspectorAssetGroup), chinese: chinese,
                             summary: model.selectedAsset?.displayName ?? model.localized(.noAssetSelected)) {
                SelectedAssetSection(model: model)
            }
            InspectorSection(id: "photo-info", title: model.localized(.inspectorPhotoInfoGroup), chinese: chinese,
                             summary: photoSummary, initiallyExpanded: false) {
                PhotoInfoSection(model: model)
            }
            WorkspaceStorageView(model: model, failure: $storageFailure)
                .padding(12)
                .background(PhotonStackTheme.card, in: RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.card))
            VStack(alignment: .leading, spacing: 12) {
                ProjectSection(model: model)
                SettingsLink {
                    Label(chinese ? "语言与外观…" : "Language & appearance…", systemImage: "gearshape")
                }
                .buttonStyle(.bordered)
                .help(chinese ? "在设置窗口更改界面语言与外观（⌘,）" : "Change interface language and appearance in Settings (⌘,)")
                .accessibilityIdentifier("workspace.settings")
            }
            .padding(12)
            .background(PhotonStackTheme.card, in: RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.card))
        }
    }

    private var historyContent: some View {
        InspectorSection(id: "history", title: model.localized(.inspectorHistoryGroup), chinese: chinese,
                         summary: "\(model.project.editGraph.operations.count) \(model.localized(.editGraphSection)) · \(model.jobs.count) \(model.localized(.tasksSection))") {
            EditGraphSection(model: model)
            JobsSection(jobs: model.jobs, model: model)
        }
    }

    private var processingParametersBinding: Binding<ProcessingParameters> {
        Binding(get: { model.parameters }, set: { model.setProcessingParameters($0) })
    }

    private var workflowSummary: String {
        "\(model.roleName(.light)) \(model.lightAssets.count) · \(model.roleName(.dark)) \(model.darkAssets.count) · \(model.roleName(.flat)) \(model.flatAssets.count)"
    }

    private var workspaceSummary: String {
        "\(model.project.layers.count) \(model.localized(.layersLabel)) · \(model.project.artifacts.count) \(model.localized(.artifactsLabel))"
    }

    private var photoSummary: String {
        guard let metadata = model.selectedAsset?.metadata else { return model.localized(.metadataUnavailable) }
        return [dimensions(metadata), cameraName(metadata), exposure(metadata)].compactMap(\.self).joined(separator: " · ")
    }

    private func dimensions(_ metadata: AssetMetadata) -> String? {
        guard let width = metadata.width, let height = metadata.height else {
            return nil
        }
        return "\(width) x \(height)"
    }

    private func cameraName(_ metadata: AssetMetadata) -> String? {
        let name = [metadata.cameraMake, metadata.cameraModel]
            .compactMap { value in
                let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed?.isEmpty == false ? trimmed : nil
            }
            .joined(separator: " ")
        return name.isEmpty ? nil : name
    }

    private func exposure(_ metadata: AssetMetadata) -> String? {
        guard let exposure = metadata.exposureTimeSeconds, exposure.isFinite, exposure > 0 else {
            return nil
        }
        if exposure > 0, exposure < 1 {
            let denominator = (1.0 / exposure).rounded()
            if denominator.isFinite, denominator <= Double(Int.max) {
                return "1/\(Int(denominator)) s"
            }
        }
        return exposure < 0.01 ? String(format: "%.3g s", exposure) : String(format: "%.2f s", exposure)
    }
}
