import Foundation

/// IDs are scoped to their project and collection. Preserve original IDs on
/// relocation. Only legacy path references require filesystem resolution.
public struct ProjectExportDependencies: Sendable {
    public let assetIDs: Set<PhotonStackAsset.ID>
    public let artifactIDs: Set<ProcessingArtifact.ID>
    public let operationIDs: Set<EditOperation.ID>
    public let layerIDs: Set<ProcessingLayer.ID>
}

extension ProjectReplayPlanner {
    public enum ExportTarget: Sendable {
        case source(EditGraphReplayPlan?, fallback: URL?)
        case layers([ProcessingLayer])
    }

    public func dependencies(for target: ExportTarget) -> ProjectExportDependencies {
        var traversal = ExportDependencyTraversal()
        switch target {
        case .layers(let layers):
            for layer in layers { collectExportDependencies(from: layer, traversal: &traversal) }
        case .source(let plan?, _):
            collectExportDependency(at: plan.input, traversal: &traversal)
            for operation in plan.operations { collectExportDependencies(from: operation, traversal: &traversal) }
        case .source(nil, let url?):
            collectExportDependency(at: url, traversal: &traversal)
        case .source(nil, nil):
            if let selectedAsset { traversal.assetIDs.insert(selectedAsset.id) }
        }
        return ProjectExportDependencies(assetIDs: traversal.assetIDs, artifactIDs: traversal.artifactIDs,
                                         operationIDs: traversal.operationIDs, layerIDs: traversal.layerIDs)
    }

    private func collectExportDependencies(
        from layer: ProcessingLayer,
        traversal: inout ExportDependencyTraversal
    ) {
        guard traversal.layerIDs.insert(layer.id).inserted else {
            return
        }
        if let inputURL = layer.inputURL {
            collectExportDependency(at: inputURL, traversal: &traversal)
        }
        collectExportDependencies(from: layer.parameters, traversal: &traversal)
        if let sourceArtifactID = layer.sourceArtifactID {
            collectExportDependencies(fromArtifactID: sourceArtifactID, traversal: &traversal)
        }
        if let maskArtifactID = layer.maskArtifactID {
            collectExportDependencies(fromArtifactID: maskArtifactID, traversal: &traversal)
        }
        guard let operation = editOperation(for: layer) else {
            return
        }
        collectExportDependencies(from: operation, traversal: &traversal)
        guard let index = targetIndex(nil, operation.id, { _ in true }) else { return }
        if traversal.graph == nil { traversal.graph = dependencies() }
        if let plan = traversal.graph?.replay(through: index) {
            collectExportDependency(at: plan.input, traversal: &traversal)
            for operation in plan.operations {
                collectExportDependencies(from: operation, traversal: &traversal)
            }
        }
    }

    private func collectExportDependencies(
        from operation: EditOperation,
        traversal: inout ExportDependencyTraversal
    ) {
        guard traversal.operationIDs.insert(operation.id).inserted else {
            return
        }
        collectExportDependencies(from: operation.parameters, traversal: &traversal)
    }

    private func collectExportDependencies(
        fromArtifactID artifactID: ProcessingArtifact.ID,
        traversal: inout ExportDependencyTraversal
    ) {
        guard traversal.artifactIDs.insert(artifactID).inserted,
              let artifact = project.artifacts.first(where: { $0.id == artifactID })
        else {
            return
        }
        for sourceArtifactID in artifact.sourceArtifactIDs {
            collectExportDependencies(fromArtifactID: sourceArtifactID, traversal: &traversal)
        }
        collectExportDependencies(from: artifact.parameters, traversal: &traversal)
        collectExportDependencies(from: artifact.metrics, traversal: &traversal)
        for outputURL in artifact.outputURLs {
            collectExportDependency(at: outputURL, traversal: &traversal)
        }
        for frame in artifact.frames {
            collectExportDependencies(from: frame.metrics, traversal: &traversal)
            if let sourceURL = frame.sourceURL {
                collectExportDependency(at: sourceURL, traversal: &traversal)
            }
            if let outputURL = frame.outputURL {
                collectExportDependency(at: outputURL, traversal: &traversal)
            }
        }
    }

    private func collectExportDependencies(
        from parameters: [String: String],
        traversal: inout ExportDependencyTraversal
    ) {
        let singleAssetIDKeys = ["assetID", "referenceID", "movingID", "sourceAssetID"]
        let assetIDListKeys = [
            "calibrationBiasIDs",
            "calibrationDarkIDs",
            "calibrationFlatIDs",
            "calibrationLightIDs",
            "lightIDs",
            "movingFrameIDs",
            "panelIDs",
            "selectedMovingFrameIDs",
            "sourceFrameIDs",
            "sourceLightIDs",
        ]
        for key in singleAssetIDKeys {
            if let assetID = parameters[key].flatMap(UUID.init(uuidString:)) {
                traversal.assetIDs.insert(assetID)
            }
        }
        for key in assetIDListKeys {
            guard let value = parameters[key] else {
                continue
            }
            for token in value.split(separator: ",") {
                if let assetID = UUID(uuidString: token.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    traversal.assetIDs.insert(assetID)
                }
            }
        }

        for key in ["artifactID", "sourceArtifactID", "sourceMaskID"] {
            if let artifactID = parameters[key].flatMap(UUID.init(uuidString:)) {
                collectExportDependencies(fromArtifactID: artifactID, traversal: &traversal)
            }
        }
        for key in ["layerID", "sourceLayerID"] {
            if let layerID = parameters[key].flatMap(UUID.init(uuidString:)),
               let layer = project.layers.first(where: { $0.id == layerID }) {
                collectExportDependencies(from: layer, traversal: &traversal)
            }
        }
        if let operationID = parameters["operationID"].flatMap(UUID.init(uuidString:)),
           let operation = project.editGraph.operations.first(where: { $0.id == operationID }) {
            collectExportDependencies(from: operation, traversal: &traversal)
        }

        for path in parameters.values {
            collectExportDependency(at: URL(fileURLWithPath: path), traversal: &traversal)
        }
    }

    private func collectExportDependency(
        at url: URL,
        traversal: inout ExportDependencyTraversal
    ) {
        // A stack records one source path per exposure. Looking up each path
        // by resolving every asset again made toolbar availability quadratic.
        // Scope this index to one traversal so the next check still observes
        // missing files, relinks and changed symlink targets.
        if traversal.assetIdentityIndex == nil {
            var index: [String: PhotonStackAsset.ID] = [:]
            for asset in project.assets {
                let path = asset.originalURL.standardizedFileURL.path
                let identity = PhotonStackProject.assetIdentityPath(for: asset.originalURL)
                traversal.pathIdentities[path] = identity
                if index[identity] == nil { index[identity] = asset.id }
            }
            traversal.assetIdentityIndex = index
        }
        let path = url.standardizedFileURL.path
        let identityPath: String
        if let cached = traversal.pathIdentities[path] { identityPath = cached }
        else {
            identityPath = PhotonStackProject.assetIdentityPath(for: url)
            traversal.pathIdentities[path] = identityPath
        }
        if let assetID = traversal.assetIdentityIndex?[identityPath] {
            traversal.assetIDs.insert(assetID)
        }
    }
}

private struct ExportDependencyTraversal {
    var graph: EditDependencyGraph?
    var assetIdentityIndex: [String: PhotonStackAsset.ID]?
    var pathIdentities: [String: String] = [:]
    var assetIDs: Set<PhotonStackAsset.ID> = []
    var layerIDs: Set<ProcessingLayer.ID> = []
    var artifactIDs: Set<ProcessingArtifact.ID> = []
    var operationIDs: Set<EditOperation.ID> = []
}
