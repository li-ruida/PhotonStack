import Foundation

package extension ProjectReplayPlanner {
    /// Resolve the name from the visible lineage. Defer graph compilation
    /// and library lookups on the common direct-photo and batch paths.
    func exportBaseName(format: String, input: URL?, batchQueue: [BatchQueueItem],
                        layerAssetID: UUID?, isShowingMosaicPreview: @autoclosure () -> Bool,
                        firstPanel: @autoclosure () -> PhotonStackAsset?,
                        firstLight: @autoclosure () -> PhotonStackAsset?,
                        lookup: (UUID) -> PhotonStackAsset?, lineage: () -> EditGraphReplayPlan?) -> String {
        func single(_ url: URL) -> String {
            let stem = url.deletingPathExtension().lastPathComponent
            return AssetKind.detect(from: url).rawValue == format ? stem + "-export" : stem
        }
        if let input {
            if selectedAsset?.originalURL == input || selectedAsset?.mosaicFolder?.frames.contains(input) == true {
                return single(input)
            }
            if let item = batchQueue.last(where: { $0.outputURL == input }) {
                return single(item.inputURL)
            }
        }

        let plan = lineage()
        let source = plan?.input ?? input
        let product = plan?.operations.last { $0.isEnabled && ($0.kind == .stack || $0.kind == .mosaic) }
            ?? project.editGraph.operations.last {
                guard let source, $0.isEnabled, $0.kind == .stack || $0.kind == .mosaic else { return false }
                return $0.parameters["output"] == source.path || $0.parameters["previewOutput"] == source.path
            }
        if product?.kind == .mosaic || isShowingMosaicPreview() {
            let first = product?.parameters["panelIDs"]?.split(separator: ",").first
            let panel = first.flatMap { UUID(uuidString: String($0)) }.flatMap { lookup($0) } ?? firstPanel()
            if let panel {
                let stem = panel.mosaicFolder?.directory.lastPathComponent ?? panel.originalURL.deletingPathExtension().lastPathComponent
                return stem + "-mosaic"
            }
        }
        if let reference = stackExportReference(product: product, source: source, input: input, lookup: lookup, firstLight: firstLight) {
            return reference.deletingPathExtension().lastPathComponent + "-stack"
        }
        if let source, project.assets.contains(where: { $0.originalURL == source }) { return single(source) }
        if let id = layerAssetID, let asset = lookup(id) {
            return single(asset.originalURL)
        }
        return selectedAsset.map { single($0.originalURL) } ?? "photonstack-export"
    }

    private func stackExportReference(product: EditOperation?, source: URL?, input: URL?,
                                      lookup: (UUID) -> PhotonStackAsset?, firstLight: () -> PhotonStackAsset?) -> URL? {
        // A later analysis can replace the report while an earlier result is still on screen.
        if let report = project.deepSkySettings?.lastReport, report.success, !report.analysisOnly {
            let paths = [report.developed, report.backgroundMaster, report.master]
            let matches = paths.contains { path in
                !path.isEmpty && (path == source?.path || path == input?.path || path == product?.parameters["output"])
            }
            if matches, let frame = report.frames.first(where: \.reference)
                ?? report.frames.first(where: { $0.index == report.referenceIndex }), !frame.input.isEmpty {
                return ProjectResourcePath.referenceURL(frame.input)
            }
        }
        guard let product, product.kind == .stack else { return nil }
        if let artifact = product.parameters["sourceArtifactID"].flatMap(UUID.init(uuidString:)),
           let sequence = project.artifacts.first(where: { $0.id == artifact }),
           let id = sequence.parameters["referenceID"].flatMap(UUID.init(uuidString:)) {
            return lookup(id)?.originalURL
        }
        // The standard alignment workflow registers against the middle light.
        if let ids = product.parameters["calibrationLightIDs"]?.split(separator: ","), !ids.isEmpty {
            let index = product.parameters["alignment"] == "none" ? 0 : ids.count / 2
            if let id = UUID(uuidString: String(ids[index])), let light = lookup(id) { return light.originalURL }
        }
        return firstLight()?.originalURL
    }
}

package extension ExportOptions {
    func resolved(for output: URL, values: FITSValueMode?) -> ExportOptions {
        let imageExtension = output.pathExtension.lowercased()
        let bitDepth: ExportBitDepth
        switch imageExtension {
        case "jpg", "jpeg", "heic", "heif", "hif":
            bitDepth = .eight
        case "tif", "tiff":
            bitDepth = self.bitDepth == .automatic ? .sixteen : self.bitDepth
        case "png":
            bitDepth = self.bitDepth == .automatic ? .eight : self.bitDepth
        default:
            bitDepth = self.bitDepth
        }
        return ExportOptions(
            bitDepth: bitDepth,
            colorSpace: self.colorSpace,
            fitsValueMode: values ?? self.fitsValueMode,
            jpegQuality: self.jpegQuality
        )
    }
}
