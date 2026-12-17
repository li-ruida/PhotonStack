import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    private func editOperationBranch(containing operationID: EditOperation.ID) -> EditOperationBranch? {
        let operations = project.editGraph.operations
        guard let startIndex = operations.firstIndex(where: { $0.id == operationID }) else {
            return nil
        }

        var component: Set<Int> = [startIndex]
        var pending = [startIndex]
        while let index = pending.popLast() {
            let operation = operations[index]
            for candidateIndex in operations.indices where component.contains(candidateIndex) == false {
                let candidate = operations[candidateIndex]
                let operationInput = operation.upstreamInputPath
                let operationOutput = operation.parameters["output"]
                let candidateInput = candidate.upstreamInputPath
                let candidateOutput = candidate.parameters["output"]
                let isConnected = Self.storedPathsReferenceSameFile(operationInput, candidateOutput) ||
                    Self.storedPathsReferenceSameFile(operationOutput, candidateInput)
                if isConnected {
                    component.insert(candidateIndex)
                    pending.append(candidateIndex)
                }
            }
        }

        let roots = component.filter { index in
            guard let inputPath = operations[index].upstreamInputPath else {
                return true
            }
            return component.contains { candidateIndex in
                Self.storedPath(
                    operations[candidateIndex].parameters["output"],
                    references: URL(fileURLWithPath: inputPath)
                )
            } == false
        }
        guard roots.count == 1, let rootIndex = roots.first else {
            return nil
        }

        var orderedIndices: [Int] = []
        var visited: Set<Int> = []
        var cursor: Int? = rootIndex
        while let index = cursor {
            guard visited.insert(index).inserted else {
                return nil
            }
            orderedIndices.append(index)
            guard let outputPath = operations[index].parameters["output"] else {
                cursor = nil
                continue
            }
            let successors = component.filter { candidateIndex in
                Self.storedPath(
                    operations[candidateIndex].upstreamInputPath,
                    references: URL(fileURLWithPath: outputPath)
                )
            }
            guard successors.count <= 1 else {
                return nil
            }
            cursor = successors.first
        }

        guard visited == component else {
            return nil
        }
        return EditOperationBranch(
            operationIDs: orderedIndices.map { operations[$0].id },
            rootInputPath: operations[rootIndex].parameters["input"]
        )
    }

    private func rewiredEditOperations(
        operationIDs: [EditOperation.ID],
        rootInputPath: String?
    ) -> [EditOperation]? {
        var result: [EditOperation] = []
        var inputPath = rootInputPath
        for (index, operationID) in operationIDs.enumerated() {
            guard var operation = project.editGraph.operations.first(where: { $0.id == operationID }) else {
                return nil
            }
            if let inputPath {
                operation.parameters["input"] = inputPath
            } else {
                operation.parameters.removeValue(forKey: "input")
            }
            result.append(operation)
            inputPath = operation.parameters["output"]
            if index < operationIDs.index(before: operationIDs.endIndex), inputPath == nil {
                return nil
            }
        }
        return result
    }

    public func stepBackPreview() {
        guard canModifyWorkspaceProducts else {
            return
        }
        cancelCurvePreview()
        _ = restorePreviousPreviewState(command: localized(.restoredPreview))
    }

    var canUndoWorkspaceChange: Bool {
        canModifyWorkspaceProducts && pendingTool == nil && (canStepBack || canUndoEditGraph)
    }

    var canRedoWorkspaceChange: Bool {
        canModifyWorkspaceProducts && pendingTool == nil && (!history.forward.isEmpty || canRedoEditGraph)
    }

    @discardableResult
    func changeWorkspaceHistory(redo: Bool) -> Bool {
        guard redo ? canRedoWorkspaceChange : canUndoWorkspaceChange else { return false }
        if redo ? !history.forward.isEmpty : canStepBack {
            _ = restorePreviousPreviewState(command: localized(.restoredPreview), redo: redo)
        } else if redo { redoEditGraphChange() }
        else { undoEditGraphChange() }
        if editGraphNeedsReplay && canReplayEditGraph { startReplayEditGraph() }
        return true
    }

    public func toggleEditOperation(_ operationID: EditOperation.ID) {
        guard canModifyWorkspaceProducts,
              let index = project.editGraph.operations.firstIndex(where: { $0.id == operationID }),
              !project.editGraph.operations[index].isFITSReviewCopy
        else {
            return
        }

        let affectedBranch = editOperationBranch(containing: operationID)?.operationIDs ?? [operationID]
        let affectsCurrentWorkspace = editGraphBranchAffectsCurrentWorkspace(affectedBranch)
        recordEditGraphUndoSnapshot(includePreview: true)
        project.editGraph.operations[index].isEnabled.toggle()
        synchronizeOperationLayerVisibility(
            operationID: operationID,
            isEnabled: project.editGraph.operations[index].isEnabled
        )
        if affectsCurrentWorkspace {
            if previewOperationID.map(affectedBranch.contains) != true {
                previewOperationID = affectedBranch.last
            }
            editGraphNeedsReplay = true
        }
        project.updatedAt = Date()
        triggerAutosave()
    }

    public func canMoveEditOperation(_ operationID: EditOperation.ID, direction: EditOperationMoveDirection) -> Bool {
        guard canModifyWorkspaceProducts,
              let branch = editOperationBranch(containing: operationID),
              let index = branch.operationIDs.firstIndex(of: operationID)
        else {
            return false
        }

        // The first display transform is also the branch's input boundary.
        // A later denoise or curve must never be moved ahead of that boundary.
        if let rootID = branch.operationIDs.first, index < 2,
           project.editGraph.operations.contains(where: { $0.id == rootID && $0.isFITSReviewCopy }),
           index == 0 || direction == .up { return false }
        switch direction {
        case .up:
            return index > branch.operationIDs.startIndex
        case .down:
            return index < branch.operationIDs.index(before: branch.operationIDs.endIndex)
        }
    }

    public func moveEditOperation(_ operationID: EditOperation.ID, direction: EditOperationMoveDirection) {
        guard canMoveEditOperation(operationID, direction: direction),
              let branch = editOperationBranch(containing: operationID),
              let index = branch.operationIDs.firstIndex(of: operationID)
        else {
            return
        }

        let targetIndex: Int
        switch direction {
        case .up:
            targetIndex = index - 1
        case .down:
            targetIndex = index + 1
        }

        guard branch.operationIDs.indices.contains(targetIndex) else {
            return
        }

        var reorderedIDs = branch.operationIDs
        reorderedIDs.swapAt(index, targetIndex)
        guard let reordered = rewiredEditOperations(
            operationIDs: reorderedIDs,
            rootInputPath: branch.rootInputPath
        ) else {
            return
        }

        let branchPositions = branch.operationIDs.compactMap { operationID in
            project.editGraph.operations.firstIndex(where: { $0.id == operationID })
        }.sorted()
        guard branchPositions.count == reordered.count else {
            return
        }
        let affectsCurrentWorkspace = editGraphBranchAffectsCurrentWorkspace(branch.operationIDs)
        recordEditGraphUndoSnapshot(includePreview: true)
        for (position, operation) in zip(branchPositions, reordered) {
            project.editGraph.operations[position] = operation
        }
        reorderOperationLinkedLayers(
            originalOperationIDs: branch.operationIDs,
            reorderedOperationIDs: reorderedIDs
        )
        if affectsCurrentWorkspace {
            previewOperationID = reordered.last?.id
            editGraphNeedsReplay = true
        }
        project.updatedAt = Date()
        triggerAutosave()
    }

    public func deleteEditOperation(_ operationID: EditOperation.ID) {
        guard canModifyWorkspaceProducts,
              !project.editGraph.operations.contains(where: { $0.id == operationID && $0.isFITSReviewCopy }),
              let branch = editOperationBranch(containing: operationID)
        else {
            return
        }

        let remainingIDs = branch.operationIDs.filter { $0 != operationID }
        let affectsCurrentWorkspace = editGraphBranchAffectsCurrentWorkspace(branch.operationIDs)
        let rewired: [EditOperation]
        if remainingIDs.isEmpty {
            rewired = []
        } else {
            guard let remainingOperations = rewiredEditOperations(
                operationIDs: remainingIDs,
                rootInputPath: branch.rootInputPath
            ) else {
                return
            }
            rewired = remainingOperations
        }

        recordEditGraphUndoSnapshot(includePreview: true)
        for operation in rewired {
            guard let index = project.editGraph.operations.firstIndex(where: { $0.id == operation.id }) else {
                continue
            }
            project.editGraph.operations[index] = operation
        }
        project.editGraph.operations.removeAll { $0.id == operationID }
        removeLayersLinked(toOperationID: operationID)
        if let currentPreviewOperationID = previewOperationID,
           branch.operationIDs.contains(currentPreviewOperationID) {
            previewOperationID = rewired.last?.id
            if rewired.isEmpty {
                previewURL = branch.rootInputPath.map(URL.init(fileURLWithPath:)) ?? selectedAsset?.originalURL
                editGraphNeedsReplay = false
                canvasMode = .sourcePreview
                histogram = nil
                curveReferenceHistogram = nil
            } else {
                editGraphNeedsReplay = true
            }
        } else if affectsCurrentWorkspace {
            previewOperationID = rewired.last?.id
            if rewired.isEmpty {
                previewURL = branch.rootInputPath.map(URL.init(fileURLWithPath:)) ?? selectedAsset?.originalURL
                editGraphNeedsReplay = false
                canvasMode = .sourcePreview
                histogram = nil
                curveReferenceHistogram = nil
            } else {
                editGraphNeedsReplay = true
            }
        }
        project.updatedAt = Date()
        triggerAutosave()
    }

    private func removeLayersLinked(toOperationID operationID: EditOperation.ID) {
        let removedLayerIDs = Set(project.layers.compactMap { layer -> ProcessingLayer.ID? in
            layer.parameters["operationID"] == operationID.uuidString ? layer.id : nil
        })
        guard removedLayerIDs.isEmpty == false else {
            return
        }

        let originalLayers = project.layers
        let parentByLayerID = Dictionary(uniqueKeysWithValues: originalLayers.map { layer in
            (
                layer.id,
                layer.parameters["sourceLayerID"].flatMap(UUID.init(uuidString:))
            )
        })
        let firstRemovedIndex = originalLayers.indices.first(where: {
            removedLayerIDs.contains(originalLayers[$0].id)
        }) ?? originalLayers.endIndex
        project.layers.removeAll { removedLayerIDs.contains($0.id) }

        for index in project.layers.indices {
            guard var sourceLayerID = project.layers[index].parameters["sourceLayerID"]
                .flatMap(UUID.init(uuidString:)),
                removedLayerIDs.contains(sourceLayerID)
            else {
                continue
            }

            var visited: Set<ProcessingLayer.ID> = []
            while removedLayerIDs.contains(sourceLayerID), visited.insert(sourceLayerID).inserted {
                guard let parent = parentByLayerID[sourceLayerID] ?? nil else {
                    break
                }
                sourceLayerID = parent
            }
            if removedLayerIDs.contains(sourceLayerID) == false,
               sourceLayerID != project.layers[index].id,
               project.layers.contains(where: { $0.id == sourceLayerID }) {
                project.layers[index].parameters["sourceLayerID"] = sourceLayerID.uuidString
            } else {
                project.layers[index].parameters.removeValue(forKey: "sourceLayerID")
            }
        }

        if activeLayerID.map(removedLayerIDs.contains) == true {
            activeLayerID = preferredActiveLayerID(near: firstRemovedIndex)
        }
    }

    private func editGraphBranchAffectsCurrentWorkspace(
        _ operationIDs: [EditOperation.ID]
    ) -> Bool {
        let operationIDs = Set(operationIDs)
        if previewOperationID.map(operationIDs.contains) == true {
            return true
        }
        guard canvasMode == .layerComposite else {
            return false
        }
        return project.layers.contains { layer in
            layer.parameters["operationID"]
                .flatMap(UUID.init(uuidString:))
                .map(operationIDs.contains) == true
        }
    }

    @discardableResult
    func synchronizeOperationLayerVisibilityWithEditGraph() -> Bool {
        var changed = false
        for operation in project.editGraph.operations {
            changed = synchronizeOperationLayerVisibility(
                operationID: operation.id,
                isEnabled: operation.isEnabled
            ) || changed
        }
        return changed
    }

    @discardableResult
    private func synchronizeOperationLayerVisibility(
        operationID: EditOperation.ID,
        isEnabled: Bool
    ) -> Bool {
        let storedVisibilityKey = "visibilityBeforeOperationDisable"
        var changed = false
        for index in project.layers.indices where
            project.layers[index].parameters["operationID"] == operationID.uuidString {
            if isEnabled {
                if let storedVisibility = project.layers[index].parameters.removeValue(
                    forKey: storedVisibilityKey
                ) {
                    let restoredVisibility = storedVisibility == "true"
                    changed = true
                    project.layers[index].isVisible = restoredVisibility
                }
            } else {
                if project.layers[index].parameters[storedVisibilityKey] == nil {
                    project.layers[index].parameters[storedVisibilityKey] = String(
                        project.layers[index].isVisible
                    )
                    changed = true
                }
                if project.layers[index].isVisible {
                    changed = true
                }
                project.layers[index].isVisible = false
            }
        }
        return changed
    }

    private func reorderOperationLinkedLayers(
        originalOperationIDs: [EditOperation.ID],
        reorderedOperationIDs: [EditOperation.ID]
    ) {
        let operationIDs = Set(originalOperationIDs)
        let linkedIndices = project.layers.indices.filter { index in
            project.layers[index].parameters["operationID"]
                .flatMap(UUID.init(uuidString:))
                .map(operationIDs.contains) == true
        }
        guard linkedIndices.count > 1 else {
            return
        }

        let originalLinkedLayers = linkedIndices.map { project.layers[$0] }
        let linkedLayerIDs = Set(originalLinkedLayers.map(\.id))
        var groups: [EditOperation.ID: [ProcessingLayer]] = [:]
        for layer in originalLinkedLayers {
            guard let operationID = layer.parameters["operationID"].flatMap(UUID.init(uuidString:)) else {
                continue
            }
            groups[operationID, default: []].append(layer)
        }
        var reorderedLayers = reorderedOperationIDs.flatMap { groups[$0] ?? [] }
        guard reorderedLayers.count == linkedIndices.count else {
            return
        }

        var rootSourceLayerID = originalLinkedLayers.first?.parameters["sourceLayerID"]
            .flatMap(UUID.init(uuidString:))
        var visited: Set<ProcessingLayer.ID> = []
        while let sourceLayerID = rootSourceLayerID,
              linkedLayerIDs.contains(sourceLayerID),
              visited.insert(sourceLayerID).inserted {
            rootSourceLayerID = originalLinkedLayers.first(where: { $0.id == sourceLayerID })?
                .parameters["sourceLayerID"]
                .flatMap(UUID.init(uuidString:))
        }
        if let sourceLayerID = rootSourceLayerID,
           project.layers.contains(where: { $0.id == sourceLayerID }) == false {
            rootSourceLayerID = nil
        }

        for index in reorderedLayers.indices {
            let sourceLayerID = index == reorderedLayers.startIndex
                ? rootSourceLayerID
                : reorderedLayers[reorderedLayers.index(before: index)].id
            if let sourceLayerID, sourceLayerID != reorderedLayers[index].id {
                reorderedLayers[index].parameters["sourceLayerID"] = sourceLayerID.uuidString
            } else {
                reorderedLayers[index].parameters.removeValue(forKey: "sourceLayerID")
            }
        }
        for (index, layer) in zip(linkedIndices, reorderedLayers) {
            project.layers[index] = layer
        }
    }

    func editableEditOperationParameters(
        for operation: EditOperation
    ) -> [EditableEditOperationParameter] {
        let rules = Self.editOperationParameterRules(for: operation)
        return operation.parameters.compactMap { key, value in
            guard let rule = rules[key] else {
                return nil
            }
            return EditableEditOperationParameter(key: key, value: value, editor: rule.editor)
        }
        .sorted { $0.key < $1.key }
    }

    @discardableResult
    public func updateEditOperationParameter(
        _ operationID: EditOperation.ID,
        key: String,
        value: String
    ) -> Bool {
        guard canModifyWorkspaceProducts,
              let index = project.editGraph.operations.firstIndex(where: { $0.id == operationID })
        else {
            return false
        }

        let operation = project.editGraph.operations[index]
        guard let rule = Self.editOperationParameterRules(for: operation)[key],
              let normalizedValue = rule.normalizedValue(value)
        else {
            showEditOperationParameterValidationError(key: key)
            return false
        }

        var candidateParameters = operation.parameters
        candidateParameters[key] = normalizedValue
        guard Self.editOperationParametersAreValid(candidateParameters, for: operation.kind) else {
            showEditOperationParameterValidationError(key: key)
            return false
        }

        if errorMessage == editParameterValidationErrorMessage {
            errorMessage = nil
        }
        editParameterValidationErrorMessage = nil

        guard operation.parameters[key] != normalizedValue else {
            return true
        }

        let affectedBranch = editOperationBranch(containing: operationID)?.operationIDs ?? [operationID]
        let affectsCurrentWorkspace = editGraphBranchAffectsCurrentWorkspace(affectedBranch)
        recordEditGraphUndoSnapshot(includePreview: true)
        project.editGraph.operations[index].parameters[key] = normalizedValue
        if affectsCurrentWorkspace {
            if previewOperationID.map(affectedBranch.contains) != true {
                previewOperationID = affectedBranch.last
            }
            editGraphNeedsReplay = true
        }
        project.updatedAt = Date()
        triggerAutosave()
        return true
    }

    private func showEditOperationParameterValidationError(key: String) {
        let message = "\(localized(.invalidEditOperationParameter)): \(key)"
        editParameterValidationErrorMessage = message
        errorMessage = message
    }

    private static func editOperationParameterRules(
        for operation: EditOperation
    ) -> [String: EditOperationParameterRule] {
        let alignment = EditOperationParameterRule.options(AlignmentMethod.allCases.map(\.rawValue))
        let stackMethod = EditOperationParameterRule.options(StackMethod.allCases.map(\.rawValue))
        let masterMethod = EditOperationParameterRule.options([
            StackMethod.average.rawValue,
            StackMethod.median.rawValue,
        ])
        let calibrationBiasState = EditOperationParameterRule.options(CalibrationBiasState.allCases.map(\.rawValue))
        let rawRules: [String: EditOperationParameterRule] = [
            "rawWhiteBalance": .options(RawWhiteBalanceMode.allCases.map(\.rawValue)),
            "rawExposureBias": .decimal(-2...2),
            "rawBlackLevel": .options(RawBlackLevelMode.allCases.map(\.rawValue)),
            "rawDemosaic": .options(RawDemosaicQuality.allCases.map(\.rawValue)),
            "rawLinear": .toggle,
        ]

        switch operation.kind {
        case .rawDecode:
            return rawRules.merging(["width": .integer(320...4096)]) { current, _ in current }
        case .preview:
            return ["width": .integer(320...4096)]
        case .crop:
            return [
                "aspect": .aspectRatio,
                "margin": .decimal(0...0.45),
            ]
        case .calibrate:
            return [
                "masterMethod": masterMethod,
                "darkBiasState": calibrationBiasState,
                "flatBiasState": calibrationBiasState,
            ]
        case .register:
            return ["alignment": alignment]
        case .stack:
            return rawRules.merging([
                "masterMethod": masterMethod,
                "stackMethod": stackMethod,
                "method": stackMethod,
                "alignment": alignment,
            ]) { current, _ in current }
        case .drizzle:
            return [
                "scale": .integer(1...4),
                "pixfrac": .decimal(0.1...1),
                "alignment": alignment,
            ]
        case .cloudRemove:
            return ["strength": .decimal(0...1)]
        case .background:
            return [
                "model": .options(["global", "grid"]),
                "mode": .options(["subtract", "divide"]),
                "strength": .decimal(0...1),
                "preserveBrightness": .toggle,
                "protectBrightTargets": .toggle,
            ]
        case .normalize:
            return [
                "targetBackground": .decimal(0.02...0.6),
                "targetScale": .decimal(0.5...2),
            ]
        case .stretch:
            if operation.isFITSReviewCopy { return [:] }
            if operation.parameters["mode"] == "astro-v1" {
                return ["mode": .options(["astro-v1"]), "linearDisplayColor": .toggle, "stellarBalance": .toggle,
                        "toneCurve": .options(["rational", "asinh"]), "toneScale": .decimal(0...1_000_000_000), "whitePoint": .decimal(0...1_000_000_000),
                        "brightness": .decimal(0.3...4), "background": .decimal(0.01...0.12), "starExposure": .decimal(0.1...1), "starPeakThreshold": .decimal(0...1), "starColorCleanup": .decimal(0...1),
                        "saturation": .decimal(0...1.5), "redGain": .decimal(0.6...1.4), "blueGain": .decimal(0.6...1.4)]
            }
            return ["targetBackground": .decimal(0.05...0.65)]
        case .curves:
            return [
                "black": .decimal(0...1),
                "midInput": .decimal(0...1),
                "midOutput": .decimal(0...1),
                "white": .decimal(0...1),
                "channel": .options(CurveChannel.allCases.map(\.rawValue)),
                "points": .curvePoints,
            ]
        case .localContrast:
            if operation.parameters["mode"] == "continuum-v1" {
                return ["amount": .decimal(0...2), "fineRadius": .integer(1...63), "radius": .integer(2...64),
                        "starChroma": .decimal(0...1), "points": .curvePoints]
            }
            return [
                "amount": .decimal(0...1),
                "radius": .integer(1...64),
            ]
        case .denoise:
            if operation.parameters["mode"] == "display-grid-v1" {
                return ["amount": .decimal(0...1)]
            }
            return [
                "amount": .decimal(0...1),
                "chromaAmount": .decimal(0...1),
                "radius": .integer(1...8),
            ]
        case .sharpen:
            return [
                "amount": .decimal(0...1),
                "radius": .integer(1...8),
            ]
        case .deconvolve:
            return [
                "iterations": .integer(1...32),
                "radius": .integer(1...8),
                "sigma": .decimal(0.5...3.5),
            ]
        case .colorNeutralize:
            if operation.parameters["mode"] == "removeGreen" {
                if operation.parameters["greenMethod"] != nil {
                    return ["amount": .decimal(0...1), "backgroundLimit": .decimal(0...1),
                            "greenMethod": .options(GreenCastSettings.Method.allCases.map(\.rawValue)),
                            "greenThreshold": .decimal(0...1), "preserveLightness": .toggle]
                }
                return [
                    "amount": .decimal(0...1),
                    "backgroundLimit": .decimal(0...1),
                ]
            }
            return ["strength": .decimal(0...1)]
        case .photoAdjust:
            var rules = Dictionary(uniqueKeysWithValues: PhotoAdjustments.Control.allCases.map {
                ($0.rawValue, EditOperationParameterRule.decimal($0.range))
            })
            rules["aspect"] = .options(PhotoAdjustments.Aspect.allCases.map(\.rawValue))
            rules["quarterTurns"] = .integer(0...3)
            rules["cropScale"] = .decimal(1...3)
            rules["mirror"] = .toggle
            rules["horizontalPosition"] = .decimal(0...1)
            rules["verticalPosition"] = .decimal(0...1)
            return rules
        case .colorSaturate:
            return ["amount": .decimal(-0.5...1.5)]
        case .starDetect:
            return [
                "sigmaThreshold": .decimal(0.1...20),
                "minPeak": .decimal(0...1),
                "maxStars": .integer(1...100_000),
            ]
        case .starMask:
            return [
                "radius": .integer(1...32),
                "largeRadius": .integer(1...64),
                "layered": .toggle,
                "sigmaThreshold": .decimal(0.1...20),
                "minPeak": .decimal(0...1),
                "maxStars": .integer(1...100_000),
            ]
        case .starReduce:
            return [
                "amount": .decimal(0...1),
                "profileAware": .toggle,
                "edgeAware": .toggle,
            ]
        case .comaReduce:
            return [
                "amount": .decimal(0...1),
                "radius": .integer(2...16),
                "eccentricity": .decimal(0.1...0.9),
                "edgeAware": .toggle,
            ]
        case .artifactRemove:
            if operation.parameters["mode"] == "cleanSequence" {
                return [
                    "outputFormat": .options(["png", "tiff"]),
                    "minWeight": .decimal(0...1),
                    "recurrenceThreshold": .integer(1...64),
                ]
            }
            return [
                "removeAirplanes": .toggle,
                "removeDrones": .toggle,
                "removeSatellites": .toggle,
                "removeMeteors": .toggle,
            ]
        case .mosaic:
            return [
                "overlapPixels": .integer(0...4096),
                "projection": .options(MosaicProjection.allCases.map(\.rawValue)),
                "layout": .options(MosaicLayoutMode.allCases.map(\.rawValue)),
                "alignment": .options(MosaicAlignmentMode.allCases.map(\.rawValue)),
                "blend": .options(MosaicBlendMode.allCases.map(\.rawValue)),
                "exposureMatching": .toggle,
                "adaptiveBackground": .toggle,
                "columns": .integer(1...12),
            ]
        case .inspect, .meteorRestore, .histogram, .artifactDetect, .cloudDetect, .export:
            return [:]
        }
    }

    private static func editOperationParametersAreValid(
        _ parameters: [String: String],
        for kind: ProcessingOperationKind
    ) -> Bool {
        switch kind {
        case .photoAdjust:
            return PhotoAdjustments(operationParameters: parameters) != nil
        case .denoise:
            return parameters["mode"] == nil || DisplayGridSettings(operationParameters: parameters) != nil
        case .localContrast:
            if parameters["mode"] != nil {
                return ContinuumToneSettings(operationParameters: parameters) != nil
            }
            return true
        case .starMask:
            guard let radiusValue = parameters["radius"],
                  let largeRadiusValue = parameters["largeRadius"],
                  let radius = Int(radiusValue),
                  let largeRadius = Int(largeRadiusValue)
            else {
                return true
            }
            return largeRadius >= radius
        default:
            return true
        }
    }

    static func invalidEditOperationParameterKey(in operation: EditOperation) -> String? {
        let rules = editOperationParameterRules(for: operation).merging(
            structuralEditOperationParameterRules(for: operation)
        ) { visible, _ in visible }
        for key in rules.keys.sorted() {
            guard let value = operation.parameters[key],
                  rules[key]?.normalizedValue(value) == nil
            else {
                continue
            }
            return key
        }
        guard editOperationParametersAreValid(operation.parameters, for: operation.kind) else {
            return operation.kind == .starMask ? "largeRadius" : "parameters"
        }
        return nil
    }

    private static func structuralEditOperationParameterRules(
        for operation: EditOperation
    ) -> [String: EditOperationParameterRule] {
        switch operation.kind {
        case .register:
            return ["batch": .toggle]
        case .denoise:
            return operation.parameters["mode"] == nil ? [:] : ["mode": .options(["display-grid-v1"])]
        case .localContrast:
            return operation.parameters["mode"] == nil ? [:] : ["mode": .options(["continuum-v1"])]
        case .stack:
            return [
                "calibrationApplied": .toggle,
                "inputs": .integer(1...100_000),
            ]
        case .drizzle:
            return ["alignTranslation": .toggle]
        case .colorNeutralize:
            return operation.parameters["mode"] == nil
                ? [:]
                : ["mode": .options(["removeGreen"])]
        case .artifactRemove:
            return operation.parameters["mode"] == nil
                ? [:]
                : ["mode": .options(["cleanSequence"])]
        case .meteorRestore:
            return [
                "mode": .options(["extract", "restore", "restoreSequence"]),
                "sources": .integer(1...100_000),
            ]
        default:
            return [:]
        }
    }

    public func undoEditGraphChange() {
        guard canModifyWorkspaceProducts,
              let previous = history.undo(current: currentEditGraphHistoryState())
        else {
            return
        }

        // The pre-copy preview is a stack/mosaic bookmark or an original,
        // not an instruction to rerun the acquisition workflow on Command-Z.
        if let copy = project.editGraph.operations.last, copy.isFITSReviewCopy,
           previewOperationID == copy.id, !previous.editGraph.operations.contains(where: { $0.id == copy.id }),
           history.previews.last?.editGraph == previous.editGraph {
            restorePreviousPreviewState(command: localized(.restoredPreview), movingGraph: false)
            return
        }
        restoreEditGraphHistoryState(previous)
        editGraphNeedsReplay = true
        project.updatedAt = Date()
        triggerAutosave()
    }

    public func redoEditGraphChange() {
        guard canModifyWorkspaceProducts,
              let next = history.redo(current: currentEditGraphHistoryState())
        else {
            return
        }

        if let copy = next.editGraph.operations.last, copy.isFITSReviewCopy,
           next.previewOperationID == copy.id, !project.editGraph.operations.contains(where: { $0.id == copy.id }) {
            // Snapshot the original with its own graph, before installing the
            // copy graph whose pixels will be restored by replay.
            appendPreviewHistoryState()
        }
        restoreEditGraphHistoryState(next)
        editGraphNeedsReplay = true
        project.updatedAt = Date()
        triggerAutosave()
    }

    public func parameterValue(_ operationID: EditOperation.ID, key: String) -> String {
        guard let operation = project.editGraph.operations.first(where: { $0.id == operationID }) else {
            return ""
        }
        return operation.parameters[key] ?? ""
    }
}
