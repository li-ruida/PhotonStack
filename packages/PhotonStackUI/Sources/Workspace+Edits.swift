import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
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

        let affectedBranch = project.editGraph.linearBranch(containing: operationID)?.operationIDs ?? [operationID]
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
              let branch = project.editGraph.linearBranch(containing: operationID),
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
              let branch = project.editGraph.linearBranch(containing: operationID),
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
        guard let reordered = project.editGraph.rewiredOperations(
            operationIDs: reorderedIDs,
            rootInputPath: branch.rootInputPath
        ) else {
            return
        }

        let members = Set(branch.operationIDs)
        let branchPositions = project.editGraph.operations.indices.filter {
            members.contains(project.editGraph.operations[$0].id)
        }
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
              let branch = project.editGraph.linearBranch(containing: operationID)
        else {
            return
        }

        let remainingIDs = branch.operationIDs.filter { $0 != operationID }
        let affectsCurrentWorkspace = editGraphBranchAffectsCurrentWorkspace(branch.operationIDs)
        let rewired: [EditOperation]
        if remainingIDs.isEmpty {
            rewired = []
        } else {
            guard let remainingOperations = project.editGraph.rewiredOperations(
                operationIDs: remainingIDs,
                rootInputPath: branch.rootInputPath
            ) else {
                return
            }
            rewired = remainingOperations
        }

        recordEditGraphUndoSnapshot(includePreview: true)
        let replacements = Dictionary(uniqueKeysWithValues: rewired.map { ($0.id, $0) })
        project.editGraph.operations = project.editGraph.operations.compactMap { operation in
            operation.id == operationID ? nil : replacements[operation.id] ?? operation
        }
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
        operation.definition.editableParameters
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
        guard let normalizedValue = operation.definition.replacement(key: key, value: value) else {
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

        let affectedBranch = project.editGraph.linearBranch(containing: operationID)?.operationIDs ?? [operationID]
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
