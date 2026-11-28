import PhotonStackAppCore
import PhotonStackProcessing
import Foundation
#if os(macOS)
import AppKit
#endif
import os
import SwiftUI
import UniformTypeIdentifiers

struct PhotonStackPreview: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @StateObject private var scientificPreviews = DeepSkyReviewPreviewStore()
    @State private var magnification = 1.0
    @State private var fitToWindow = true
    @State private var showArtifactMarkedPreview = false

    @State private var showAlignmentStars = true

    var body: some View {
        let stars = model.visibleMosaicReport?.placements.flatMap(\.alignmentStars) ?? []
        VStack(spacing: 0) {
            if model.isShowingMosaicPreview || model.isShowingMosaicResult {
                HStack {
                    Label(model.isShowingMosaicResult ? (model.language == .simplifiedChinese ? "拼接成片" : "Mosaic result")
                          : (model.language == .simplifiedChinese ? "拼接预览" : "Mosaic preview"), systemImage: "rectangle.3.group")
                    Spacer()
                    if !stars.isEmpty {
                        Toggle(model.language == .simplifiedChinese ? "标记配准星点（\(stars.count)）" : "Alignment stars (\(stars.count))",
                               isOn: $showAlignmentStars)
                            .toggleStyle(.checkbox)
                            .accessibilityIdentifier("mosaic.overlay")
                    }
                }
                .font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
            }
            if model.latestDeepSkyResultURL != nil {
                WorkspacePreviewSourceControl(model: model, imageURL: currentURL)
            }
            PreviewZoomBar(
                model: model,
                magnification: $magnification,
                fitToWindow: $fitToWindow,
                showArtifactMarkedPreview: $showArtifactMarkedPreview,
                hasArtifactMarkedPreview: model.artifactMarkedPreviewURL != nil,
                imageURL: currentURL
            )

            ZStack {
                Color.clear.photonStackCanvas()

                CurvePreviewCanvas(curves: model.interactiveCurve, input: model.currentInputURL,
                                  showCurve: !showArtifactMarkedPreview, magnification: $magnification, fit: $fitToWindow) {
                    if let url = currentURL {
                        if ["fit", "fits", "fts"].contains(url.pathExtension.lowercased()) {
                            WorkspaceFITSPreview(model: model, previews: scientificPreviews, input: url,
                                isMosaic: model.isShowingMosaicResult, alignmentStars: showAlignmentStars ? stars : [],
                                magnification: $magnification, fitToWindow: $fitToWindow)
                                .padding(16)
                        } else {
                            PlatformImageView(url: url, preview: model.photoPreview, edits: model.photoDraft, input: model.currentInputURL, allowsDraft: !showArtifactMarkedPreview, alignmentStars: currentURL == model.previewURL && showAlignmentStars ? stars : [], magnification: $magnification, fitToWindow: $fitToWindow)
                                .padding(16)
                        }
                    } else {
                        ContentUnavailableView(model.localized(.noImage), systemImage: "photo")
                            .environment(\.colorScheme, .dark)
                    }
                }
            }
            .onReceive(model.photoDraft.$picking) { if $0 { showArtifactMarkedPreview = false } }
            .onChange(of: model.selectedAssetID) { _, _ in
                magnification = 1.0
                fitToWindow = true
                showArtifactMarkedPreview = false
            }
            .onChange(of: model.previewURL) { oldValue, newValue in
                guard oldValue != newValue, newValue != nil else {
                    return
                }
                magnification = 1.0
                fitToWindow = true
            }
            .onChange(of: model.artifactMarkedPreviewURL) { _, url in
                showArtifactMarkedPreview = url != nil
            }
        }
    }

    private var currentURL: URL? {
        if showArtifactMarkedPreview, let markedPreview = model.artifactMarkedPreviewURL {
            return markedPreview
        }
        return model.previewURL ?? model.selectedAsset?.originalURL
    }
}

private struct CurvePreviewCanvas<Base: View>: View {
    @ObservedObject var curves: InteractiveCurvePreview
    let input: URL?
    let showCurve: Bool
    @Binding var magnification: Double
    @Binding var fit: Bool
    @ViewBuilder var base: () -> Base

    var body: some View {
        if showCurve, let frame = curves.frame, frame.input == input {
            NativeImagePreview(url: frame.file ?? frame.input, magnification: $magnification, fitToWindow: $fit,
                               decodedImage: frame.image).padding(16)
        } else {
            base()
        }
    }
}

private struct PreviewZoomBar: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var magnification: Double
    @Binding var fitToWindow: Bool
    @Binding var showArtifactMarkedPreview: Bool
    let hasArtifactMarkedPreview: Bool
    let imageURL: URL?

    var body: some View {
        HStack(spacing: 8) {
            Button {
                fitToWindow = true
            } label: {
                Label(model.localized(.fitToWindow), systemImage: "arrow.up.left.and.arrow.down.right")
                    .labelStyle(.iconOnly)
            }
            .help(model.localized(.fitToWindow))

            Button {
                fitToWindow = false
                magnification = 1.0
            } label: {
                Text(model.localized(.actualSize))
                    .font(.caption)
                    .frame(minWidth: 34)
            }
            .help(model.localized(.actualSize))

            Divider()
                .frame(height: 18)

            Button {
                fitToWindow = false
                magnification = max(0.1, magnification / 1.25)
            } label: {
                Label(model.localized(.zoomOut), systemImage: "minus.magnifyingglass")
                    .labelStyle(.iconOnly)
            }
            .help(model.localized(.zoomOut))

            Slider(
                value: Binding(
                    get: { magnification },
                    set: { value in
                        fitToWindow = false
                        magnification = value
                    }
                ),
                in: 0.1...8.0
            )
            .frame(minWidth: 70, idealWidth: 120, maxWidth: 150)
            .accessibilityLabel(model.language == .simplifiedChinese ? "缩放比例" : "Zoom level")

            Button {
                fitToWindow = false
                magnification = min(8.0, magnification * 1.25)
            } label: {
                Label(model.localized(.zoomIn), systemImage: "plus.magnifyingglass")
                    .labelStyle(.iconOnly)
            }
            .help(model.localized(.zoomIn))

            Text("\(Int((magnification * 100).rounded()))%")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)

            Menu {
                Picker(model.language == .simplifiedChinese ? "画布背景" : "Canvas background", selection: Binding(
                    get: { model.canvasBackground }, set: { model.setCanvasBackground($0) }
                )) {
                    Text(model.language == .simplifiedChinese ? "近黑" : "Near black").tag(PhotonStackCanvasBackground.nearBlack)
                    Text(model.language == .simplifiedChinese ? "深灰" : "Deep gray").tag(PhotonStackCanvasBackground.darkGray)
                    Text(model.language == .simplifiedChinese ? "中灰" : "Mid gray").tag(PhotonStackCanvasBackground.middleGray)
                }
            } label: {
                Label(model.language == .simplifiedChinese ? "画布背景" : "Canvas background", systemImage: "circle.lefthalf.filled")
                    .labelStyle(.iconOnly)
            }
            .fixedSize(horizontal: true, vertical: false)
            .help(model.language == .simplifiedChinese ? "画布背景" : "Canvas background")
            .accessibilityIdentifier("workspace.canvas-background")

            if hasArtifactMarkedPreview {
                Divider()
                    .frame(height: 18)

                Picker("", selection: $showArtifactMarkedPreview) {
                    Text(model.localized(.originalPreview)).tag(false)
                    Text(model.localized(.markedPreview)).tag(true)
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 128)
                .help(model.localized(.artifactMarkedPreview))
            }

            Spacer()

            if model.latestDeepSkyResultURL == nil, let imageURL {
                Text(imageURL.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(imageURL.path)
                    .accessibilityLabel("\(model.localized(.currentImageLabel)): \(imageURL.lastPathComponent)")
                    .accessibilityIdentifier("workspace.current-image")
            }
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(PhotonStackTheme.chrome)
        .disabled(imageURL == nil)
    }
}

private struct PlatformImageView: View {
    let url: URL
    @ObservedObject var preview: PhotoAdjustmentPreview
    @ObservedObject var edits: PhotoAdjustmentDraft
    let input: URL?
    let allowsDraft: Bool
    let alignmentStars: [CGPoint]
    private var draft: PhotoAdjustmentPreview.Frame? {
        guard allowsDraft, let frame = preview.frame, frame.input == input else { return nil }
        return frame
    }
    @Binding var magnification: Double
    @Binding var fitToWindow: Bool

    private var samplePoint: ((CGPoint) -> Void)? {
        guard edits.picking, let draft, draft.settings == edits.settings else { return nil }
        return { point in edits.sample(input: draft.input, point: point, displayed: draft.settings) }
    }

    var body: some View {
        #if os(macOS)
        NativeImagePreview(url: url, magnification: $magnification, fitToWindow: $fitToWindow, decodedImage: draft?.image, decodedSize: draft?.sourceSize, samplePoint: samplePoint, alignmentStars: alignmentStars)
        #else
        if let draft {
            Image(decorative: draft.image, scale: 1).resizable().scaledToFit()
                .overlay {
                    if let samplePoint {
                        GeometryReader { geometry in
                            Color.clear.contentShape(Rectangle()).onTapGesture { point in
                                samplePoint(CGPoint(x: point.x / geometry.size.width, y: point.y / geometry.size.height))
                            }
                        }
                    }
                }
        } else if let data = try? Data(contentsOf: url), let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
        } else {
            ContentUnavailableView(url.lastPathComponent, systemImage: "exclamationmark.triangle")
        }
        #endif
    }
}
