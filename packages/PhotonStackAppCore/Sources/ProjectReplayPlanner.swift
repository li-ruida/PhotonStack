import Foundation

/// Use a fresh snapshot for each decision. Canonical file identities can
/// change even when the project is unchanged.
public struct ProjectReplayPlanner: Sendable {
    let project: PhotonStackProject
    let selectedAsset: PhotonStackAsset?

    public init(project: PhotonStackProject, selectedAsset: PhotonStackAsset?) {
        self.project = project
        self.selectedAsset = selectedAsset
    }

    public enum Purpose: Sendable { case preview, export }

    /// A named operation may be bypassed. A URL alone must name exactly one
    /// enabled output. Only preview recovery can use the saved workspace URL.
    public func plan(for purpose: Purpose, operationID: UUID?, previewURL: URL?) -> EditGraphReplayPlan? {
        func eligible(_ operation: EditOperation) -> Bool {
            purpose == .preview || operation.isFullResolutionExportOperation
        }
        if let operationID, let plan = replay(finalOperationID: operationID, finalOperationIsEligible: eligible) {
            return plan
        }
        if let previewURL, let plan = replay(targetURL: previewURL, finalOperationIsEligible: eligible) {
            return plan
        }
        guard purpose == .preview, let saved = project.workspaceState?.previewURL,
              previewURL.map({ PhotonStackProject.assetIdentityPath(for: $0) }) != PhotonStackProject.assetIdentityPath(for: saved)
        else { return nil }
        return replay(targetURL: saved, finalOperationIsEligible: eligible)
    }

    public func replay(targetURL: URL? = nil, finalOperationID: UUID? = nil,
                       finalOperationIsEligible: (EditOperation) -> Bool) -> EditGraphReplayPlan? {
        guard let index = targetIndex(targetURL, finalOperationID, finalOperationIsEligible) else { return nil }
        return dependencies()?.replay(through: index)
    }

    func dependencies() -> EditDependencyGraph? {
        try? EditDependencyGraph(project.editGraph, assets: project.assets, fallback: selectedAsset?.originalURL)
    }

    func targetIndex(_ url: URL?, _ id: UUID?, _ eligible: (EditOperation) -> Bool) -> Int? {
        guard url != nil || id != nil else { return nil }
        let target = id == nil ? url.map(PhotonStackProject.assetIdentityPath(for:)) : nil
        var match: Int?
        for (index, operation) in project.editGraph.operations.enumerated() {
            if let id {
                guard operation.id == id else { continue }
            } else {
                guard operation.isEnabled, let target,
                      Self.matches(operation.parameters["output"], target) ||
                      Self.matches(operation.parameters["previewOutput"], target) else { continue }
            }
            guard eligible(operation) else { continue }
            guard match == nil else { return nil }
            match = index
        }
        return match
    }

    private static func matches(_ path: String?, _ target: String) -> Bool {
        guard let path else { return false }
        return ProjectResourcePath.identity(path) == target
    }

    public var layersAllowReplay: Bool {
        return project.layers.allSatisfy { layer in
            guard layer.kind != .mask else {
                return true
            }
            guard layer.isVisible,
                  layer.maskArtifactID == nil,
                  layer.blendMode == .normal,
                  layer.opacity >= 0.999
            else {
                return false
            }

            if layer.kind == .stars || layer.kind == .meteors {
                return layer.parameters["source"] == "operation"
            }
            return true
        }
    }

    public func editOperation(for layer: ProcessingLayer) -> EditOperation? {
        if let rawOperationID = layer.parameters["operationID"] {
            guard let operationID = UUID(uuidString: rawOperationID) else {
                return nil
            }
            return project.editGraph.operations.first(where: { $0.id == operationID })
        }
        guard let inputURL = layer.inputURL else {
            return nil
        }
        let target = PhotonStackProject.assetIdentityPath(for: inputURL)
        let matchingOperations = project.editGraph.operations.filter {
            Self.matches($0.parameters["output"], target)
        }
        return matchingOperations.count == 1 ? matchingOperations[0] : nil
    }

    public func calibrationOperation(before stackOperation: EditOperation) -> EditOperation? {
        guard let stackIndex = project.editGraph.operations.firstIndex(where: { $0.id == stackOperation.id }) else {
            return nil
        }
        return project.editGraph.operations[..<stackIndex]
            .reversed()
            .first { $0.kind == .calibrate }
    }

    public func workflowOperations(for plan: EditGraphReplayPlan) throws -> [EditOperation] {
        var operations = plan.operations.filter { $0.isEnabled }
        // Project replay starts at the pinned master. Reusable workflows
        // produce their own master from the corresponding stack recipe.
        if let copy = operations.first, copy.isFITSReviewCopy,
           let sourceID = copy.parameters["sourceStackID"] {
            let sources = project.editGraph.operations.filter { $0.id.uuidString == sourceID }
            guard sources.count == 1, let stack = sources.first, stack.isEnabled,
                  stack.kind == .stack, stack.parameters["mode"] == "deepSkyRecipe" else {
                throw WorkflowError("找不到该副本对应的堆栈配方，请检查处理历史。 / The original stack recipe for this copy is missing or ambiguous.")
            }
            operations.insert(stack, at: 0)
        }
        // Sequence macros replay their own decoding/calibration. Earlier preview operations
        // are not a per-frame pipeline and must not be applied to just the first exposure.
        if let sequenceIndex = operations.lastIndex(where: { $0.kind == .stack || $0.kind == .drizzle }) {
            var sequence = operations[sequenceIndex]
            if sequence.kind == .stack, sequence.parameters["mode"] != "deepSkyRecipe",
               let calibration = calibrationOperation(before: sequence), calibration.isEnabled {
                sequence.parameters.merge(calibration.parameters) { value, _ in value }
                sequence.parameters["calibrationApplied"] = "true"
            }
            operations = [sequence] + Array(operations.dropFirst(sequenceIndex + 1))
        }
        return operations.filter(\.isFullResolutionExportOperation)
    }

    public func linearPreviewFallback() -> EditGraphReplayPlan? {
        guard let selectedAsset, !ProjectResourcePath.isForeign(selectedAsset.originalURL) else {
            return nil
        }
        let enabledOperations = project.editGraph.operations.filter(\.isEnabled)
        guard enabledOperations.isEmpty == false else {
            return nil
        }

        func identityPath(_ path: String) -> String {
            ProjectResourcePath.identity(path) ?? path
        }

        var expectedInputPath: String? = PhotonStackProject.assetIdentityPath(for: selectedAsset.originalURL)
        for operation in enabledOperations {
            if operation.kind == .rawDecode,
               let rawAssetID = operation.parameters["assetID"].flatMap(UUID.init(uuidString:)),
               let recordedAsset = project.assets.first(where: { $0.id == rawAssetID }),
               recordedAsset.id != selectedAsset.id {
                return nil
            }
            if let recordedInput = operation.parameters["input"],
               let expectedInputPath,
               identityPath(recordedInput) != expectedInputPath {
                return nil
            }
            if operation.advancesMainImage {
                expectedInputPath = operation.parameters["output"].map(identityPath)
            }
        }

        return EditGraphReplayPlan(
            input: selectedAsset.originalURL,
            operations: enabledOperations,
            anchorOperationID: enabledOperations.last?.id
        )
    }
}

public extension EditOperation {
    var isFullResolutionExportOperation: Bool {
        kind != .preview && advancesMainImage
    }

    func preservesFITS(_ inputIsFITS: Bool, rawLinear: @autoclosure () -> Bool) -> Bool {
        switch kind {
        case .rawDecode: return rawLinear()
        case .stack: return parameters["mode"] != "deepSkyRecipe"
        case .drizzle, .register, .mosaic: return true
        case .background, .normalize, .crop, .artifactRemove, .meteorRestore, .preview: return inputIsFITS
        default: return false
        }
    }

    var advancesMainImage: Bool {
        switch kind {
        case .calibrate, .starDetect, .starMask, .inspect, .histogram,
             .artifactDetect, .cloudDetect, .export:
            return false
        case .artifactRemove:
            return parameters["mode"] != "cleanSequence"
        case .meteorRestore:
            return parameters["mode"] != "extract"
        case .rawDecode, .preview, .background, .normalize, .stack, .drizzle, .mosaic, .crop, .register,
             .stretch, .curves, .photoAdjust, .localContrast, .denoise, .sharpen, .deconvolve,
             .colorNeutralize, .colorSaturate, .starReduce, .comaReduce, .cloudRemove:
            return true
        }
    }
}
