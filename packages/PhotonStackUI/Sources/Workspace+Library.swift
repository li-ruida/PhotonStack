import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    func importWelcomeAssets(_ urls: [URL], mosaic: Bool) -> Bool {
        guard !urls.isEmpty, project.assets.isEmpty, canImportAssetsImmediately else { return false }
        let previous = project.mosaicWorkflow
        project.mosaicWorkflow = mosaic
        guard importAssets(from: urls) else {
            project.mosaicWorkflow = previous
            return false
        }
        if mosaic && parameters.mosaicAlignment == .manual { parameters.mosaicAlignment = .auto }
        return true
    }

    public var canImportAssetsImmediately: Bool {
        activeTask == nil &&
            batchTask == nil &&
            foregroundTaskRequested == false &&
            isProcessing == false &&
            isBatchRunning == false
    }

    @discardableResult
    public func importAssets(from urls: [URL]) -> Bool {
        // Finder and drag-and-drop share this entry point. A project must
        // never be expanded as a folder of lights or a mosaic panel.
        if urls.contains(where: { $0.pathExtension.lowercased() == ProjectRepository.packageExtension }) {
            guard urls.count == 1, let directory = urls.first else {
                errorMessage = language == .simplifiedChinese ? "请单独打开一个项目。" : "Open one project at a time."
                return false
            }
            guard canImportAssetsImmediately else {
                errorMessage = language == .simplifiedChinese ? "请在处理结束后打开项目。" : "Open the project after processing finishes."
                return false
            }
            requestOpenProject(from: directory)
            return false
        }
        if usesMosaicWorkflow {
            let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            if !folders.isEmpty {
                guard canImportAssetsImmediately else {
                    pendingAssetImportURLs.append(contentsOf: urls.filter { !pendingAssetImportURLs.contains($0) })
                    pendingAssetImportCount = pendingAssetImportURLs.count
                    commandOutput = String(format: localized(.assetImportQueued), pendingAssetImportCount)
                    return false
                }
                do {
                    for folder in folders { _ = folder.startAccessingSecurityScopedResource() }
                    let groups = try MosaicPanelFolder.discover(in: folders)
                    let imported = adoptMosaicFolders(groups)
                    let members = Set(groups.flatMap(\.frames).map(PhotonStackProject.assetIdentityPath(for:)))
                    let files = urls.filter { !folders.contains($0) && !members.contains(PhotonStackProject.assetIdentityPath(for: $0)) }
                    let addedFiles = !files.isEmpty && importAssets(from: files)
                    return imported || addedFiles
                } catch {
                    errorMessage = processingErrorMessage(error)
                    return false
                }
            }
        }
        var seenPaths = Set(project.assets.map {
            PhotonStackProject.assetIdentityPath(for: $0.originalURL)
        })
        seenPaths.formUnion(pendingAssetImportURLs.map {
            PhotonStackProject.assetIdentityPath(for: $0)
        })
        let readableURLs = expandedImportAssetURLs(from: urls).filter { url in
            seenPaths.insert(PhotonStackProject.assetIdentityPath(for: url)).inserted
        }.map { url in
            _ = url.startAccessingSecurityScopedResource()
            return url
        }
        guard readableURLs.isEmpty == false else {
            return false
        }

        guard canImportAssetsImmediately else {
            pendingAssetImportURLs.append(contentsOf: readableURLs)
            pendingAssetImportCount = pendingAssetImportURLs.count
            commandOutput = String(format: localized(.assetImportQueued), pendingAssetImportCount)
            return false
        }

        cancelRawPreviewUpdate()
        let imported = importReadableAssets(from: readableURLs)
        if imported && usesMosaicWorkflow { project.regroupMosaicLightSequences() }
        return imported
    }

    private func adoptMosaicFolders(_ groups: [MosaicPanelFolder]) -> Bool {
        project.preserveLegacyMosaicSelections()
        cancelRawPreviewUpdate()
        var changed = false
        for group in groups {
            guard let first = group.frames.first else { continue }
            let members = Set(group.frames.map(PhotonStackProject.assetIdentityPath(for:)))
            let previous = project.assets.first {
                $0.mosaicFolder.map { PhotonStackProject.assetIdentityPath(for: $0.directory) } == PhotonStackProject.assetIdentityPath(for: group.directory)
            }
            let representative = previous.flatMap {
                members.contains(PhotonStackProject.assetIdentityPath(for: $0.originalURL)) ? $0.originalURL : nil
            } ?? first
            let representativePath = PhotonStackProject.assetIdentityPath(for: representative)
            if let previous, PhotonStackProject.assetIdentityPath(for: previous.originalURL) != representativePath {
                guard project.relinkAsset(previous.id, to: representative) else { continue }
            }
            if !project.assets.contains(where: { PhotonStackProject.assetIdentityPath(for: $0.originalURL) == representativePath }) {
                _ = importReadableAssets(from: [representative])
            }
            guard let index = project.assets.firstIndex(where: { PhotonStackProject.assetIdentityPath(for: $0.originalURL) == representativePath }) else { continue }
            let asset = project.assets[index]
            if asset.role != .mosaic { setRole(.mosaic, for: asset) }
            if asset.mosaicFolder != group || asset.role != .mosaic {
                project.assets[index].mosaicFolder = group
                changed = true
            }
            // A folder may have previously been imported as individual panel images.
            let duplicates = mosaicAssets.filter { $0.id != asset.id && members.contains(PhotonStackProject.assetIdentityPath(for: $0.originalURL)) }
            for duplicate in duplicates {
                if duplicate.role == .mosaic { setRole(.light, for: duplicate) }
                project.mosaicPanelOrder.removeAll { $0 == duplicate.id }
                changed = true
            }
        }
        if changed {
            errorMessage = nil
            project.updatedAt = Date()
            triggerAutosave()
        }
        return changed
    }

    private var defaultImportRole: CalibrationFrameRole {
        if usesMosaicWorkflow { return .mosaic }
        if project.template == .mosaic { return .light }
        return project.template?.defaultImportedAssetRole ?? .light
    }

    @discardableResult
    private func importReadableAssets(from readableURLs: [URL]) -> Bool {
        let shouldAdoptImportedSelection = project.assets.isEmpty || selectedAsset == nil

        let existingAssetIDs = Set(project.assets.map(\.id))
        project.addAssets(
            from: readableURLs,
            role: defaultImportRole
        )
        let importedAssets = project.assets.filter { existingAssetIDs.contains($0.id) == false }
        guard importedAssets.isEmpty == false else {
            return false
        }
        syncBatchRegistrationSelection(selectNewCandidates: true)
        recordRawSequenceArtifact(for: importedAssets)
        applyAstroStackingDefaultsIfNeeded(for: importedAssets)
        if shouldAdoptImportedSelection {
            selectedAssetID = importedAssets.first?.id ?? project.assets.first?.id
            activeLayerID = nil
            previewURL = selectedAsset?.originalURL
            previewOperationID = nil
            editGraphNeedsReplay = false
            canvasMode = .sourcePreview
            artifactTrailReport = nil
            cloudRegionReport = nil
            detectedStarCount = nil
            replaceMarkedPreview(nil)
            histogram = nil
            curveReferenceHistogram = nil
            clearPreviewHistory()
        }
        errorMessage = nil
        commandOutput = String(format: localized(.assetsImported), importedAssets.count)
        refreshMetadataIfNeeded(for: selectedAsset)
        triggerAutosave()
        return true
    }

    // Finder opens the requested image even if it is already in the library.
    // Regular imports intentionally keep the current preview.
    func openExternalAssets(_ urls: [URL]) {
        importAssets(from: urls)
        guard let first = urls.first,
              !urls.contains(where: { $0.pathExtension.lowercased() == ProjectRepository.packageExtension })
        else { return }
        if canImportAssetsImmediately {
            showExternalAsset(first)
        } else if !pendingAssetImportURLs.isEmpty {
            pendingExternalSelection = first
        }
    }

    private func showExternalAsset(_ url: URL) {
        let path = PhotonStackProject.assetIdentityPath(for: url)
        guard let asset = project.assets.first(where: {
            PhotonStackProject.assetIdentityPath(for: $0.originalURL) == path
        }), selectedAssetID != asset.id || previewURL != asset.originalURL else { return }
        select(asset)
    }

    func importPendingAssetsIfPossible() {
        guard canImportAssetsImmediately, pendingAssetImportURLs.isEmpty == false else {
            return
        }
        let urls = pendingAssetImportURLs
        let selection = pendingExternalSelection
        clearPendingAssetImports()
        cancelRawPreviewUpdate()
        _ = importAssets(from: urls)
        if let selection { showExternalAsset(selection) }
    }

    func clearPendingAssetImports() {
        pendingAssetImportURLs.removeAll()
        pendingExternalSelection = nil
        pendingAssetImportCount = 0
    }

    private func expandedImportAssetURLs(from urls: [URL]) -> [URL] {
        let fileManager = FileManager.default
        var expanded: [URL] = []
        var seen = Set<String>()

        func appendIfSupported(_ url: URL) {
            guard AssetKind.detect(from: url) != .unknown else {
                return
            }
            guard seen.insert(PhotonStackProject.assetIdentityPath(for: url)).inserted else {
                return
            }
            expanded.append(url)
        }

        for url in urls {
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                guard let enumerator = fileManager.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]
                ) else {
                    continue
                }
                for case let child as URL in enumerator {
                    let resourceValues = try? child.resourceValues(forKeys: [.isRegularFileKey])
                    if resourceValues?.isRegularFile == true {
                        appendIfSupported(child)
                    }
                }
            } else {
                appendIfSupported(url)
            }
        }

        return expanded.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private func applyAstroStackingDefaultsIfNeeded(for importedAssets: [PhotonStackAsset]) {
        let importedRawCount = importedAssets
            .filter { $0.kind == .raw && $0.role == .light }
            .count
        let lightRawCount = project.assets
            .filter { $0.kind == .raw && $0.role == .light }
            .count

        guard importedRawCount >= 3 || lightRawCount >= 3 else {
            return
        }

        selectedTemplate = .deepSky
        parameters.workflowStackMethod = .winsorized
        parameters.workflowAlignment = .distortion
        parameters.workflowRestoreMeteors = false
        parameters.rawProcessingOptions.blackLevelMode = .auto
        parameters.stretchTargetBackground = 0.16
        parameters.localContrastAmount = 0.18
        parameters.localContrastRadius = 18
        parameters.denoiseAmount = 0.30
        parameters.denoiseChromaAmount = 0.55
        parameters.denoiseRadius = 2
        parameters.starReductionAmount = 0.30
        parameters.profileAwareStarReduction = true
        parameters.edgeAwareStarReduction = true
        parameters.comaReductionAmount = 0.85
        parameters.comaReductionRadius = 10
        parameters.comaReductionEccentricity = 0.20
        parameters.edgeAwareComaReduction = true
    }

    public func select(_ asset: PhotonStackAsset) {
        guard canModifyProcessingConfiguration, let current = self.asset(withID: asset.id) else { return }
        selectSource(current.originalURL, owner: current)
    }

    func previewMosaicFrame(_ url: URL, in panelID: PhotonStackAsset.ID) -> Bool {
        guard canModifyProcessingConfiguration, usesMosaicWorkflow,
              let panel = mosaicAssets.first(where: { $0.id == panelID }),
              panel.mosaicFolder?.frames.contains(url) == true,
              !rejectUnavailableWorkspaceURL(url, name: url.lastPathComponent) else { return false }
        selectSource(url, owner: panel)
        return true
    }

    func selectSource(_ url: URL, owner asset: PhotonStackAsset) {
        history.beginBrowsing(from: currentPreviewHistoryState())
        parkAdjustment()
        rememberCurrentResult()
        // A queued composite can have the same selected asset as the frame
        // just clicked. Invalidate it before resolving the frame's draft.
        layerPreviewGeneration += 1
        layerPreviewTask?.cancel()
        layerPreviewTask = nil
        cancelCurvePreview()
        cancelMetadataRefresh()
        cancelRawPreviewUpdate()
        activeLayerID = nil
        selectedAssetID = asset.id
        restorePersistedRawOptions(for: asset)
        cancelHistogramRefresh()
        previewURL = url
        previewOperationID = nil
        editGraphNeedsReplay = false
        canvasMode = .sourcePreview
        artifactTrailReport = nil
        cloudRegionReport = nil
        detectedStarCount = nil
        replaceMarkedPreview(nil)
        histogram = nil
        curveReferenceHistogram = nil
        pendingLayerOpacityAdjustment = nil
        pendingLayerMaskAdjustment = nil
        commandOutput = ""
        errorMessage = nil
        if url == asset.originalURL { refreshMetadataIfNeeded(for: asset) }
        synchronizeAdjustmentTarget()
        triggerAutosave()
    }

    public func removeAsset(_ asset: PhotonStackAsset) {
        removeAssets([asset])
    }

    private func removeAssets(_ requested: [PhotonStackAsset]) {
        guard canModifyProcessingConfiguration else { return }
        let existingIDs = Set(project.assets.map(\.id))
        let assets = requested.filter { existingIDs.contains($0.id) }
        guard !assets.isEmpty else { return }
        let ids = Set(assets.map(\.id))
        pendingAssetRemovalIDs.removeAll(where: ids.contains)
        cancelMetadataRefresh()
        cancelRawPreviewUpdate()
        let preservedRawOptions = assets.last(where: { $0.kind == .raw }).map {
            persistedRawOptions(for: $0) ?? parameters.rawProcessingOptions
        }
        let removedWasSelected = selectedAssetID.map(ids.contains) ?? true
        let previousLayerIDs = Set(project.layers.map(\.id))
        let previousLayers = project.layers
        let previousOperations = project.editGraph.operations
        let previousArtifacts = project.artifacts

        project.removeAssets(ids)

        let remainingLayerIDs = Set(project.layers.map(\.id))
        let removedLayerIDs = previousLayerIDs.subtracting(remainingLayerIDs)
        let removedOperationIDs = Set(previousOperations.map(\.id))
            .subtracting(project.editGraph.operations.map(\.id))
        retireDrafts(assets: ids, layers: removedLayerIDs, operations: removedOperationIDs)
        let removedArtifactIDs = Set(previousArtifacts.map(\.id))
            .subtracting(project.artifacts.map(\.id))
        var invalidatedPaths = Set(assets.map { PhotonStackProject.assetIdentityPath(for: $0.originalURL) })
        for layer in previousLayers where removedLayerIDs.contains(layer.id) {
            if let inputURL = layer.inputURL {
                invalidatedPaths.insert(PhotonStackProject.assetIdentityPath(for: inputURL))
            }
        }
        for operation in previousOperations where removedOperationIDs.contains(operation.id) {
            for key in ["output", "previewOutput"] {
                if let path = operation.parameters[key] {
                    invalidatedPaths.insert(
                        PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: path))
                    )
                }
            }
        }
        for artifact in previousArtifacts where removedArtifactIDs.contains(artifact.id) {
            invalidatedPaths.formUnion(artifact.outputURLs.map {
                PhotonStackProject.assetIdentityPath(for: $0)
            })
            invalidatedPaths.formUnion(artifact.frames.compactMap(\.outputURL).map {
                PhotonStackProject.assetIdentityPath(for: $0)
            })
        }
        let removedWasPreviewed = previewURL.map { preview in
            invalidatedPaths.contains(PhotonStackProject.assetIdentityPath(for: preview)) ||
                assets.contains { $0.id == selectedAssetID && $0.mosaicFolder?.frames.contains(preview) == true }
        } == true
            || activeLayerID.map(removedLayerIDs.contains) == true
            || previewOperationID.map(removedOperationIDs.contains) == true

        batchQueue.removeAll { item in
            invalidatedPaths.contains(PhotonStackProject.assetIdentityPath(for: item.inputURL)) ||
                item.outputURL.map {
                    invalidatedPaths.contains(PhotonStackProject.assetIdentityPath(for: $0))
                } == true
        }
        syncProjectBatchQueue()
        batchRegistrationSelection.subtract(ids)
        batchRegistrationCandidateIDs.subtract(ids)
        if let currentActiveLayerID = activeLayerID, removedLayerIDs.contains(currentActiveLayerID) {
            activeLayerID = nil
        }

        if removedWasSelected {
            selectedAssetID = project.assets.first?.id
        }
        if previewOperationID.map(removedOperationIDs.contains) == true {
            previewOperationID = nil
        }
        if removedWasPreviewed || (canvasMode == .sourcePreview && currentInputURL == nil) {
            previewURL = selectedAsset?.originalURL
            previewOperationID = nil
            editGraphNeedsReplay = false
            canvasMode = .sourcePreview
        }
        if project.assets.isEmpty {
            selectedAssetID = nil
            if canvasMode == .sourcePreview {
                previewURL = nil
                previewOperationID = nil
                editGraphNeedsReplay = false
            }
        }

        if let preservedRawOptions,
           let remainingRawAsset = selectedAsset.flatMap({ $0.kind == .raw ? $0 : nil })
                ?? project.assets.first(where: { $0.kind == .raw }) {
            parameters.rawProcessingOptions = preservedRawOptions
            upsertRawDecodeOperation(for: remainingRawAsset, options: preservedRawOptions, outputURL: nil)
        } else {
            restorePersistedRawOptions(for: selectedAsset)
        }

        artifactTrailReport = nil
        cloudRegionReport = nil
        detectedStarCount = nil
        replaceMarkedPreview(nil)
        histogram = nil
        curveReferenceHistogram = nil
        commandOutput = ""
        clearPreviewHistory()
        clearEditGraphHistory()
        reconcileLayerCompositeAfterProjectMutation(layerStackChanged: previousLayers != project.layers)
        syncBatchRegistrationSelection(selectNewCandidates: false)
        triggerAutosave()
        refreshMetadataIfNeeded(for: selectedAsset)
    }

    public var assetsPendingRemoval: [PhotonStackAsset] {
        let byID = Dictionary(project.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return pendingAssetRemovalIDs.compactMap { byID[$0] }
    }

    public func requestAssetRemoval(_ asset: PhotonStackAsset) {
        requestAssetRemoval([asset])
    }

    public func requestAssetRemoval(_ assets: [PhotonStackAsset]) {
        guard canModifyProcessingConfiguration else {
            return
        }
        let existingIDs = Set(project.assets.map(\.id))
        var seen = Set<UUID>()
        pendingAssetRemovalIDs = assets.compactMap { asset in
            existingIDs.contains(asset.id) && seen.insert(asset.id).inserted ? asset.id : nil
        }
    }

    public func cancelAssetRemoval() {
        pendingAssetRemovalIDs.removeAll()
    }

    public func confirmAssetRemoval(_ requestedAssets: [PhotonStackAsset]? = nil) {
        guard canModifyProcessingConfiguration else {
            return
        }
        let assets = requestedAssets ?? assetsPendingRemoval
        pendingAssetRemovalIDs.removeAll()
        removeAssets(assets)
    }

    public var artifactPendingRemoval: ProcessingArtifact? {
        pendingArtifactRemovalID.flatMap { pendingID in
            project.artifacts.first { $0.id == pendingID }
        }
    }

    public func requestArtifactRemoval(_ artifact: ProcessingArtifact) {
        guard canModifyWorkspaceProducts,
              project.artifacts.contains(where: { $0.id == artifact.id })
        else {
            return
        }
        pendingArtifactRemovalID = artifact.id
    }

    public func cancelArtifactRemoval() {
        pendingArtifactRemovalID = nil
    }

    public func confirmArtifactRemoval(_ requestedArtifact: ProcessingArtifact? = nil) {
        guard canModifyWorkspaceProducts,
              let artifact = requestedArtifact ?? artifactPendingRemoval,
              project.artifacts.contains(where: { $0.id == artifact.id })
        else {
            return
        }
        pendingArtifactRemovalID = nil
        removeArtifact(artifact)
    }

    public func removeArtifact(_ artifact: ProcessingArtifact) {
        guard canModifyWorkspaceProducts,
              project.artifacts.contains(where: { $0.id == artifact.id })
        else {
            return
        }
        pendingArtifactRemovalID = nil
        let previousArtifacts = project.artifacts
        let previousLayers = project.layers
        project.removeArtifact(artifact.id)

        let remainingArtifactIDs = Set(project.artifacts.map(\.id))
        let removedArtifactIDs = Set(previousArtifacts.map(\.id)).subtracting(remainingArtifactIDs)
        guard removedArtifactIDs.isEmpty == false else {
            return
        }
        let remainingLayerIDs = Set(project.layers.map(\.id))
        let removedLayerIDs = Set(previousLayers.map(\.id)).subtracting(remainingLayerIDs)
        var invalidatedPaths = Set(previousArtifacts
            .filter { removedArtifactIDs.contains($0.id) }
            .flatMap(\.outputURLs)
            .map { PhotonStackProject.assetIdentityPath(for: $0) })
        invalidatedPaths.formUnion(previousArtifacts
            .filter { removedArtifactIDs.contains($0.id) }
            .flatMap { $0.frames.compactMap(\.outputURL) }
            .map { PhotonStackProject.assetIdentityPath(for: $0) })

        let removedWasActive = activeLayerID.map(removedLayerIDs.contains) == true
        batchQueue.removeAll { item in
            invalidatedPaths.contains(PhotonStackProject.assetIdentityPath(for: item.inputURL)) ||
                item.outputURL.map {
                    invalidatedPaths.contains(PhotonStackProject.assetIdentityPath(for: $0))
                } == true
        }
        syncProjectBatchQueue()
        if removedWasActive {
            activeLayerID = nil
        }
        let removedWasPreviewed = previewURL.map {
            invalidatedPaths.contains(PhotonStackProject.assetIdentityPath(for: $0))
        } == true ||
            removedWasActive
        if removedWasPreviewed || (canvasMode == .sourcePreview && currentInputURL == nil) {
            previewURL = selectedAsset?.originalURL
            previewOperationID = nil
            editGraphNeedsReplay = false
            canvasMode = .sourcePreview
        }

        artifactTrailReport = nil
        cloudRegionReport = nil
        detectedStarCount = nil
        replaceMarkedPreview(nil)
        histogram = nil
        curveReferenceHistogram = nil
        commandOutput = ""
        clearPreviewHistory()
        clearEditGraphHistory()
        reconcileLayerCompositeAfterProjectMutation(layerStackChanged: previousLayers != project.layers)
        triggerAutosave()
    }

    @discardableResult
    public func relinkAsset(_ asset: PhotonStackAsset, to replacementURL: URL) -> Bool {
        guard canModifyProcessingConfiguration else {
            return false
        }

        var isDirectory: ObjCBool = false
        let fileExists = FileManager.default.fileExists(
            atPath: replacementURL.path,
            isDirectory: &isDirectory
        )
        guard fileExists,
              isDirectory.boolValue == false,
              AssetKind.detect(from: replacementURL) != .unknown
        else {
            errorMessage = localized(.relinkAssetInvalid)
            return false
        }
        guard project.assets.contains(where: {
            $0.id != asset.id &&
                PhotonStackProject.assetIdentityPath(for: $0.originalURL) ==
                    PhotonStackProject.assetIdentityPath(for: replacementURL)
        }) == false else {
            errorMessage = localized(.relinkAssetDuplicate)
            return false
        }

        let oldURL = asset.originalURL
        let replayPlan = fullResolutionExportReplayPlan()
        let previewUsesAsset = replayPlan.map {
            Self.urlsReferenceSameFile($0.input, oldURL)
        } == true || replayPlan?.operations.contains(where: {
            $0.parameters["assetID"] == asset.id.uuidString ||
                $0.parameters.values.contains { Self.storedPath($0, references: oldURL) }
        }) == true

        _ = replacementURL.startAccessingSecurityScopedResource()
        cancelMetadataRefresh()
        cancelRawPreviewUpdate()
        guard project.relinkAsset(asset.id, to: replacementURL) else {
            errorMessage = localized(.relinkAssetDuplicate)
            return false
        }
        let relinkedLayers = project.layers.compactMap { layer in
            layer.inputURL == replacementURL ? layer.id : nil
        }
        retireDrafts(assets: [asset.id], layers: Set(relinkedLayers))

        for index in batchQueue.indices {
            if Self.urlsReferenceSameFile(batchQueue[index].inputURL, oldURL) {
                batchQueue[index].inputURL = replacementURL
            }
            if batchQueue[index].outputURL.map({
                Self.urlsReferenceSameFile($0, oldURL)
            }) == true {
                batchQueue[index].outputURL = replacementURL
            }
        }
        syncProjectBatchQueue()

        if previewURL.map({ Self.urlsReferenceSameFile($0, oldURL) }) == true ||
            (previewURL == nil && selectedAsset?.id == asset.id) {
            previewURL = replacementURL
            previewOperationID = nil
            editGraphNeedsReplay = false
        } else if previewUsesAsset {
            editGraphNeedsReplay = true
        }

        artifactTrailReport = nil
        cloudRegionReport = nil
        detectedStarCount = nil
        replaceMarkedPreview(nil)
        histogram = nil
        curveReferenceHistogram = nil
        clearPreviewHistory()
        // Both histories contain layer and graph snapshots with the old path.
        // Reinstating one would silently undo only part of the relink.
        clearEditGraphHistory()
        errorMessage = nil
        commandOutput = "\(localized(.relinkAssetSuccess)): \(replacementURL.path)"
        synchronizeAdjustmentTarget()
        triggerAutosave()
        refreshMetadataIfNeeded(for: project.assets.first { $0.id == asset.id })
        return true
    }

    public func setRole(_ role: CalibrationFrameRole, for asset: PhotonStackAsset) {
        guard canModifyProcessingConfiguration,
              project.assets.contains(where: { $0.id == asset.id })
        else {
            return
        }
        project.updateRole(for: asset.id, role: role)
        synchronizeSourceArtifactRole(for: asset.id, role: role)
        syncBatchRegistrationSelection(selectNewCandidates: true)
        triggerAutosave()
    }

    public func importMosaicPanels(from urls: [URL]) {
        guard canImportAssetsImmediately, canModifyProcessingConfiguration else { return }
        let firstPanelImport = mosaicAssets.isEmpty
        importAssets(from: urls)
        let paths = Set(urls.map { PhotonStackProject.assetIdentityPath(for: $0) })
        for asset in project.assets where asset.role != .mosaic &&
            paths.contains(PhotonStackProject.assetIdentityPath(for: asset.originalURL)) {
            setRole(.mosaic, for: asset)
        }
        project.regroupMosaicLightSequences()
        if firstPanelImport && !mosaicAssets.isEmpty && parameters.mosaicAlignment == .manual {
            var updated = parameters
            updated.mosaicAlignment = .auto
            setProcessingParameters(updated)
        }
    }

    public func moveMosaicPanel(_ assetID: PhotonStackAsset.ID, direction: EditOperationMoveDirection) {
        guard canModifyProcessingConfiguration else {
            return
        }
        var orderedIDs = mosaicAssets.map(\.id)
        guard let index = orderedIDs.firstIndex(of: assetID) else {
            return
        }

        let targetIndex: Int
        switch direction {
        case .up:
            targetIndex = index - 1
        case .down:
            targetIndex = index + 1
        }

        guard orderedIDs.indices.contains(targetIndex) else {
            return
        }

        orderedIDs.swapAt(index, targetIndex)
        project.mosaicPanelOrder = orderedIDs
        triggerAutosave()
    }

    public func moveMosaicPanel(_ assetID: PhotonStackAsset.ID, before targetID: PhotonStackAsset.ID) {
        guard canModifyProcessingConfiguration else {
            return
        }
        var orderedIDs = mosaicAssets.map(\.id)
        guard let sourceIndex = orderedIDs.firstIndex(of: assetID),
              let targetIndex = orderedIDs.firstIndex(of: targetID),
              sourceIndex != targetIndex
        else {
            return
        }

        let moved = orderedIDs.remove(at: sourceIndex)
        let adjustedTargetIndex = sourceIndex < targetIndex ? targetIndex - 1 : targetIndex
        orderedIDs.insert(moved, at: adjustedTargetIndex)
        project.mosaicPanelOrder = orderedIDs
        triggerAutosave()
    }

    private func refreshMetadataIfNeeded(for asset: PhotonStackAsset?) {
        guard let asset, asset.metadata == nil else {
            return
        }

        cancelMetadataRefresh()
        let generation = metadataRefreshGeneration
        let projectID = project.id
        let assetID = asset.id
        let assetIdentity = Self.workspaceFileIdentityPath(for: asset.originalURL)
        metadataRefreshTask = Task { @MainActor in
            defer {
                if generation == self.metadataRefreshGeneration {
                    self.metadataRefreshTask = nil
                }
            }
            do {
                let result = try await processingService.inspect(asset)
                try Task.checkCancellation()
                guard generation == metadataRefreshGeneration,
                      project.id == projectID,
                      let currentAsset = project.assets.first(where: { $0.id == assetID }),
                      Self.workspaceFileIdentityPath(for: currentAsset.originalURL) == assetIdentity,
                      let metadata = try? WorkspaceReportDecoder.parseInspectMetadata(result)
                else {
                    return
                }
                project.updateMetadata(for: assetID, metadata: metadata)
                triggerAutosave()
            } catch {
                // Metadata is nice-to-have; keep the import/select flow quiet if ImageIO cannot inspect a file.
            }
        }
    }

    func cancelMetadataRefresh() {
        metadataRefreshGeneration += 1
        metadataRefreshTask?.cancel()
        metadataRefreshTask = nil
    }
}
