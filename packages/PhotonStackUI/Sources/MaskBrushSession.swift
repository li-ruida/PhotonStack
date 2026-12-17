import Foundation
import PhotonStackAppCore

struct MaskBrushSourceChanged: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Scope brush strokes to the layer and exact source files shown at open.
struct MaskBrushSession: Sendable {
    let project: UUID
    let layer: ProcessingLayer
    let maskURL: URL
    let referenceURL: URL
    let maskVersion: PreviewFileVersion
    let referenceVersion: PreviewFileVersion

    @MainActor init?(model: PhotonStackWorkspaceModel, layerID: UUID, maskURL: URL) {
        guard let layer = model.project.layers.first(where: { $0.id == layerID }), layer.kind != .mask,
              model.layerMaskArtifact(layerID)?.previewURL == maskURL, let reference = layer.inputURL,
              let maskVersion = PreviewFileVersion(maskURL.path),
              let referenceVersion = PreviewFileVersion(reference.path) else { return nil }
        project = model.project.id
        self.layer = layer
        self.maskURL = maskURL
        self.maskVersion = maskVersion
        referenceURL = reference
        self.referenceVersion = referenceVersion
    }

    var filesMatch: Bool {
        PreviewFileVersion(maskURL.path) == maskVersion && PreviewFileVersion(referenceURL.path) == referenceVersion
    }

    var canOverlay: Bool {
        guard let mask = RasterGeometry(maskURL), let layer = RasterGeometry(referenceURL),
              mask.orientation == 1, layer.orientation == 1 else { return false }
        // Allow one pixel of rounding when the layer is a proportional proxy.
        let scale = min(Double(mask.width) / Double(layer.width), Double(mask.height) / Double(layer.height))
        return abs(Double(mask.width) - scale * Double(layer.width)) <= max(1, scale) &&
            abs(Double(mask.height) - scale * Double(layer.height)) <= max(1, scale)
    }

    @MainActor func matches(_ model: PhotonStackWorkspaceModel) -> Bool {
        model.project.id == project && model.project.layers.first(where: { $0.id == layer.id }) == layer &&
            model.layerMaskArtifact(layer.id)?.previewURL == maskURL && filesMatch
    }

    static func render(_ strokes: [MaskBrushStroke], from original: ProcessingArtifact, input: URL,
                       output: URL) throws -> ProcessingArtifact {
        var parameters = original.parameters
        let allStrokes = try LayerRenderer.decodeMaskBrushStrokes(parameters) + strokes
        parameters["source"] = "manualBrush"
        parameters["sourceMaskID"] = original.id.uuidString
        parameters["brushStrokes"] = try LayerRenderer.encodeMaskBrushStrokes(allStrokes)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try LayerRenderer.renderMaskBrushStrokes(strokes, input: input, output: output)
        return ProcessingArtifact(kind: .mask, name: "\(original.name) · Brush", operationKind: original.operationKind,
                                  sourceArtifactIDs: [original.id], outputURLs: [output], parameters: parameters,
                                  metrics: original.metrics)
    }
}
