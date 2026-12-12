import CryptoKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
@testable import PhotonStackUI
#if !WORKSPACE_LATENCY_STANDALONE
import AppKit
import SwiftUI
import Testing
#endif

/// Opt-in benchmark with read-only inputs. Only schema/recipe inspection invokes
/// the CLI; no image processing, source writes, user settings or autosave occur.
/// The optional never-shown native host changes only its isolated model.
#if WORKSPACE_LATENCY_STANDALONE
@main enum WorkspaceLatencyStandalone {
    @MainActor static func main() async throws { try await runWorkspaceInteractionLatencyBenchmark() }
}
#else
@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_UI_LATENCY_REPORT"] != nil)) @MainActor
func workspaceInteractionLatencyRealReportBenchmark() async throws {
    try await runWorkspaceInteractionLatencyBenchmark()
}
#endif

private actor LatencySettingsStore: AppSettingsStoring {
    private var settings = AppSettings(autosaveEnabled: false, language: .english)
    func load() -> AppSettings { settings }
    func save(_ value: AppSettings) { settings = value }
}

@MainActor private func runWorkspaceInteractionLatencyBenchmark() async throws {
    let env = ProcessInfo.processInfo.environment
    func required(_ key: String) throws -> String {
        guard let value = env[key], !value.isEmpty else {
            throw NSError(domain: "WorkspaceLatencyBenchmark", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Missing environment: " + key])
        }
        return value
    }
    let reportURL = URL(fileURLWithPath: try required("PHOTONSTACK_UI_LATENCY_REPORT"))
    let recipeURL = URL(fileURLWithPath: env["PHOTONSTACK_UI_LATENCY_RECIPE"] ??
                       reportURL.deletingLastPathComponent().appendingPathComponent("recipe.txt").path)
    let root = URL(fileURLWithPath: try required("PHOTONSTACK_UI_LATENCY_ROOT"), isDirectory: true)
    guard !FileManager.default.fileExists(atPath: root.path) else {
        throw NSError(domain: "WorkspaceLatencyBenchmark", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "Output directory must be new"])
    }
    let cli = URL(fileURLWithPath: try required("PHOTONSTACK_TEST_CLI"))
    let reportData = try Data(contentsOf: reportURL)
    let recipeData = try Data(contentsOf: recipeURL)
    let report = try JSONDecoder().decode(DeepSkyReport.self, from: reportData)
    let service = CLIProcessingService(executableURL: cli)
    let inspected = try await service.inspectDeepSkyRecipe(recipeURL)
    var settings = DeepSkySettings()
    settings.values = inspected.values
    settings.lastReport = report
    let decisions = (inspected.values["selection.overrides"] ?? "").split(separator: ",")
    if decisions.count == inspected.inputs.count {
        for (input, decision) in zip(inspected.inputs, decisions) where decision != "auto" {
            settings.overrides[input] = String(decision)
        }
    }
    var project = PhotonStackProject(name: "Read-only UI latency benchmark")
    project.assets = inspected.inputs.map { PhotonStackAsset(originalURL: URL(fileURLWithPath: $0), kind: .fits) }
    project.deepSkySettings = settings
    if !report.developed.isEmpty {
        project.appendOperation(EditOperation(kind: .stack,
            parameters: ["mode": "deepSkyRecipe", "output": report.developed]))
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let model = PhotonStackWorkspaceModel(project: project, language: .english,
        autosaveEnabled: false, processingService: service, settingsRepository: LatencySettingsStore(),
        previewDirectory: root.appendingPathComponent("previews"))
    await model.loadDeepSkySchema()
    guard model.deepSkySchema != nil else {
        throw NSError(domain: "WorkspaceLatencyBenchmark", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: model.errorMessage ?? "No schema"])
    }
    let iterations = max(3, min(101, Int(env["PHOTONSTACK_UI_LATENCY_ITERATIONS"] ?? "21") ?? 21))
    var measurements: [[String: Any]] = []
    var checksum = 0
    func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
    }
    func record(_ name: String, samples: [Double]) {
        let sorted = (samples.count > 1 ? Array(samples.dropFirst()) : samples).sorted()
        measurements.append(["name": name, "iterations": samples.count, "samplesMs": samples,
            "firstMs": samples[0], "warmMedianMs": sorted[sorted.count / 2],
            "warmP95Ms": sorted[min(sorted.count - 1, Int(ceil(Double(sorted.count) * 0.95)) - 1)],
            "maxMs": samples.max() ?? 0])
    }
    func measure(_ name: String, _ operation: () throws -> Int) rethrows {
        var samples: [Double] = []
        for _ in 0..<iterations {
            let start = ContinuousClock.now
            let result = try operation()
            samples.append(milliseconds(since: start))
            checksum &+= result
        }
        record(name, samples: samples)
    }
    measure("displayedRecipe") { model.displayedDeepSkyRecipe()?.utf8.count ?? 0 }
    measure("baselineCanRefinishEquivalent") {
        guard model.canModifyWorkspaceProducts, let previous = model.deepSkySettings.lastReport,
              previous.success, !previous.analysisOnly, !previous.master.isEmpty,
              FileManager.default.fileExists(atPath: previous.master) else { return 0 }
        let reusableNoise = model.deepSkySettings.values["denoise.noise-model"] != "independent-luminance" ||
            (previous.noiseReferencePaths.count == 3 && previous.noiseReferencePaths.allSatisfy {
                FileManager.default.fileExists(atPath: $0)
            })
        return reusableNoise && DeepSkyReview.sameStackRecipe(try? model.deepSkyRecipeText(), previous.recipe) ? 1 : 0
    }
    measure("modelCanRefinish") { model.canRefinishDeepSkyMaster ? 1 : 0 }
    measure("journeyThreeStates") {
        (model.journeyAnalysisIsCurrent ? 1 : 0) + (model.journeyResultIsCurrent ? 1 : 0) + model.journeyKeptCount
    }
    measure("settingsGetter100") { (0..<100).reduce(0) { sum, _ in sum + model.deepSkySettings.values.count } }
    #if !WORKSPACE_LATENCY_STANDALONE
    measure("displayedSettingsGetter100") { (0..<100).reduce(0) { sum, _ in sum + model.displayedDeepSkySettings.values.count } }
    #endif
    measure("toolbarPresentation") {
        let presentation = WorkspaceJourneyPresentation(model: model, finishingRequested: false)
        return presentation.primaryTitle.count + presentation.primaryHelp.count + presentation.excludedCount
    }
    measure("showingStates") { (model.isShowingLatestDeepSkyResult ? 1 : 0) + (model.isShowingSelectedOriginal ? 1 : 0) }
    try measure("uncachedRecipeActionPath") { try model.deepSkyRecipeText().utf8.count }
    #if !WORKSPACE_LATENCY_STANDALONE
    if env["PHOTONSTACK_UI_LATENCY_HOST"] == "1" {
        _ = NSApplication.shared
        let key = "develop.brightness"
        guard let fieldSchema = model.deepSkySchema?.fields.first(where: { $0.key == key }),
              let originalValue = model.project.deepSkySettings?.values[key] else {
            throw NSError(domain: "WorkspaceLatencyBenchmark", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "Brightness field unavailable"])
        }
        let start = ContinuousClock.now
        let host = NSHostingView(rootView: DeepSkySettingsView(model: model,
            expandedGroups: .constant(["selection", "stack", "develop"]), onEditProtection: {})
            .padding(16).frame(width: 1000, height: 700))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        func field(in view: NSView) -> NSTextField? {
            if let text = view as? NSTextField, text.isEditable, text.placeholderString == fieldSchema.label {
                return text
            }
            for child in view.subviews { if let match = field(in: child) { return match } }
            return nil
        }
        func waitForValue(_ value: String) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                if field(in: host)?.stringValue == value { return }
                try await Task.sleep(for: .milliseconds(1))
            } while ContinuousClock.now < deadline
            throw NSError(domain: "WorkspaceLatencyBenchmark", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "Native parameter field did not update"])
        }
        try await waitForValue(originalValue)
        record("nativeHostFirstLayout", samples: [milliseconds(since: start)])
        measure("nativeHostWarmLayout") { host.layoutSubtreeIfNeeded(); return host.subviews.count }
        var editSamples: [Double] = []
        for index in 0..<iterations {
            let value = index.isMultiple(of: 2) ? "1.001" : "1.002"
            let editStart = ContinuousClock.now
            model.setDeepSkyValue(value, for: key)
            try await waitForValue(value)
            editSamples.append(milliseconds(since: editStart))
        }
        model.setDeepSkyValue(originalValue, for: key)
        try await waitForValue(originalValue)
        record("nativeHostParameterChangeToFieldUpdate", samples: editSamples)
    }
    #endif
    let reportUnchanged = try Data(contentsOf: reportURL) == reportData
    let recipeUnchanged = try Data(contentsOf: recipeURL) == recipeData
    let summary: [String: Any] = [
        "label": env["PHOTONSTACK_UI_LATENCY_LABEL"] ?? "unspecified",
        "capturedAt": ISO8601DateFormatter().string(from: Date()),
        "operatingSystem": ProcessInfo.processInfo.operatingSystemVersionString,
        "runtimeExecutable": CommandLine.arguments.first ?? "",
        "warmStatistics": "Exclude the first invocation; p95 is nearest-rank",
        "reportPath": reportURL.path, "reportSHA256": SHA256.hash(data: reportData).map { String(format: "%02x", $0) }.joined(),
        "recipePath": recipeURL.path, "recipeSHA256": SHA256.hash(data: recipeData).map { String(format: "%02x", $0) }.joined(),
        "frameCount": report.frames.count, "assetCount": project.assets.count,
        "reportBytes": reportData.count, "recipeBytes": recipeData.count,
        "schemaFieldCount": model.deepSkySchema?.fields.count ?? 0,
        "masterExists": FileManager.default.fileExists(atPath: report.master),
        "reportUnchanged": reportUnchanged, "recipeUnchanged": recipeUnchanged,
        "canRefinish": model.canRefinishDeepSkyMaster,
        "analysisCurrent": model.journeyAnalysisIsCurrent, "resultCurrent": model.journeyResultIsCurrent,
        "measurements": measurements, "checksum": checksum,
        "scope": "MainActor model reads; optional never-shown native parameter host. Not native click-to-frame latency.",
        "nativeHostEnabled": env["PHOTONSTACK_UI_LATENCY_HOST"] == "1",
        "nativeHostMethod": "First layout, forced warm layout, then isolated model parameter mutations until NSTextField updates; 1 ms polling only when not yet ready. No window is shown."
    ]
    let data = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: root.appendingPathComponent("benchmark.json"), options: .atomic)
    for item in measurements {
        print("UI_LATENCY \(item["name"]!) first=\(item["firstMs"]!)ms median=\(item["warmMedianMs"]!)ms p95=\(item["warmP95Ms"]!)ms")
    }
    guard reportUnchanged && recipeUnchanged else {
        throw NSError(domain: "WorkspaceLatencyBenchmark", code: 4,
                      userInfo: [NSLocalizedDescriptionKey: "Read-only inputs changed during benchmark"])
    }
}
