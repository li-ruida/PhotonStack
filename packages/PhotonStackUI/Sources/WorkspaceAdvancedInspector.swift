import PhotonStackAppCore
import PhotonStackProcessing
import Foundation
#if os(macOS)
import AppKit
#endif
import os
import SwiftUI
import UniformTypeIdentifiers

enum AdvancedTool: String, CaseIterable {
    case photometry, plugins, astrometry, finishing, channels, narrowband, starLayers, background, clouds, normalize, color, trails, stars, deconvolve, drizzle

    func title(chinese: Bool) -> String {
        switch self {
        case .photometry: chinese ? "时间序列测光" : "Time-series photometry"
        case .plugins: chinese ? "本地插件" : "Processing extensions"
        case .astrometry: chinese ? "星图定位" : "Plate solving & WCS"
        case .channels: chinese ? "通道合色" : "Channels & expressions"
        case .starLayers: chinese ? "星云与星点分层" : "Nebula & star layers"
        case .narrowband: chinese ? "双窄带与 HOO" : "Dual band & HOO"
        case .finishing: chinese ? "色彩与拉伸" : "Display finishing"
        case .background: chinese ? "背景校正" : "Background"
        case .clouds: chinese ? "云雾" : "Clouds"
        case .normalize: chinese ? "信号归一化" : "Normalize"
        case .color: chinese ? "色彩校正" : "Color correction"
        case .trails: chinese ? "航迹与流星" : "Trails & meteors"
        case .stars: chinese ? "星点蒙版" : "Star masks"
        case .deconvolve: chinese ? "反卷积" : "Deconvolution"
        case .drizzle: chinese ? "Drizzle 堆栈" : "Drizzle stack"
        }
    }
}

@MainActor
final class AdvancedToolSettings: ObservableObject {
    let photometry = TimeSeriesSession()
    let plugins = ImagePluginSession()
    let starLayers = StarLayerSession()
    let psf = PsfMeasurementSession()
    let channels = ChannelCompositionSession()
    let narrowband = NarrowbandSession()
    @Published var tool: AdvancedTool = .finishing
    @Published var backgroundModel = "grid"
    @Published var backgroundMode = "subtract"
    @Published var backgroundStrength = 0.35
    @Published var preserveBackgroundBrightness = true
    @Published var protectBrightBackgroundTargets = true
    @Published var selectedCloudIndices: Set<Int> = []
    @Published var targetBackground = 0.25
    @Published var targetScale = 1.0
    @Published var neutralizeStrength = 1.0
    @Published var saturationAmount = 0.2
    @Published var starDetectionThreshold = 3.0
    @Published var starMinimumPeak = 0.05
    @Published var starMaskRadius = 2
    @Published var largeStarMaskRadius = 6
    @Published var layeredStarMask = true
    @Published var deconvolutionIterations = 8
    @Published var deconvolutionRadius = 2
    @Published var deconvolutionSigma = 1.2
    @Published var drizzleScale = 2
    @Published var drizzlePixfrac = 1.0
    @Published var drizzleAlignment: AlignmentMethod = .distortion
    @Published var selectedArtifactIndices: Set<Int> = []
    @Published var removeSelectedMeteors = false
}

struct AdvancedProcessingSection: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var parameters: ProcessingParameters
    @ObservedObject var settings: AdvancedToolSettings
    private var chinese: Bool { model.language == .simplifiedChinese }
    @State private var backgroundReview = false
    @State private var showPhotometry = false
    @State private var searchText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField(chinese ? "搜索工具" : "Search tools", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("finish.advanced.search")
                .padding(.bottom, 8)
            if filteredTools.isEmpty {
                Text(chinese ? "没有匹配的工具" : "No matching tools")
                    .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                    .padding(.bottom, 8)
            }
            // Search affects presentation only. Keep each group's and tool's
            // identity so an inline editor's in-progress settings survive it.
            ForEach(AdvancedToolGroup.allCases, id: \.self) { group in
                let groupVisible = group.tools.contains { filteredTools.contains($0) }
                InspectorSection(id: "finish.advanced." + group.rawValue,
                                 title: group.title(chinese: chinese), chinese: chinese,
                                 initiallyExpanded: group == .background,
                                 collapsible: searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(group.tools, id: \.self) { tool in
                            let toolVisible = filteredTools.contains(tool)
                            VStack(alignment: .leading, spacing: 8) {
                                toolEntry(tool)
                                if settings.tool == tool {
                                    selectedToolContent
                                        .disabled(!model.canModifyProcessingConfiguration || !model.canProcessCurrentInput || model.editGraphNeedsReplay)
                                        .help(toolAvailabilityHelp)
                                }
                            }
                            .padding(.bottom, toolVisible ? 8 : 0)
                            .frame(height: toolVisible ? nil : 0, alignment: .top)
                            .clipped()
                            .opacity(toolVisible ? 1 : 0)
                            .disabled(!toolVisible)
                            .allowsHitTesting(toolVisible)
                            .accessibilityHidden(!toolVisible)
                        }
                    }
                }
                .frame(height: groupVisible ? nil : 0, alignment: .top)
                .clipped()
                .opacity(groupVisible ? 1 : 0)
                .disabled(!groupVisible)
                .allowsHitTesting(groupVisible)
                .accessibilityHidden(!groupVisible)
                .padding(.bottom, groupVisible ? 8 : 0)
            }
        }
        .onChange(of: model.artifactTrailReport) { _, report in
            settings.selectedArtifactIndices = Set(
                report?.topItems
                    .filter { $0.kind != "meteor" }
                    .prefix(8)
                    .map(\.index) ?? []
            )
            settings.removeSelectedMeteors = false
            model.refreshArtifactMarkedPreview(selectedIndices: settings.selectedArtifactIndices)
        }
        .onChange(of: model.cloudRegionReport) { _, report in
            settings.selectedCloudIndices.removeAll()
            model.refreshCloudMarkedPreview(selectedIndices: settings.selectedCloudIndices)
        }
        .onChange(of: settings.starMaskRadius) { _, radius in
            settings.largeStarMaskRadius = max(settings.largeStarMaskRadius, radius)
        }
    }

    private var toolAvailabilityHelp: String {
        if !model.canModifyProcessingConfiguration { return chinese ? "任务进行中" : "A task is running" }
        if model.editGraphNeedsReplay { return chinese ? "请先重放编辑历史" : "Replay the edit history first" }
        if !model.canProcessCurrentInput { return chinese ? "请选择可读取的图像" : "Select an available image" }
        return settings.tool.title(chinese: chinese)
    }

    private var filteredTools: [AdvancedTool] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return AdvancedTool.allCases }
        return AdvancedTool.allCases.filter { tool in
            [tool.title(chinese: true), tool.title(chinese: false), tool.rawValue, tool.searchTerms]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private func toolEntry(_ tool: AdvancedTool) -> some View {
        Button { settings.tool = tool } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(tool.title(chinese: chinese))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if settings.tool == tool {
                    Image(systemName: "chevron.down").font(.caption)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.callout.weight(settings.tool == tool ? .semibold : .regular))
        .foregroundStyle(settings.tool == tool ? PhotonStackTheme.textPrimary : PhotonStackTheme.textSecondary)
        .accessibilityAddTraits(settings.tool == tool ? .isSelected : [])
        .accessibilityIdentifier("finish.advanced.tool." + tool.rawValue)
        .help(tool.title(chinese: chinese))
    }

    @ViewBuilder
    private var selectedToolContent: some View {
        if let source = model.fitsReviewSource, settings.tool == .color {
            SpectralCalibrationControl(model: model)
            FITSReviewEditingControl(model: model, source: source)
        } else if let source = model.visibleScientificMaster,
                  [.background, .clouds, .normalize, .trails, .stars, .deconvolve].contains(settings.tool) {
            FITSReviewEditingControl(model: model, source: source)
        } else {
            toolControls
        }
    }

    private var toolControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch settings.tool {
            case .photometry:
                Button(chinese ? "测量光变…":"Select stars & measure light curve…") {showPhotometry=true}
                    .accessibilityIdentifier("photometry.open-tool")
                    .sheet(isPresented:$showPhotometry){TimeSeriesView(model:model,session:settings.photometry)}
            case .plugins:
                ImagePluginControl(model:model,session:settings.plugins)
            case .astrometry:
                PlateSolveControl(model: model)
                SkyAnnotationControl(model: model)
            case .channels:
                ChannelCompositionControl(model: model, session: settings.channels)
            case .starLayers:
                StarLayersControl(model: model, session: settings.starLayers)
            case .narrowband:
                NarrowbandControl(model: model, session: settings.narrowband)
            case .finishing:
                VStack(alignment: .leading, spacing: 10) {
                    AstroDevelopControl(model: model).id(model.adjustmentTarget)
                    GeneralizedStretchControl(model: model)
                    if let source = model.fitsReviewSource {
                        FITSReviewEditingControl(model: model, source: source)
                    } else {
                        ContinuumToneControl(model: model)
                        DisplayGridControl(model: model)
                    }
                }
                .buttonStyle(.bordered)

            case .background:
                Button(chinese ? "手动背景校正…" : "Review background samples…") { backgroundReview = true }
                    .disabled(model.currentInputURL == nil || model.hasActiveProcessing)
                    .help(toolAvailabilityHelp)
                    .accessibilityIdentifier("background.open-review")
                    .sheet(isPresented: $backgroundReview) {
                        if let input = model.currentInputURL {
                            BackgroundReviewView(model: model, input: input)
                        }
                    }
                Picker(model.localized(.backgroundModel), selection: $settings.backgroundModel) {
                    Text(model.localized(.globalModel)).tag("global")
                    Text(model.localized(.gridModel)).tag("grid")
                }
                .pickerStyle(.segmented)

                Picker(model.localized(.backgroundMode), selection: $settings.backgroundMode) {
                    Text(model.localized(.subtractMode)).tag("subtract")
                    Text(model.localized(.divideMode)).tag("divide")
                }
                .pickerStyle(.segmented)

                ParameterSlider(title: model.localized(.backgroundStrength), value: $settings.backgroundStrength, range: 0.0...1.0, continuous: true, resetValue: 0.35, resetLabel: chinese ? "重置" : "Reset")

                if settings.backgroundMode == "divide" {
                    Toggle(
                        model.localized(.preserveBackgroundBrightness),
                        isOn: $settings.preserveBackgroundBrightness
                    )
                    .toggleStyle(.checkbox)
                    .help(model.localized(.preserveBackgroundBrightnessHelp))
                }

                if settings.backgroundModel == "grid" {
                    Toggle(
                        model.localized(.protectBrightBackgroundTargets),
                        isOn: $settings.protectBrightBackgroundTargets
                    )
                    .toggleStyle(.checkbox)
                    .help(model.localized(.protectBrightBackgroundTargetsHelp))
                }

                TonePreviewStatus(preview: model.liveTone, model: model)
                    .onChange(of: TonePreviewSettings.background(grid: settings.backgroundModel == "grid",
                        divide: settings.backgroundMode == "divide", strength: settings.backgroundStrength,
                        preserve: settings.preserveBackgroundBrightness, protect: settings.protectBrightBackgroundTargets)) { _, value in
                        model.liveTone.request(value, model: model)
                    }
                Button {
                    model.startBackgroundPreview(
                        model: settings.backgroundModel,
                        mode: settings.backgroundMode,
                        strength: settings.backgroundStrength,
                        preserveBrightness: settings.preserveBackgroundBrightness,
                        protectBrightTargets: settings.protectBrightBackgroundTargets
                    )
                } label: {
                    Label(model.localized(.applyBackground), systemImage: "circle.lefthalf.filled")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.canProcessCurrentInput == false || model.isProcessing)
                .help(toolAvailabilityHelp)

            case .clouds:
                let hasReferences = model.temporalCloudReferenceCount >= 2
                Text(model.localized(.cloudsSection))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                ParameterSlider(title: model.localized(.cloudRemovalStrength), value: $parameters.cloudRemovalStrength, range: 0.0...1.0, resetValue: ProcessingParameters().cloudRemovalStrength, resetLabel: chinese ? "重置" : "Reset")

                Button {
                    model.startDetectClouds()
                } label: {
                    Label(model.localized(.detectClouds), systemImage: "cloud")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.canProcessCurrentInput == false || model.isProcessing)
                .help(toolAvailabilityHelp)

                Button {
                    model.startDetectCloudsTemporally()
                } label: {
                    Label(chinese ? "跨帧检测云雾" : "Detect clouds across frames", systemImage: "rectangle.3.group.bubble")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!hasReferences || model.canProcessCurrentInput == false || model.isProcessing)
                .help(!hasReferences ? (chinese ? "至少需要 3 张同尺寸亮场或参考帧" : "Requires at least 3 light or reference frames of the same size") : toolAvailabilityHelp)

                if !hasReferences {
                    Text(chinese ? "至少需要 3 张尺寸相同的亮场或参考帧。" : "Add at least 3 light or reference frames of the same size.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let report = model.cloudRegionReport {
                    Text("\(model.localized(.cloudSummary)): \(report.clouds)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if report.temporalFramesUsed > 0 {
                        Text(chinese ? "已比对 \(report.temporalFramesUsed) 帧，确认 \(report.temporallyConfirmedClouds) 处疑似云雾。"
                             : "Compared \(report.temporalFramesUsed) frames and confirmed \(report.temporallyConfirmedClouds) cloud candidates.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if report.topItems.isEmpty == false {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(model.localized(.topCloudRegions))
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            HStack(spacing: 8) {
                                Button {
                                    selectVisibleClouds(report)
                                } label: {
                                    Label(model.localized(.selectAllClouds), systemImage: "checklist.checked")
                                        .frame(maxWidth: .infinity)
                                }

                                Button {
                                    clearCloudSelection()
                                } label: {
                                    Label(model.localized(.clearCloudSelection), systemImage: "xmark.circle")
                                        .frame(maxWidth: .infinity)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Text(model.localized(.selectedCloudPreviewHint))
                                .font(.caption2)
                                .foregroundStyle(.secondary)

                            ForEach(report.topItems) { item in
                                Toggle(isOn: cloudSelectionBinding(for: item.index)) {
                                    HStack {
                                        Image(systemName: "cloud")
                                            .foregroundStyle(.cyan)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.displayLabel).font(.caption)
                                            Text(chinese
                                                 ? "覆盖 \(item.coverage * 100, format: .number.precision(.fractionLength(1)))% · 置信度 \(item.confidence, format: .number.precision(.fractionLength(2)))"
                                                 : "Coverage \(item.coverage * 100, format: .number.precision(.fractionLength(1)))% · Confidence \(item.confidence, format: .number.precision(.fractionLength(2)))")
                                                .font(.caption2).foregroundStyle(.secondary)
                                            if item.temporalSupport > 0 {
                                                Text(chinese ? "支持帧数：\(item.temporalSupport)" : "Supporting frames: \(item.temporalSupport)")
                                                    .font(.caption2).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                    }
                                }
                                .toggleStyle(.checkbox)
                            }

                            if report.items.count > report.topItems.count {
                                Text(model.localized(.cloudTop20Hint))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Button {
                        model.startRemoveClouds(
                            selectedIndices: Array(settings.selectedCloudIndices).sorted(),
                            strength: model.parameters.cloudRemovalStrength
                        )
                    } label: {
                        Label(model.localized(.removeSelectedClouds), systemImage: "cloud.sun")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(settings.selectedCloudIndices.isEmpty || model.canProcessCurrentInput == false || model.isProcessing)
                    .help(settings.selectedCloudIndices.isEmpty ? (chinese ? "请先检测并选择云雾区域" : "Detect and select cloud regions first") : toolAvailabilityHelp)
                    if report.temporalFramesUsed > 0 {
                        Text(chinese ? "请保留同组的至少 3 帧，以便使用本次检测的蒙版去除云雾。"
                             : "Keep at least 3 frames from this group to remove clouds with the detected mask.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            case .normalize:
                ParameterSlider(title: model.localized(.targetBackground), value: $settings.targetBackground, range: 0.02...0.6, continuous: true, resetValue: 0.25, resetLabel: chinese ? "重置" : "Reset")
                ParameterSlider(title: model.localized(.targetScale), value: $settings.targetScale, range: 0.5...2.0, continuous: true, resetValue: 1.0, resetLabel: chinese ? "重置" : "Reset")

                TonePreviewStatus(preview: model.liveTone, model: model)
                    .onChange(of: TonePreviewSettings.normalize(target: settings.targetBackground, scale: settings.targetScale)) { _, value in
                        model.liveTone.request(value, model: model)
                    }
                Button {
                    model.startNormalizePreview(targetBackground: settings.targetBackground, targetScale: settings.targetScale)
                } label: {
                    Label(model.localized(.normalizeAction), systemImage: "equal.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.canProcessCurrentInput == false || model.isProcessing)
                .help(toolAvailabilityHelp)
            case .color:
                SpectralCalibrationControl(model: model)
                Text(model.localized(.colorSection))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                ParameterSlider(title: model.localized(.neutralizeStrength), value: $settings.neutralizeStrength, range: 0.0...1.0, resetValue: 1.0, resetLabel: chinese ? "重置" : "Reset")
                ParameterSlider(title: model.localized(.saturationAmount), value: $settings.saturationAmount, range: -0.5...1.5, resetValue: 0.2, resetLabel: chinese ? "重置" : "Reset")

                HStack {
                    Button {
                        model.startColorNeutralizePreview(strength: settings.neutralizeStrength)
                    } label: {
                        Label(model.localized(.neutralizeAction), systemImage: "eyedropper.halffull")
                            .frame(maxWidth: .infinity)
                    }

                    Button {
                        model.startColorSaturatePreview(amount: settings.saturationAmount)
                    } label: {
                        Label(model.localized(.saturationAction), systemImage: "paintpalette")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.canProcessCurrentInput == false || model.isProcessing)
                .help(toolAvailabilityHelp)
                GreenCastControl(model: model)
            case .trails:
                Text(model.localized(.artifactTrailsSection))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                HStack {
                    Button {
                        model.startDetectArtifactTrails()
                    } label: {
                        Label(model.localized(.detectArtifactTrails), systemImage: "scope")
                            .frame(maxWidth: .infinity)
                    }

                    Button {
                        model.startRemoveArtifactTrails(selectedIndices: nil, removeMeteors: false)
                    } label: {
                        Label(model.localized(.removeArtificialTrails), systemImage: "wand.and.stars")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.canProcessCurrentInput == false || model.isProcessing)
                .help(toolAvailabilityHelp)

                Button {
                    model.startCleanTimelapseArtifactSequence()
                } label: {
                    Label(model.localized(.cleanTimelapseTrails), systemImage: "film.stack")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.canCleanTimelapseArtifactSequence == false || model.isProcessing)
                .help(model.isProcessing ? toolAvailabilityHelp : (chinese ? "需要可读取的延时摄影序列" : "Requires an available timelapse sequence"))

                HStack {
                    Button {
                        model.startExtractMeteorLayer()
                    } label: {
                        Label(model.localized(.extractMeteorLayer), systemImage: "sparkles")
                            .frame(maxWidth: .infinity)
                    }

                    Button {
                        model.startRestoreMeteorsFromSelectedAsset()
                    } label: {
                        Label(model.localized(.restoreMeteorsAction), systemImage: "rectangle.stack.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.canRestoreMeteorsFromSelectedAsset == false || model.isProcessing)
                .help(model.isProcessing ? toolAvailabilityHelp : (chinese ? "需要可用的源图与处理结果" : "Requires an available source image and processing result"))

                if let report = model.artifactTrailReport {
                    Text("\(model.localized(.artifactTrailSummary)): \(report.trails)   \(model.localized(.protectedMeteors)): \(report.protectedMeteors)")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if report.topItems.isEmpty == false {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(model.localized(.topArtifactTrails))
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            HStack(spacing: 8) {
                                Button {
                                    selectVisibleArtificialArtifacts(report)
                                } label: {
                                    Label(model.localized(.selectAllArtificialTrails), systemImage: "checklist.checked")
                                        .frame(maxWidth: .infinity)
                                }

                                Button {
                                    clearArtifactSelection()
                                } label: {
                                    Label(model.localized(.clearArtifactSelection), systemImage: "xmark.circle")
                                        .frame(maxWidth: .infinity)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Text(model.localized(.selectedArtifactPreviewHint))
                                .font(.caption2)
                                .foregroundStyle(.secondary)

                            ForEach(report.topItems) { item in
                                Toggle(isOn: artifactSelectionBinding(for: item.index)) {
                                    HStack {
                                        Image(systemName: artifactIcon(for: item))
                                            .foregroundStyle(artifactColor(for: item))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(artifactKindName(item.kind))
                                                .font(.caption)
                                            Group {
                                                Text("\(model.localized(.artifactTrailWeight)) \(item.weight, format: .number.precision(.fractionLength(2))) · \(chinese ? "长度" : "Length") \(item.length, format: .number.precision(.fractionLength(0))) px")
                                                Text("\(chinese ? "平均亮度" : "Mean brightness") \(item.meanBrightness, format: .number.precision(.fractionLength(2))) · \(chinese ? "置信度" : "Confidence") \(item.confidence, format: .number.precision(.fractionLength(2)))")
                                            }
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text(item.displayLabel)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .toggleStyle(.checkbox)
                            }

                            if report.items.count > report.topItems.count {
                                Text(model.localized(.artifactTrailTop20Hint))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Toggle(model.localized(.allowMeteorRemoval), isOn: $settings.removeSelectedMeteors)
                        .toggleStyle(.checkbox)

                    Button {
                        model.startRemoveArtifactTrails(
                            selectedIndices: Array(settings.selectedArtifactIndices).sorted(),
                            removeMeteors: settings.removeSelectedMeteors
                        )
                    } label: {
                        Label(model.localized(.removeSelectedTrails), systemImage: "checklist.checked")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(settings.selectedArtifactIndices.isEmpty || model.canProcessCurrentInput == false || model.isProcessing)
                    .help(settings.selectedArtifactIndices.isEmpty ? (chinese ? "请先检测并选择航迹" : "Detect and select trails first") : toolAvailabilityHelp)
                }
            case .stars:
                Text(model.localized(.starToolsSection))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                ParameterSlider(
                    title: model.localized(.starDetectionThreshold),
                    value: $settings.starDetectionThreshold,
                    range: 1.0...8.0, resetValue: 3.0, resetLabel: chinese ? "重置" : "Reset"
                )
                ParameterSlider(
                    title: model.localized(.starMinimumPeak),
                    value: $settings.starMinimumPeak,
                    range: 0.0...0.5, resetValue: 0.05, resetLabel: chinese ? "重置" : "Reset"
                )
                Stepper(
                    "\(model.localized(.starMaskRadius)) \(settings.starMaskRadius)",
                    value: $settings.starMaskRadius,
                    in: 1...16
                )
                Stepper(
                    "\(model.localized(.largeStarMaskRadius)) \(settings.largeStarMaskRadius)",
                    value: $settings.largeStarMaskRadius,
                    in: max(settings.starMaskRadius, 2)...32
                )
                Toggle(model.localized(.layeredStarMask), isOn: $settings.layeredStarMask)

                HStack {
                    Button {
                        model.startDetectStars(
                            sigmaThreshold: settings.starDetectionThreshold,
                            minPeak: settings.starMinimumPeak
                        )
                    } label: {
                        Label(model.localized(.detectStarsAction), systemImage: "sparkle.magnifyingglass")
                            .frame(maxWidth: .infinity)
                    }

                    Button {
                        model.startCreateStarMask(
                            radius: settings.starMaskRadius,
                            largeRadius: settings.largeStarMaskRadius,
                            layered: settings.layeredStarMask,
                            sigmaThreshold: settings.starDetectionThreshold,
                            minPeak: settings.starMinimumPeak
                        )
                    } label: {
                        Label(model.localized(.createStarMaskAction), systemImage: "circle.grid.cross")
                            .frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.canProcessCurrentInput == false || model.isProcessing)
                .help(toolAvailabilityHelp)

                if let count = model.detectedStarCount {
                    Text("\(model.localized(.detectedStarsLabel)): \(count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .deconvolve:
                PsfMeasurementControl(model: model, session: settings.psf)
                Text(model.localized(.deconvolutionSection))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Stepper(
                    "\(model.localized(.deconvolutionIterations)) \(settings.deconvolutionIterations)",
                    value: $settings.deconvolutionIterations,
                    in: 1...32
                )
                Stepper(
                    "\(model.localized(.deconvolutionRadius)) \(settings.deconvolutionRadius)",
                    value: $settings.deconvolutionRadius,
                    in: 1...8
                )
                ParameterSlider(title: model.localized(.deconvolutionSigma), value: $settings.deconvolutionSigma, range: 0.5...3.5, resetValue: 1.2, resetLabel: chinese ? "重置" : "Reset")

                Button {
                    model.startDeconvolvePreview(
                        iterations: settings.deconvolutionIterations,
                        radius: settings.deconvolutionRadius,
                        sigma: settings.deconvolutionSigma
                    )
                } label: {
                    Label(model.localized(.deconvolveAction), systemImage: "scope")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.canProcessCurrentInput == false || model.isProcessing)
                .help(toolAvailabilityHelp)
            case .drizzle:
                Text(model.localized(.drizzleSection))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Stepper("\(model.localized(.drizzleScale)) \(settings.drizzleScale)x", value: $settings.drizzleScale, in: 1...4)
                ParameterSlider(
                    title: model.localized(.drizzlePixfrac),
                    value: $settings.drizzlePixfrac,
                    range: 0.1...1.0, resetValue: 1.0, resetLabel: chinese ? "重置" : "Reset"
                )
                Picker(model.localized(.drizzleAlign), selection: $settings.drizzleAlignment) {
                    ForEach(AlignmentMethod.allCases, id: \.self) { method in
                        Text(model.alignmentMethodName(method)).tag(method)
                    }
                }
                .pickerStyle(.menu)

                Button {
                    model.startRunDrizzle(
                        scale: settings.drizzleScale,
                        pixfrac: settings.drizzlePixfrac,
                        alignment: settings.drizzleAlignment
                    )
                } label: {
                    Label(model.localized(.drizzleAction), systemImage: "rectangle.grid.2x2")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(model.canRunDrizzle == false || model.isProcessing)
                .help(model.isProcessing ? toolAvailabilityHelp : (chinese ? "请先导入可用于 Drizzle 的图像序列" : "Import an image sequence eligible for Drizzle first"))
            }
        }
    }

    private func cloudSelectionBinding(for index: Int) -> Binding<Bool> {
        Binding {
            settings.selectedCloudIndices.contains(index)
        } set: { isSelected in
            if isSelected {
                settings.selectedCloudIndices.insert(index)
            } else {
                settings.selectedCloudIndices.remove(index)
            }
            model.refreshCloudMarkedPreview(selectedIndices: settings.selectedCloudIndices)
        }
    }

    private func selectVisibleClouds(_ report: CloudRegionReport) {
        settings.selectedCloudIndices = Set(report.topItems.map(\.index))
        model.refreshCloudMarkedPreview(selectedIndices: settings.selectedCloudIndices)
    }

    private func clearCloudSelection() {
        settings.selectedCloudIndices.removeAll()
        model.refreshCloudMarkedPreview(selectedIndices: settings.selectedCloudIndices)
    }

    private func artifactSelectionBinding(for index: Int) -> Binding<Bool> {
        Binding {
            settings.selectedArtifactIndices.contains(index)
        } set: { isSelected in
            if isSelected {
                settings.selectedArtifactIndices.insert(index)
            } else {
                settings.selectedArtifactIndices.remove(index)
            }
            model.refreshArtifactMarkedPreview(selectedIndices: settings.selectedArtifactIndices)
        }
    }

    private func selectVisibleArtificialArtifacts(_ report: ArtifactTrailReport) {
        settings.selectedArtifactIndices = Set(
            report.topItems
                .filter { $0.kind != "meteor" }
                .map(\.index)
        )
        model.refreshArtifactMarkedPreview(selectedIndices: settings.selectedArtifactIndices)
    }

    private func clearArtifactSelection() {
        settings.selectedArtifactIndices.removeAll()
        model.refreshArtifactMarkedPreview(selectedIndices: settings.selectedArtifactIndices)
    }

    private func artifactKindName(_ kind: String) -> String {
        switch kind {
        case "airplane":
            return model.localized(.airplaneTrail)
        case "drone":
            return model.localized(.droneTrail)
        case "satellite":
            return model.localized(.satelliteTrail)
        case "meteor":
            return model.localized(.meteorTrail)
        default:
            return kind
        }
    }

    private func artifactIcon(for item: ArtifactTrailItem) -> String {
        switch item.kind {
        case "airplane":
            return "airplane"
        case "drone":
            return "dot.radiowaves.left.and.right"
        case "satellite":
            return "dot.circle"
        case "meteor":
            return "sparkles"
        default:
            return "line.diagonal"
        }
    }

    private func artifactColor(for item: ArtifactTrailItem) -> Color {
        switch item.kind {
        case "meteor":
            return .green
        case "drone":
            return .orange
        case "satellite":
            return .cyan
        default:
            return .blue
        }
    }
}

private enum AdvancedToolGroup: String, CaseIterable {
    case color, background, stars, composition

    var tools: [AdvancedTool] {
        switch self {
        case .color: [.color, .astrometry, .photometry]
        case .background: [.finishing, .background, .clouds, .normalize]
        case .stars: [.starLayers, .stars, .deconvolve, .trails]
        case .composition: [.channels, .narrowband, .drizzle, .plugins]
        }
    }

    func title(chinese: Bool) -> String {
        switch self {
        case .color: chinese ? "色彩与校准" : "Color & calibration"
        case .background: chinese ? "背景与拉伸" : "Background & stretch"
        case .stars: chinese ? "星点与 PSF" : "Stars & PSF"
        case .composition: chinese ? "合成与通道" : "Composition & channels"
        }
    }
}

private extension AdvancedTool {
    var searchTerms: String {
        switch self {
        case .color: "SPCC spectral calibration green cast 色偏 光谱校准"
        case .astrometry: "WCS plate solve annotation 星图 解算 天体测量 标注"
        case .photometry: "light curve 光变 测光"
        case .finishing: "GHS generalized stretch develop diffuse tone grid 深空显影 广义双曲拉伸 星系层次 细纹"
        case .deconvolve: "PSF 反卷积"
        case .plugins: "plugin extension 插件"
        default: ""
        }
    }
}
