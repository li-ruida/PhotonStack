import Foundation
import Observation
import PhotonStackAppCore

import PhotonStackProcessing

@Observable @MainActor
final class WorkspaceCanvasStore {
    var previewURL: URL?
    var previewOperationID: EditOperation.ID?
    var activeLayerID: ProcessingLayer.ID?
    var editGraphNeedsReplay = false
    var canvasMode: WorkspaceCanvasMode = .sourcePreview
    var histogram: HistogramSnapshot?
    var curveReferenceHistogram: HistogramSnapshot?
    var detectedStarCount: Int?
    var isRawPreviewUpdating = false
    var rawDecodeStatus: RawDecodeStatus?
}
