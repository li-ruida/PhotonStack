import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI

/// Published only to the canvas. Dragging sliders doesn't invalidate the workspace
/// or substitute a preview bitmap for the input to another edit or export.
@MainActor
final class InteractiveCurvePreview: ObservableObject {
    struct Frame {
        let input: URL
        let image: CGImage?
        let file: URL?
        var sourceSize: CGSize? = nil
    }
    @Published var frame: Frame?
}

protocol PhotoAdjustmentPreviewRendering: Sendable {
    func preview(input: URL, adjustments: PhotoAdjustments, warnings: PhotoClippingWarnings,
                 preciseWarnings: Bool) async throws -> (image: CGImage, sourceSize: CGSize)
}

extension PhotoAdjustmentRenderer: PhotoAdjustmentPreviewRendering {}

@MainActor
final class PhotoAdjustmentPreview: ObservableObject {
    struct Frame {
        let input: URL
        let settings: PhotoAdjustments
        let image: CGImage
        let sourceSize: CGSize
    }
    @Published private(set) var frame: Frame?
    @Published private(set) var errorMessage: String?
    private var pending: (input: URL, settings: PhotoAdjustments, warnings: PhotoClippingWarnings)?
    private var task: Task<Void, Never>?
    private var renderer: (any PhotoAdjustmentPreviewRendering)?
    private var refinement: Task<Void, Never>?
    private var generation = 0

    init(renderer: (any PhotoAdjustmentPreviewRendering)? = nil) {
        self.renderer = renderer
    }

    func schedule(input: URL, settings: PhotoAdjustments, warnings: PhotoClippingWarnings = []) {
        generation += 1
        refinement?.cancel()
        refinement = nil
        pending = (input, settings, warnings)
        guard task == nil else { return }
        let renderer = renderer ?? PhotoAdjustmentRenderer()
        self.renderer = renderer
        task = Task {
            // Consume the most recent slider state per frame. Only one render
            // is active even when pointer events arrive faster than the GPU.
            while !Task.isCancelled, let (source, values, warnings) = pending {
                pending = nil
                let revision = generation
                do {
                    let preview = try await renderer.preview(input: source, adjustments: values, warnings: warnings,
                                                             preciseWarnings: false)
                    try Task.checkCancellation()
                    // While dragging, completed frames for this source and
                    // overlay remain useful even when a newer value is queued.
                    if let pending, pending.input != source || pending.warnings != warnings { continue }
                    frame = Frame(input: source, settings: values, image: preview.image, sourceSize: preview.sourceSize)
                    if errorMessage != nil { errorMessage = nil }
                    if !warnings.isEmpty, revision == generation {
                        refinement = Task {
                            defer { if revision == generation { refinement = nil } }
                            do {
                                try await Task.sleep(for: .milliseconds(200))
                                let precise = try await renderer.preview(input: source, adjustments: values, warnings: warnings,
                                                                        preciseWarnings: true)
                                try Task.checkCancellation()
                                guard revision == generation else { return }
                                frame = Frame(input: source, settings: values, image: precise.image, sourceSize: precise.sourceSize)
                            } catch {
                                guard !Task.isCancelled, revision == generation else { return }
                                errorMessage = error.localizedDescription
                            }
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    guard revision == generation else { continue }
                    frame = nil
                    errorMessage = error.localizedDescription
                }
            }
            if !Task.isCancelled { task = nil }
        }
    }

    func clear(releaseSource: Bool = false) {
        generation += 1
        refinement?.cancel()
        refinement = nil
        task?.cancel()
        task = nil
        pending = nil
        if frame != nil { frame = nil }
        if errorMessage != nil { errorMessage = nil }
        if releaseSource { renderer = nil }
    }
}

@MainActor
final class PhotoAdjustmentDraft: ObservableObject {
    @Published var settings = PhotoAdjustments()
    @Published private(set) var picking = false
    @Published private(set) var sampleRejected = false
    @Published private(set) var sampleError: String?
    private var sampleTask: Task<Void, Never>?

    func togglePicker() {
        let wasPicking = picking
        cancelPicker()
        picking = !wasPicking
    }

    func cancelPicker() {
        sampleTask?.cancel()
        sampleTask = nil
        if picking { picking = false }
        if sampleRejected { sampleRejected = false }
        if sampleError != nil { sampleError = nil }
    }

    func sample(input: URL, point: CGPoint, displayed: PhotoAdjustments) {
        guard picking, displayed == settings else { return }
        sampleTask?.cancel()
        sampleTask = Task {
            do {
                let sample = try await PhotoAdjustmentRenderer().neutralSample(input: input, adjustments: displayed, at: point)
                guard !Task.isCancelled, picking, displayed == settings else { return }
                guard let sample else {
                    sampleRejected = true
                    return
                }
                var next = settings
                next.neutralSample = sample
                next[.warmth] = 0
                next[.tint] = 0
                settings = next
                cancelPicker()
            } catch {
                guard !Task.isCancelled else { return }
                sampleError = error.localizedDescription
            }
        }
    }
}

struct PhotoDraftNotice: View {
    @ObservedObject var draft: PhotoAdjustmentDraft
    let chinese: Bool
    let resume: () -> Void

    var body: some View {
        if !draft.settings.isNeutral {
            Button(chinese ? "继续未应用的调整" : "Resume unapplied edits", action: resume)
                .buttonStyle(.link)
        }
    }
}

struct PhotoAdjustmentEditor: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let input: URL
    @ObservedObject var draft: PhotoAdjustmentDraft
    @SceneStorage("finish.composition.expanded") private var compositionExpanded = false
    @State private var sourceSize: CGSize?
    @State private var warnShadows = false
    @State private var warnHighlights = false
    private var warnings: PhotoClippingWarnings {
        var warnings = PhotoClippingWarnings()
        if warnShadows { warnings.insert(.shadows) }
        if warnHighlights { warnings.insert(.highlights) }
        return warnings
    }
    private var chinese: Bool { model.language == .simplifiedChinese }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if PhotoAdjustments.supports(input) {
                sectionTitle(chinese ? "明暗" : "Light")
                adjustmentRows([.exposure, .contrast, .highlights, .shadows, .blackPoint, .whitePoint])
                ViewThatFits(in: .horizontal) {
                    HStack { clippingToggles }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { clippingToggles }
                }.toggleStyle(.checkbox)
                sectionTitle(chinese ? "色彩" : "Color")
                ViewThatFits(in: .horizontal) {
                    HStack { whiteBalanceButtons }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { whiteBalanceButtons }
                }
                if let sample = draft.settings.neutralSample {
                    let factors = [sample.red, sample.green, sample.blue].map {
                        (sample.luminance / $0).formatted(.number.precision(.fractionLength(3)))
                    }.joined(separator: " / ")
                    Text((chinese ? "取样增益 R/G/B  " : "Sample gains R/G/B  ") + factors)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if draft.picking {
                    let prompt = draft.sampleRejected
                        ? (chinese ? "此处太暗、亮度溢出或透明。请另选一处中性灰。" : "Sample too dark, clipped or transparent. Choose another neutral area.")
                        : (chinese ? "请点画布中的中性灰区域（5 × 5 像素）。" : "Click a neutral gray area on the canvas (5 × 5 pixels).")
                    Text(draft.sampleError ?? prompt).font(.caption)
                }
                adjustmentRows([.warmth, .tint, .saturation, .vibrance])
                cropSection
                if !draft.settings.isNeutral {
                    Text(chinese ? "要将预览中的修改导出，请先点“应用调整”。" : "Choose Apply edits before exporting.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                PhotoPreviewError(preview: model.photoPreview)
            } else if AssetKind.detect(from: input) == .fits {
                Text(chinese ? "先将线性 FITS 显影，再调整明暗和色彩。" : "Develop the linear FITS to adjust light and color.")
                    .font(.callout)
                AstroDevelopControl(model: model)
            } else if AssetKind.detect(from: input) == .raw, input == model.selectedAsset?.originalURL {
                Button(chinese ? "解码 RAW 后调整" : "Decode RAW to edit") { model.prepareRawForFinishing() }
                    .disabled(model.isRawPreviewUpdating)
                    .help(model.isRawPreviewUpdating ? (chinese ? "正在解码 RAW" : "RAW decoding is in progress") : (chinese ? "解码当前 RAW，保留原片" : "Decode the current RAW while preserving the original"))
                if model.isRawPreviewUpdating { ProgressView().controlSize(.small) }
            } else {
                Text(chinese ? "请选择已显影的图像。" : "Select a developed image.")
            }
        }
        .onChange(of: PreviewRequest(input: input, settings: draft.settings, warnings: warnings, picking: draft.picking), initial: true) { _, request in
            guard request.input == model.currentInputURL, request.settings == draft.settings else { return }
            model.markPhotoDraft(for: request.settings.isNeutral ? nil : request.input)
            guard request.settings == draft.settings else { return }
            if (request.settings.isNeutral && request.warnings.isEmpty && !request.picking) || !PhotoAdjustments.supports(request.input) {
                model.photoPreview.clear()
            } else {
                model.photoPreview.schedule(input: request.input, settings: request.settings, warnings: request.warnings)
            }
        }
        .task(id: compositionExpanded) {
            if compositionExpanded, sourceSize == nil {
                sourceSize = await PhotoAdjustmentRenderer.sourceSize(at: input)
            }
        }
        .onChange(of: compositionExpanded) { _, expanded in
            if expanded { draft.cancelPicker() }
        }
        .onDisappear {
            draft.cancelPicker()
            if model.hasPendingPhotoEdit, let current = model.currentInputURL {
                model.photoPreview.schedule(input: current, settings: draft.settings)
            } else { model.photoPreview.clear() }
        }
    }

    @ViewBuilder
    private var whiteBalanceButtons: some View {
        Button {
            draft.togglePicker()
        } label: {
            Label(draft.picking ? (chinese ? "取消取样" : "Cancel sampling")
                  : (chinese ? "取样白平衡" : "Sample white balance"), systemImage: "eyedropper")
        }
        .accessibilityIdentifier("finish.white-balance-picker")
        if draft.settings.neutralSample != nil {
            Button(chinese ? "清除取样" : "Clear sample") {
                draft.cancelPicker()
                draft.settings.neutralSample = nil
            }
        }
    }

    private var cropSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { compositionExpanded.toggle() } label: {
                HStack {
                    Text(chinese ? "裁切与旋转" : "Crop & rotate")
                    Spacer(minLength: 8)
                    Image(systemName: compositionExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(PhotonStackTheme.textSecondary)
            .accessibilityIdentifier("finish.tab.composition")
            .accessibilityValue(compositionExpanded ? (chinese ? "已展开" : "Expanded") : (chinese ? "已折叠" : "Collapsed"))
            .help(chinese ? "展开或折叠裁切与旋转" : "Expand or collapse crop and rotation")
            CollapsibleInspectorContent(isExpanded: compositionExpanded) {
                Picker(chinese ? "裁切比例" : "Aspect ratio", selection: $draft.settings.aspect) {
                    ForEach(PhotoAdjustments.Aspect.allCases, id: \.self) { aspect in
                        Text(aspect == .original ? (chinese ? "原始比例" : "Original") : aspect.rawValue).tag(aspect)
                    }
                }
                HStack {
                    Button { draft.settings.rotate(clockwise: false) } label: {
                        Label(chinese ? "左转" : "Left", systemImage: "rotate.left")
                    }
                    Button { draft.settings.rotate(clockwise: true) } label: {
                        Label(chinese ? "右转" : "Right", systemImage: "rotate.right")
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { flipControls }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { flipControls }
                }
                ParameterSlider(title: chinese ? "裁切缩放" : "Crop zoom",
                    value: $draft.settings.cropScale, range: 1...3, continuous: true,
                    resetValue: PhotoAdjustments().cropScale, resetLabel: chinese ? "重置" : "Reset")
                if let sourceSize {
                    let size = draft.settings.quarterTurns.isMultiple(of: 2) ? sourceSize
                        : CGSize(width: sourceSize.height, height: sourceSize.width)
                    let crop = draft.settings.cropRect(in: size)
                    if crop.width < size.width {
                        ParameterSlider(title: chinese ? "水平取景" : "Horizontal framing",
                            value: $draft.settings.horizontalPosition, range: 0...1, continuous: true,
                            resetValue: PhotoAdjustments().horizontalPosition, resetLabel: chinese ? "重置" : "Reset")
                    }
                    if crop.height < size.height {
                        ParameterSlider(title: chinese ? "垂直取景" : "Vertical framing",
                            value: $draft.settings.verticalPosition, range: 0...1, continuous: true,
                            resetValue: PhotoAdjustments().verticalPosition, resetLabel: chinese ? "重置" : "Reset")
                    }
                    Text("\(Int(crop.width)) × \(Int(crop.height)) px")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }

            }
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private var flipControls: some View {
        Toggle(chinese ? "水平翻转" : "Flip horizontally", isOn: $draft.settings.mirror)
            .toggleStyle(.button)
        Toggle(chinese ? "垂直翻转" : "Flip vertically", isOn: $draft.settings.flipVertical)
            .toggleStyle(.button)
    }

    @ViewBuilder
    private var clippingToggles: some View {
        Toggle(chinese ? "标记纯黑（蓝）" : "Mark clipped blacks (blue)", isOn: $warnShadows)
            .accessibilityIdentifier("finish.warn-shadows")
            .help(chinese ? "蓝色标出调整后红、绿、蓝三个通道都变黑的像素。仅在预览中显示。" : "Show blue where all three channels clip to black after adjustments. Preview only.")
        Toggle(chinese ? "标记高光溢出（红）" : "Mark clipped highlights (red)", isOn: $warnHighlights)
            .accessibilityIdentifier("finish.warn-highlights")
            .help(chinese ? "红色标出调整后任一通道达到最大亮度的像素。仅在预览中显示。" : "Show red where any channel reaches maximum brightness after adjustments. Preview only.")
    }

    private func sectionTitle(_ title: String) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Rectangle().fill(.separator).frame(height: 1)
        }
        .padding(.top, 4)
    }

    private func adjustmentRows(_ controls: [PhotoAdjustments.Control]) -> some View {
        VStack(spacing: 1) {
            ForEach(controls, id: \.self) { control in
                ParameterSlider(title: control.title(chinese: chinese), value: Binding(
                    get: { draft.settings[control] },
                    set: { draft.settings[control] = $0 }
                ), range: draft.settings.allowedRange(for: control), continuous: true,
                   resetValue: control.neutralValue, resetLabel: chinese ? "重置" : "Reset")
                    .accessibilityIdentifier("finish." + control.rawValue)
            }
        }
    }

    private struct PreviewRequest: Equatable {
        let input: URL
        let settings: PhotoAdjustments
        let warnings: PhotoClippingWarnings
        let picking: Bool
    }
}


private struct PhotoPreviewError: View {
    @ObservedObject var preview: PhotoAdjustmentPreview
    var body: some View {
        if let message = preview.errorMessage {
            Text(message).font(.caption).foregroundStyle(PhotonStackTheme.error)
        }
    }
}
