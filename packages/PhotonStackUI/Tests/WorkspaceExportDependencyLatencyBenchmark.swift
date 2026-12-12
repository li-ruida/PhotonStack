import CryptoKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
@testable import PhotonStackUI
#if !WORKSPACE_EXPORT_LATENCY_STANDALONE
import Testing
#endif

/// Real completed-stack provenance, read-only inputs and an isolated model.
/// No image decoding, processing, export, autosave or user settings are invoked.
#if WORKSPACE_EXPORT_LATENCY_STANDALONE
@main enum WorkspaceExportLatencyStandalone {
    @MainActor static func main() async throws { try await measureCompletedStackExportEligibility() }
}
#else
@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_UI_EXPORT_LATENCY_REPORT"] != nil)) @MainActor
func workspaceCompletedStackExportEligibilityBenchmark() async throws {
    try await measureCompletedStackExportEligibility()
}
#endif

private actor ExportLatencySettingsStore: AppSettingsStoring {
    private var value = AppSettings(autosaveEnabled: false, language: .english)
    func load() -> AppSettings { value }
    func save(_ settings: AppSettings) { value = settings }
}

@MainActor private func measureCompletedStackExportEligibility() async throws {
    let env = ProcessInfo.processInfo.environment
    func required(_ key: String) throws -> String {
        guard let value = env[key], !value.isEmpty else {
            throw NSError(domain: "ExportLatencyBenchmark", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Missing environment: " + key])
        }
        return value
    }
    let reportURL = URL(fileURLWithPath: try required("PHOTONSTACK_UI_EXPORT_LATENCY_REPORT"))
    let recipeURL = reportURL.deletingLastPathComponent().appendingPathComponent("recipe.txt")
    let root = URL(fileURLWithPath: try required("PHOTONSTACK_UI_EXPORT_LATENCY_ROOT"))
    guard !FileManager.default.fileExists(atPath: root.path) else {
        throw NSError(domain: "ExportLatencyBenchmark", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "Output directory must be new"])
    }
    let reportData = try Data(contentsOf: reportURL), recipeData = try Data(contentsOf: recipeURL)
    let report = try JSONDecoder().decode(DeepSkyReport.self, from: reportData)
    let service = CLIProcessingService(executableURL: URL(fileURLWithPath: try required("PHOTONSTACK_TEST_CLI")))
    let inspected = try await service.inspectDeepSkyRecipe(recipeURL)
    var project = PhotonStackProject(name: "Completed-stack export eligibility benchmark")
    project.assets = inspected.inputs.map { PhotonStackAsset(originalURL: URL(fileURLWithPath: $0), kind: .fits) }
    var settings = DeepSkySettings()
    settings.values = inspected.values
    settings.lastReport = report
    let decisions = (inspected.values["selection.overrides"] ?? "").split(separator: ",")
    if decisions.count == inspected.inputs.count {
        for (input, decision) in zip(inspected.inputs, decisions) where decision != "auto" {
            settings.overrides[input] = String(decision)
        }
    }
    project.deepSkySettings = settings
    let output = URL(fileURLWithPath: report.developed)
    let directory = reportURL.deletingLastPathComponent()
    // Mirrors runDeepSkyWorkflow + recordOperation. There is deliberately no
    // synthetic `input`: stack recording supplies no sourceURL and no layer.
    var recorded = ["mode": "deepSkyRecipe", "recipe": report.recipe,
        "report": directory.appendingPathComponent("app-report.json").path,
        "calibrationLightIDs": project.assets.map(\.id.uuidString).joined(separator: ","),
        "calibrationDarkIDs": "", "calibrationBiasIDs": "", "calibrationFlatIDs": "",
        "output": output.path]
    for (index, frame) in report.frames.enumerated() { recorded["inputPath.\(index)"] = frame.input }
    let operation = EditOperation(kind: .stack, parameters: recorded)
    project.appendOperation(operation)
    let masters = ([report.master, report.backgroundMaster, report.rejectionLow, report.rejectionHigh] +
                   report.noiseReferencePaths + report.drizzlePaths).filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) }
    project.appendArtifact(ProcessingArtifact(kind: .stackMaster, name: "Deep Sky Linear Masters",
        operationKind: .stack, outputDirectory: directory, outputURLs: masters,
        parameters: ["recipe": report.recipe], metrics: ["frames": String(report.selectedCount)]))
    project.workspaceState = ProjectWorkspaceState(selectedAssetID: project.assets.first?.id,
        previewURL: output, previewOperationID: operation.id, editGraphNeedsReplay: false, canvasMode: .sourcePreview)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        processingService: service, settingsRepository: ExportLatencySettingsStore(),
        previewDirectory: root.appendingPathComponent("previews"))
    await model.loadDeepSkySchema()
    guard model.previewURL == output, model.currentInputURL == output, model.deepSkySchema != nil else {
        throw NSError(domain: "ExportLatencyBenchmark", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "Completed-stack preview/schema unavailable"])
    }
    let iterations = max(3, min(31, Int(env["PHOTONSTACK_UI_EXPORT_LATENCY_ITERATIONS"] ?? "3") ?? 3))
    var measurements: [[String: Any]] = []
    var checksum = 0
    func measure(_ name: String, _ operation: () -> Int) {
        var samples: [Double] = [], results: [Int] = []
        for index in 0..<iterations {
            let start = ContinuousClock.now
            let result = operation()
            let duration = start.duration(to: .now).components
            let milliseconds = Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
            samples.append(milliseconds); results.append(result); checksum &+= result
            print("EXPORT_UI_LATENCY \(name) sample=\(index) result=\(result) ms=\(milliseconds)")
            fflush(stdout)
        }
        let warm = Array(samples.dropFirst()).sorted()
        measurements.append(["name": name, "samplesMs": samples, "results": results,
            "firstMs": samples[0], "warmMedianMs": warm[warm.count / 2],
            "warmP95Ms": warm[min(warm.count - 1, Int(ceil(Double(warm.count) * 0.95)) - 1)],
            "maxMs": samples.max() ?? 0])
    }
    measure("canExportCurrentImage") { model.canExportCurrentImage ? 1 : 0 }
    measure("exportEligibilityAndToolbarPresentation") {
        let presentation = WorkspaceJourneyPresentation(model: model, finishingRequested: false)
        return (model.canExportCurrentImage ? 1 : 0) + (model.canRefinishDeepSkyMaster ? 1 : 0) +
            presentation.primaryTitle.count + presentation.primaryHelp.count + presentation.excludedCount
    }
    let reportUnchanged = try Data(contentsOf: reportURL) == reportData
    let recipeUnchanged = try Data(contentsOf: recipeURL) == recipeData
    let summary: [String: Any] = [
        "label": env["PHOTONSTACK_UI_EXPORT_LATENCY_LABEL"] ?? "unspecified",
        "capturedAt": ISO8601DateFormatter().string(from: Date()),
        "scope": "Synchronous MainActor completed-stack export eligibility; not native event-to-frame latency",
        "frameCount": report.frames.count, "assetCount": project.assets.count,
        "operationParameterCount": recorded.count, "recordedInputPathCount": report.frames.count,
        "hasSyntheticInputParameter": recorded["input"] != nil,
        "previewURL": model.previewURL?.path ?? "", "currentInputURL": model.currentInputURL?.path ?? "",
        "previewOperationID": operation.id.uuidString, "canvasMode": model.canvasMode.rawValue,
        "reportSHA256": SHA256.hash(data: reportData).map { String(format: "%02x", $0) }.joined(),
        "recipeSHA256": SHA256.hash(data: recipeData).map { String(format: "%02x", $0) }.joined(),
        "reportUnchanged": reportUnchanged, "recipeUnchanged": recipeUnchanged,
        "operatingSystem": ProcessInfo.processInfo.operatingSystemVersionString,
        "measurements": measurements, "checksum": checksum]
    try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        .write(to: root.appendingPathComponent("benchmark.json"), options: .atomic)
    guard reportUnchanged && recipeUnchanged else {
        throw NSError(domain: "ExportLatencyBenchmark", code: 4,
                      userInfo: [NSLocalizedDescriptionKey: "Read-only inputs changed during benchmark"])
    }
}
