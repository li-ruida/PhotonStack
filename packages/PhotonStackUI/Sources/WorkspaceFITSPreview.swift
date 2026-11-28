import SwiftUI

/// Render scientific frames through the same CFA-aware path as frame review.
/// The display TIFF stays in a bounded temporary cache, never in the edit graph.
struct WorkspaceFITSPreview: View {
    @Environment(\.canvasInteraction) private var interaction
    @ObservedObject var model: PhotonStackWorkspaceModel
    @ObservedObject var previews: DeepSkyReviewPreviewStore
    @ObservedObject var curves: InteractiveCurvePreview
    let input: URL
    var allowsCurve = true
    var isMosaic = false
    var alignmentStars: [CGPoint] = []
    @Binding var magnification: Double
    @Binding var fitToWindow: Bool
    @State private var loadedKey: String?
    @State private var preview: URL?
    @State private var failure: String?
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var requestKey: String { input.path + "|" + model.deepSkyReviewDecodeKey(for: input) }
    private var curve: InteractiveCurvePreview.Frame? {
        allowsCurve && curves.frame?.input == model.currentInputURL ? curves.frame : nil
    }
    private var renderURL: URL? { curve?.file ?? (curve?.image != nil ? curve?.input : preview) }

    var body: some View {
        ZStack {
                Color.clear.photonStackCanvas()
                if let renderURL {
                    NativeImagePreview(url: renderURL, magnification: $magnification, fitToWindow: $fitToWindow,
                                       decodedImage: curve?.image, alignmentStars: alignmentStars)
                }
                if curve == nil, loadedKey == requestKey, let failure {
                    Text(failure).font(.callout).multilineTextAlignment(.center)
                        .padding().background(PhotonStackTheme.raised, in: RoundedRectangle(cornerRadius: 8))
                } else if preview == nil && interaction == nil {
                    ProgressView(chinese ? "读取原片…" : "Loading original…")
                        .padding().background(PhotonStackTheme.raised, in: RoundedRectangle(cornerRadius: 8))
                }
        }
        .task(id: requestKey) {
            interaction?.loading = true
            do {
                let output = try await previews.load(input.path, model: model)
                try Task.checkCancellation()
                preview = output
                failure = nil
                loadedKey = requestKey
                interaction?.loading = false
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                failure = model.processingErrorMessage(error)
                loadedKey = requestKey
                interaction?.loading = false
            }
        }
    }
}
