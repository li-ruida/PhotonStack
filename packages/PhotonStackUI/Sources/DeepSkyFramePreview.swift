import AppKit
import PhotonStackAppCore
import SwiftUI

@MainActor
final class DeepSkyReviewPreviewStore: ObservableObject {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonStackFrameReview-\(UUID().uuidString)")
    private struct Key: Hashable {
        let input: String
        let version: PreviewFileVersion?
        let decode: String
    }
    private var cache: [Key: URL] = [:]
    private var order: [Key] = []
    private var lastNavigation: ContinuousClock.Instant?

    private func key(_ input: String, model: PhotonStackWorkspaceModel) -> Key {
        Key(input: input, version: PreviewFileVersion(input),
            decode: model.deepSkyReviewDecodeKey(for: URL(fileURLWithPath: input)))
    }

    func invalidate(_ input: String, model: PhotonStackWorkspaceModel) {
        let request = key(input, model: model)
        order.removeAll { $0 == request }
        if let url = cache.removeValue(forKey: request) { try? FileManager.default.removeItem(at: url) }
    }

    func cachedURL(_ input: String, model: PhotonStackWorkspaceModel) -> URL? {
        cachedURL(for: key(input, model: model))
    }

    private func cachedURL(for key: Key) -> URL? {
        guard key.version != nil, let url = cache[key], FileManager.default.fileExists(atPath: url.path) else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return url
    }

    func load(_ input: String, model: PhotonStackWorkspaceModel, browsing: Bool = false) async throws -> URL {
        try Task.checkCancellation()
        let now = ContinuousClock.now
        let rapidNavigation = browsing && lastNavigation.map { now - $0 < .milliseconds(150) } == true
        if browsing { lastNavigation = now }
        var request = key(input, model: model)
        if let url = cachedURL(for: request) { return url }
        // SwiftUI cancels the old selection's task while the arrow key repeats.
        // A single click or a cached frame can be shown immediately.
        if rapidNavigation {
            try await Task.sleep(for: .milliseconds(100))
            request = key(input, model: model)
            if let url = cachedURL(for: request) { return url }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent(UUID().uuidString + ".tiff")
        do {
            try await model.makeDeepSkyReviewPreview(input: URL(fileURLWithPath: input), output: output)
            try Task.checkCancellation()
            guard request == key(input, model: model) else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: input])
            }
            if let existing = cachedURL(for: request) {
                try? FileManager.default.removeItem(at: output)
                return existing
            }
            cache[request] = output
            order.removeAll { $0 == request }
            order.append(request)
            while order.count > 4 {
                if let expired = cache.removeValue(forKey: order.removeFirst()) { try? FileManager.default.removeItem(at: expired) }
            }
            return output
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

struct DeepSkyFramePreview: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let frame: DeepSkyReport.Frame
    let reference: DeepSkyReport.Frame?
    @StateObject private var previews = DeepSkyReviewPreviewStore()
    @State private var currentURL: URL?
    @State private var referenceURL: URL?
    @State private var showingReference = false
    @State private var loading = false
    @State private var referenceLoading = false
    @State private var failure: String?
    @State private var referenceFailure: String?
    @State private var magnification = 1.0
    @State private var fit = true
    @State private var releaseGeneration = 0
    @State private var retry = 0
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var canCompare: Bool { referenceURL != nil && !frame.reference && !loading && failure == nil }
    private var displayedURL: URL? { showingReference && canCompare ? referenceURL : currentURL }
    private var requestKey: [String] {
        [frame.input, reference?.input].compactMap { $0 }.flatMap {
            [$0, model.deepSkyReviewDecodeKey(for: URL(fileURLWithPath: $0))]
        }
    }

    var body: some View {
        ZStack {
            Color.clear.photonStackCanvas()
            if let url = displayedURL {
                NativeImagePreview(url: url, magnification: $magnification, fitToWindow: $fit)
                    // Never label the previous exposure as the newly selected one.
                    .opacity(loading || failure != nil ? 0 : 1)
            }
            if let failure, !loading {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(PhotonStackTheme.error)
                    Text(failure).font(.caption).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    Button(chinese ? "重试" : "Retry") { retry += 1 }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("review.preview.retry")
                    Button(chinese ? "在访达中显示原片" : "Show original in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: frame.input)])
                    }
                    .buttonStyle(.bordered)
                }
                .padding(12).photonStackHUDSurface()
                .padding(.horizontal, 12)
                .accessibilityIdentifier("review.preview.error")
            }
        }
        .frame(minHeight: 190)
        .overlay(alignment: .top) { information.padding(8) }
        .overlay(alignment: .bottom) { controls.padding(8) }
        .clipShape(RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.control))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("review.preview")
        .task(id: requestKey + [String(retry)]) {
            releaseGeneration += 1
            referenceURL = nil; showingReference = false; failure = nil; loading = true
            referenceFailure = nil; referenceLoading = false
            do {
                let current = try await previews.load(frame.input, model: model, browsing: true)
                try Task.checkCancellation()
                currentURL = current; loading = false
                if let reference, reference.input != frame.input {
                    // A failed reference remains a partial failure; the current
                    // frame stays visible and usable at its existing zoom.
                    referenceLoading = true
                    do {
                        let other = try await previews.load(reference.input, model: model)
                        try Task.checkCancellation()
                        referenceURL = other
                        referenceLoading = false
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        guard !Task.isCancelled else { return }
                        referenceFailure = model.processingErrorMessage(error)
                        referenceLoading = false
                    }
                }
            } catch is CancellationError { }
            catch { if !Task.isCancelled { failure = model.processingErrorMessage(error); loading = false } }
        }
        .onDisappear { showingReference = false }
    }

    private var information: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Label(showingReference && canCompare
                      ? (chinese ? "参考帧 #\((reference?.index ?? 0) + 1)" : "Reference #\((reference?.index ?? 0) + 1)")
                      : (chinese ? "原片 #\(frame.index + 1)" : "Original #\(frame.index + 1)"),
                      systemImage: showingReference && canCompare ? "star" : "photo")
                    .font(.caption.weight(.medium)).monospacedDigit()
                Text(chinese ? "拉伸预览 · 未配准" : "Stretched · Unregistered")
                    .font(.caption2).foregroundStyle(PhotonStackTheme.textSecondary)
            }
            .padding(8).photonStackHUDSurface()
            .help(chinese ? "单张拉伸预览 · 未配准 · 不改原片；用于检查星形与轨迹，不直接比较亮度。"
                  : "Stretched original, unregistered. Inspect star shape and trails; brightness is not directly comparable. The original is unchanged.")
            Spacer(minLength: 0)
            if loading || referenceLoading {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text(loading ? (chinese ? "读取原片…" : "Loading original…")
                         : (chinese ? "读取参考帧…" : "Loading reference…"))
                        .font(.caption)
                }
                .padding(8).photonStackHUDSurface()
                .accessibilityIdentifier("review.preview.loading")
            } else if let referenceFailure {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(PhotonStackTheme.warning)
                    .padding(8).photonStackHUDSurface()
                    .help((chinese ? "参考帧无法读取：" : "Reference preview unavailable: ") + referenceFailure)
                    .accessibilityLabel(chinese ? "参考帧无法读取" : "Reference preview unavailable")
                    .accessibilityValue(referenceFailure)
                    .accessibilityIdentifier("review.preview.reference-error")
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button(chinese ? "适应" : "Fit") { fit = true }
                .help(chinese ? "查看整张原片" : "Fit the full frame")
                .accessibilityIdentifier("review.preview.fit")
            Button("1:1") { fit = false; magnification = 1 }
                .help(chinese ? "一个原片像素对应一个屏幕像素" : "One source pixel per screen pixel")
                .accessibilityIdentifier("review.preview.native")
            Button("2×") { fit = false; magnification = 2 }
                .help(chinese ? "以 2 倍像素大小查看星形与轨迹" : "Inspect star shape and trails at twice the pixel size")
                .accessibilityIdentifier("review.preview.double")
            Divider().frame(height: 20)
            ReviewReferenceHoldButton(chinese: chinese, enabled: canCompare,
                                      help: comparisonHelp, releaseGeneration: releaseGeneration) { holding in
                showingReference = holding && canCompare
            }
        }
        .buttonStyle(.bordered).controlSize(.small)
        .padding(8).photonStackHUDSurface()
    }

    private var comparisonHelp: String {
        if loading { return chinese ? "正在读取当前原片" : "The current original is loading" }
        if failure != nil { return chinese ? "当前原片无法读取" : "The current original is unavailable" }
        if frame.reference { return chinese ? "当前帧就是参考帧" : "This is the reference frame" }
        if reference == nil { return chinese ? "报告没有参考帧" : "The report has no reference frame" }
        if referenceLoading { return chinese ? "正在读取参考帧" : "The reference frame is loading" }
        if let referenceFailure { return (chinese ? "参考帧无法读取：" : "Reference preview unavailable: ") + referenceFailure }
        if referenceURL == nil { return chinese ? "参考帧预览尚不可用" : "The reference preview is not available yet" }
        return chinese ? "按住鼠标或聚焦后按住空格查看参考帧，松开恢复；辅助功能操作可切换。保持缩放，预览未配准，亮度不可直接比较。"
            : "Hold the mouse or focused Space to view the reference; release to restore. Accessibility press toggles. Zoom is retained; previews are unregistered and brightness is not directly comparable."
    }
}
