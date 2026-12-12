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
    @State private var retry = 0
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var requestKey: String { input.path + "|" + model.deepSkyReviewDecodeKey(for: input) }
    private var curve: InteractiveCurvePreview.Frame? {
        allowsCurve && curves.frame?.input == model.currentInputURL ? curves.frame : nil
    }
    var body: some View {
        let request = requestKey
        let currentPreview = loadedKey == request ? preview : nil
        let renderURL = curve?.file ?? (curve?.image != nil ? curve?.input : currentPreview)
        ZStack {
                Color.clear.photonStackCanvas()
                if let renderURL {
                    NativeImagePreview(url: renderURL, magnification: $magnification, fitToWindow: $fitToWindow,
                                       decodedImage: curve?.image, alignmentStars: alignmentStars)
                }
                if curve == nil, loadedKey == request, let failure {
                    VStack(spacing: 10) {
                        Text(failure).font(.callout).multilineTextAlignment(.center).textSelection(.enabled)
                        Button(chinese ? "重试" : "Retry") { retry += 1 }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("workspace.fits.retry")
                    }
                    .padding().background(PhotonStackTheme.raised, in: RoundedRectangle(cornerRadius: 8))
                } else if renderURL == nil && interaction == nil {
                    ProgressView(chinese ? "读取原片…" : "Loading original…")
                        .padding().background(PhotonStackTheme.raised, in: RoundedRectangle(cornerRadius: 8))
                }
        }
        .task(id: [request, String(retry)]) {
            failure = nil
            if renderURL == nil, let interaction {
                interaction.loading = true
                interaction.pixel = nil
                interaction.displayedInfo = nil
                interaction.imageSize = .zero
                interaction.loadFailure = nil
            }
            do {
                let output = try await previews.load(input.path, model: model, browsing: true)
                try Task.checkCancellation()
                preview = output
                failure = nil
                loadedKey = request
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled else { return }
                preview = nil
                failure = model.processingErrorMessage(error)
                loadedKey = request
                interaction?.loading = false
            }
        }
    }
}
