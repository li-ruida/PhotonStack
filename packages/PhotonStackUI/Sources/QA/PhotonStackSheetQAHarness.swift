#if (DEBUG || PHOTONSTACK_QA) && os(macOS)
import AppKit
import PhotonStackAppCore
import SwiftUI

/// Instrumented host for the separately bundled QA application. It presents the
/// shipping views, so lifecycle evidence does not come from UI replicas.
@MainActor
public struct PhotonStackSheetQAHarness: View {
    public static let identifiers = [
        "new-project", "workflow-library", "deep-sky", "result-comparison", "mask-brush", "mosaic-seams",
        "background-protection", "ghs", "background", "plate-solve", "spcc", "sky-annotation", "photometry",
        "spcc-library", "spcc-narrowband", "gaia-catalog", "ser-import", "xisf-exchange", "calibration-library",
        "calibration-import", "calibration-build", "calibration-construction", "calibration-review",
        "calibration-declaration", "calibration-quality", "calibration-job", "calibration-stack", "calibration-batch", "workspace-export"
    ]
    @ObservedObject private var model: PhotonStackWorkspaceModel
    private let repository: WorkflowRepository
    private let root: URL
    private let tool: String
    @StateObject private var batch = WorkflowBatchRun()
    @StateObject private var photometry = TimeSeriesSession()
    @State private var presented = false
    @State private var reviewFilter: DeepSkyReviewFilter?
    @State private var draft = NewProjectDraft(name: "QA synthetic project", template: .deepSky)
    @State private var fixture: SheetQAFixture?
    @State private var error: String?
    private var chinese: Bool { model.language == .simplifiedChinese }

    public init(model: PhotonStackWorkspaceModel, repository: WorkflowRepository, root: URL, tool: String) {
        precondition(Bundle.main.bundleIdentifier == "dev.photonstack.qualityqa")
        precondition(Self.identifiers.contains(tool))
        self.model = model; self.repository = repository; self.root = root; self.tool = tool
    }

    public var body: some View {
        VStack(spacing: 20) {
            Text("PhotonStack — isolated sheet lifecycle QA").font(.title2)
            Text(tool).monospaced()
            Text("Synthetic UI fixtures · no scientific quality claim").foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("qa.sheet.fixture-error") }
            Button("Open \(tool)") { presented = true }
                .disabled(fixture == nil)
                .accessibilityIdentifier("qa.sheet.open")
            if fixture == nil && error == nil { ProgressView() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PhotonStackTheme.chrome)
        .task {
            guard fixture == nil, error == nil else { return }
            do {
                await model.loadUserSettings()
                let value = try await SheetQAFixture.prepare(root: root, tool: tool, display: model.project.assets.first!.originalURL)
                if tool == "photometry" { await photometry.choose(value.lights, using: value.service) }
                if tool == "mask-brush" {
                    let mask = value.root.appendingPathComponent("synthetic-mask.png")
                    try LayerRenderer.renderMaskBrushStrokes([
                        .init(mode: .hide, points: [.init(x: 0.5, y: 0.5)], diameterFraction: 2),
                        .init(mode: .reveal, points: [.init(x: 0.32, y: 0.6), .init(x: 0.52, y: 0.39)],
                              diameterFraction: 0.18)
                    ], input: value.display, output: mask)
                    let artifact = ProcessingArtifact(kind: .mask, name: "QA", outputURLs: [mask])
                    model.project.appendArtifact(artifact)
                    model.project.appendLayer(.init(id: value.layerID, name: "QA · " + value.display.lastPathComponent,
                                                    kind: .adjustment, inputURL: value.display, maskArtifactID: artifact.id))
                }
                fixture = value
            } catch { self.error = error.localizedDescription }
        }
        .sheet(isPresented: $presented) {
            if let fixture { sheet(fixture) }
        }
    }

    @ViewBuilder private func sheet(_ f: SheetQAFixture) -> some View {
        switch tool {
        case "workspace-export":
            WorkspaceExportSheet(model: model, onChooseDestination: { _ in presented = false })
        case "new-project":
            NewProjectSheet(model: model, draft: $draft, onCancel: { presented = false }, onCreate: { presented = false })
        case "workflow-library":
            WorkflowLibrarySheet(model: model, batch: batch, presented: $presented, repository: repository)
        case "deep-sky":
            DeepSkyRecipeSheet(model: model, presented: $presented, reviewFilter: $reviewFilter, onImport: {})
        case "result-comparison":
            ResultComparisonView(currentURL: f.display, referenceURL: f.display, chinese: chinese)
        case "mask-brush":
            MaskBrushEditorSheet(model: model, layerID: f.layerID, maskURL: f.root.appendingPathComponent("synthetic-mask.png"))
        case "mosaic-seams":
            MosaicSeamReportView(report: f.seams, chinese: chinese)
        case "background-protection":
            BackgroundProtectionEditor(model: model, report: f.backgroundReport)
        case "ghs": GeneralizedStretchView(model: model, source: f.display)
        case "background": BackgroundReviewView(model: model, input: f.source)
        case "plate-solve": PlateSolveView(model: model, source: f.source)
        case "spcc": SpectralCalibrationView(model: model, source: f.rgb)
        case "sky-annotation": SkyAnnotationView(source: f.source, chinese: chinese)
        case "photometry": TimeSeriesView(model: model, session: photometry)
        case "spcc-library": SpectralProfileLibraryView(chinese: chinese, library: f.spectral, use: { _ in })
        case "spcc-narrowband":
            if let base = f.profileEntry, let inspection = f.profileSelection {
                SpectralNarrowbandProfileView(chinese: chinese, library: f.spectral, base: base, inspected: inspection, created: { _ in })
            }
        case "gaia-catalog": GaiaCatalogDownloadView(source: f.rgb, chinese: chinese, use: { _ in })
        case "ser-import": SerImportView(model: model)
        case "xisf-exchange": XisfExchangeView(model: model)
        case "calibration-library": CalibrationLibraryView(library: f.calibration, lights: f.lights, chinese: chinese, openProject: { _ in })
        case "calibration-import":
            CalibrationMasterImportView(session: f.calibrationSession, chinese: chinese, close: { presented = false })
        case "calibration-build":
            CalibrationMasterBuildView(library: f.calibration, entries: f.entries, chinese: chinese, saved: { _ in })
        case "calibration-construction":
            if let entry = f.entries.first { CalibrationConstructionView(library: f.calibration, entry: entry, chinese: chinese) }
        case "calibration-review":
            if let entry = f.entries.first { CalibrationMasterReviewView(library: f.calibration, entry: entry, chinese: chinese) }
        case "calibration-declaration": CalibrationDeclarationView(library: f.calibration, chinese: chinese)
        case "calibration-quality":
            if let entry = f.entries.first { CalibrationQualityView(library: f.calibration, entry: entry, chinese: chinese) }
        case "calibration-job":
            CalibrationJobView(library: f.calibration, launch: .init(directory: f.jobDirectory), chinese: chinese, openProject: { _ in })
        case "calibration-stack":
            if let report = f.jobReport {
                CalibrationStackProjectView(library: f.calibration, directory: f.jobDirectory, report: report, chinese: chinese, openProject: { _ in })
            }
        case "calibration-batch":
            CalibrationBatchView(library: f.calibration, launch: .init(directory: f.batchDirectory), chinese: chinese, openProject: { _ in })
        default: EmptyView()
        }
    }
}
#endif
