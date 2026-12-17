import Foundation
import Observation
import PhotonStackAppCore

import PhotonStackProcessing

@Observable @MainActor
final class WorkspaceCanvasStore {
    // One bounded cache per window. Comparison can reuse the canvas pixels,
    // and export can explain an engine fallback without another render.
    let reviews = DeepSkyReviewPreviewStore()
    // Updated by the native canvas only after it has actually replaced the pixels.
    var displayedFITSReview: DeepSkyReviewPreviewStore.Key?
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
