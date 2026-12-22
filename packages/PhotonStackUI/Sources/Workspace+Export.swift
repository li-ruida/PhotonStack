import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import AppKit
import CoreImage
import ImageIO
import SwiftUI

// A single save panel owns this decision. Never persist clipping consent
// in project preferences, or reuse it after changing the source or encoding.
struct FITSExportChoice {
    let source: URL
    let format: WorkspaceExportFormat
    let options: ExportOptions
    let copyOriginal: Bool
    let approvedSHA: String?

    func matches(_ plan: WorkspaceFITSExport?, output: URL, requested: ExportOptions) -> Bool {
        guard let plan, plan.source == source, !plan.mode.requiresSpectralRecipe,
              requested == options, AssetKind.detect(from: output) == AssetKind.detect(
                from: URL(fileURLWithPath: "export." + format.filenameExtension)) else { return false }
        return copyOriginal ? format == .fits && approvedSHA == nil : format != .fits && !plan.isMaster && plan.transfer == .scientific
    }
}

struct WorkspaceExportRequest {
    static let reuseKey = "PhotonStack.reuseExportDirectory"
    static let directoryKey = "PhotonStack.lastExportDirectory"

    let selections: [WorkspaceExportSelection]
    let preferredDirectory: URL?

    var writableDirectory: URL? {
        guard let directory = preferredDirectory, directory.isFileURL else { return nil }
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, manager.isWritableFile(atPath: directory.path),
              manager.isExecutableFile(atPath: directory.path) else { return nil }
        return directory
    }
}

struct WorkspaceExportSelection {
    let format: WorkspaceExportFormat
    let choice: FITSExportChoice?
}

struct WorkspaceExportTarget {
    let output: URL
    let choice: FITSExportChoice?
    // Only a save panel can authorize replacing a specific file.
    var automaticallyNamed = false
}

private struct PreparedImageExport {
    let target: WorkspaceExportTarget
    let plan: WorkspaceFITSExport?
    let spectralRecipe: URL?
    let options: ExportOptions
}

private final class ExportInputs {
    var reconstructed: URL?
    var review: URL?
    var temporaryReview: URL?
}

private struct ExportFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension PhotonStackWorkspaceModel {
    /// Use the image being exported, even if a different frame is selected in
    /// the sidebar or the canvas is showing a temporary full-size render.
    func exportBaseName(for format: WorkspaceExportFormat) -> String {
        let layer = canvasMode == .layerComposite ? visiblePreviewLayers.last : nil
        let input = layer?.inputURL ?? currentInputURL
        func single(_ url: URL) -> String {
            let stem = url.deletingPathExtension().lastPathComponent
            return AssetKind.detect(from: url).rawValue == format.rawValue ? stem + "-export" : stem
        }
        if let input {
            if selectedAsset?.originalURL == input || selectedAsset?.mosaicFolder?.frames.contains(input) == true {
                return single(input)
            }
            if let item = batchQueue.last(where: { $0.outputURL == input }) {
                return single(item.inputURL)
            }
        }

        let plan = canvasMode == .layerComposite
            ? editGraphReplayPlan(targetURL: input, finalOperationIsEligible: isFullResolutionExportOperation)
            : fullResolutionExportReplayPlan()
        let source = plan?.input ?? input
        let product = plan?.operations.last { $0.isEnabled && ($0.kind == .stack || $0.kind == .mosaic) }
            ?? project.editGraph.operations.last {
                guard let source, $0.isEnabled, $0.kind == .stack || $0.kind == .mosaic else { return false }
                return $0.parameters["output"] == source.path || $0.parameters["previewOutput"] == source.path
            }
        if product?.kind == .mosaic || isShowingMosaicPreview {
            let first = product?.parameters["panelIDs"]?.split(separator: ",").first
            let panel = first.flatMap { UUID(uuidString: String($0)) }.flatMap { asset(withID: $0) } ?? mosaicAssets.first
            if let panel {
                let stem = panel.mosaicFolder?.directory.lastPathComponent ?? panel.originalURL.deletingPathExtension().lastPathComponent
                return stem + "-mosaic"
            }
        }
        if let reference = stackExportReference(product: product, source: source, input: input) {
            return reference.deletingPathExtension().lastPathComponent + "-stack"
        }
        if let source, project.assets.contains(where: { $0.originalURL == source }) { return single(source) }
        if let id = layer?.parameters["assetID"].flatMap(UUID.init(uuidString:)), let asset = asset(withID: id) {
            return single(asset.originalURL)
        }
        return selectedAsset.map { single($0.originalURL) } ?? "photonstack-export"
    }

    private func stackExportReference(product: EditOperation?, source: URL?, input: URL?) -> URL? {
        // A later analysis can replace the report while an earlier result is still on screen.
        if let report = project.deepSkySettings?.lastReport, report.success, !report.analysisOnly {
            let paths = [report.developed, report.backgroundMaster, report.master]
            let matches = paths.contains { path in
                !path.isEmpty && (path == source?.path || path == input?.path || path == product?.parameters["output"])
            }
            if matches, let frame = report.frames.first(where: \.reference)
                ?? report.frames.first(where: { $0.index == report.referenceIndex }), !frame.input.isEmpty {
                return URL(fileURLWithPath: frame.input)
            }
        }
        guard let product, product.kind == .stack else { return nil }
        if let artifact = product.parameters["sourceArtifactID"].flatMap(UUID.init(uuidString:)),
           let sequence = project.artifacts.first(where: { $0.id == artifact }),
           let id = sequence.parameters["referenceID"].flatMap(UUID.init(uuidString:)) {
            return asset(withID: id)?.originalURL
        }
        // The standard alignment workflow registers against the middle light.
        if let ids = product.parameters["calibrationLightIDs"]?.split(separator: ","), !ids.isEmpty {
            let index = product.parameters["alignment"] == "none" ? 0 : ids.count / 2
            if let id = UUID(uuidString: String(ids[index])), let light = asset(withID: id) { return light.originalURL }
        }
        return lightAssets.first?.originalURL
    }

    public func exportCurrentImage(to output: URL) async {
        let choice = pendingFITSExportChoice
        pendingFITSExportChoice = nil
        await exportImages([WorkspaceExportTarget(output: output, choice: choice)])
    }

    func exportImages(_ targets: [WorkspaceExportTarget]) async {
        guard let first = targets.first, validateExportVersion() else { return }
        guard editGraphNeedsReplay == false else {
            errorMessage = localized(.editGraphNeedsReplay)
            return
        }
        guard hasAmbiguousEditGraphProvenance == false else {
            errorMessage = localized(.editGraphAmbiguousProvenance)
            return
        }
        if let missingAsset = verifiedExportBlockingAsset {
            errorMessage = "\(localized(.missingAssetExportError)): \(missingAsset.displayName)"
            return
        }
        if let missingWorkspaceSource = exportBlockingWorkspaceSourceName {
            errorMessage = "\(localized(.missingWorkspaceSourceError)): \(missingWorkspaceSource)"
            return
        }
        guard exportCanvasInputsAvailable else {
            errorMessage = localized(.missingWorkspaceSourceError)
            return
        }

        var items: [PreparedImageExport] = []
        for target in targets {
            guard let item = prepareExport(target) else { return }
            items.append(item)
        }
        let useFolder = items.count > 1 || first.automaticallyNamed
        let directory = first.output.deletingLastPathComponent()
        let jobItems = items
        await runProcessingJob(title: "Export Image", kind: .export, outputURL: useFolder ? directory : first.output) {
            let inputs = ExportInputs()
            defer {
                if let review = inputs.temporaryReview { try? FileManager.default.removeItem(at: review) }
                self.clearReplayTemporaryDirectories()
            }
            self.updateProgress(0, message: self.language == .simplifiedChinese ? "检查导出位置…" : "Checking export destination…")
            if !useFolder {
                return try await self.writeImage(jobItems[0], to: first.output, inputs: inputs, multiple: false, progress: 0)
            }
            return try await self.writeImagesInFolder(jobItems, in: directory, inputs: inputs)
        }
    }

    private func prepareExport(_ target: WorkspaceExportTarget) -> PreparedImageExport? {
        let output = target.output
        let choice = target.choice
        let taskRequestedExportOptions = exportOptions
        let plan = fitsExportPlan(outputIsFITS: AssetKind.detect(from: output) == .fits)
        if let choice, !choice.matches(plan, output: output, requested: taskRequestedExportOptions) {
            errorMessage = language == .simplifiedChinese
                ? "来源、导出格式或设置已更改。请重新打开导出面板。"
                : "The source, format or settings changed. Reopen the export sheet."
            return nil
        }
        let mode = plan?.mode ?? fitsMode
        let spectralRecipe = mode.requiresSpectralRecipe ? plan.flatMap {
            SpectralCalibrationDisplayPreview.recipe(for: $0.source)
        } : nil
        // A missing or replaced package must not silently turn an already
        // displayed SPCC master into an ordinary, white-balanced conversion.
        if let plan {
            let displayed = canvas.displayedFITSReview.flatMap { $0.input == plan.source.path ? $0 : nil }
            if mode.requiresSpectralRecipe || displayed?.mode.requiresSpectralRecipe == true {
                guard spectralRecipe != nil,
                      displayed?.sameSource(as: canvas.reviews.key(plan.source.path, model: self, mode: mode)) != false else {
                    errorMessage = language == .simplifiedChinese
                        ? "SPCC 校准结果已更改或缺少文件。请重新打开完整的校准结果，再导出。"
                        : "The SPCC result changed or is incomplete. Reopen the complete calibration before exporting."
                    return nil
                }
            }
        }
        let taskExportOptions = Self.effectiveExportOptions(taskRequestedExportOptions, for: output,
                                                           values: choice?.copyOriginal == true ? .scientific : plan?.effectiveValues)
        return PreparedImageExport(target: target, plan: plan, spectralRecipe: spectralRecipe, options: taskExportOptions)
    }

    private func writeImagesInFolder(_ items: [PreparedImageExport], in directory: URL,
                                     inputs: ExportInputs) async throws -> ProcessingCommandResult {
        let manager = FileManager.default
        let staging = directory.appendingPathComponent(".photonstack-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        let chinese = language == .simplifiedChinese
        var files: [(staged: URL, destination: URL)] = []
        var published: [URL] = []
        var current = ""
        do {
            for (index, item) in items.enumerated() {
                try Task.checkCancellation()
                let requested = item.target.output
                current = requested.lastPathComponent
                let output = Self.availableOutput(requested)
                try await validateExportDestinationInBackground(output, additionalSource: item.plan?.source)
                let staged = staging.appendingPathComponent(current)
                let progress = Double(index) / Double(items.count)
                let scope = ProcessingProgressScope(lowerBound: progress, upperBound: Double(index + 1) / Double(items.count))
                _ = try await ProcessingProgressContext.$progressScope.withValue(scope) {
                    try await self.writeImage(item, to: staged, inputs: inputs, multiple: true, progress: progress)
                }
                files.append((staged, output))
            }
            // Publish only after all encoders finish. A name claimed while
            // encoding must not replace another file, including a new original.
            try Task.checkCancellation()
            for file in files {
                current = file.destination.lastPathComponent
                try manager.moveItem(at: file.staged, to: file.destination)
                published.append(file.destination)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let saved = published.map(\.lastPathComponent).joined(separator: ", ")
            let detail = published.isEmpty ? "" : (chinese ? "\n已保存 \(saved)" : "\nSaved \(saved)")
            let reason = processingErrorMessage(error)
            throw ExportFailure(message: (chinese ? "导出 \(current) 失败。\(reason)" : "Failed to export \(current). \(reason)") + detail)
        }
        if let activeProgressJobID {
            lastFolderExport = (activeProgressJobID, published)
        }
        let summary = (chinese ? "已导出 \(published.count) 个文件" : "Exported \(published.count) files")
            + "\n" + directory.path + "\n" + published.map(\.lastPathComponent).joined(separator: "\n")
        return ProcessingCommandResult(command: [], exitCode: 0, standardOutput: summary, standardError: "")
    }

    private static func availableOutput(_ requested: URL) -> URL {
        var output = requested
        var index = 2
        while FileManager.default.fileExists(atPath: output.path) {
            let stem = requested.deletingPathExtension().lastPathComponent
            output = requested.deletingLastPathComponent()
                .appendingPathComponent("\(stem)-\(index).\(requested.pathExtension)")
            index += 1
        }
        return output
    }

    private func writeImage(_ item: PreparedImageExport, to output: URL, inputs: ExportInputs,
                            multiple: Bool, progress: Double) async throws -> ProcessingCommandResult {
        let choice = item.target.choice
        let plan = item.plan
        let spectralRecipe = item.spectralRecipe
        let taskExportOptions = item.options
        let taskRawOptions = parameters.rawProcessingOptions
        try await validateExportDestinationInBackground(output)
        let replacingImage = FileManager.default.fileExists(atPath: output.path)
        let prefix = multiple ? output.pathExtension.uppercased() + " · " : ""
        updateProgress(progress, message: prefix + (language == .simplifiedChinese ? "准备全分辨率图像…" : "Preparing full-resolution image…"))
        let input: URL?
        var renderReport: ProcessingCommandResult?
        var copyReport: ProcessingCommandResult?
        if let plan {
            switch plan.transfer {
            case .scientific, .normalized:
                input = plan.source
                if spectralRecipe != nil || choice?.copyOriginal == true {
                    // A saved calibration must always verify its complete
                    // package. Byte copy is only offered for ordinary FITS.
                    try await self.validateExportDestinationInBackground(output, additionalSource: plan.source)
                    let destination = replacingImage
                        ? output.deletingLastPathComponent().appendingPathComponent(".\(UUID()).fits") : output
                    if let spectralRecipe {
                        renderReport = try await self.processingService.runCLI(arguments: [
                            "spcc-export", "--recipe", spectralRecipe.path, "--output", destination.path
                        ])
                    } else {
                        copyReport = try await self.processingService.copyOriginalFITS(input: plan.source, output: destination)
                    }
                    if replacingImage {
                        defer { try? FileManager.default.removeItem(at: destination) }
                        try await self.validateExportDestinationInBackground(output, additionalSource: plan.source)
                        try Task.checkCancellation()
                        _ = try FileManager.default.replaceItemAt(output, withItemAt: destination)
                    }
                }
            case .review(let reviewMode):
                // review-preview already emits a full-resolution sRGB TIFF.
                // For a new matching file use its atomic, create-only
                // transaction. Never clean the published file as a proxy.
                if let review = inputs.review {
                    input = review
                    break
                }
                let display: URL
                if Self.canWriteReviewDirectly(source: plan.source, output: output, options: taskExportOptions) {
                    try await validateExportDestinationInBackground(output, additionalSource: plan.source)
                    display = output
                } else {
                    display = makePreviewOutput(prefix: "export-scientific", extension: "tiff")
                    try FileManager.default.createDirectory(at: display.deletingLastPathComponent(), withIntermediateDirectories: true)
                    inputs.temporaryReview = display
                }
                let report = try await makeDeepSkyReviewPreview(
                    input: plan.source, output: display, mode: reviewMode, fullPrecision: true)
                if display == output { renderReport = report }
                inputs.review = display
                input = display
            }
        } else if let reconstructed = inputs.reconstructed {
            input = reconstructed
        } else {
            if canReplayFullResolutionForExport {
                input = try await replayEditGraphForExport()
            } else {
                input = try await exportInputURL()
            }
            inputs.reconstructed = input
        }
        guard let input else {
            throw LayerStackPreviewError.noVisibleLayers
        }
        let result: ProcessingCommandResult
        if let copyReport {
            result = copyReport
        } else if let renderReport {
            result = renderReport
        } else {
            try await self.validateExportDestinationInBackground(output, additionalSource: plan?.source ?? input)
            updateProgress(progress, message: prefix + (language == .simplifiedChinese ? "写出图像…" : "Writing image…"))
            if let sha = choice?.approvedSHA {
                result = try await self.processingService.convertConfirmedFITS(
                    input: input, output: output, options: taskExportOptions, approvedSHA: sha)
            } else {
                result = try await self.processingService.convert(
                    input: input, output: output, options: taskExportOptions, rawOptions: taskRawOptions)
            }
        }
        try Task.checkCancellation()
        return result
    }

    static func canWriteReviewDirectly(source: URL, output: URL, options: ExportOptions) -> Bool {
        // Both renderers can publish new full-resolution sRGB TIFFs directly.
        (output.pathExtension == "tiff" || output.pathExtension == "tif")
            && options.bitDepth == .sixteen && options.colorSpace == .srgb
            && options.fitsValueMode == .display && AssetKind.detect(from: source) == .fits
            && !FileManager.default.fileExists(atPath: output.path)
    }

    func validateExportDestination(_ output: URL, additionalSource: URL? = nil) throws {
        let sources = try exportDestinationSources(additionalSource: additionalSource)
        try WorkspaceExportProtection.validate(output, sources: sources, managedPreviewDirectory: previewDirectory)
    }

    private func validateExportDestinationInBackground(_ output: URL, additionalSource: URL? = nil) async throws {
        // Snapshot value state on the main actor; resolve aliases/inodes off it.
        // Recreate the snapshot at each write boundary to retain source guards.
        let sources = try exportDestinationSources(additionalSource: additionalSource)
        try await WorkspaceExportProtection.validateInBackground(
            output, sources: sources, managedPreviewDirectory: previewDirectory)
    }

    private func exportDestinationSources(additionalSource: URL?) throws -> [URL] {
        var paths = previewCacheProtectedPaths(resolvingAliases: false)
        var recipes: Set<String> = []
        if let currentProjectDirectory {
            paths.insert(currentProjectDirectory.appendingPathComponent(ProjectRepository.projectFileName).path)
            paths.insert(currentProjectDirectory.appendingPathComponent(ProjectRepository.databaseName).path)
        }
        func addSourcePath(_ path: String) {
            if path.hasPrefix("/") { paths.insert(path) }
            else {
                // Engine recipes resolve relative inputs from the recipe's
                // working directory, including export replay's temporary recipe.
                paths.insert(deepSkyWorkingDirectory.appendingPathComponent(path).standardizedFileURL.path)
                paths.insert(previewDirectory.appendingPathComponent(path).standardizedFileURL.path)
            }
        }
        func addRecipe(_ recipe: String?) throws {
            guard let recipe, recipe.hasPrefix("PHOTONSTACK_DEEP_SKY_RECIPE "),
                  recipes.insert(recipe).inserted else { return }
            for path in try DeepSkyResultReuse.sourcePaths(inRecipe: recipe) { addSourcePath(path) }
        }
        if let settings = project.deepSkySettings {
            for path in try DeepSkyResultReuse.calibrationSourcePaths(values: settings.values) { addSourcePath(path) }
            try addRecipe(settings.lastReport?.recipe)
        }
        for graph in [project.editGraph] + history.previews.map(\.editGraph) + (history.undoStack + history.redoStack).map(\.editGraph) {
            for operation in graph.operations { try addRecipe(operation.parameters["recipe"]) }
        }
        if let additionalSource { paths.insert(additionalSource.path) }
        return paths.map { URL(fileURLWithPath: $0) }
    }

    public func exportProductManifest(to output: URL) async {
        await runLocalJob(title: "Export Product Manifest", kind: .export) {
            try self.validateExportDestination(output)
            let markdown = self.productManifestMarkdown()
            let directory = output.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try markdown.write(to: output, atomically: true, encoding: .utf8)
            return "Exported product manifest: \(output.path)"
        }
    }

    private static func effectiveExportOptions(_ options: ExportOptions, for output: URL, values: FITSValueMode?) -> ExportOptions {
        let imageExtension = output.pathExtension.lowercased()
        let bitDepth: ExportBitDepth
        switch imageExtension {
        case "jpg", "jpeg", "heic", "heif", "hif":
            bitDepth = .eight
        case "tif", "tiff":
            bitDepth = options.bitDepth == .automatic ? .sixteen : options.bitDepth
        case "png":
            bitDepth = options.bitDepth == .automatic ? .eight : options.bitDepth
        default:
            bitDepth = options.bitDepth
        }
        return ExportOptions(
            bitDepth: bitDepth,
            colorSpace: options.colorSpace,
            fitsValueMode: values ?? options.fitsValueMode,
            jpegQuality: options.jpegQuality
        )
    }

    func defaultProductManifestURL() -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        let fileName = "PhotonStack-Product-Manifest-\(formatter.string(from: Date())).md"
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    func layerStackSignature(_ layers: [ProcessingLayer]) -> String {
        layers
            .map { layer in
                [
                    layer.id.uuidString,
                    layer.name,
                    layer.inputURL?.path ?? "",
                    String(layer.isVisible),
                    String(format: "%.4f", layer.opacity),
                    layer.blendMode.rawValue,
                    layer.maskArtifactID?.uuidString ?? "",
                    layer.maskArtifactID.flatMap { maskID in
                        project.artifacts.first(where: { $0.id == maskID })?.previewURL?.path
                    } ?? "",
                    layer.parameters["maskInverted"] ?? "false",
                    layer.parameters["maskDensity"] ?? "1",
                    layer.parameters["maskFeatherFraction"] ?? "0",
                ].joined(separator: ":")
            }
            .joined(separator: "|")
    }

    /// The preview's file extension alone is insufficient. A stack displayed
    /// as a PNG may replay into a linear FITS, while a composite is a PNG.
    var exportMayReadFITS: Bool {
        func preservesFITS(_ inputIsFITS: Bool, operation: EditOperation) -> Bool {
            switch operation.kind {
            case .rawDecode: return rawOptionsParameter(in: operation).linearOutput
            case .stack: return operation.parameters["mode"] != "deepSkyRecipe"
            case .drizzle, .register, .mosaic: return true
            case .background, .normalize, .crop, .artifactRemove, .meteorRestore, .preview: return inputIsFITS
            default: return false
            }
        }
        if canReplayFullResolutionForExport, let replay = fullResolutionExportReplayPlan() {
            return replay.operations.reduce(AssetKind.detect(from: replay.input) == .fits, preservesFITS)
        }
        if canvasMode != .sourcePreview, !visiblePreviewLayers.isEmpty {
            guard visiblePreviewLayers.count == 1, let layer = visiblePreviewLayers.first,
                  layer.maskArtifactID == nil, layer.blendMode == .normal, layer.opacity >= 0.999 else { return false }
            if let operation = editOperation(for: layer) {
                return preservesFITS(true, operation: operation)
            }
            if let id = layer.parameters["assetID"].flatMap(UUID.init(uuidString:)),
               let asset = project.assets.first(where: { $0.id == id }) {
                return asset.kind == .fits || (asset.kind == .raw && (persistedRawOptions(for: asset) ?? parameters.rawProcessingOptions).linearOutput)
            }
            return (layer.inputURL ?? selectedAsset?.originalURL).map { AssetKind.detect(from: $0) == .fits } ?? false
        }
        return currentInputURL.map { AssetKind.detect(from: $0) == .fits } ?? false
    }

    var canReplayFullResolutionForExport: Bool {
        guard fullResolutionExportReplayPlan() != nil
        else {
            return false
        }

        if canvasMode == .sourcePreview {
            return true
        }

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

    func isFullResolutionExportOperation(_ operation: EditOperation) -> Bool {
        switch operation.kind {
        case .rawDecode, .background, .normalize, .stack, .drizzle, .mosaic, .crop, .register,
             .stretch, .curves, .photoAdjust, .localContrast, .denoise, .sharpen, .deconvolve,
             .colorNeutralize, .colorSaturate, .starReduce, .comaReduce, .cloudRemove:
            return true
        case .artifactRemove:
            return operation.parameters["mode"] != "cleanSequence"
        case .meteorRestore:
            return operation.parameters["mode"] != "extract"
        case .inspect, .preview, .calibrate, .histogram, .starDetect, .starMask,
             .artifactDetect, .cloudDetect, .export:
            return false
        }
    }

    private func replayEditGraphForExport() async throws -> URL? {
        guard let replayPlan = fullResolutionExportReplayPlan() else {
            return nil
        }

        try FileManager.default.createDirectory(at: previewDirectory, withIntermediateDirectories: true)
        clearReplayTemporaryDirectories()
        replayStackSourceInputs = nil
        replayRegisteredSequence = nil
        replayNeedsMeteorSequenceSources = replayPlan.operations.contains(where: isMeteorSequenceRestore)
        defer {
            replayStackSourceInputs = nil
            replayRegisteredSequence = nil
            replayNeedsMeteorSequenceSources = false
        }
        var input = replayPlan.input
        for operation in replayPlan.operations {
            try Task.checkCancellation()
            input = try await applyReplayOperation(
                operation,
                input: input,
                mode: .fullResolutionExport,
                fingerprint: replayPlan.fingerprints[operation.id]
            )
        }
        return input
    }

    func fullResolutionExportReplayPlan() -> EditGraphReplayPlan? {
        if let previewOperationID,
           let plan = editGraphReplayPlan(
               finalOperationID: previewOperationID,
               finalOperationIsEligible: isFullResolutionExportOperation
           ) {
            return plan
        }
        guard let previewURL else {
            return nil
        }
        return editGraphReplayPlan(
            targetURL: previewURL,
            finalOperationIsEligible: isFullResolutionExportOperation
        )
    }

    private func exportInputURL() async throws -> URL? {
        if canvasMode == .sourcePreview {
            return currentInputURL
        }

        let visibleLayers = visiblePreviewLayers
        guard visibleLayers.isEmpty == false else {
            if let sourceLayer = emptyLayerStackSourceLayer {
                let replayContext = FullResolutionLayerReplayContext()
                let sourceURL = try await fullResolutionInput(for: sourceLayer, context: replayContext)
                let compositingURL = try await fullResolutionCompositingInput(
                    sourceURL,
                    context: replayContext
                )
                let output = makePreviewOutput(prefix: "export-layer-stack-empty", extension: "png")
                try await Task.detached(priority: .userInitiated) {
                    try LayerRenderer.renderEmptyLayerStack(sourceURL: compositingURL, output: output, format: .RGBA16)
                }.value
                return output
            }
            return selectedAsset?.originalURL ?? currentInputURL
        }

        let replayContext = FullResolutionLayerReplayContext()
        let canReturnScientificLayerDirectly = visibleLayers.count == 1 &&
            visibleLayers[0].maskArtifactID == nil &&
            visibleLayers[0].blendMode == .normal &&
            visibleLayers[0].opacity >= 0.999
        var layerInputURLs: [ProcessingLayer.ID: URL] = [:]
        var maskInputURLs: [ProcessingLayer.ID: URL] = [:]
        for layer in visibleLayers {
            try Task.checkCancellation()
            let resolvedInput = try await fullResolutionInput(for: layer, context: replayContext)
            let layerInput: URL
            if canReturnScientificLayerDirectly {
                layerInput = resolvedInput
            } else {
                layerInput = try await fullResolutionCompositingInput(
                    resolvedInput,
                    context: replayContext
                )
            }
            layerInputURLs[layer.id] = layerInput
            if let maskArtifactID = layer.maskArtifactID {
                let maskInput = try await fullResolutionMaskInput(
                    for: maskArtifactID,
                    layer: layer,
                    layerInput: layerInput,
                    context: replayContext
                )
                maskInputURLs[layer.id] = maskInput
            }
        }

        if canReturnScientificLayerDirectly,
           let layer = visibleLayers.first {
            guard let layerInput = layerInputURLs[layer.id] else {
                throw LayerStackPreviewError.cannotReadLayer(layer.name)
            }
            return layerInput
        }

        let output = makePreviewOutput(prefix: "export-layer-stack", extension: "png")
        try await Task.detached(priority: .userInitiated) { [layerInputURLs, maskInputURLs] in
            try LayerRenderer.renderLayerStack(layers: visibleLayers, output: output, format: .RGBA16,
                                      layerInputURLs: layerInputURLs, maskInputURLs: maskInputURLs)
        }.value
        try Task.checkCancellation()
        return output
    }

    private func fullResolutionInput(
        for layer: ProcessingLayer,
        context: FullResolutionLayerReplayContext
    ) async throws -> URL {
        guard isLayerReplaySourceAvailable(layer) else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(layer.name)"
            )
        }
        guard let fallbackInput = layer.inputURL ?? selectedAsset?.originalURL else {
            throw LayerStackPreviewError.noVisibleLayers
        }
        if let cached = context.layerOutputs[layer.id] {
            return cached
        }
        guard context.resolvingLayerIDs.insert(layer.id).inserted else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(layer.name)"
            )
        }
        defer {
            context.resolvingLayerIDs.remove(layer.id)
        }

        let resolved: URL
        if let operation = editOperation(for: layer) {
            resolved = try await fullResolutionOutput(
                for: operation,
                sourceLayerID: layer.parameters["sourceLayerID"].flatMap(UUID.init(uuidString:)),
                context: context
            )
        } else if let assetID = layer.parameters["assetID"].flatMap(UUID.init(uuidString:)),
                  let asset = project.assets.first(where: { $0.id == assetID }) {
            resolved = try await fullResolutionInput(for: asset, context: context)
        } else {
            resolved = fallbackInput
        }

        context.layerOutputs[layer.id] = resolved
        return resolved
    }

    func editOperation(for layer: ProcessingLayer) -> EditOperation? {
        if let rawOperationID = layer.parameters["operationID"] {
            guard let operationID = UUID(uuidString: rawOperationID) else {
                return nil
            }
            return project.editGraph.operations.first(where: { $0.id == operationID })
        }
        guard let inputURL = layer.inputURL else {
            return nil
        }
        let matchingOperations = project.editGraph.operations.filter {
            Self.storedPath($0.parameters["output"], references: inputURL)
        }
        return matchingOperations.count == 1 ? matchingOperations[0] : nil
    }

    private func fullResolutionOutput(
        for operation: EditOperation,
        sourceLayerID: ProcessingLayer.ID?,
        context: FullResolutionLayerReplayContext
    ) async throws -> URL {
        if let cached = context.operationOutputs[operation.id] {
            return cached
        }
        guard context.resolvingOperationIDs.insert(operation.id).inserted else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
            )
        }
        defer {
            context.resolvingOperationIDs.remove(operation.id)
        }

        let previousMeteorSequenceRequirement = replayNeedsMeteorSequenceSources
        if isMeteorSequenceRestore(operation) {
            replayNeedsMeteorSequenceSources = true
        }
        defer {
            replayNeedsMeteorSequenceSources = previousMeteorSequenceRequirement
            if isMeteorSequenceRestore(operation) {
                replayStackSourceInputs = nil
            }
        }

        let input: URL?
        if operation.kind == .rawDecode {
            input = try replayRawAsset(for: operation).originalURL
        } else if let sourceLayerID,
                  let sourceLayer = project.layers.first(where: { $0.id == sourceLayerID }) {
            input = try await fullResolutionInput(for: sourceLayer, context: context)
        } else if let inputPath = operation.parameters["input"] {
            input = try await fullResolutionInput(
                matching: URL(fileURLWithPath: inputPath),
                context: context
            )
        } else {
            input = selectedAsset?.originalURL
        }

        guard let input else {
            throw EditGraphReplayError(
                message: "\(localized(.editGraphInvalidRecordedAssets)): \(operation.kind.rawValue)"
            )
        }
        guard operation.isEnabled else {
            context.operationOutputs[operation.id] = input
            return input
        }
        let output = try await applyReplayOperation(
            operation,
            input: input,
            mode: .fullResolutionExport
        )
        context.operationOutputs[operation.id] = output
        return output
    }

    private func fullResolutionInput(
        matching sourceURL: URL,
        context: FullResolutionLayerReplayContext
    ) async throws -> URL {
        let sourceIdentity = Self.workspaceFileIdentityPath(for: sourceURL)
        if let asset = project.assets.first(where: {
            Self.workspaceFileIdentityPath(for: $0.originalURL) == sourceIdentity
        }) {
            return try await fullResolutionInput(for: asset, context: context)
        }
        let sourceLayers = project.layers.filter {
            $0.kind != .mask && $0.inputURL.map {
                Self.workspaceFileIdentityPath(for: $0) == sourceIdentity
            } == true
        }
        guard sourceLayers.count <= 1 else {
            throw EditGraphReplayError(message: localized(.editGraphAmbiguousProvenance))
        }
        if let sourceLayer = sourceLayers.first {
            return try await fullResolutionInput(for: sourceLayer, context: context)
        }
        let sourceOperations = project.editGraph.operations.filter {
            $0.parameters["output"].map {
                Self.workspaceFileIdentityPath(for: URL(fileURLWithPath: $0)) == sourceIdentity
            } ?? false
        }
        guard sourceOperations.count <= 1 else {
            throw EditGraphReplayError(message: localized(.editGraphAmbiguousProvenance))
        }
        if let operation = sourceOperations.first {
            return try await fullResolutionOutput(
                for: operation,
                sourceLayerID: nil,
                context: context
            )
        }
        return sourceURL.standardizedFileURL
    }

    private func fullResolutionInput(
        for asset: PhotonStackAsset,
        context: FullResolutionLayerReplayContext
    ) async throws -> URL {
        guard asset.kind == .raw else {
            return asset.originalURL
        }
        if let cached = context.assetOutputs[asset.id] {
            return cached
        }

        let rawOptions = persistedRawOptions(for: asset) ?? parameters.rawProcessingOptions
        let scientificOutput = rawOptions.linearOutput
        var cacheParameters = rawDecodeParameters(from: rawOptions)
        cacheParameters["assetID"] = asset.id.uuidString
        cacheParameters["mode"] = "fullResolutionLayerExport"
        let output = makeCachedPreviewOutput(
            prefix: "export-layer-raw",
            input: asset.originalURL,
            parameters: cacheParameters,
            extension: scientificOutput ? "fits" : "tiff"
        )
        _ = try await runValidatedCachedStep(output: output, command: "full-resolution layer RAW") {
            try await processingService.convert(
                input: asset.originalURL,
                output: output,
                options: ExportOptions(
                    bitDepth: .sixteen,
                    colorSpace: rawOptions.linearOutput ? .linearSRGB : .srgb,
                    fitsValueMode: scientificOutput ? .scientific : .display,
                    jpegQuality: 1.0
                ),
                rawOptions: rawOptions
            )
        }
        context.assetOutputs[asset.id] = output
        return output
    }

    private func fullResolutionCompositingInput(
        _ input: URL,
        context: FullResolutionLayerReplayContext
    ) async throws -> URL {
        guard AssetKind.detect(from: input) == .fits else {
            return input
        }
        let cacheKey = Self.workspaceFileIdentityPath(for: input)
        if let cached = context.compositingOutputs[cacheKey] {
            return cached
        }
        let output = makeCachedPreviewOutput(
            prefix: "export-layer-composite-input",
            input: input,
            parameters: ["mode": "fullResolutionDisplayComposite"],
            extension: "tiff"
        )
        _ = try await runValidatedCachedStep(output: output, command: "full-resolution compositing input") {
            try await processingService.convert(
                input: input,
                output: output,
                options: ExportOptions(
                    bitDepth: .sixteen,
                    colorSpace: .linearSRGB,
                    fitsValueMode: .display,
                    jpegQuality: 1.0
                ),
                rawOptions: parameters.rawProcessingOptions
            )
        }
        context.compositingOutputs[cacheKey] = output
        return output
    }

    private func fullResolutionMaskInput(
        for artifactID: ProcessingArtifact.ID,
        layer: ProcessingLayer,
        layerInput: URL,
        context: FullResolutionLayerReplayContext
    ) async throws -> URL {
        let cacheKey = "\(artifactID.uuidString):\(layer.id.uuidString)"
        if let cached = context.maskOutputs[cacheKey] {
            return cached
        }
        guard let artifact = project.artifacts.first(where: { $0.id == artifactID }),
              let previewURL = artifact.previewURL,
              inputFileExists(previewURL)
        else {
            throw LayerStackPreviewError.cannotReadMask(layer.name)
        }

        let matchingOperations = project.editGraph.operations.filter { operation in
            operation.kind == .starMask && Self.storedPath(
                operation.parameters["output"],
                references: previewURL
            )
        }
        let operation = matchingOperations.count == 1 ? matchingOperations[0] : nil
        guard artifact.operationKind == .starMask || operation != nil else {
            context.maskOutputs[cacheKey] = previewURL
            return previewURL
        }

        let maskParameters = artifact.parameters.merging(
            operation?.parameters ?? [:],
            uniquingKeysWith: { current, _ in current }
        )
        let radiusScale = try fullResolutionMaskRadiusScale(
            previewMask: previewURL,
            fullResolutionInput: layerInput,
            layerName: layer.name
        )
        let previewRadius = intParameter("radius", parameters: maskParameters, defaultValue: 2)
        let previewLargeRadius = intParameter("largeRadius", parameters: maskParameters, defaultValue: 4)
        let fullResolutionRadius = scaledMaskRadius(
            previewRadius,
            scale: radiusScale,
            lowerBound: 1,
            upperBound: 32
        )
        let fullResolutionLargeRadius = scaledMaskRadius(
            previewLargeRadius,
            scale: radiusScale,
            lowerBound: fullResolutionRadius,
            upperBound: 64
        )
        let brushStrokes = try LayerRenderer.decodeMaskBrushStrokes(maskParameters)
        var generatorParameters = maskParameters
        generatorParameters.removeValue(forKey: "brushStrokes")
        generatorParameters.removeValue(forKey: "sourceMaskID")
        generatorParameters.removeValue(forKey: "source")
        generatorParameters["layerID"] = layer.id.uuidString
        generatorParameters["mode"] = "fullResolutionExportBase"
        generatorParameters["fullResolutionRadius"] = String(fullResolutionRadius)
        generatorParameters["fullResolutionLargeRadius"] = String(fullResolutionLargeRadius)
        let baseOutput = makeCachedPreviewOutput(
            prefix: "export-layer-mask-base",
            input: layerInput,
            parameters: generatorParameters,
            extension: "tiff"
        )
        _ = try await runValidatedCachedStep(output: baseOutput, command: "full-resolution star mask") {
            try await processingService.createStarMask(
                input: layerInput,
                output: baseOutput,
                radius: fullResolutionRadius,
                largeRadius: fullResolutionLargeRadius,
                layered: boolParameter("layered", parameters: maskParameters, defaultValue: true),
                sigmaThreshold: doubleParameter("sigmaThreshold", parameters: maskParameters, defaultValue: 3.0),
                minPeak: doubleParameter("minPeak", parameters: maskParameters, defaultValue: 0.02),
                maxStars: intParameter("maxStars", parameters: maskParameters, defaultValue: 50_000)
            )
        }

        let output: URL
        if brushStrokes.isEmpty {
            output = baseOutput
        } else {
            var brushParameters = [
                "artifactID": artifactID.uuidString,
                "layerID": layer.id.uuidString,
                "mode": "fullResolutionExportBrush",
                "brushStrokes": try LayerRenderer.encodeMaskBrushStrokes(brushStrokes),
            ]
            brushParameters["sourceMaskID"] = artifact.parameters["sourceMaskID"] ?? ""
            output = makeCachedPreviewOutput(
                prefix: "export-layer-mask-brush",
                input: baseOutput,
                parameters: brushParameters,
                extension: "png"
            )
            if cachedResultIfAvailable(output: output, command: "full-resolution mask brush") == nil {
                try LayerRenderer.renderMaskBrushStrokes(brushStrokes, input: baseOutput, output: output)
                try Task.checkCancellation()
                recordValidatedCacheOutput(output)
            }
        }
        context.maskOutputs[cacheKey] = output
        return output
    }

    private func fullResolutionMaskRadiusScale(
        previewMask: URL,
        fullResolutionInput: URL,
        layerName: String
    ) throws -> Double {
        guard let previewSize = imagePixelSize(at: previewMask),
              let fullResolutionSize = imagePixelSize(at: fullResolutionInput),
              previewSize.width > 0,
              previewSize.height > 0
        else {
            throw LayerStackPreviewError.cannotReadMask(layerName)
        }
        let scale = max(
            1,
            max(
                fullResolutionSize.width / previewSize.width,
                fullResolutionSize.height / previewSize.height
            )
        )
        guard scale.isFinite else {
            throw LayerStackPreviewError.cannotReadMask(layerName)
        }
        return scale
    }

    private func scaledMaskRadius(
        _ previewRadius: Int,
        scale: Double,
        lowerBound: Int,
        upperBound: Int
    ) -> Int {
        let clampedPreviewRadius = min(max(previewRadius, 1), upperBound)
        let scaled = Double(clampedPreviewRadius) * scale
        guard scaled.isFinite else {
            return upperBound
        }
        let bounded = min(
            max(scaled.rounded(), Double(lowerBound)),
            Double(upperBound)
        )
        return Int(bounded)
    }

    func imagePixelSize(at url: URL) -> (width: Double, height: Double)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width.isFinite,
              height.isFinite,
              width > 0,
              height > 0
        else {
            return nil
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? (height, width) : (width, height)
    }

    private func productManifestMarkdown() -> String {
        var lines: [String] = []
        let timestamp = ISO8601DateFormatter().string(from: Date())
        lines.append("# PhotonStack Product Manifest")
        lines.append("")
        lines.append("- Generated: \(timestamp)")
        lines.append("- Project: \(project.name)")
        lines.append("- Assets: \(project.assets.count)")
        lines.append("- Artifacts: \(project.artifacts.count)")
        lines.append("- Layers: \(project.layers.count)")
        if let previewURL {
            lines.append("- Current preview: \(previewURL.path)")
        }
        lines.append("")

        lines.append("## Assets")
        lines.append("")
        lines.append("| Name | Role | Kind | Source |")
        lines.append("| --- | --- | --- | --- |")
        if project.assets.isEmpty {
            lines.append("| None | | | |")
        } else {
            for asset in project.assets {
                lines.append("| \(manifestCell(asset.displayName)) | \(manifestCell(language.roleName(asset.role))) | \(manifestCell(asset.kind.rawValue)) | \(manifestCell(asset.originalURL.path)) |")
            }
        }
        lines.append("")

        lines.append("## Artifacts")
        lines.append("")
        lines.append("| Kind | Name | Frames | Operation | Output | Metrics |")
        lines.append("| --- | --- | ---: | --- | --- | --- |")
        if project.artifacts.isEmpty {
            lines.append("| None | | 0 | | | |")
        } else {
            for artifact in project.artifacts {
                let metrics = artifact.metrics
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key)=\($0.value)" }
                    .joined(separator: ", ")
                let output = artifact.outputDirectory?.path ?? artifact.previewURL?.path ?? ""
                lines.append("| \(manifestCell(artifactKindName(artifact.kind))) | \(manifestCell(artifact.name)) | \(artifact.frameCount) | \(manifestCell(artifact.operationKind?.rawValue ?? "")) | \(manifestCell(output)) | \(manifestCell(metrics)) |")
            }
        }
        lines.append("")

        lines.append("## Layers")
        lines.append("")
        lines.append("| Order | Name | Kind | Visible | Opacity | Blend | Source |")
        lines.append("| ---: | --- | --- | --- | ---: | --- | --- |")
        if project.layers.isEmpty {
            lines.append("| 0 | None | | | | | |")
        } else {
            for (offset, layer) in project.layers.reversed().enumerated() {
                let sourceName = layer.sourceArtifactID.flatMap { sourceID in
                    project.artifacts.first { $0.id == sourceID }?.name
                } ?? layer.inputURL?.lastPathComponent ?? ""
                lines.append("| \(offset + 1) | \(manifestCell(layer.name)) | \(manifestCell(layerKindName(layer.kind))) | \(layer.isVisible) | \(String(format: "%.2f", layer.opacity)) | \(manifestCell(layerBlendModeName(layer.blendMode))) | \(manifestCell(sourceName)) |")
            }
        }
        lines.append("")

        lines.append("## Recent Jobs")
        lines.append("")
        lines.append("| Title | Kind | Status | Output |")
        lines.append("| --- | --- | --- | --- |")
        if jobs.isEmpty {
            lines.append("| None | | | |")
        } else {
            for job in jobs.suffix(10).reversed() {
                lines.append("| \(manifestCell(job.title)) | \(manifestCell(job.kind.rawValue)) | \(manifestCell(job.status.rawValue)) | \(manifestCell(job.outputURL?.path ?? "")) |")
            }
        }

        if commandOutput.isEmpty == false {
            lines.append("")
            lines.append("## Last Command Output")
            lines.append("")
            lines.append("```text")
            lines.append(truncatedManifestText(commandOutput))
            lines.append("```")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    private func manifestCell(_ value: String) -> String {
        value
            .replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private func truncatedManifestText(_ value: String) -> String {
        let maxLength = 12_000
        guard value.count > maxLength else {
            return value
        }
        return String(value.prefix(maxLength)) + "\n...[truncated]"
    }
}
