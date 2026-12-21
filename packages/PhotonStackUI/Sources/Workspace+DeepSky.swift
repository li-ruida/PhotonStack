import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

extension PhotonStackWorkspaceModel {
    func invalidateDeepSkyPresentation() {
        displayRecipe = nil
        displayRecipePrepared = false
        displaySettings = nil
        displayRecipeMatch = nil
    }

    /// Only for rendering controls. Actions use `deepSkySettings` and generate
    /// a fresh recipe so filesystem changes never authorize stale processing.
    var displayedDeepSkySettings: DeepSkySettings {
        if displaySettings == nil {
            var settings = deepSkySettings
            settings.lastReport = nil
            displaySettings = settings
        }
        var settings = displaySettings ?? DeepSkySettings()
        settings.lastReport = project.deepSkySettings?.lastReport
        return settings
    }

    func deepSkyRecipeMatch(for report: DeepSkyReport) -> DeepSkyRecipeMatch {
        let current = displayedDeepSkyRecipe()
        if let cached = displayRecipeMatch, cached.current == current, cached.previous == report.recipe {
            return cached.value
        }
        let value = DeepSkyRecipeMatch(current: current, previous: report.recipe)
        displayRecipeMatch = (current, report.recipe, value)
        return value
    }

    public var deepSkyWorkingDirectory: URL {
        currentProjectDirectory?.appendingPathComponent("processing", isDirectory: true) ?? previewDirectory
    }

    public func inspectDeepSkyResources(recipe: String, destination: URL) async throws -> DeepSkyResourcePlan {
        try await processingService.preflightDeepSky(recipeText: recipe, destination: destination)
    }

    public var deepSkySettings: DeepSkySettings {
        (project.deepSkySettings ?? DeepSkySettings()).includingCalibrationAssets(project.assets)
    }

    public func loadDeepSkySchema() async {
        guard deepSkySchema == nil else { return }
        scheduleAssetAvailability()
        do { deepSkySchema = try await processingService.deepSkySchema() }
        catch { errorMessage = processingErrorMessage(error) }
    }

    public func setDeepSkyValue(_ value: String, for key: String) {
        guard !isProcessing else { return }
        var settings = deepSkySettings
        if let schema = deepSkySchema {
            settings.setCompatibleValue(value, for: key, schema: schema)
        } else {
            settings.values[key] = value
        }
        project.deepSkySettings = settings
        project.updatedAt = Date()
        triggerAutosave()
    }

    public func setDeepSkyOverride(_ value: String, path: String) {
        updateDeepSkyOverrides([path: value])
    }

    public func configureStarTrailComposition() {
        guard !isProcessing, let schema = deepSkySchema else { return }
        var settings = deepSkySettings
        settings.configureStarTrailComposition(schema: schema)
        project.deepSkySettings = settings
        project.updatedAt = Date()
        triggerAutosave()
    }

    public func updateDeepSkyOverrides(_ changes: [String: String]) {
        guard !isProcessing else { return }
        var settings = deepSkySettings
        let paths = Set(lightAssets.map { PhotonStackProject.assetIdentityPath(for: $0.originalURL) })
        let unusable = Set((settings.lastReport?.frames ?? []).filter { !$0.usable }.map {
            PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: $0.input))
        })
        for (requestedPath, value) in changes where ["auto", "keep", "reject"].contains(value) {
            let path = PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: requestedPath))
            guard paths.contains(path) else { continue }
            guard value != "keep" || !unusable.contains(path) else { continue }
            if requestedPath != path { settings.overrides.removeValue(forKey: requestedPath) }
            if value == "auto" { settings.overrides.removeValue(forKey: path) }
            else { settings.overrides[path] = value }
        }
        project.deepSkySettings = settings
        project.updatedAt = Date()
        triggerAutosave()
    }

    private func reviewValue(_ key: String, initialDefault: String) -> String {
        // Inspection normalizes old recipes, including their legacy Malvar
        // default. A new project may request a preview before loading a schema.
        project.deepSkySettings?.values[key] ?? deepSkySchema?.fields.first { $0.key == key }?.defaultValue ?? initialDefault
    }

    var fitsReviewDecode: FITSReviewDecode {
        let gains = ["decode.cfa-red", "decode.cfa-green", "decode.cfa-blue"].map {
            reviewValue($0, initialDefault: "1")
        }
        return FITSReviewDecode(debayer: reviewValue("decode.debayer", initialDefault: "on"),
                                demosaic: reviewValue("decode.demosaic", initialDefault: "malvar-guarded"),
                                gains: gains.joined(separator: ","))
    }

    func deepSkyReviewDecodeArguments(for input: URL, decode: FITSReviewDecode? = nil) -> [String] {
        switch AssetKind.detect(from: input) {
        case .fits:
            return (decode ?? fitsReviewDecode).arguments
        case .raw:
            // The stack decodes linear sensor values before its display render.
            return [
                "--raw-white-balance", reviewValue("raw.white-balance", initialDefault: "camera"),
                "--raw-temperature", reviewValue("raw.temperature", initialDefault: "6500"),
                "--raw-tint", reviewValue("raw.tint", initialDefault: "0"),
                "--raw-exposure-bias", reviewValue("raw.exposure", initialDefault: "0"),
                "--raw-black-level", reviewValue("raw.black-level", initialDefault: "camera"),
                "--raw-black-value", reviewValue("raw.manual-black", initialDefault: "0"),
                "--raw-demosaic", reviewValue("raw.demosaic", initialDefault: "high"),
                "--raw-linear", "on"
            ]
        default:
            return []
        }
    }

    func deepSkyReviewDecodeKey(for input: URL) -> String {
        deepSkyReviewDecodeArguments(for: input).joined(separator: "|") + SpectralCalibrationDisplayPreview.cacheKey(for: input)
    }

    /// Only resolve unedited scientific products. Hand-developed TIFFs,
    /// user adjustments and layer compositions retain their own appearance.
    var visibleScientificMaster: URL? {
        guard canvasMode == .sourcePreview, let preview = previewURL else { return nil }
        if isShowingMosaicResult, let path = latestMosaicOperation?.parameters["output"] {
            let url = URL(fileURLWithPath: path)
            if AssetKind.detect(from: url) == .fits { return url }
        }
        if let report = project.deepSkySettings?.lastReport, preview.path == report.developed,
           preview.lastPathComponent == "stack-preview.tiff", !report.backgroundMaster.isEmpty,
           FileManager.default.fileExists(atPath: report.backgroundMaster) {
            return URL(fileURLWithPath: report.backgroundMaster)
        }
        return nil
    }

    /// The preview cache, mosaic renderer and display export share a single
    /// decode policy. Existing spectral calibration owns its display transfer.
    @discardableResult
    func makeDeepSkyReviewPreview(input: URL, output: URL, mode: FITSPreviewMode = .neutral,
                                  fullPrecision: Bool = false, decode: FITSReviewDecode? = nil,
                                  trimCoverage: Bool = false, structureVersion: Int? = nil) async throws -> ProcessingCommandResult {
        var arguments: [String]
        let recipe = SpectralCalibrationDisplayPreview.recipe(for: input)
        if mode.requiresSpectralRecipe && recipe == nil {
            throw ProcessingServiceError.invalidArguments(language == .simplifiedChinese
                ? "此步骤需要独立校准的 calibrated.fits 及其完整 SPCC 结果目录。"
                : "This step requires a calibrated.fits file with its own complete SPCC result folder.")
        }
        if recipe != nil && mode == .structure {
            throw ProcessingServiceError.invalidArguments(language == .simplifiedChinese
                ? "此母片已校准。请用「SPCC · 突出主体」来保留校准记录。"
                : "Choose SPCC · Emphasize structure for this calibrated master to retain the calibration record.")
        }
        if let recipe, mode != .spectral && mode != .spectralStructure {
            // Keep existing saved copies on the exact transfer they used.
            guard !trimCoverage else { throw CocoaError(.featureUnsupported) }
            arguments = ["spcc-preview", "--recipe", recipe.path, "--output", output.path, "--full-resolution", "1"]
        } else {
            arguments = ["review-preview", "--input", input.path, "--output", output.path]
                + deepSkyReviewDecodeArguments(for: input, decode: decode)
                + (AssetKind.detect(from: input) == .fits ? ["--fits-preview", mode.rawValue] : [])
                + (fullPrecision || mode == .spectral || mode.emphasizesStructure ? ["--preview-depth", "16"] : [])
                + (trimCoverage ? ["--trim-coverage", "full"] : [])
            // A new request lets the decoder preserve an already rendered
            // FITS. Only a recorded linear structure transfer pins a version.
            if let structureVersion, mode.emphasizesStructure {
                arguments += ["--render-version", String(structureVersion)]
            }
        }
        let result = try await processingService.runCLI(arguments: arguments)
        try Task.checkCancellation()
        return result
    }

    public func resetDeepSkySettings() {
        guard !isProcessing else { return }
        var settings = deepSkySettings
        settings.values = [:]
        project.deepSkySettings = settings
        project.updatedAt = Date()
        triggerAutosave()
    }

    func displayedDeepSkyRecipe() -> String? {
        if displayRecipePrepared { return displayRecipe }
        if let schema = deepSkySchema {
            displayRecipe = try? displayedDeepSkySettings.recipe(schema: schema, inputs: lightAssets.map(\.originalURL))
        }
        displayRecipePrepared = true
        return displayRecipe
    }

    public func deepSkyRecipeText() throws -> String {
        guard let schema = deepSkySchema else { throw DeepSkyRecipeError.unsupportedVersion }
        return try deepSkySettings.recipe(schema: schema, inputs: lightAssets.map(\.originalURL))
    }

    public func exportDeepSkyRecipe(to url: URL) {
        guard !isProcessing else { return }
        do {
            try validateExportDestination(url)
            try deepSkyRecipeText().write(to: url, atomically: true, encoding: .utf8)
        }
        catch { errorMessage = processingErrorMessage(error) }
    }

    public func startImportDeepSkyRecipe(from url: URL) {
        launch { await self.importDeepSkyRecipe(from: url) }
    }

    public func importDeepSkyRecipe(from url: URL) async {
        guard !isProcessing else { return }
        let projectID = project.id
        deepSkyRecipeImportGeneration += 1
        let generation = deepSkyRecipeImportGeneration
        do {
            let parsed = try await processingService.inspectDeepSkyRecipe(url)
            try Task.checkCancellation()
            guard project.id == projectID, deepSkyRecipeImportGeneration == generation else { return }
            guard parsed.version == 1 else { throw DeepSkyRecipeError.unsupportedVersion }
            var settings = DeepSkySettings()
            settings.values = parsed.values
            let overrides = (parsed.values["selection.overrides"] ?? "").split(separator: ",").map(String.init)
            if !overrides.isEmpty {
                guard overrides.count == parsed.inputs.count else { throw DeepSkyRecipeError.invalidReport }
                for (path, override) in zip(parsed.inputs, overrides) {
                    settings.overrides[PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: path))] = override
                }
            }
            // An imported recipe describes its own exact input sequence. Avoid
            // silently mixing those inputs with a different open project's lights.
            let current = lightAssets.map { PhotonStackProject.assetIdentityPath(for: $0.originalURL) }
            let imported = parsed.inputs.map { PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: $0)) }
            if !imported.isEmpty, current != imported {
                guard current.isEmpty else {
                    throw EditGraphReplayError(message: "参数文件中的亮场顺序与当前项目不同。请在空项目中导入，以保留参考帧和权重的对应关系。")
                }
                project.addAssets(from: parsed.inputs.map { URL(fileURLWithPath: $0) }, role: .light)
            }
            if current == imported { settings.lastReport = deepSkySettings.lastReport }
            project.deepSkySettings = settings
            project.updatedAt = Date()
            triggerAutosave()
        } catch is CancellationError {
        } catch {
            guard project.id == projectID, deepSkyRecipeImportGeneration == generation, !Task.isCancelled else { return }
            errorMessage = processingErrorMessage(error)
        }
    }

    private var latestDeepSkyResult: (operation: UUID, url: URL)? {
        guard let operation = project.editGraph.operations.last(where: {
            $0.isEnabled && $0.parameters["mode"] == "deepSkyRecipe"
        }), let path = operation.parameters["output"], !path.isEmpty,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return (operation.id, URL(fileURLWithPath: path))
    }

    public var latestDeepSkyResultURL: URL? { latestDeepSkyResult?.url }

    public func showLatestDeepSkyResult() {
        guard canModifyProcessingConfiguration, let result = latestDeepSkyResult else { return }
        history.beginBrowsing(from: currentPreviewHistoryState())
        rememberCurrentResult()
        // Navigation supersedes a background RAW preview without interrupting
        // an actual processing job or letting the late preview replace the result.
        cancelRawPreviewUpdate()
        activeLayerID = nil
        setPreview(result.url, trackHistory: false, operationID: result.operation, canvasMode: .sourcePreview)
        errorMessage = nil
        synchronizeAdjustmentTarget()
        triggerAutosave()
    }

    public var isShowingLatestDeepSkyResult: Bool {
        guard canvasMode == .sourcePreview,
              let currentInputURL, let result = latestDeepSkyResultURL else { return false }
        return Self.urlsReferenceSameFile(currentInputURL, result)
    }

    public var isShowingSelectedOriginal: Bool {
        guard canvasMode == .sourcePreview,
              let currentInputURL, let selectedAsset else { return false }
        return Self.urlsReferenceSameFile(currentInputURL, selectedAsset.originalURL)
    }

    public func showSelectedOriginal() {
        guard canModifyProcessingConfiguration, let selectedAsset,
              !rejectMissingAsset(in: [selectedAsset]) else { return }
        history.beginBrowsing(from: currentPreviewHistoryState())
        rememberCurrentResult()
        cancelRawPreviewUpdate()
        activeLayerID = nil
        setPreview(selectedAsset.originalURL, trackHistory: false, canvasMode: .sourcePreview)
        errorMessage = nil
        synchronizeAdjustmentTarget()
        triggerAutosave()
    }

    public var canRefinishDeepSkyMaster: Bool {
        guard canModifyWorkspaceProducts, let previous = project.deepSkySettings?.lastReport,
              previous.success, !previous.analysisOnly, !previous.master.isEmpty,
              FileManager.default.fileExists(atPath: previous.master) else { return false }
        return canReuseDeepSkyNoise(previous) && deepSkyRecipeMatch(for: previous).stack
    }

    private func canReuseDeepSkyNoise(_ previous: DeepSkyReport) -> Bool {
        project.deepSkySettings?.values["denoise.noise-model"] != "independent-luminance" ||
            (previous.noiseReferencePaths.count == 3 && previous.noiseReferencePaths.allSatisfy { FileManager.default.fileExists(atPath: $0) })
    }

    public func startRefinishDeepSkyMaster() {
        launch { await self.refinishDeepSkyMaster() }
    }

    public func refinishDeepSkyMaster() async {
        // launch() marks a foreground task pending, so test recipe validity here
        // independently of the UI's idle-only availability check.
        guard let previous = deepSkySettings.lastReport, previous.success, !previous.analysisOnly,
              canReuseDeepSkyNoise(previous),
              DeepSkyReview.sameStackRecipe(try? deepSkyRecipeText(), previous.recipe),
              FileManager.default.fileExists(atPath: previous.master) else { return }
        await runJob(title: "Deep Sky Background & Denoise", kind: .stack) {
            let root = self.currentProjectDirectory?.appendingPathComponent("processing", isDirectory: true) ?? self.previewDirectory
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let directory = root.appendingPathComponent("deep-sky-finish-\(UUID().uuidString)")
            let recipeURL = root.appendingPathComponent("recipe-\(UUID().uuidString).txt")
            let recipe = try self.deepSkyRecipeText()
            try recipe.write(to: recipeURL, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: recipeURL) }
            let report = try await self.workerControls.run {
                try await self.processingService.finishDeepSky(recipe: recipeURL,
                    master: URL(fileURLWithPath: previous.master), outputDirectory: directory, previous: previous,
                    buildIdentity: self.cacheBuildIdentity)
            }
            try Task.checkCancellation()
            var settings = self.deepSkySettings; settings.lastReport = report
            self.project.deepSkySettings = settings
            self.project.appendArtifact(ProcessingArtifact(kind: .stackMaster, name: "Deep Sky Reprocessed Background",
                operationKind: .stack, outputDirectory: directory,
                outputURLs: ([report.backgroundMaster] + report.noiseReferencePaths + report.drizzlePaths + report.monoPaths).map { URL(fileURLWithPath: $0) }, parameters: ["recipe": recipe],
                metrics: ["frames": String(report.selectedCount)]))
            let output = URL(fileURLWithPath: report.developed)
            try await self.commitPreviewAfterHistogramRefresh(output)
            // A replay may rebuild the full recipe if the cached result is gone.
            // This keeps saved project export independent of a hidden temp master.
            self.recordOperation(.stack, parameters: ["mode": "deepSkyRecipe", "recipe": report.recipe,
                "report": directory.appendingPathComponent("app-report.json").path,
                "sourceMaster": previous.master, "masterReused": "true"], outputURL: output, promoteToLayer: true)
            self.project.updatedAt = Date(); self.triggerAutosave()
            return "Updated background, denoising and development from \(previous.master)"
        }
    }

    public func startDeepSkyWorkflow(analyzeOnly: Bool) {
        launch { await self.runDeepSkyWorkflow(analyzeOnly: analyzeOnly) }
    }

    public func runDeepSkyWorkflow(analyzeOnly: Bool) async {
        let count = lightAssets.count, limit = DeepSkyLightLimit.current
        guard count <= limit else {
            errorMessage = DeepSkyLightLimit.message(count: count, limit: limit, chinese: language == .simplifiedChinese)
            return
        }
        guard !rejectMissingAsset(in: lightAssets) else { return }
        await runJob(title: analyzeOnly ? "Deep Sky Frame Assessment" : "Deep Sky Recipe", kind: .stack) {
            let jobID = self.activeProgressJobID
            try await self.calibrationLibrary.verifyStackProject(self.project)
            if self.deepSkySchema == nil { self.deepSkySchema = try await self.processingService.deepSkySchema() }
            let recipe = try self.deepSkyRecipeText()
            let root = self.currentProjectDirectory?.appendingPathComponent("processing", isDirectory: true) ?? self.previewDirectory
            let run = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe, backend: self.computeBackend,
                previous: self.deepSkySettings.lastReport?.analysisCache)
            try Task.checkCancellation()
            guard self.activeProgressJobID == jobID else { throw CancellationError() }
            let directory = run.output
            let recipeURL = root.appendingPathComponent("recipe-\(UUID().uuidString).txt")
            try recipe.write(to: recipeURL, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: recipeURL) }
            let report: DeepSkyReport
            do {
                report = try await self.workerControls.run {
                    try await self.processingService.deepSky(
                        recipe: recipeURL,
                        outputDirectory: directory,
                        analyzeOnly: analyzeOnly,
                        analysisWorkers: self.analysisWorkerCount,
                        stackWorkers: self.stackWorkerCount,
                        computeBackend: self.computeBackend,
                        buildIdentity: self.cacheBuildIdentity,
                        analysisCache: run.candidate
                    )
                }
            } catch {
                try Task.checkCancellation()
                guard self.activeProgressJobID == jobID else { throw CancellationError() }
                // Even selection safeguards return a reviewable report. Never
                // interpret process failure as a successful stack.
                if let data = try? Data(contentsOf: directory.appendingPathComponent("report.json")),
                   let partial = try? JSONDecoder().decode(DeepSkyReport.self, from: data),
                   (try? partial.validate()) != nil {
                    var settings = self.deepSkySettings
                    settings.lastReport = partial
                    self.project.deepSkySettings = settings
                    self.triggerAutosave()
                    if partial.errorCode == "SelectionNeedsReview" {
                        let rejected = partial.frames.filter { $0.errorCode == "RegistrationRejected" }.count
                        let minimum = DeepSkyReview.minimumKept(settings: settings, count: partial.inputCount)
                        let detail = self.language == .simplifiedChinese
                            ? "保留 \(partial.selectedCount)/\(partial.inputCount) 张，至少需要 \(minimum) 张。" +
                                (rejected > 0 ? "\(rejected) 张配准失败，请检查配准模型和参考帧。" : "请复查排除原因和手动标记。")
                            : "Kept \(partial.selectedCount)/\(partial.inputCount) frames, minimum \(minimum). " +
                                (rejected > 0 ? "Registration failed for \(rejected) frames. Check alignment and reference frame." : "Review exclusions and manual decisions.")
                        throw ProcessingServiceError.invalidArguments(detail)
                    }
                }
                throw error
            }
            try Task.checkCancellation()
            guard self.activeProgressJobID == jobID else { throw CancellationError() }
            var settings = self.deepSkySettings
            settings.lastReport = report
            self.lastPerformance = report.performance
            self.project.deepSkySettings = settings
            if !analyzeOnly {
                let output = URL(fileURLWithPath: report.developed)
                let masters = ([report.master, report.backgroundMaster, report.rejectionLow, report.rejectionHigh] + report.noiseReferencePaths + report.drizzlePaths + report.monoPaths)
                    .filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) }
                self.project.appendArtifact(ProcessingArtifact(
                    kind: .stackMaster, name: "Deep Sky Linear Masters", operationKind: .stack,
                    outputDirectory: directory, outputURLs: masters,
                    parameters: ["recipe": report.recipe], metrics: ["frames": String(report.selectedCount)]))
                try await self.commitPreviewAfterHistogramRefresh(output)
                var recorded = ["mode": "deepSkyRecipe", "recipe": report.recipe,
                    "report": directory.appendingPathComponent("app-report.json").path,
                    "calibrationLightIDs": self.lightAssets.map(\.id.uuidString).joined(separator: ","),
                    "calibrationDarkIDs": self.darkAssets.map(\.id.uuidString).joined(separator: ","),
                    "calibrationBiasIDs": self.biasAssets.map(\.id.uuidString).joined(separator: ","),
                    "calibrationFlatIDs": self.flatAssets.map(\.id.uuidString).joined(separator: ",")]
                for (index, frame) in report.frames.enumerated() { recorded["inputPath.\(index)"] = frame.input }
                self.recordOperation(.stack, parameters: recorded, outputURL: output, promoteToLayer: true)
            }
            self.project.updatedAt = Date()
            self.triggerAutosave()
            return "Deep sky: \(report.selectedCount)/\(report.inputCount) frames. Report: \(directory.appendingPathComponent("report.json").path)"
        }
    }
}
