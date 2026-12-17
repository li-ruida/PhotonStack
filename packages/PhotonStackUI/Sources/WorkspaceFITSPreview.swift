import PhotonStackAppCore
import SwiftUI

/// The display TIFF stays in a bounded temporary cache, never in the edit graph.
/// Switching transfers on a single image keeps the native scroll view mounted.
/// Changing the file or its decoder immediately retires the previous pixels.
struct WorkspaceFITSPreview: View {
    @Environment(\.canvasInteraction) private var interaction
    @Environment(\.canvasProvenance) private var provenance
    @ObservedObject var model: PhotonStackWorkspaceModel
    @ObservedObject var previews: DeepSkyReviewPreviewStore
    @ObservedObject var curves: InteractiveCurvePreview
    let input: URL
    var mode: FITSPreviewMode = .neutral
    var allowsCurve = true
    var matchedReference: CGImage? = nil
    var alignmentStars: [CGPoint] = []
    @Binding var magnification: Double
    @Binding var fitToWindow: Bool

    private struct Request: Equatable {
        let key: DeepSkyReviewPreviewStore.Key?
        let retry: Int
    }
    private struct Loaded {
        let key: DeepSkyReviewPreviewStore.Key
        let preview: DeepSkyReviewPreviewStore.Preview
        let info: CanvasHUDInfo?
    }
    @State private var loaded: Loaded?
    @State private var failure: (request: Request, message: String)?
    @State private var retry = 0
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var curve: InteractiveCurvePreview.Frame? {
        allowsCurve && curves.frame?.input == model.currentInputURL ? curves.frame : nil
    }

    private func reviewInfo(_ preview: DeepSkyReviewPreviewStore.Preview, key: DeepSkyReviewPreviewStore.Key) -> CanvasHUDInfo? {
        var info = provenance
        info?.domain = preview.appearance.title(chinese: chinese)
        info?.fitsReview = key
        return info
    }

    var body: some View {
        let key = AssetKind.detect(from: input) == .fits ? previews.key(input.path, model: model, mode: mode) : nil
        let request = Request(key: key, retry: retry)
        let sameSource = key.flatMap { key in loaded.flatMap { $0.key.sameSource(as: key) ? $0 : nil } }
        let switching = sameSource != nil && sameSource?.key != key
        let currentPreview = key == nil ? input : sameSource?.preview.url
        let renderURL = currentPreview ?? curve?.file ?? (curve?.image != nil ? curve?.input : nil)
        ZStack {
            Color.clear.photonStackCanvas()
            if let renderURL {
                WorkspaceDisplayImage(url: renderURL, preview: model.photoPreview, curves: curves,
                                      edits: model.photoDraft, input: model.currentInputURL,
                                      allowsDraft: allowsCurve, matchedReference: matchedReference, alignmentStars: alignmentStars,
                                      magnification: $magnification, fitToWindow: $fitToWindow)
                    .environment(\.canvasProvenance, curve != nil ? provenance :
                        (switching ? sameSource?.info : sameSource.flatMap { reviewInfo($0.preview, key: $0.key) } ?? provenance))
            }
            if curve == nil, let failure, failure.request == request {
                WorkspaceLoadFailure(model: model, input: input, reason: failure.message,
                                     retryIdentifier: "workspace.fits.retry") {
                    retry += 1
                }
            } else if curve == nil && switching {
                ProgressView((chinese ? "正在切换到" : "Switching to ") + mode.title(chinese: chinese))
                    .controlSize(.small).padding(8).photonStackHUDSurface()
                    .allowsHitTesting(false)
            } else if renderURL == nil && interaction == nil {
                ProgressView(chinese ? "读取原片…" : "Loading original…")
                    .padding().background(PhotonStackTheme.raised, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .task(id: request) {
            failure = nil
            guard let key else { loaded = nil; return }
            if renderURL == nil, let interaction {
                interaction.loading = true
                interaction.pixel = nil
                interaction.displayedInfo = nil
                interaction.imageSize = .zero
                interaction.loadFailure = nil
            }
            do {
                let output = try await previews.loadPreview(input.path, model: model, browsing: !switching, mode: mode)
                try Task.checkCancellation()
                loaded = Loaded(key: key, preview: output, info: reviewInfo(output, key: key))
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                failure = (request, model.processingErrorMessage(error))
                interaction?.loading = false
            }
        }
    }
}
