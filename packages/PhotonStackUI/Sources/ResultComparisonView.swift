import AppKit
import ImageIO
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
import UniformTypeIdentifiers

struct ResultComparisonControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    var context = "workspace"
    @State private var presented = false
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var currentResult: URL? {
        context == "deep-sky" ? model.latestDeepSkyResultURL : (model.previewURL ?? model.latestDeepSkyResultURL)
    }

    var body: some View {
        Button { presented = true } label: {
            Label(chinese ? "成片对比" : "Compare results", systemImage: "rectangle.on.rectangle")
        }
        .accessibilityIdentifier(context == "workspace" ? "result-comparison.open" : "result-comparison.open.\(context)")
        .help(chinese ? "在同一位置和缩放下切换成片，检查细节与噪点。" : "Compare detail and noise at the same position and zoom.")
        .disabled(model.isProcessing)
        .sheet(isPresented: $presented) {
            if let master = model.fitsReviewSource, currentResult == model.previewURL, previousResult == nil,
               model.visibleScientificMaster != nil || model.hasAlternateFITSReview(master) {
                ResultComparisonView(currentURL: master, referenceURL: master, chinese: chinese,
                                     review: .init(model: model, mode: model.fitsReviewMode(for: master)),
                                     excludesDraft: model.pendingTool != nil)
            } else {
                ResultComparisonView(currentURL: currentResult,
                                     referenceURL: previousResult, chinese: chinese, historySources: historySources,
                                     excludesDraft: model.pendingTool != nil)
            }
        }
    }

    private var previousResult: URL? {
        let current = currentResult
        if let input = ResultComparisonHistory.finishingInput(current: current,
                                                               operations: model.project.editGraph.operations) {
            return input
        }
        // Only suggest an earlier result from this project's deep-sky history.
        // Arbitrary loaded photographs must be selected explicitly.
        guard current == model.latestDeepSkyResultURL else { return nil }
        return model.project.editGraph.operations.reversed().compactMap { operation -> URL? in
            guard operation.isEnabled, operation.parameters["mode"] == "deepSkyRecipe",
                  let path = operation.parameters["output"], !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path)
            return url != current && FileManager.default.fileExists(atPath: path) ? url : nil
        }.first
    }

    private var historySources: ResultComparisonSources? {
        guard let current = currentResult, let reference = previousResult else { return nil }
        func report(_ output: URL) -> URL? {
            guard let operation = model.project.editGraph.operations.last(where: {
                $0.isEnabled && $0.parameters["mode"] == "deepSkyRecipe" && $0.parameters["output"] == output.path
            }), let path = operation.parameters["report"] else { return nil }
            return URL(fileURLWithPath: path)
        }
        guard let a = report(current), let b = report(reference) else { return nil }
        return ResultComparisonSources(currentReport: a, referenceReport: b)
    }
}

/// Suggest the actual input of a known, geometry-preserving display adjustment.
/// Matching the output matters: the last history entry may belong to another branch.
enum ResultComparisonHistory {
    private static let displayExtensions: Set<String> = ["tif", "tiff", "png", "jpg", "jpeg", "heic", "heif"]
    static func finishingInput(current: URL?, operations: [EditOperation]) -> URL? {
        guard let current,
              let operation = operations.last(where: { $0.parameters["output"] == current.path }),
              operation.isEnabled else { return nil }
        let mode = operation.parameters["mode"]
        let displayFinishing = (operation.kind == .localContrast && mode == "continuum-v1")
            || (operation.kind == .denoise && mode == "display-grid-v1")
            || (operation.kind == .colorNeutralize && mode == "removeGreen")
        guard displayFinishing || preservesGeometry(operation),
              let path = operation.parameters["input"], !path.isEmpty else { return nil }
        let input = URL(fileURLWithPath: path)
        guard input.standardizedFileURL != current.standardizedFileURL,
              displayExtensions.contains(input.pathExtension.lowercased()),
              displayExtensions.contains(current.pathExtension.lowercased()),
              FileManager.default.fileExists(atPath: input.path),
              FileManager.default.fileExists(atPath: current.path) else { return nil }
        if !displayFinishing {
            // The curves tool may commit a smaller proxy and replay it for
            // export. Never swap a proxy and a full-size image at 1:1.
            guard let source = RasterGeometry(input), source == RasterGeometry(current) else { return nil }
        }
        return input
    }

    /// A committed curve may contain only an engine preview. Request the
    /// identity curve from that same decoder at precisely the same width,
    /// never a geometrically similar but differently sampled original.
    static func curvePreviewReference(current: URL?, operations: [EditOperation],
                                      service: any ProcessingService) async -> (URL, CGImage)? {
        guard let current, let node = operations.last(where: { $0.parameters["output"] == current.path }),
              node.isEnabled, node.kind == .curves, preservesGeometry(node),
              let path = node.parameters["input"], !path.isEmpty else { return nil }
        let input = URL(fileURLWithPath: path)
        guard input.standardizedFileURL != current.standardizedFileURL,
              displayExtensions.contains(input.pathExtension.lowercased()),
              displayExtensions.contains(current.pathExtension.lowercased()),
              let originalStamp = PreviewFileVersion(path), let currentStamp = PreviewFileVersion(current.path),
              let source = RasterGeometry(input), let proxy = RasterGeometry(current),
              source.orientation == 1, proxy.orientation == 1, source.width > proxy.width,
              (512...1600).contains(proxy.width), proxy.height <= 8_192,
              abs(Double(source.height) * Double(proxy.width) / Double(source.width) - Double(proxy.height)) <= 1,
              !Task.isCancelled else { return nil }
        guard let image = try? await EngineCurvePreview.interactiveImage(
            using: service, input: input, width: proxy.width, rawOptions: RawProcessingOptions(),
            points: [(0, 0), (0.5, 0.5), (1, 1)], channel: .rgb),
            !Task.isCancelled, image.width == proxy.width, image.height == proxy.height,
            PreviewFileVersion(path) == originalStamp, PreviewFileVersion(current.path) == currentStamp else { return nil }
        return (input, image)
    }

    private static func preservesGeometry(_ operation: EditOperation) -> Bool {
        let parameters = operation.parameters
        guard parameters["mode"] == nil else { return false }
        switch operation.kind {
        case .photoAdjust:
            guard let edits = PhotoAdjustments(operationParameters: parameters) else { return false }
            return edits.aspect == .original && edits.quarterTurns == 0 && edits.cropScale == 1 &&
                !edits.mirror && !edits.flipVertical
        case .curves: return parameters["points"]?.isEmpty == false
        case .denoise, .sharpen: return parameters["amount"] != nil
        case .stretch: return parameters["targetBackground"] != nil
        default: return false
        }
    }
}

/// Header-only alignment check. Never decode a full frame to decide whether
/// to offer the Before button or to load a mask reference.
struct RasterGeometry: Equatable, Sendable {
    let width: Int
    let height: Int
    let orientation: Int
    init?(_ url: URL) {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let image = CGImageSourceCreateWithURL(url as CFURL, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        self.width = width
        self.height = height
        orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
    }
}

struct ResultComparisonPair {
    let current: CGImage
    let reference: CGImage
    static func validate(current: CGImage, reference: CGImage) -> Bool {
        current.width == reference.width && current.height == reference.height
    }
}

/// The comparison sheet's native loader reads display files. Scientific inputs
/// use the same cache and transfer as the canvas, even when the reference is
/// an external TIFF selected later.
@MainActor
struct ResultComparisonReview {
    let model: PhotonStackWorkspaceModel
    let mode: FITSPreviewMode

    func preview(_ url: URL, reference: Bool) async throws -> DeepSkyReviewPreviewStore.Preview? {
        guard AssetKind.detect(from: url) == .fits else { return nil }
        return try await model.canvas.reviews.loadPreview(url.path, model: model, mode: reference ? mode.comparison : mode)
    }
}

struct ResultComparisonView: View {
    @Environment(\.dismiss) private var dismiss
    @State var currentURL: URL?
    @State var referenceURL: URL?
    let chinese: Bool
    @State var historySources: ResultComparisonSources? = nil
    var review: ResultComparisonReview? = nil
    var excludesDraft = false
    @State private var currentAppearance: FITSReviewAppearance?
    @State private var referenceAppearance: FITSReviewAppearance?
    @State private var pair: ResultComparisonPair?
    @State private var error: String?
    @State private var loading = false
    @State private var loadRevision = 0
    @State private var showReference = false
    @State private var magnification = 1.0
    @State private var fitToWindow = true
    @State private var commonRegion: CGRect?

    var body: some View {
        ToolSheetShell(id: "result-comparison", title: chinese ? "成片对比" : "Compare results",
                       size: .standard, chinese: chinese, onClose: { dismiss() }) {
            if excludesDraft {
                Label(chinese ? "这里只比较已应用版本。返回画布，按住「对比」可检查正在试调的效果。"
                      : "Applied images only. Hold Compare on the canvas to inspect your pending adjustment.",
                      systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                chooseButton(reference: true)
                chooseButton(reference: false)
                Spacer()
                Button(chinese ? "适配" : "Fit") { fitToWindow = true }
                    .accessibilityIdentifier("result-comparison.fit")
                Button("1:1") { fitToWindow = false; magnification = 1 }
                    .accessibilityIdentifier("result-comparison.native")
                Button("2×") { fitToWindow = false; magnification = 2 }
                    .accessibilityIdentifier("result-comparison.double")
                Text("\(Int((magnification * 100).rounded()))%")
                    .monospacedDigit().frame(width: 55)
            }
            HStack {
                Picker(chinese ? "显示" : "Show", selection: $showReference) {
                    Text(chinese ? "参考成片" : "Reference").tag(true)
                    Text(chinese ? "当前成片" : "Current").tag(false)
                }.pickerStyle(.segmented).frame(width: 280)
                Button(chinese ? "切换（空格）" : "Toggle (Space)") { showReference.toggle() }
                    .keyboardShortcut(.space, modifiers: [])
                    .accessibilityIdentifier("result-comparison.toggle")
                Spacer()
                if let pair { Text("\(pair.current.width) × \(pair.current.height) px").foregroundStyle(.secondary) }
            }.disabled(pair == nil || loading)
                .help(loading ? (chinese ? "正在读取图像" : "Loading images") : pair == nil ? (chinese ? "请选择两张构图和尺寸相同的成片" : "Choose two results with matching framing and dimensions") : (chinese ? "切换成片（Space）" : "Toggle results (Space)"))
            HStack {
                Text((chinese ? "参考图 · " : "Reference · ") + name(referenceURL, appearance: referenceAppearance))
                    .help(referenceURL?.path ?? "")
                Spacer()
                Text((chinese ? "当前图 · " : "Current · ") + name(currentURL, appearance: currentAppearance))
                    .help(currentURL?.path ?? "")
            }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if let region = commonRegion {
                Text(chinese ? "同一母片的共同区域：\(Int(region.width)) × \(Int(region.height)) px；原像素对比，未缩放配准。"
                     : "Shared master region: \(Int(region.width)) × \(Int(region.height)) px; original pixels without resampling.")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("result-comparison.common-region")
            }
        } content: {
            ZStack {
                if let pair, let currentURL, let referenceURL {
                    NativeImagePreview(url: showReference ? referenceURL : currentURL,
                                       magnification: $magnification, fitToWindow: $fitToWindow,
                                       decodedImage: showReference ? pair.reference : pair.current,
                                       centerFirstImage: true)
                } else if loading {
                    ProgressView(chinese ? "正在读取原生像素…" : "Loading native pixels…")
                } else {
                    ContentUnavailableView(chinese ? "选择两张成片" : "Choose two results",
                                           systemImage: "rectangle.on.rectangle",
                                           description: Text(chinese ? "使用相同构图、相同尺寸的 TIFF、PNG、JPEG 或 HEIF 成片。" : "Choose TIFF, PNG, JPEG or HEIF images with identical framing and dimensions."))
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } footer: {
            if let error { StatusBanner(kind: .error, message: error, chinese: chinese) }
            DisclosureGroup(chinese ? "关于此方法" : "About this method") {
            Text(chinese ? "切换时保持位置与缩放。比较环状边缘、暗纹和背景颗粒；此窗口不会改变项目或导出结果。" : "Position and zoom stay fixed while switching. Inspect edges, dust lanes and grain. This view does not change the project or exported result.")
                .font(.caption).foregroundStyle(.secondary)
            }
        }
            .task(id: loadRevision) { await loadPair() }
    }

    private func name(_ url: URL?, appearance: FITSReviewAppearance?) -> String {
        let prefix = appearance.map { $0.title(chinese: chinese) + " · " } ?? ""
        return prefix + (url?.lastPathComponent ?? "—")
    }

    private func chooseButton(reference: Bool) -> some View {
        let url = reference ? referenceURL : currentURL
        let label = reference ? (chinese ? "选择参考图…" : "Choose reference…") : (chinese ? "选择当前图…" : "Choose current…")
        return Button(label) {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.tiff, .png, .jpeg, .heic]
            panel.allowsMultipleSelection = false
            panel.message = chinese ? "选择相同构图的已显影成片。" : "Select a developed image with matching framing."
            if panel.runModal() == .OK, let chosen = panel.url {
                // Clear both decoded images before any new file can be labelled.
                pair = nil; error = nil; commonRegion = nil; historySources = nil
                currentAppearance = nil
                referenceAppearance = nil
                if reference { referenceURL = chosen } else { currentURL = chosen }
                loadRevision += 1
            }
        }.help(url?.path ?? label)
            .accessibilityIdentifier(reference ? "result-comparison.choose-reference" : "result-comparison.choose-current")
    }

    @MainActor private func loadPair() async {
        pair = nil; error = nil; loading = false; commonRegion = nil
        guard let currentURL, let referenceURL else { return }
        let sameFile = currentURL.standardizedFileURL == referenceURL.standardizedFileURL
        guard !sameFile || (review != nil && AssetKind.detect(from: currentURL) == .fits) else {
            error = chinese ? "请选择两张不同的成片。" : "Choose two different image files."; return
        }
        loading = true
        do {
            let a = try await review?.preview(currentURL, reference: false)
            let b = try await review?.preview(referenceURL, reference: true)
            try Task.checkCancellation()
            currentAppearance = a?.appearance
            referenceAppearance = b?.appearance
            if sameFile && a?.appearance == b?.appearance {
                error = chinese ? "两种设置使用了相同的显示效果。可另选参考图。"
                    : "Both settings produced the same appearance. Choose a different reference."
                loading = false
                return
            }
            let loader = NativePreviewImageLoader()
            guard let current = try await loader.load(a?.url ?? currentURL),
                  let reference = try await loader.load(b?.url ?? referenceURL) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try Task.checkCancellation()
            if let historySources {
                let geometry = try await ResultComparisonProvenanceLoader().load(historySources,
                    currentURL: currentURL, referenceURL: referenceURL,
                    currentSize: CGSize(width: current.width, height: current.height),
                    referenceSize: CGSize(width: reference.width, height: reference.height))
                try Task.checkCancellation()
                pair = try geometry.crop(current: current, reference: reference)
                commonRegion = geometry.common
                fitToWindow = false; magnification = 1; showReference = false; loading = false
                return
            }
            guard ResultComparisonPair.validate(current: current, reference: reference) else {
                error = chinese ? "尺寸不同：当前图 \(current.width)×\(current.height)，参考图 \(reference.width)×\(reference.height)。请使用同一裁边范围的成片，避免缩放造成误判。" : "Dimensions differ: current \(current.width)×\(current.height), reference \(reference.width)×\(reference.height). Use the same crop for a fair comparison."
                loading = false; return
            }
            pair = ResultComparisonPair(current: current, reference: reference)
            fitToWindow = true; showReference = false; loading = false
        } catch is CancellationError { return }
        catch let issue as ResultComparisonGeometryError {
            guard !Task.isCancelled else { return }
            switch issue {
            case .unavailable:
                error = chinese ? "旧成片缺少母片来源或裁边记录，无法自动核对位置。可手动选择两张已确认构图一致的成片。"
                    : "A result lacks master identity or crop metadata. Manually choose images whose framing you have verified."
            case .unrelated:
                error = chinese ? "两张成片来自不同母片，无法自动保证位置一致。请手动选择并确认构图。"
                    : "These results use different masters. Choose images manually after checking their framing."
            case .inconsistent:
                error = chinese ? "成片尺寸与裁边记录不一致，无法安全对齐。请检查所选文件。"
                    : "Image dimensions do not match the crop record. Check the selected files."
            case .noOverlap:
                error = chinese ? "两张成片的裁边没有共同区域。" : "The two crops have no overlapping region."
            case .changedOutput:
                error = chinese ? "成片文件在处理完成后被修改，原裁边记录可能已失效。请手动选择并确认构图。"
                    : "An image was changed after processing. Its crop record may be stale; choose and verify the framing manually."
            }
            loading = false
        }
        catch {
            guard !Task.isCancelled else { return }
            self.error = chinese ? "无法读取成片，请检查文件是否仍然存在。" : "Cannot read the image. Check that the file still exists."
            loading = false
        }
    }
}
