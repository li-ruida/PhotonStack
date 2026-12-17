import PhotonStackAppCore
import PhotonStackProcessing
import Foundation
#if os(macOS)
import AppKit
#endif
import os
import SwiftUI
import UniformTypeIdentifiers

struct AdjustmentsInspectorSection: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var parameters: ProcessingParameters
    @State private var selectedTab: AdjustmentInspectorTab = .basic
    private var photoDraft: PhotoAdjustmentDraft { model.photoDraft }
    @State private var detailTool: DetailTool = .denoise
    @StateObject private var advanced = AdvancedToolSettings()

    private var chinese: Bool { model.language == .simplifiedChinese }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                ForEach(AdjustmentInspectorTab.allCases, id: \.self) { tab in
                    Button {
                        selectedTab = tab
                    } label: {
                        Text(tab.shortTitle(chinese: chinese))
                            .font(.callout.weight(selectedTab == tab ? .semibold : .regular))
                            .fixedSize(horizontal: true, vertical: false)
                            .foregroundStyle(selectedTab == tab ? .primary : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 28)
                            .contentShape(Rectangle())
                            .overlay(alignment: .bottom) {
                                if selectedTab == tab {
                                    Capsule().fill(PhotonStackTheme.accent).frame(width: 22, height: 2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .help(tab.title(chinese: chinese))
                    .accessibilityLabel(tab.title(chinese: chinese))
                    .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
                    .accessibilityIdentifier("finish.tab." + tab.rawValue)
                }
            }
            .background(alignment: .bottom) { Divider() }

            if !model.canModifyProcessingConfiguration {
                Text(chinese ? "任务进行中，可浏览其他工具。" : "Processing. You can browse other tools.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.editGraphNeedsReplay {
                Button(model.localized(.replayEditGraph)) { model.startReplayEditGraph() }
                    .disabled(!model.canReplayEditGraph)
            } else if !model.canProcessCurrentInput {
                Text(chinese ? "请选择可读取的图像或图像图层。" : "Select an available image or image layer.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let tool = model.pendingTool, !isEditing(tool) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.pendingAdjustmentMessage)
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(chinese ? "继续调整" : "Resume") { resume(tool) }
                            .accessibilityIdentifier("finish.resume")
                        Button(chinese ? "放弃试调" : "Discard draft", role: .destructive) { model.discardPendingAdjustment() }
                            .accessibilityIdentifier("finish.discard")
                    }
                }
                .disabled(!model.canModifyWorkspaceProducts)
            }
            selectedContent
                .disabled((model.pendingTool.map { !isEditing($0) } ?? false) ||
                          (selectedTab != .advanced && (!model.canModifyProcessingConfiguration ||
                          !model.canProcessCurrentInput || model.editGraphNeedsReplay)))
                .help(model.canModifyProcessingConfiguration
                      ? (model.editGraphNeedsReplay ? (chinese ? "请先重放编辑历史" : "Replay the edit history first")
                         : (chinese ? "调整当前图像" : "Adjust the current image"))
                      : (chinese ? "任务进行中" : "A task is running"))
        }
        .controlSize(.small)
        .onChange(of: model.adjustmentTarget, initial: true) { _, _ in
            if let tool = model.pendingTool, model.adjustments.current?.target == model.adjustmentTarget {
                resume(tool)
            }
        }
    }

    private func isEditing(_ tool: AdjustmentTool) -> Bool {
        switch tool {
        case .photo: selectedTab == .basic
        case .curve: selectedTab == .curves
        case .stretch: selectedTab == .detail && detailTool == .stretch
        case .develop: (selectedTab == .basic && model.fitsReviewSource != nil) ||
            (selectedTab == .advanced && advanced.tool == .finishing)
        case .background: selectedTab == .advanced && advanced.tool == .background
        case .normalize: selectedTab == .advanced && advanced.tool == .normalize
        }
    }

    private func resume(_ tool: AdjustmentTool) {
        switch tool {
        case .photo: selectedTab = .basic
        case .curve: selectedTab = .curves
        case .stretch: detailTool = .stretch; selectedTab = .detail
        case .develop:
            if model.fitsReviewSource != nil { selectedTab = .basic }
            else { advanced.tool = .finishing; selectedTab = .advanced }
        case .background:
            if case let .tone(.background(grid, divide, strength, preserve, protect)) = model.adjustments.current?.values {
                advanced.backgroundModel = grid ? "grid" : "global"
                advanced.backgroundMode = divide ? "divide" : "subtract"
                advanced.backgroundStrength = strength
                advanced.preserveBackgroundBrightness = preserve
                advanced.protectBrightBackgroundTargets = protect
            }
            advanced.tool = .background
            selectedTab = .advanced
        case .normalize:
            if case let .tone(.normalize(target, scale)) = model.adjustments.current?.values {
                advanced.targetBackground = target
                advanced.targetScale = scale
            }
            advanced.tool = .normalize
            selectedTab = .advanced
        }
    }

    @ViewBuilder
    private var selectedContent: some View {
        switch selectedTab {
        case .basic:
            if let source = model.fitsReviewSource {
                FITSReviewEditingControl(model: model, source: source, offerCalibration: true)
                Divider()
                Text(chinese ? "从 FITS 重新显影" : "Develop from FITS")
                    .font(.callout.weight(.medium))
                AstroDevelopControl(model: model).id(model.adjustmentTarget)
                GeneralizedStretchControl(model: model)
            } else if let input = model.currentInputURL {
                SkyFinishingMenu(model: model)
                PhotoAdjustmentEditor(model: model, input: input, draft: photoDraft)
                    .id(input)
            }
        case .curves:
            if let source = model.fitsReviewSource {
                FITSReviewEditingControl(model: model, source: source)
            } else {
                HistogramCurvesSection(model: model, parameters: $parameters)
            }
        case .detail:
            ParametersSection(parameters: $parameters, model: model, tool: $detailTool)
        case .advanced:
            AdvancedProcessingSection(model: model, parameters: $parameters, settings: advanced)
        }
    }
}

private enum AdjustmentInspectorTab: String, CaseIterable {
    case basic, curves, detail, advanced

    func title(chinese: Bool) -> String {
        switch self {
        case .basic: chinese ? "明暗与色彩" : "Light & color"
        case .curves: chinese ? "直方图 / 曲线" : "Histogram / curves"
        case .detail: chinese ? "细节与星点" : "Detail & stars"
        case .advanced: chinese ? "高级处理" : "Advanced"
        }
    }

    func shortTitle(chinese: Bool) -> String {
        switch self {
        case .basic: chinese ? "基础" : "Basic"
        case .curves: chinese ? "曲线" : "Curves"
        case .detail: chinese ? "细节" : "Detail"
        case .advanced: chinese ? "高级" : "Advanced"
        }
    }
}

private enum DetailTool: String, CaseIterable {
    case denoise, sharpen, contrast, stretch, stars, coma

    var name: LocalizedTextKey {
        switch self {
        case .denoise: .denoiseAction
        case .sharpen: .sharpenAction
        case .contrast: .contrastAction
        case .stretch: .autoStretchAction
        case .stars: .starsAction
        case .coma: .comaAction
        }
    }
}

private struct ParametersSection: View {
    @Binding var parameters: ProcessingParameters
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var tool: DetailTool
    private let defaults = ProcessingParameters()
    private var resetLabel: String { model.language == .simplifiedChinese ? "重置" : "Reset" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(model.language == .simplifiedChinese ? "工具" : "Tool", selection: $tool) {
                ForEach(DetailTool.allCases, id: \.self) { Text(model.localized($0.name)).tag($0) }
            }
            if let source = model.fitsReviewSource, tool != .stretch {
                FITSReviewEditingControl(model: model, source: source)
            } else {
                detailControls
            }
        }
        .monospacedDigit()
    }

    @ViewBuilder private var detailControls: some View {
        switch tool {
        case .stretch:
            ParameterSlider(title: model.localized(.targetBackground), value: Binding(
                get: { parameters.stretchTargetBackground },
                set: { value in
                    parameters.stretchTargetBackground = value
                    model.liveTone.request(.stretch(value), model: model)
                }), range: 0.05...0.65, continuous: true,
                            resetValue: defaults.stretchTargetBackground, resetLabel: resetLabel)
                .accessibilityIdentifier("parameters.stretch-target")
            TonePreviewStatus(preview: model.liveTone, model: model)
        case .denoise:
            ParameterSlider(title: model.localized(.denoiseParameter), value: $parameters.denoiseAmount, range: 0...1,
                            resetValue: defaults.denoiseAmount, resetLabel: resetLabel)
            ParameterSlider(title: model.localized(.chromaDenoiseParameter), value: $parameters.denoiseChromaAmount, range: 0...1,
                            resetValue: defaults.denoiseChromaAmount, resetLabel: resetLabel)
            Stepper("\(model.localized(.denoiseRadius))  \(parameters.denoiseRadius)", value: $parameters.denoiseRadius, in: 1...8)
        case .sharpen:
            ParameterSlider(title: model.localized(.sharpenParameter), value: $parameters.sharpenAmount, range: 0...1,
                            resetValue: defaults.sharpenAmount, resetLabel: resetLabel)
            Stepper("\(model.localized(.sharpenRadius))  \(parameters.sharpenRadius)", value: $parameters.sharpenRadius, in: 1...8)
        case .contrast:
            ParameterSlider(title: model.localized(.localContrast), value: $parameters.localContrastAmount, range: 0...1,
                            resetValue: defaults.localContrastAmount, resetLabel: resetLabel)
            Stepper("\(model.localized(.contrastRadius))  \(parameters.localContrastRadius)", value: $parameters.localContrastRadius, in: 1...64)
        case .stars:
            ParameterSlider(title: model.localized(.starReduction), value: $parameters.starReductionAmount, range: 0...1,
                            resetValue: defaults.starReductionAmount, resetLabel: resetLabel)
            Toggle(model.localized(.profileAwareStars), isOn: $parameters.profileAwareStarReduction)
            Toggle(model.localized(.edgeAwareStars), isOn: $parameters.edgeAwareStarReduction)
        case .coma:
            ParameterSlider(title: model.localized(.comaReduction), value: $parameters.comaReductionAmount, range: 0...1,
                            resetValue: defaults.comaReductionAmount, resetLabel: resetLabel)
            Stepper("\(model.localized(.comaRadius))  \(parameters.comaReductionRadius)", value: $parameters.comaReductionRadius, in: 2...16)
            ParameterSlider(title: model.localized(.comaEccentricity), value: $parameters.comaReductionEccentricity, range: 0.1...0.9,
                            resetValue: defaults.comaReductionEccentricity, resetLabel: resetLabel)
            Toggle(model.localized(.edgeAwareComa), isOn: $parameters.edgeAwareComaReduction)
        }
        Button(model.language == .simplifiedChinese ? "应用" + model.localized(tool.name) : "Apply " + model.localized(tool.name)) {
            switch tool {
            case .stretch: model.startAutoStretchPreview()
            case .denoise: model.startDenoisePreview()
            case .sharpen: model.startSharpenPreview()
            case .contrast: model.startLocalContrastPreview()
            case .stars: model.startReduceStarsPreview()
            case .coma: model.startReduceComaPreview()
            }
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("finish.apply-detail")
        Divider()
        Stepper("\(model.localized(.previewWidth))  \(parameters.previewWidth) px", value: $parameters.previewWidth, in: 320...4096, step: 256)
    }
}

private struct HistogramCurvesSection: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var parameters: ProcessingParameters
    @State private var selectedCurvePointID: CurveEditorPoint.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.localized(.histogramCurvesSection))
                .font(.headline)

            ViewThatFits(in: .horizontal) {
                channelPicker
                    .pickerStyle(.segmented)
                    .fixedSize(horizontal: true, vertical: false)
                channelPicker.pickerStyle(.menu)
            }

            CurveEditorView(
                model: model,
                snapshot: model.curveReferenceHistogram ?? model.histogram,
                parameters: $parameters,
                selectedPointID: $selectedCurvePointID
            )
                .frame(height: 156)

            HStack(spacing: 8) {
                CurvePointFields(model: model, parameters: $parameters, selection: $selectedCurvePointID)

                Spacer()

                Button {
                    parameters.addCurvePoint(input: 0.5, output: 0.5)
                    selectedCurvePointID = parameters.curveEditorPoints.min { left, right in
                        abs(left.input - 0.5) < abs(right.input - 0.5)
                    }?.id
                    model.startCurvePreview()
                } label: {
                    Label(model.localized(.addCurvePoint), systemImage: "plus")
                        .labelStyle(.iconOnly)
                }
                .help(model.localized(.addCurvePoint))

                Button(role: .destructive) {
                    if let selectedCurvePointID {
                        parameters.deleteCurvePoint(selectedCurvePointID)
                        self.selectedCurvePointID = parameters.curveEditorPoints.first?.id
                        model.startCurvePreview()
                    }
                } label: {
                    Label(model.localized(.deleteCurvePoint), systemImage: "trash")
                        .labelStyle(.iconOnly)
                }
                .help(model.localized(.deleteCurvePoint))
                .disabled(selectedCurvePointID == nil || parameters.curveEditorPoints.count <= 2)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .buttonStyle(.bordered)

            if let histogram = model.curveReferenceHistogram ?? model.histogram {
                HStack {
                    Text("\(model.language == .simplifiedChinese ? "最小" : "min") \(histogram.minimum, format: .number.precision(.fractionLength(3)))")
                    Spacer()
                    Text("\(model.language == .simplifiedChinese ? "均值" : "mean") \(histogram.mean, format: .number.precision(.fractionLength(3)))")
                    Spacer()
                    Text("\(model.language == .simplifiedChinese ? "最大" : "max") \(histogram.maximum, format: .number.precision(.fractionLength(3)))")
                }
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }

            ViewThatFits(in: .horizontal) {
                HStack {
                    refreshHistogramButton
                    previewCurveButton
                    applyCurveButton
                    Spacer(minLength: 0)
                    resetCurveButton
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        refreshHistogramButton
                        previewCurveButton
                    }
                    HStack {
                        applyCurveButton
                        Spacer(minLength: 0)
                        resetCurveButton
                    }
                }
            }
            .buttonStyle(.bordered)

            Picker(
                model.localized(.curvePreset),
                selection: Binding(
                    get: { parameters.matchingCurvePreset },
                    set: { preset in
                        parameters.applyCurvePreset(preset)
                        model.startCurvePreview()
                    }
                )
            ) {
                ForEach(CurvePreset.allCases) { preset in
                    Text(model.curvePresetName(preset))
                        .tag(preset)
                }
            }
            .pickerStyle(.menu)

            HStack {
                Button {
                    model.saveCurrentCurvePreset()
                } label: {
                    Label(model.localized(.saveCurvePreset), systemImage: "plus")
                }

                Spacer()

                #if os(macOS)
                Button {
                    if let url = NativeFilePanels.openCurvePresetLibraryURL(
                        message: model.localized(.importCurvePresetsMessage)
                    ) {
                        model.importCustomCurvePresets(from: url)
                    }
                } label: {
                    Label(model.localized(.importCurvePresets), systemImage: "square.and.arrow.down")
                        .labelStyle(.iconOnly)
                }
                .help(model.localized(.importCurvePresets))

                Button {
                    if let url = NativeFilePanels.exportCurvePresetLibraryURL(
                        message: model.localized(.exportCurvePresetsMessage)
                    ) {
                        model.exportCustomCurvePresets(to: url)
                    }
                } label: {
                    Label(model.localized(.exportCurvePresets), systemImage: "square.and.arrow.up")
                        .labelStyle(.iconOnly)
                }
                .help(model.localized(.exportCurvePresets))
                .disabled(model.customCurvePresets.isEmpty)
                #endif
            }
            .buttonStyle(.bordered)

            if model.customCurvePresets.isEmpty == false {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.localized(.customCurvePresets))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    ForEach(model.customCurvePresets) { preset in
                        HStack(spacing: 6) {
                            TextField(
                                model.localized(.nameLabel),
                                text: Binding(
                                    get: { preset.name },
                                    set: { model.renameCustomCurvePreset(preset.id, name: $0) }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)

                            Button {
                                model.applyCustomCurvePreset(preset)
                            } label: {
                                Label(model.localized(.applyCurve), systemImage: "paintbrush")
                                    .labelStyle(.iconOnly)
                            }
                            .help(model.localized(.applyCurve))

                            Button(role: .destructive) {
                                model.deleteCustomCurvePreset(preset.id)
                            } label: {
                                Label(model.localized(.deleteOperation), systemImage: "trash")
                                    .labelStyle(.iconOnly)
                            }
                            .help(model.localized(.deleteOperation))
                        }
                    }
                }
            }
        }
    }

    private var channelPicker: some View {
        Picker(model.localized(.curveChannel), selection: Binding(
            get: { parameters.curveChannel },
            set: { parameters.curveChannel = $0; model.startCurvePreview() })) {
            ForEach(CurveChannel.allCases) { channel in
                Text(model.curveChannelName(channel)).tag(channel)
            }
        }
    }

    private var refreshHistogramButton: some View {
        Button(model.localized(.refreshHistogram)) { model.startRefreshHistogram() }
            .disabled(!model.canProcessCurrentInput || model.isProcessing)
    }

    private var previewCurveButton: some View {
        Button(model.localized(.previewAction)) { model.startCurvePreview() }
            .disabled(!model.canProcessCurrentInput || model.isProcessing)
    }

    private var applyCurveButton: some View {
        Button(model.localized(.applyCurve)) { model.startApplyCurve() }
            .disabled(!model.canProcessCurrentInput || model.isProcessing)
    }

    private var resetCurveButton: some View {
        Button {
            model.resetCurveControlPoints()
            selectedCurvePointID = parameters.curveEditorPoints[1].id
        } label: {
            Label(model.localized(.resetCurvePoints), systemImage: "arrow.counterclockwise")
                .labelStyle(.iconOnly)
        }
        .help(model.localized(.resetCurvePoints))
    }
}

/// The selected point can be moved precisely without a mouse. Submit through
/// the same normalization and pending-preview path as a handle drag.
private struct CurvePointFields: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var parameters: ProcessingParameters
    @Binding var selection: CurveEditorPoint.ID?
    private var zh: Bool { model.language == .simplifiedChinese }

    var body: some View {
        let points = parameters.curveEditorPoints
        if let point = points.first(where: { $0.id == selection }) ?? points.dropFirst().first ?? points.first {
            Picker(zh ? "控制点" : "Point", selection: Binding(get: { point.id }, set: { selection = $0 })) {
                ForEach(Array(points.enumerated()), id: \.element.id) { index, item in
                    Text("#\(index + 1)").tag(item.id)
                }
            }
            .labelsHidden()
            .frame(width: 52)
            .accessibilityIdentifier("finish.curve.point")
            .onChange(of: point.id, initial: true) { _, id in selection = id }
            coordinate(.input, point: point)
            coordinate(.output, point: point)
        }
    }

    private enum Axis { case input, output }
    private func coordinate(_ axis: Axis, point: CurveEditorPoint) -> some View {
        let title = axis == .input ? (zh ? "输入" : "Input") : (zh ? "输出" : "Output")
        let field = Binding<Double>(get: { axis == .input ? point.input : point.output }, set: { value in
            guard value.isFinite, let current = parameters.curveEditorPoints.first(where: { $0.id == point.id }) else { return }
            let value = min(max(value, 0), 1)
            parameters.updateCurvePoint(current.id, input: axis == .input ? value : current.input,
                                        output: axis == .output ? value : current.output)
            selection = current.id
            model.startCurvePreview()
        })
        return HStack(spacing: 3) {
            Text(axis == .input ? "x" : "y")
            TextField(title, value: field, format: .number.precision(.fractionLength(0...4)))
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 42)
                .accessibilityLabel(title)
                .accessibilityIdentifier(axis == .input ? "finish.curve.x" : "finish.curve.y")
        }
        .help(title + " · 0–1")
    }
}

private struct CurveEditorView: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let snapshot: HistogramSnapshot?
    @Binding var parameters: ProcessingParameters
    @Binding var selectedPointID: CurveEditorPoint.ID?
    @State private var draftPoints: [CurveEditorPoint] = []
    @State private var isDraggingPoint = false

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let points = currentPoints

            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(PhotonStackTheme.scopeWell)
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(PhotonStackTheme.hairline, lineWidth: 0.5)
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture()
                            .onEnded { value in
                                addPoint(at: value.location, in: size)
                            }
                    )

                Group {
                    gridPath(in: size)
                        .stroke(PhotonStackTheme.histogramStroke.opacity(0.3), style: StrokeStyle(lineWidth: 0.5, dash: [3, 4]))

                    if let snapshot, snapshot.bins.isEmpty == false {
                        let maximum = max(snapshot.bins.max() ?? 1, 1)
                        Path { path in
                            let width = size.width
                            let height = size.height
                            let step = width / CGFloat(max(snapshot.bins.count - 1, 1))

                            path.move(to: CGPoint(x: 0, y: height))
                            for index in snapshot.bins.indices {
                                let normalized = CGFloat(snapshot.bins[index]) / CGFloat(maximum)
                                let x = CGFloat(index) * step
                                let y = height - normalized * height
                                path.addLine(to: CGPoint(x: x, y: y))
                            }
                            path.addLine(to: CGPoint(x: width, y: height))
                            path.closeSubpath()
                        }
                        .fill(PhotonStackTheme.histogramFill)

                        Path { path in
                            let width = size.width
                            let height = size.height
                            let step = width / CGFloat(max(snapshot.bins.count - 1, 1))

                            for index in snapshot.bins.indices {
                                let normalized = CGFloat(snapshot.bins[index]) / CGFloat(maximum)
                                let x = CGFloat(index) * step
                                let y = height - normalized * height
                                if index == snapshot.bins.startIndex {
                                    path.move(to: CGPoint(x: x, y: y))
                                } else {
                                    path.addLine(to: CGPoint(x: x, y: y))
                                }
                            }
                        }
                        .stroke(PhotonStackTheme.histogramStroke, lineWidth: 1)
                    }

                    referencePath(in: size)
                        .stroke(PhotonStackTheme.histogramStroke.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                    curvePath(points: points, in: size)
                        .stroke(channelColor.opacity(0.95), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))

                }
                .allowsHitTesting(false)

                ForEach(points) { point in
                    let selected = point.id == selectedPointID
                    Circle()
                        .fill(selected ? channelColor : PhotonStackTheme.scopeWell)
                        .frame(width: 9, height: 9)
                        .overlay {
                            Circle()
                                .stroke(channelColor, lineWidth: 1)
                        }
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("curve-editor"))
                                .onChanged { value in
                                    isDraggingPoint = true
                                    selectedPointID = point.id
                                    updateDraft(point.id, with: value.location, in: size)
                                    scheduleInteractivePreviewIfNeeded()
                                }
                                .onEnded { value in
                                    selectedPointID = point.id
                                    updateDraft(point.id, with: value.location, in: size)
                                    commitDraftPointsAndKeepPreview()
                                    isDraggingPoint = false
                                }
                        )
                        .position(position(for: point, in: size))
                        .zIndex(1)
                }

                if snapshot?.bins.isEmpty != false {
                    Button {
                        model.startRefreshHistogram()
                    } label: {
                        Text(model.language == .simplifiedChinese ? "无直方图 · 点击刷新" : "No histogram · Click to refresh")
                            .font(.caption)
                            .foregroundStyle(PhotonStackTheme.canvasTextSecondary)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 22)
                            .background(PhotonStackTheme.scopeWell, in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canProcessCurrentInput || model.isProcessing)
                    .help(model.localized(.refreshHistogram))
                    // Keep the central default handle unobscured and draggable.
                    .offset(y: 24)
                }
            }
            .coordinateSpace(name: "curve-editor")
        }
        .onAppear {
            syncDraftPoints()
        }
        .onChange(of: parameters.curvePoints) { _, _ in
            guard isDraggingPoint == false else {
                return
            }
            syncDraftPoints()
        }
    }

    private var channelColor: Color {
        switch parameters.curveChannel {
        case .rgb:
            return PhotonStackTheme.canvasText
        case .red:
            return PhotonStackTheme.channelRed
        case .green:
            return PhotonStackTheme.channelGreen
        case .blue:
            return PhotonStackTheme.channelBlue
        case .luminance:
            return PhotonStackTheme.canvasText
        }
    }

    private var currentPoints: [CurveEditorPoint] {
        normalizedDraftPoints(draftPoints.isEmpty ? parameters.curveEditorPoints : draftPoints)
    }

    private func syncDraftPoints() {
        draftPoints = parameters.curveEditorPoints
    }

    private func ensureDraftPoints() {
        if draftPoints.isEmpty {
            draftPoints = parameters.curveEditorPoints
        }
    }

    private func gridPath(in size: CGSize) -> Path {
        Path { path in
            for fraction in [0.25, 0.5, 0.75] {
                let x = size.width * CGFloat(fraction)
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))

                let y = size.height * CGFloat(fraction)
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
        }
    }

    private func referencePath(in size: CGSize) -> Path {
        Path { path in
            path.move(to: CGPoint(x: 0, y: size.height))
            path.addLine(to: CGPoint(x: size.width, y: 0))
        }
    }

    private func curvePath(points: [CurveEditorPoint], in size: CGSize) -> Path {
        Path { path in
            let curve = WorkspaceSampledCurve(points: points)
            let samples = 96
            for sample in 0...samples {
                let input = Double(sample) / Double(samples)
                let output = curve.value(at: input)
                let point = CGPoint(
                    x: CGFloat(input) * size.width,
                    y: (1.0 - CGFloat(output)) * size.height
                )
                if sample == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }
        }
    }

    private func position(for point: CurveEditorPoint, in size: CGSize) -> CGPoint {
        CGPoint(
            x: CGFloat(point.input) * size.width,
            y: (1.0 - CGFloat(point.output)) * size.height
        )
    }

    private func updateDraft(_ id: CurveEditorPoint.ID, with location: CGPoint, in size: CGSize) {
        ensureDraftPoints()
        let width = max(size.width, 1.0)
        let height = max(size.height, 1.0)
        let input = min(max(Double(location.x / width), 0.0), 1.0)
        let output = min(max(1.0 - Double(location.y / height), 0.0), 1.0)
        guard let index = draftPoints.firstIndex(where: { $0.id == id }) else {
            return
        }
        draftPoints[index].input = input
        draftPoints[index].output = output
    }

    private func scheduleInteractivePreviewIfNeeded() {
        let normalized = normalizedDraftPoints(draftPoints)
        model.scheduleCurvePreview(points: normalized)
    }

    private func commitDraftPointsAndKeepPreview() {
        let normalized = normalizedDraftPoints(draftPoints)
        guard normalized != parameters.curveEditorPoints else {
            draftPoints = parameters.curveEditorPoints
            model.scheduleCurvePreview(points: normalized)
            return
        }
        parameters.replaceCurvePoints(normalized)
        draftPoints = parameters.curveEditorPoints
        // Dragging edits one pending curve against the session's original image.
        // The explicit Apply button is the only action that commits an operation.
        model.scheduleCurvePreview(points: parameters.curveEditorPoints)
    }

    private func addPoint(at location: CGPoint, in size: CGSize) {
        let width = max(size.width, 1.0)
        let height = max(size.height, 1.0)
        let input = min(max(Double(location.x / width), 0.0), 1.0)
        let output = min(max(1.0 - Double(location.y / height), 0.0), 1.0)
        parameters.addCurvePoint(input: input, output: output)
        draftPoints = parameters.curveEditorPoints
        model.startCurvePreview()
        selectedPointID = parameters.curveEditorPoints.min { left, right in
            squaredDistance(left, input: input, output: output) < squaredDistance(right, input: input, output: output)
        }?.id
    }

    private func normalizedDraftPoints(_ points: [CurveEditorPoint]) -> [CurveEditorPoint] {
        let source = points.count >= 2 ? points : parameters.curveEditorPoints
        var normalized = source.map { point in
            CurveEditorPoint(
                id: point.id,
                input: min(max(point.input, 0.0), 1.0),
                output: min(max(point.output, 0.0), 1.0)
            )
        }
        normalized.sort { left, right in
            if abs(left.input - right.input) < 0.000_001 {
                return left.id.uuidString < right.id.uuidString
            }
            return left.input < right.input
        }

        for index in normalized.indices.dropFirst() where normalized[index].input <= normalized[index - 1].input {
            normalized[index].input = min(normalized[index - 1].input + 0.01, 1.0)
        }
        for index in normalized.indices.dropLast().reversed() where normalized[index].input >= normalized[index + 1].input {
            normalized[index].input = max(normalized[index + 1].input - 0.01, 0.0)
        }
        return normalized
    }

    private func squaredDistance(_ point: CurveEditorPoint, input: Double, output: Double) -> Double {
        let dx = point.input - input
        let dy = point.output - output
        return dx * dx + dy * dy
    }
}

/// The cached canvas TIFF may be 8-bit and is never the source for edits.
struct FITSReviewEditingControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let source: URL
    var offerCalibration = false
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var colorAction: SpectralFinishingAction {
        guard model.canvas.displayedFITSReview?.input == source.path else { return .none }
        let appearance = model.canvas.reviews.cachedAppearance(source, model: model, mode: model.fitsReviewMode(for: source))
        return SpectralFinishingAction(appearance: appearance)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(source.lastPathComponent).font(.callout.weight(.medium))
                .lineLimit(1).truncationMode(.middle).help(source.path)
            let action = colorAction
            if offerCalibration && action == .offerCalibration {
                SpectralCalibrationControl(model: model)
                Text(chinese ? "可选。用设备响应和恒星光谱校准星色，需要已定位的线性 RGB 母片。"
                    : "Optional. Calibrate star colors from your system response and stellar spectra using a solved linear RGB master.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
            }
            if action == .continueEditing {
                Label(chinese ? "已应用 SPCC 星色校准" : "SPCC star colors applied", systemImage: "checkmark.circle")
                    .font(.callout.weight(.medium))
                    .accessibilityIdentifier("finish.fits.spectral")
                Text(chinese ? "用当前星色创建全分辨率 16 位 TIFF 副本，继续调色。校准后的线性 FITS 保持不变。"
                    : "Keep these star colors in a full-resolution 16-bit TIFF for further grading. The calibrated linear FITS stays intact.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(chinese ? "按当前显示效果创建全分辨率 16 位 TIFF 副本，再调整色彩、曲线和细节。原始 FITS 保持不变。"
                    : "Keep this appearance in a full-resolution 16-bit TIFF for color, curves and detail edits. The source FITS stays intact.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            FITSReviewCopyButton(model: model, tone: model.liveTone, chinese: chinese)
                .id(source)
        }
        .padding(.vertical, 4)
    }
}

private struct FITSReviewCopyButton: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @ObservedObject var tone: LiveTonePreview
    let chinese: Bool
    @State private var trimCoverage = false

    var body: some View {
        let canTrim = model.canTrimFITSReview
        if canTrim {
            Toggle(chinese ? "裁去覆盖不足的边缘" : "Trim incomplete coverage", isOn: $trimCoverage)
                .help(chinese ? "在副本中保留完全覆盖的最大矩形，可能裁掉部分有效画面。" :
                    "Keep the largest fully covered rectangle in the copy. This may exclude some valid pixels.")
                .accessibilityIdentifier("finish.fits.trim-coverage")
        }
        Button {
            let crop = canTrim && trimCoverage
            model.launch { await model.createFITSReviewCopy(trimCoverage: crop) }
        } label: {
            Label(chinese ? "按当前预览开始后期" : "Edit from current preview", systemImage: "doc.on.doc")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(tone.active || !model.canCreateFITSReviewCopy)
        .accessibilityIdentifier("finish.fits.create-copy")
        if tone.active {
            Text(chinese ? "请先应用或取消实时预览。" : "Apply or cancel the live preview first.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
