import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    public func saveProject(to directory: URL) async {
        await runLocalJob(title: "Save Project", kind: .export) {
            await self.waitForPendingAutosave()
            self.syncProjectBatchQueue()
            self.syncProjectWorkspaceState()
            let generation = self.projectChangeGeneration
            let projectSnapshot = self.project
            try await self.projectRepository.save(projectSnapshot, to: directory)
            try Task.checkCancellation()
            self.currentProjectDirectory = directory
            self.markRecentProject(directory: directory)
            if self.projectChangeGeneration == generation {
                self.hasUnsavedChanges = false
            }
            return "\(self.localized(.savedProject)): \(directory.path)"
        }
    }

    func openRevisionCopy(from directory: URL, revision: Int64) {
        guard !hasUnsavedChanges, !hasActiveProcessing else { return }
        clearPendingAssetImports()
        launch { await self.loadProject(from: directory, revision: revision) }
    }

    public func loadProject(from directory: URL, revision: Int64? = nil) async {
        await runLocalJob(title: "Open Project", kind: .inspect) {
            self.cancelMetadataRefresh()
            self.clearPendingAssetImports()
            await self.waitForPendingAutosave()
            var loaded = try await self.projectRepository.load(from: directory, revision: revision)
            if loaded.mosaicWorkflow ?? (loaded.template == .mosaic) { loaded.regroupMosaicLightSequences() }
            try Task.checkCancellation()
            self.clearProjectTransientState()
            self.project = loaded
            self.lastPerformance = loaded.deepSkySettings?.lastReport?.performance
            if self.usesManagedPreviewDirectory {
                self.previewDirectory = Self.managedPreviewDirectory(for: loaded.id)
            }
            self.batchQueue = Self.restoredBatchQueue(from: loaded.batchQueue)
            self.resetBatchRegistrationSelection(selectAll: true)
            self.restoreWorkspaceState(from: loaded)
            let repairedOperationLayerVisibility = self.synchronizeOperationLayerVisibilityWithEditGraph()
            if repairedOperationLayerVisibility {
                self.editGraphNeedsReplay = true
                self.project.updatedAt = Date()
            }
            self.restorePersistedRawOptions(for: self.selectedAsset)
            // Opening an older revision is non-destructive. The next save
            // chooses a fresh destination and never autosaves over the source.
            self.currentProjectDirectory = revision == nil ? directory : nil
            self.clearPreviewHistory()
            self.clearEditGraphHistory()
            if revision == nil { self.markRecentProject(directory: directory) }
            self.projectChangeGeneration += 1
            self.hasUnsavedChanges = repairedOperationLayerVisibility || revision != nil
            if repairedOperationLayerVisibility && revision == nil {
                self.scheduleAutosaveIfNeeded()
            }
            return "\(self.localized(.openedProject)): \(directory.path)"
        }
    }

    func restoreWorkspaceState(from loaded: PhotonStackProject) {
        currentResultBookmark = loaded.workspaceState?.lastResult
        if let workspaceState = loaded.workspaceState {
            selectedAssetID = workspaceState.selectedAssetID.flatMap { selectedID in
                loaded.assets.contains(where: { $0.id == selectedID }) ? selectedID : nil
            } ?? loaded.assets.first?.id
            if let savedActiveLayerID = workspaceState.activeLayerID {
                activeLayerID = loaded.layers.first(where: {
                    $0.id == savedActiveLayerID && $0.inputURL.map(workspaceFileExists) == true
                })?.id
            } else {
                activeLayerID = nil
            }
            previewOperationID = workspaceState.previewOperationID.flatMap { operationID in
                loaded.editGraph.operations.contains(where: { $0.id == operationID }) ? operationID : nil
            }
            let savedPreview = workspaceState.previewURL.flatMap { url in
                workspaceFileExists(url) ? url : nil
            }
            previewURL = savedPreview
                ?? activeLayer?.inputURL.flatMap { workspaceFileExists($0) ? $0 : nil }
                ?? (selectedAsset?.originalURL).flatMap { workspaceFileExists($0) ? $0 : nil }
                ?? loaded.layers.last(where: {
                    $0.inputURL.map(workspaceFileExists) == true
                })?.inputURL
            if previewOperationID == nil, let recordedPreview = workspaceState.previewURL {
                previewOperationID = Self.uniqueEditOperationID(
                    for: recordedPreview,
                    in: loaded.editGraph.operations
                )
            }
            editGraphNeedsReplay = workspaceState.editGraphNeedsReplay == true ||
                (previewOperationID != nil && savedPreview == nil)
            canvasMode = workspaceState.canvasMode
                ?? inferredLegacyCanvasMode(savedPreview: savedPreview)
        } else {
            selectedAssetID = loaded.assets.first?.id
            activeLayerID = nil
            previewURL = (loaded.assets.first?.originalURL).flatMap { workspaceFileExists($0) ? $0 : nil }
            previewOperationID = previewURL.flatMap { candidateURL in
                Self.uniqueEditOperationID(for: candidateURL, in: loaded.editGraph.operations)
            }
            editGraphNeedsReplay = false
            canvasMode = loaded.layers.contains(where: { $0.kind != .mask }) ? .layerComposite : .sourcePreview
        }
        // A missing saved preview may have fallen back to a source image while
        // retaining its operation ID for replay. Never bookmark that fallback.
        if loaded.workspaceState?.previewURL == previewURL { rememberCurrentResult() }
    }

    func persistBatchQueue() {
        syncProjectBatchQueue()
        triggerAutosave()
    }

    func syncProjectBatchQueue() {
        project.replaceBatchQueue(batchQueue)
    }

    private func syncProjectWorkspaceState() {
        if previewOperationID == nil, let previewURL {
            previewOperationID = Self.uniqueEditOperationID(
                for: previewURL,
                in: project.editGraph.operations
            )
        }
        rememberCurrentResult()
        project.workspaceState = ProjectWorkspaceState(
            selectedAssetID: selectedAssetID,
            activeLayerID: activeLayerID,
            previewURL: previewURL,
            previewOperationID: previewOperationID,
            editGraphNeedsReplay: editGraphNeedsReplay,
            canvasMode: canvasMode,
            lastResult: currentResultBookmark
        )
    }

    var hasAmbiguousEditGraphProvenance: Bool {
        if let previewOperationID {
            // A single stack node has no possible producer collision. The
            // graph resolves it to its recorded input or the selected asset.
            // Skip building content hashes for hundreds of exposure paths
            // just to display the toolbar. Replay still builds the full plan.
            if project.editGraph.operations.count == 1,
               let operation = project.editGraph.operations.first,
               operation.id == previewOperationID, operation.kind == .stack {
                return operation.parameters["input"] == nil && selectedAsset == nil
            }
            return editGraphReplayPlan(
                finalOperationID: previewOperationID,
                finalOperationIsEligible: { _ in true }
            ) == nil
        }
        guard canvasMode == .sourcePreview else {
            return false
        }
        var targets: [URL] = []
        if let previewURL {
            targets.append(previewURL)
        }
        if let persistedPreviewURL = project.workspaceState?.previewURL,
           targets.contains(where: {
               Self.urlsReferenceSameFile($0, persistedPreviewURL)
           }) == false {
            targets.append(persistedPreviewURL)
        }
        return targets.contains { target in
            Self.editOperations(for: target, in: project.editGraph.operations).count > 1
        }
    }

    static func uniqueEditOperationID(
        for outputURL: URL,
        in operations: [EditOperation]
    ) -> EditOperation.ID? {
        let matches = editOperations(for: outputURL, in: operations)
        return matches.count == 1 ? matches[0].id : nil
    }

    private static func editOperations(
        for outputURL: URL,
        in operations: [EditOperation]
    ) -> [EditOperation] {
        operations.filter { operation in
            storedPath(operation.parameters["output"], references: outputURL) ||
                storedPath(operation.parameters["previewOutput"], references: outputURL)
        }
    }

    static func workspaceFileIdentityPath(for url: URL) -> String {
        PhotonStackProject.assetIdentityPath(for: url)
    }

    static func urlsReferenceSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        workspaceFileIdentityPath(for: lhs) == workspaceFileIdentityPath(for: rhs)
    }

    static func storedPath(_ path: String?, references url: URL) -> Bool {
        guard let path, path.hasPrefix("/") else {
            return false
        }
        return workspaceFileIdentityPath(for: URL(fileURLWithPath: path)) ==
            workspaceFileIdentityPath(for: url)
    }

    static func storedPathsReferenceSameFile(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs, lhs.hasPrefix("/"), rhs.hasPrefix("/") else {
            return false
        }
        return workspaceFileIdentityPath(for: URL(fileURLWithPath: lhs)) ==
            workspaceFileIdentityPath(for: URL(fileURLWithPath: rhs))
    }

    private func inferredLegacyCanvasMode(savedPreview: URL?) -> WorkspaceCanvasMode {
        guard let activeLayer else {
            return .sourcePreview
        }
        if activeLayer.kind == .mask {
            return .sourcePreview
        }
        if let savedPreview,
           selectedAsset.map({ Self.urlsReferenceSameFile(savedPreview, $0.originalURL) }) == true,
           activeLayer.inputURL.map({ Self.urlsReferenceSameFile(savedPreview, $0) }) != true {
            return .sourcePreview
        }
        return .layerComposite
    }

    func triggerAutosave() {
        projectChangeGeneration += 1
        hasUnsavedChanges = true
        scheduleAutosaveIfNeeded()
    }

    func scheduleAutosaveIfNeeded() {
        autosaveDelay?.cancel()
        guard hasUnsavedChanges, autosaveEnabled, currentProjectDirectory != nil else {
            autosaveDelay = nil
            return
        }
        autosaveDelay = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.flushScheduledAutosave()
        }
    }

    func flushScheduledAutosave() {
        guard autosaveDelay != nil else { return }
        autosaveDelay?.cancel()
        autosaveDelay = nil
        guard hasUnsavedChanges, autosaveEnabled, let currentProjectDirectory else {
            return
        }

        syncProjectWorkspaceState()

        let projectSnapshot = project
        let directorySnapshot = currentProjectDirectory
        let projectGeneration = projectChangeGeneration
        let previousTask = autosaveTask
        let repository = projectRepository
        autosaveGeneration += 1
        let generation = autosaveGeneration
        // Serialize durable snapshots, including a project being closed or replaced.

        autosaveTask = Task { @MainActor [weak self] in
            await previousTask?.value
            defer {
                if let self, self.autosaveGeneration == generation {
                    self.autosaveTask = nil
                }
            }
            do {
                try Task.checkCancellation()
                try await repository.autosave(projectSnapshot, to: directorySnapshot)
                try Task.checkCancellation()
                guard let self,
                      self.autosaveGeneration == generation,
                      self.projectChangeGeneration == projectGeneration,
                      self.currentProjectDirectory == directorySnapshot
                else {
                    return
                }
                self.hasUnsavedChanges = false
                self.commandOutput = "\(self.localized(.autosavedProject)): \(directorySnapshot.path)"
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      self.autosaveGeneration == generation,
                      self.currentProjectDirectory == directorySnapshot
                else {
                    return
                }
                self.errorMessage = self.processingErrorMessage(error)
            }
        }
    }

    private func waitForPendingAutosave() async {
        flushScheduledAutosave()
        await autosaveTask?.value
    }
}
