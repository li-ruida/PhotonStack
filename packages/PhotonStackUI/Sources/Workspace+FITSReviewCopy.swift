import Foundation
import ImageIO
import PhotonStackAppCore
import PhotonStackProcessing

struct FITSReviewDecode: Equatable {
    let debayer: String
    let demosaic: String
    let gains: String

    var arguments: [String] {
        ["--fits-debayer", debayer, "--fits-demosaic", demosaic, "--fits-cfa-gains", gains]
    }
}

private struct FITSReviewCopy {
    let mode: FITSPreviewMode
    let decode: FITSReviewDecode
    let sourceVersion: String
    let structureVersion: Int?
    let trimCoverage: Bool
    let id: UUID

    init(mode: FITSPreviewMode, decode: FITSReviewDecode, sourceVersion: String, trimCoverage: Bool) {
        self.mode = mode
        self.decode = decode
        self.sourceVersion = sourceVersion
        structureVersion = nil
        self.trimCoverage = trimCoverage
        id = UUID()
    }

    init?(_ parameters: [String: String]) {
        guard let mode = parameters["fitsPreviewMode"].flatMap(FITSPreviewMode.init(rawValue:)),
              let debayer = parameters["fitsDebayer"], let demosaic = parameters["fitsDemosaic"],
              let gains = parameters["fitsCFAGains"], let version = parameters["sourceVersion"],
              let id = parameters["copyID"].flatMap(UUID.init(uuidString:)) else { return nil }
        self.mode = mode
        decode = FITSReviewDecode(debayer: debayer, demosaic: demosaic, gains: gains)
        sourceVersion = version
        if mode.emphasizesStructure {
            // A project replays the exact display transfer used to begin editing.
            // Portable presets deliberately use the current renderer instead.
            guard let saved = parameters["renderVersion"], mode.supportsRenderVersion(saved),
                  let revision = Int(saved) else { return nil }
            if parameters["appliedMode"] == "saved" {
                guard revision == 2 else { return nil }
                structureVersion = nil
            } else {
                structureVersion = revision
            }
        } else {
            structureVersion = nil
        }
        guard parameters["trimCoverage"] == nil || parameters["trimCoverage"] == "full" else { return nil }
        trimCoverage = parameters["trimCoverage"] == "full"
        self.id = id
    }

    var parameters: [String: String] {
        var result = ["mode": EditOperation.fitsReviewCopyMode, "fitsPreviewMode": mode.rawValue,
         "fitsDebayer": decode.debayer, "fitsDemosaic": decode.demosaic, "fitsCFAGains": decode.gains,
         "sourceVersion": sourceVersion, "copyID": id.uuidString]
        if trimCoverage { result["trimCoverage"] = "full" }
        if mode.emphasizesStructure { result["renderVersion"] = String(structureVersion ?? mode.renderVersion) }
        return result
    }
}

extension PhotonStackWorkspaceModel {
    /// The screen can be backed by a linear master even when the workspace
    /// bookmark points to stack-preview.tiff or mosaic-developed.tiff.
    var fitsReviewSource: URL? {
        if let master = visibleScientificMaster { return master }
        guard canvasMode == .sourcePreview, let input = currentInputURL,
              AssetKind.detect(from: input) == .fits else { return nil }
        return input
    }

    func validatedDisplayInputURL(allowStandaloneFITS: Bool = false) -> URL? {
        guard (allowStandaloneFITS ? visibleScientificMaster : fitsReviewSource) == nil else {
            errorMessage = language == .simplifiedChinese
                ? "请先在「基础」中按当前预览创建 16 位 TIFF 副本。"
                : "Create a 16-bit TIFF from the current FITS preview in Basic first."
            return nil
        }
        return validatedCurrentInputURL()
    }

    // Keep identity, change time and subsecond precision. A replacement or
    // retargeted symlink can preserve both the byte count and modification time.
    private func fitsSourceVersion(_ source: URL, legacy: Bool = false) -> String? {
        guard let v = PreviewFileVersion(source.path) else { return nil }
        let extra = legacy ? SpectralCalibrationDisplayPreview.legacyCacheKey(for: source)
                           : SpectralCalibrationDisplayPreview.cacheKey(for: source)
        return stableDigest(v.reviewSignature + extra)
    }

    var canCreateFITSReviewCopy: Bool {
        guard let key = canvas.displayedFITSReview, key.version != nil,
              let source = fitsReviewSource, !editGraphNeedsReplay, !hasPendingPhotoEdit,
              !liveTone.active, !hasAmbiguousEditGraphProvenance else { return false }
        return key == canvas.reviews.key(source.path, model: self, mode: fitsReviewMode(for: source))
    }

    private func fitsCopyOutput(_ request: FITSReviewCopy, source: URL) -> URL {
        makeCachedPreviewOutput(prefix: "fits-review", input: source, parameters: request.parameters,
                                extension: "tiff", includeEditGraph: false)
    }

    var canTrimFITSReview: Bool {
        guard let key = canvas.displayedFITSReview else { return false }
        return canvas.reviews.hasIncompleteCoverage(key)
    }

    func createFITSReviewCopy(trimCoverage: Bool = false) async {
        guard canCreateFITSReviewCopy, let source = fitsReviewSource,
              let key = canvas.displayedFITSReview, let version = fitsSourceVersion(source) else { return }
        guard !trimCoverage || canTrimFITSReview else { return }
        let request = FITSReviewCopy(mode: key.mode, decode: fitsReviewDecode, sourceVersion: version,
                                     trimCoverage: trimCoverage)
        let output = fitsCopyOutput(request, source: source)
        let title = language == .simplifiedChinese ? "创建 16 位 TIFF 副本" : "Create 16-bit TIFF copy"
        await runProcessingJob(title: title, kind: .stretch, outputURL: output) {
            let (result, parameters) = try await self.renderFITSReviewCopy(request, source: source, output: output)
            guard source == self.fitsReviewSource,
                  key == self.canvas.reviews.key(source.path, model: self, mode: self.fitsReviewMode(for: source)) else {
                try? FileManager.default.removeItem(at: output)
                throw CancellationError()
            }
            // Project replay pins this FITS file. A portable workflow also
            // needs the exact stack recipe that produced it, even after a
            // different target becomes the current stack.
            var recorded = parameters
            if self.visibleScientificMaster == source, let id = self.previewOperationID,
               self.project.editGraph.operations.contains(where: {
                   $0.id == id && $0.kind == .stack && $0.parameters["mode"] == "deepSkyRecipe"
               }) {
                recorded["sourceStackID"] = id.uuidString
            }
            self.commitPreviewWithDeferredHistogramRefresh(output)
            self.recordOperation(.stretch, parameters: recorded, outputURL: output, sourceURL: source)
            return result
        }
    }

    func replayFITSReviewCopy(_ operation: EditOperation, input: URL) async throws -> URL {
        let mismatch = EditGraphReplayError(message: language == .simplifiedChinese
            ? "FITS 原片、显示设置或渲染版本已更改。请重新确认预览并创建副本。"
            : "The FITS source, display settings or renderer changed. Review the image and create a new copy.")
        guard AssetKind.detect(from: input) == .fits, let request = FITSReviewCopy(operation.parameters),
              request.sourceVersion == fitsSourceVersion(input, legacy: !request.mode.requiresSpectralRecipe) else { throw mismatch }
        // Recompute a managed cache path, never write to a path supplied by the
        // project. The first render is full resolution, so a valid hit is final.
        let cached = fitsCopyOutput(request, source: input)
        if cachedResultIfAvailable(output: cached, command: "review-preview") != nil { return cached }
        let output = FileManager.default.fileExists(atPath: cached.path)
            ? makePreviewOutput(prefix: "replay-fits-review", extension: "tiff") : cached
        let (_, parameters) = try await renderFITSReviewCopy(request, source: input, output: output)
        guard parameters["coverageCrop"] == operation.parameters["coverageCrop"],
              parameters["appliedMode"] == operation.parameters["appliedMode"],
              parameters["renderVersion"] == operation.parameters["renderVersion"] else {
            try? FileManager.default.removeItem(at: output)
            throw mismatch
        }
        recordValidatedCacheOutput(output)
        return output
    }

    private func renderFITSReviewCopy(_ request: FITSReviewCopy, source: URL, output: URL) async throws
        -> (ProcessingCommandResult, [String: String]) {
        let result = try await makeDeepSkyReviewPreview(input: source, output: output, mode: request.mode,
                                                       fullPrecision: true, decode: request.decode,
                                                       trimCoverage: request.trimCoverage,
                                                       structureVersion: request.structureVersion)
        var valid = false
        defer { if !valid { try? FileManager.default.removeItem(at: output) } }
        guard request.sourceVersion == fitsSourceVersion(source, legacy: !request.mode.requiresSpectralRecipe),
              let image = CGImageSourceCreateWithURL(output as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyDepth] as? Int == 16,
              let report = try JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any]
        else { throw CocoaError(.fileReadCorruptFile) }
        var parameters = request.parameters
        if request.mode.requiresSpectralRecipe {
            let evidence = try SpectralDisplayEvidence.read(report, mode: request.mode)
            parameters.merge(evidence.historyParameters) { _, new in new }
        }
        if request.trimCoverage {
            guard let rect = report["coverageCrop"] as? [String: Int],
                  let x = rect["x"], let y = rect["y"], x >= 0, y >= 0,
                  let w = rect["width"], let h = rect["height"],
                  w == properties[kCGImagePropertyPixelWidth] as? Int,
                  h == properties[kCGImagePropertyPixelHeight] as? Int else { throw CocoaError(.fileReadCorruptFile) }
            parameters["coverageCrop"] = "\(x),\(y),\(w),\(h)"
        }
        if report["command"] as? String == "spcc-preview" {
            parameters["appliedMode"] = "spcc"
            parameters["renderVersion"] = "spcc-display-2"
        } else {
            guard let applied = report["appliedMode"] as? String,
                  let version = report["renderVersion"] as? Int else { throw CocoaError(.fileReadCorruptFile) }
            if request.mode.emphasizesStructure, applied == request.mode.rawValue,
               version != (request.structureVersion ?? request.mode.renderVersion) {
                throw CocoaError(.fileReadCorruptFile)
            }
            parameters["appliedMode"] = applied
            parameters["renderVersion"] = String(version)
        }
        valid = true
        return (result, parameters)
    }
}
