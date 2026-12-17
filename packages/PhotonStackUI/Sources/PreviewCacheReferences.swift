import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

/// Capture value types on the main actor. Expand URLs, recipes and panel
/// manifests off the main actor. A changed snapshot invalidates the plan.
struct PreviewCacheReferences: Equatable, Sendable {
    private let project: PhotonStackProject
    private let outputs: [URL?]
    private let draftInputs: Set<URL>
    private let previews: [PreviewHistoryState]
    private let edits: [EditGraphHistoryState]
    private let batchQueue: [BatchQueueItem]

    @MainActor init(_ model: PhotonStackWorkspaceModel) {
        project = model.project
        outputs = [model.previewURL, model.artifactMarkedPreviewURL, model.registrationReport?.outputURL,
                   model.currentResultBookmark?.previewURL]
        var draftInputs = Set<URL>()
        func retain(_ draft: PendingAdjustment) {
            draftInputs.insert(draft.target.input)
            draftInputs.insert(draft.source)
        }
        if let current = model.adjustments.current { retain(current) }
        model.adjustments.parked.values.forEach(retain)
        self.draftInputs = draftInputs
        let activeLayers = [model.pendingLayerOpacityAdjustment, model.pendingLayerMaskAdjustment]
            .compactMap { $0?.historyState }
        previews = model.history.previews + model.history.forward + activeLayers
        edits = model.history.undoStack + model.history.redoStack
        batchQueue = model.batchQueue
    }

    func protectedPaths(resolvingAliases: Bool) -> Set<String> {
        var paths: Set<String> = []
        var visited: Set<String> = []

        func add(_ url: URL?) {
            if let url {
                let standardizedURL = url.standardizedFileURL
                guard visited.insert(standardizedURL.path).inserted else { return }
                var candidates = [standardizedURL]
                if resolvingAliases {
                    candidates.append(URL(fileURLWithPath: PhotonStackProject.assetIdentityPath(for: standardizedURL)))
                }
                for candidate in candidates {
                    paths.insert(candidate.path)
                    if candidate.lastPathComponent.hasPrefix("cache-") {
                        paths.insert(candidate.appendingPathExtension("photonstack-cache-receipt").path)
                    }
                }
            }
        }

        var seenRecipes = Set<String>()
        func protectRecipe(_ recipe: String?) {
            guard let recipe, seenRecipes.insert(recipe).inserted else { return }
            for path in DeepSkySettings.sourcePaths(inRecipe: recipe) { add(URL(fileURLWithPath: path)) }
        }

        func add(_ graph: EditGraph) {
            for operation in graph.operations {
                protectRecipe(operation.parameters["recipe"])
                // Includes report/sourceMaster/inputPath provenance, not just the
                // displayed output. History retains these references as well.
                for path in operation.parameters.values where path.hasPrefix("/") && !path.contains("\n") {
                    add(URL(fileURLWithPath: path))
                }
                if let selection = operation.parameters["panelSources"], let folders = try? MosaicPanelFolder.decodeSelection(selection) {
                    for folder in folders.values { folder.frames.forEach { add($0) } }
                }
                if let report = operation.parameters["report"] {
                    add(URL(fileURLWithPath: report).deletingLastPathComponent().appendingPathComponent(DeepSkyResultReuse.receiptFileName))
                }
            }
        }

        func add(_ layers: [ProcessingLayer]) {
            for layer in layers {
                add(layer.inputURL)
            }
        }

        outputs.forEach { add($0) }
        draftInputs.forEach { add($0) }
        add(project.workspaceState?.previewURL)
        add(project.workspaceState?.lastResult?.previewURL)
        add(project.editGraph)
        add(project.layers)
        // Imported products can live inside an app-managed cache directory.
        // Once imported, their source bytes are originals regardless of name.
        for asset in project.assets {
            add(asset.originalURL)
            asset.mosaicFolder?.frames.forEach { add($0) }
        }
        for key in ["calibration.darks", "calibration.flats", "calibration.biases"] {
            for path in DeepSkySettings.calibrationPaths(project.deepSkySettings?.values[key] ?? "") ?? [] {
                add(URL(fileURLWithPath: path))
            }
        }
        if let report = project.deepSkySettings?.lastReport {
            protectRecipe(report.recipe)
            for path in [report.master, report.backgroundMaster, report.developed,
                         report.rejectionLow, report.rejectionHigh, report.sensorPatternReport ?? ""]
                + report.noiseReferencePaths + report.drizzlePaths + report.monoPaths + report.analysisCachePaths where !path.isEmpty {
                add(URL(fileURLWithPath: path))
            }
            report.frames.forEach { add(URL(fileURLWithPath: $0.input)) }
        }
        for artifact in project.artifacts {
            protectRecipe(artifact.parameters["recipe"])
            artifact.outputURLs.forEach { add($0) }
            artifact.frames.forEach { add($0.sourceURL); add($0.outputURL) }
            for path in artifact.parameters.values where path.hasPrefix("/") && !path.contains("\n") {
                add(URL(fileURLWithPath: path))
            }
        }
        for item in batchQueue {
            add(item.inputURL)
            add(item.outputURL)
        }
        for state in previews {
            add(state.previewURL)
            add(state.opposite?.input)
            add(state.editGraph)
            add(state.layers)
        }
        for state in edits {
            add(state.editGraph)
            add(state.layers)
        }
        return paths
    }

}
