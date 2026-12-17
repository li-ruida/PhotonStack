import AppKit
import PhotonStackAppCore
import SwiftUI

@MainActor
final class DeepSkyReviewPreviewStore: ObservableObject {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonStackFrameReview-\(UUID().uuidString)")
    struct Key: Hashable {
        let input: String
        let version: PreviewFileVersion?
        let decode: String
        let mode: FITSPreviewMode

        func sameSource(as other: Key) -> Bool {
            input == other.input && version == other.version && decode == other.decode
        }
    }
    struct Preview {
        let url: URL
        let appearance: FITSReviewAppearance
        let hasIncompleteCoverage: Bool
        let calibration: SpectralDisplayEvidence?
        let bytes: Int64
    }
    // Views of the same input share a render, including a simultaneous
    // reference view. Each observer can cancel independently.
    private struct Render {
        let task: Task<Preview, Error>
        var observers: Set<UUID>
    }
    private var rendering: [Key: Render] = [:]
    private var cache: [Key: Preview] = [:]
    private var order: [Key] = []
    private var lastNavigation: ContinuousClock.Instant?
    private let byteLimit: Int64

    init(byteLimit: Int64 = 384 << 20) { self.byteLimit = max(byteLimit, 0) }

    // The receipt and solved master can live on an external disk. Take
    // filesystem snapshots off the main actor, before and after rendering.
    private func snapshot(_ input: String, model: PhotonStackWorkspaceModel, mode: FITSPreviewMode) async throws -> Key {
        let url = URL(fileURLWithPath: input)
        let settings = model.deepSkyReviewDecodeArguments(for: url).joined(separator: "|")
        let result = await Task.detached(priority: Task.currentPriority) {
            Key(input: input, version: PreviewFileVersion(input),
                decode: settings + SpectralCalibrationDisplayPreview.cacheKey(for: url), mode: mode)
        }.value
        try Task.checkCancellation()
        guard settings == model.deepSkyReviewDecodeArguments(for: url).joined(separator: "|")
        else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: input]) }
        return result
    }

    func key(_ input: String, model: PhotonStackWorkspaceModel, mode: FITSPreviewMode = .neutral) -> Key {
        Key(input: input, version: PreviewFileVersion(input),
            decode: model.deepSkyReviewDecodeKey(for: URL(fileURLWithPath: input)), mode: mode)
    }

    func invalidate(_ input: String, model: PhotonStackWorkspaceModel) {
        // Retry must invalidate the selected transfer as well as stale
        // versions of the same source, including after a file replacement.
        for request in rendering.keys.filter({ $0.input == input }) {
            rendering.removeValue(forKey: request)?.task.cancel()
        }
        for request in order.filter({ $0.input == input }) {
            if let url = cache.removeValue(forKey: request)?.url { try? FileManager.default.removeItem(at: url) }
        }
        order.removeAll { $0.input == input }
    }

    func cachedURL(_ input: String, model: PhotonStackWorkspaceModel) -> URL? {
        cachedPreview(for: key(input, model: model))?.url
    }

    /// A presentation lookup must not extend an entry’s lifetime.
    func cachedAppearance(_ input: URL, model: PhotonStackWorkspaceModel, mode: FITSPreviewMode) -> FITSReviewAppearance? {
        let request = key(input.path, model: model, mode: mode)
        guard request.version != nil else { return nil }
        return cache[request]?.appearance
    }

    func hasIncompleteCoverage(_ key: Key) -> Bool {
        cache[key]?.hasIncompleteCoverage == true
    }

    func calibration(for key: Key) -> SpectralDisplayEvidence? { cache[key]?.calibration }

    private func cachedPreview(for key: Key) -> Preview? {
        guard key.version != nil, let preview = cache[key], FileManager.default.fileExists(atPath: preview.url.path) else { return nil }
        order.removeAll { $0 == key }
        order.append(key)
        return preview
    }

    func load(_ input: String, model: PhotonStackWorkspaceModel, browsing: Bool = false, mode: FITSPreviewMode = .neutral) async throws -> URL {
        try await loadPreview(input, model: model, browsing: browsing, mode: mode).url
    }

    func loadPreview(_ input: String, model: PhotonStackWorkspaceModel, browsing: Bool = false,
                     mode: FITSPreviewMode) async throws -> Preview {
        try Task.checkCancellation()
        let now = ContinuousClock.now
        let rapidNavigation = browsing && lastNavigation.map { now - $0 < .milliseconds(150) } == true
        if browsing { lastNavigation = now }
        var request = try await snapshot(input, model: model, mode: mode)
        if let hit = cachedPreview(for: request) { return hit }
        // SwiftUI cancels the old selection's task while the arrow key repeats.
        // A single click or a cached frame can be shown immediately.
        if rapidNavigation {
            try await Task.sleep(for: .milliseconds(100))
            request = try await snapshot(input, model: model, mode: mode)
            if let hit = cachedPreview(for: request) { return hit }
        }
        // Let the decoder supply its specific missing/unreadable-file error.
        // A source without an identity must not share a render or publish it.
        if request.version == nil { return try await render(request, model: model) }
        let current = request
        let observer = UUID()
        let task: Task<Preview, Error>
        if let shared = rendering[current]?.task {
            task = shared
            rendering[current]?.observers.insert(observer)
        } else {
            task = Task { @MainActor in
                try Task.checkCancellation()
                return try await self.render(current, model: model)
            }
            rendering[current] = Render(task: task, observers: [observer])
        }
        defer { unsubscribe(observer, from: current) }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            Task { @MainActor [weak self] in self?.unsubscribe(observer, from: current) }
        }
    }

    private func unsubscribe(_ observer: UUID, from key: Key) {
        guard rendering[key]?.observers.remove(observer) != nil,
              rendering[key]?.observers.isEmpty == true else { return }
        rendering.removeValue(forKey: key)?.task.cancel()
    }

    private func render(_ request: Key, model: PhotonStackWorkspaceModel) async throws -> Preview {
        let (input, mode) = (request.input, request.mode)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent(UUID().uuidString + ".tiff")
        do {
            let result = try await model.makeDeepSkyReviewPreview(input: URL(fileURLWithPath: input), output: output, mode: mode)
            try Task.checkCancellation()
            guard request.version != nil, try await snapshot(input, model: model, mode: mode) == request else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: input])
            }
            if let existing = cachedPreview(for: request) {
                try? FileManager.default.removeItem(at: output)
                return existing
            }
            let report = try? JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any]
            let calibration = mode.requiresSpectralRecipe ? try SpectralDisplayEvidence.read(report ?? [:], mode: mode) : nil
            let preview = Preview(url: output, appearance: FITSReviewAppearance(report: report ?? [:], requested: mode),
                                  hasIncompleteCoverage: report?["hasIncompleteCoverage"] as? Bool == true,
                                  calibration: calibration, bytes: FileVersionStamp(output.path)?.size ?? Int64.max / 8)
            cache[request] = preview
            order.removeAll { $0 == request }
            order.append(request)
            // Keep the currently displayed file even when it alone exceeds
            // the budget. Older entries compete on bytes as well as count.
            while order.count > 1 && (order.count > 4 || cache.values.reduce(Int64(0), { $0 + $1.bytes }) > byteLimit) {
                if let expired = cache.removeValue(forKey: order.removeFirst())?.url { try? FileManager.default.removeItem(at: expired) }
            }
            return preview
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
    @State private var current: DeepSkyReviewPreviewStore.Preview?
    @State private var referencePreview: DeepSkyReviewPreviewStore.Preview?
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
    private var canCompare: Bool { referencePreview != nil && !frame.reference && !loading && failure == nil }
    private var displayed: DeepSkyReviewPreviewStore.Preview? {
        showingReference && canCompare ? referencePreview : current
    }
    private var requestKey: [String] {
        [frame.input, reference?.input].compactMap { $0 }.flatMap {
            [$0, model.fitsMode.rawValue, model.deepSkyReviewDecodeKey(for: URL(fileURLWithPath: $0))]
        }
    }

    var body: some View {
        ZStack {
            Color.clear.photonStackCanvas()
            if let url = displayed?.url {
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
            referencePreview = nil; showingReference = false; failure = nil; loading = true
            referenceFailure = nil; referenceLoading = false
            do {
                let preview = try await previews.loadPreview(frame.input, model: model, browsing: true, mode: model.fitsMode)
                try Task.checkCancellation()
                current = preview; loading = false
                if let reference, reference.input != frame.input {
                    // A failed reference remains a partial failure; the current
                    // frame stays visible and usable at its existing zoom.
                    referenceLoading = true
                    do {
                        let other = try await previews.loadPreview(reference.input, model: model, mode: model.fitsMode)
                        try Task.checkCancellation()
                        referencePreview = other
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

    private var appearanceLabel: String {
        let status = chinese ? "未配准" : "Unregistered"
        guard !loading, failure == nil, let displayed else { return status }
        return displayed.appearance.title(chinese: chinese) + " · " + status
    }

    private var information: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Label(showingReference && canCompare
                      ? (chinese ? "参考帧 #\((reference?.index ?? 0) + 1)" : "Reference #\((reference?.index ?? 0) + 1)")
                      : (chinese ? "原片 #\(frame.index + 1)" : "Original #\(frame.index + 1)"),
                      systemImage: showingReference && canCompare ? "star" : "photo")
                    .font(.caption.weight(.medium)).monospacedDigit()
                Text(appearanceLabel)
                    .font(.caption2).foregroundStyle(PhotonStackTheme.textSecondary)
            }
            .padding(8).photonStackHUDSurface()
            .help(chinese ? "单张预览保留原片。请检查星形与轨迹，未配准的预览不宜直接比较亮度。"
                  : "Inspect star shape and trails on unregistered previews. Brightness is not directly comparable. The original is unchanged.")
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
        if referencePreview == nil { return chinese ? "参考帧预览尚不可用" : "The reference preview is not available yet" }
        return chinese ? "按住鼠标或聚焦后按住空格查看参考帧，松开恢复；辅助功能操作可切换。保持缩放，预览未配准，亮度不可直接比较。"
            : "Hold the mouse or focused Space to view the reference; release to restore. Accessibility press toggles. Zoom is retained; previews are unregistered and brightness is not directly comparable."
    }
}
