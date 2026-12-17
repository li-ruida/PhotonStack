import PhotonStackAppCore
import PhotonStackProcessing
import Foundation
#if os(macOS)
import AppKit
#endif
import os
import SwiftUI
import UniformTypeIdentifiers

struct MosaicSection: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @Binding var parameters: ProcessingParameters
    @State private var draggedMosaicPanelID: PhotonStackAsset.ID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            let plan = model.mosaicPlan

            Text(model.localized(.mosaicSection))
                .font(.headline)

            HStack {
                Text(model.localized(.mosaicPanels))
                Spacer()
                Text("\(model.mosaicAssets.count)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            if !model.usesMosaicWorkflow {
                Button {
                    if let urls = NativeFilePanels.mosaicFolders(chinese: model.language == .simplifiedChinese) {
                        model.chooseMosaicWorkflow(true, adoptExistingLights: false)
                        model.importAssets(from: urls)
                    }
                } label: {
                    Label(model.language == .simplifiedChinese ? "导入天区文件夹…" : "Add panel folders…", systemImage: "folder.badge.plus")
                }
                .disabled(!model.canImportAssetsImmediately || !model.canModifyProcessingConfiguration)

                Button {
                    if let urls = NativeFilePanels.importAssetURLs(message: model.language == .simplifiedChinese
                        ? "选择每个天区已堆叠的面板图像" : "Select the stacked image for each sky panel") {
                        model.importMosaicPanels(from: urls)
                    }
                } label: {
                    Label(model.language == .simplifiedChinese ? "导入已堆栈母片…" : "Add stacked masters…", systemImage: "plus")
                }
                .disabled(!model.canImportAssetsImmediately || !model.canModifyProcessingConfiguration)
            }

            if parameters.mosaicAlignment == .manual {
                Stepper(
                    "\(model.localized(.overlapPixels)) \(parameters.mosaicOverlapPixels)",
                    value: $parameters.mosaicOverlapPixels,
                    in: 0...4096,
                    step: 8
                )

            }
            if parameters.mosaicAlignment != .wcs {
                Picker(model.localized(.mosaicProjection), selection: $parameters.mosaicProjection) {
                    ForEach(MosaicProjection.allCases) { projection in
                        Text(model.mosaicProjectionName(projection))
                            .tag(projection)
                    }
                }
                .pickerStyle(.segmented)

                Picker(model.localized(.mosaicLayout), selection: $parameters.mosaicLayout) {
                    ForEach(MosaicLayoutMode.allCases) { layout in
                        Text(model.mosaicLayoutName(layout))
                            .tag(layout)
                    }
                }
                .pickerStyle(.segmented)

                if parameters.mosaicLayout == .grid {
                    Stepper(
                        "\(model.localized(.mosaicColumns)) \(parameters.mosaicColumns)",
                        value: $parameters.mosaicColumns,
                        in: 1...12
                    )
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(model.localized(.mosaicAlignment))
                Picker(model.localized(.mosaicAlignment), selection: $parameters.mosaicAlignment) {
                    ForEach(MosaicAlignmentMode.allCases) { alignment in
                        Text(model.mosaicAlignmentName(alignment))
                            .tag(alignment)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("mosaic.alignment")
            }

            Picker(model.localized(.mosaicBlend), selection: $parameters.mosaicBlendMode) {
                ForEach(MosaicBlendMode.allCases) { blendMode in
                    Text(model.mosaicBlendModeName(blendMode))
                        .tag(blendMode)
                }
            }
            .pickerStyle(.segmented)

            Toggle(model.localized(.mosaicExposureMatch), isOn: $parameters.mosaicExposureMatching)
            if parameters.mosaicExposureMatching, parameters.mosaicAlignment == .auto,
               parameters.mosaicBlendMode == .feather, model.mosaicAssets.count == 2 {
                let chinese = model.language == .simplifiedChinese
                Toggle(chinese ? "匹配重叠区背景" : "Match overlap background",
                       isOn: $parameters.mosaicAdaptiveBackground)
                    .accessibilityIdentifier("mosaic.adaptive-background")
                    .help(chinese ? "仅在线性双面板的星光增益可靠、分区验证通过时，平滑过渡背景。其余情况沿用全局曝光匹配。"
                          : "Smooth the background of two linear panels only when stellar gains are reliable and held-out regions agree. Otherwise keep global exposure matching.")
            }

            Stepper(
                "\(model.localized(.mosaicPreviewWidth)) \(parameters.mosaicPreviewWidth)",
                value: $parameters.mosaicPreviewWidth,
                in: 320...4096,
                step: 80
            )

            if model.mosaicAssets.isEmpty {
                Text(model.localized(.mosaicNoPanels))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                if parameters.mosaicAlignment == .manual {
                    Button {
                        if let suggestedOverlap = plan.suggestedOverlapPixels {
                            parameters.mosaicOverlapPixels = suggestedOverlap
                        }
                    } label: {
                        Label(model.localized(.estimateOverlap), systemImage: "wand.and.stars")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(plan.suggestedOverlapPixels == nil || model.isProcessing)
                }

                if parameters.mosaicAlignment == .manual {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(model.localized(.mosaicEstimatedSize))
                            Spacer()
                            if let width = plan.estimatedWidth, let height = plan.estimatedHeight {
                                Text("\(width) x \(height)")
                                    .font(.system(.caption, design: .monospaced))
                            } else {
                                Text(model.localized(.mosaicMissingMetadata))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if plan.missingMetadataCount > 0 {
                            Text("\(model.localized(.mosaicMissingMetadata)): \(plan.missingMetadataCount)")
                                .foregroundStyle(.secondary)
                        }

                        if plan.hasHeightMismatch {
                            Text(model.localized(.mosaicHeightMismatch))
                                .foregroundStyle(PhotonStackTheme.warning)
                        }
                    }
                    .font(.caption)

                    MosaicLayoutPreviewView(plan: plan)
                        .frame(height: 72)
                } else if parameters.mosaicAlignment == .wcs {
                    Text(model.language == .simplifiedChinese
                         ? "请导入带 TAN 或 TAN-SIP 解算的 FITS 母片。预览会检查共同星点，线性成片保留天球坐标。"
                         : "Import solved TAN or TAN-SIP FITS masters. Preview checks common stars; the linear mosaic retains sky coordinates.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(model.language == .simplifiedChinese
                        ? "根据重叠天区的共同星点定位并合成。面板需要有重叠区域。"
                        : "Shared stars in the overlap determine the placement of each panel.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                ForEach(Array(model.mosaicAssets.enumerated()), id: \.element.id) { index, asset in
                    HStack(spacing: 8) {
                        Text("\(index + 1)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(asset.displayName)
                                .font(.caption)
                                .lineLimit(1)
                            if let folder = asset.mosaicFolder {
                                Text(model.language == .simplifiedChinese ? "\(folder.frames.count) 帧" : "\(folder.frames.count) frames")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            if let width = asset.metadata?.width, let height = asset.metadata?.height {
                                Text("\(width) x \(height)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        HStack(spacing: 4) {
                            Button {
                                model.moveMosaicPanel(asset.id, direction: .up)
                            } label: {
                                Label(model.localized(.moveOperationUp), systemImage: "chevron.up")
                                    .labelStyle(.iconOnly)
                            }
                            .disabled(model.isProcessing || index == 0)

                            Button {
                                model.moveMosaicPanel(asset.id, direction: .down)
                            } label: {
                                Label(model.localized(.moveOperationDown), systemImage: "chevron.down")
                                    .labelStyle(.iconOnly)
                            }
                            .disabled(model.isProcessing || index == model.mosaicAssets.count - 1)
                        }
                        .buttonStyle(.borderless)
                    }
                    .onDrag {
                        draggedMosaicPanelID = asset.id
                        return NSItemProvider(object: asset.id.uuidString as NSString)
                    }
                    .onDrop(of: [.text], delegate: MosaicPanelDropDelegate(
                        targetID: asset.id,
                        draggedID: $draggedMosaicPanelID,
                        model: model
                    ))
                    .padding(.vertical, 2)
                }

                if let report = model.visibleMosaicReport {
                    MosaicQualityReportView(model: model, report: report)
                }
            }

            if !model.usesMosaicWorkflow {
                HStack {
                    Button {
                        model.startRunMosaicPreview()
                    } label: {
                        Label(model.localized(.previewMosaic), systemImage: "eye")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.canRunMosaic == false || model.isProcessing)

                    Button {
                        model.startRunMosaic()
                    } label: {
                        Label(model.localized(.runMosaic), systemImage: "rectangle.3.group")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.canRunMosaic == false || model.isProcessing)
                }
            }
        }
        .disabled(model.canModifyProcessingConfiguration == false)
    }
}

private struct MosaicQualityReportView: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let report: MosaicQualityReport
    @State private var showingSeams = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.localized(.mosaicQualityReport))
                .font(.caption)
                .fontWeight(.semibold)

            HStack {
                Label("\(report.matches)", systemImage: "sparkles")
                Spacer()
                Text("\(model.localized(.mosaicFallbackPanels)): \(report.fallbackPanels)")
            }

            HStack {
                Text(model.mosaicAlignmentName(report.placements.first?.model == "wcs" ? .wcs : report.autoAligned ? .auto : .manual))
                Spacer()
                Text(report.exposureMatched ? model.localized(.mosaicExposureMatch) : report.blend)
            }

            if report.placements.first?.model == "wcs" {
                if let median = report.wcsMedianPixels, let p95 = report.wcsP95Pixels {
                    Text(model.language == .simplifiedChinese
                         ? "星点残差：中位数 \(median.formatted(.number.precision(.fractionLength(2)))) · P95 \(p95.formatted(.number.precision(.fractionLength(2)))) 像素"
                         : "Star residuals: median \(median.formatted(.number.precision(.fractionLength(2)))) · P95 \(p95.formatted(.number.precision(.fractionLength(2)))) px")
                } else {
                    Text(model.language == .simplifiedChinese ? "仅根据坐标定位，共同星点不足以复核。" : "Placed by WCS; too few common stars to verify.")
                }
            }

            if let seams = report.seams, seams.isValid(panelCount: report.placements.count) {
                Button(model.language == .simplifiedChinese ? "重叠区亮度检查…" : "Review overlap brightness…") {
                    showingSeams = true
                }
                .accessibilityIdentifier("mosaic.seams.open")
                .sheet(isPresented: $showingSeams) {
                    MosaicSeamReportView(report: seams, chinese: model.language == .simplifiedChinese)
                }
            }

            ForEach(report.placements.prefix(4)) { placement in
                HStack(alignment: .top) {
                    Text("#\(placement.index + 1)")
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("dx \(placement.dx, specifier: "%.1f") dy \(placement.dy, specifier: "%.1f")")
                        Text("\(transformName(placement.model))  \(placement.scale, specifier: "%.3f")x  \(placement.rotationDegrees, specifier: "%.2f")°\(placement.coarseAlignment ? "  2K" : "")")
                    }
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("\(placement.matches)")
                        if placement.locallyRefined {
                            Text(model.language == .simplifiedChinese ? "星点精校" : "Locally refined")
                        }
                        if placement.references > 0 {
                            Label("\(placement.references)", systemImage: "link")
                        }
                    }
                }
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.top, 4)
    }

    private func transformName(_ value: String) -> String {
        switch value {
        case "wcs": return "WCS"
        case "translation":
            return model.alignmentMethodName(.translation)
        case "similarity":
            return model.alignmentMethodName(.similarity)
        case "affine":
            return model.alignmentMethodName(.affine)
        default:
            return model.mosaicAlignmentName(.manual)
        }
    }
}

private struct MosaicPanelDropDelegate: DropDelegate {
    let targetID: PhotonStackAsset.ID
    @Binding var draggedID: PhotonStackAsset.ID?
    @ObservedObject var model: PhotonStackWorkspaceModel

    func dropEntered(info: DropInfo) {
        guard let draggedID, draggedID != targetID else {
            return
        }
        model.moveMosaicPanel(draggedID, before: targetID)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggedID = nil
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }
}

private struct MosaicLayoutPreviewView: View {
    let plan: MosaicPlanSummary

    var body: some View {
        GeometryReader { proxy in
            let layout = panelFrames(in: proxy.size)

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(PhotonStackTheme.card)
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(.secondary.opacity(0.22), lineWidth: 1)
                    }

                ForEach(layout) { panel in
                    RoundedRectangle(cornerRadius: 4)
                        .fill(panel.color.opacity(0.38))
                        .overlay {
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(panel.color.opacity(0.75), lineWidth: 1)
                        }
                        .frame(width: panel.frame.width, height: panel.frame.height)
                        .position(x: panel.frame.midX, y: panel.frame.midY)

                    Text("\(panel.index)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.primary)
                        .position(x: panel.frame.midX, y: panel.frame.midY)
                }
            }
        }
    }

    private func panelFrames(in size: CGSize) -> [LayoutPanel] {
        guard plan.panels.isEmpty == false else {
            return []
        }

        let widths = plan.panels.map { CGFloat($0.width ?? 1) }
        let heights = plan.panels.map { CGFloat($0.height ?? 1) }
        let effectiveOverlap = min(CGFloat(plan.overlapPixels), max((widths.min() ?? 1) - 1, 0))
        let rows = layoutRows(widths: widths, heights: heights, overlap: effectiveOverlap)
        let rawWidth = max(rows.map(\.width).max() ?? 1, 1)
        let rawHeight = max(rows.map(\.height).reduce(0, +) - effectiveOverlap * CGFloat(max(rows.count - 1, 0)), 1)
        let scale = min(size.width / rawWidth, size.height / rawHeight)
        let previewWidth = rawWidth * scale
        let previewHeight = rawHeight * scale
        let xInset = max((size.width - previewWidth) / 2.0, 0)
        let yInset = max((size.height - previewHeight) / 2.0, 0)

        var result: [LayoutPanel] = []
        var panelOffset = 0
        var y = yInset
        for row in rows {
            var x = xInset
            for column in 0..<row.count {
                let panel = plan.panels[panelOffset + column]
                let panelWidth = max(CGFloat(panel.width ?? 1) * scale, 8)
                let panelHeight = max(CGFloat(panel.height ?? 1) * scale, 12)
                let frame = CGRect(x: x, y: y + (row.height * scale - panelHeight) / 2.0, width: panelWidth, height: panelHeight)
                result.append(LayoutPanel(index: panel.index, frame: frame, color: palette[(panelOffset + column) % palette.count]))
                x += panelWidth - effectiveOverlap * scale
            }
            panelOffset += row.count
            y += row.height * scale - effectiveOverlap * scale
        }
        return result
    }

    private func layoutRows(widths: [CGFloat], heights: [CGFloat], overlap: CGFloat) -> [(width: CGFloat, height: CGFloat, count: Int)] {
        let columns = plan.layout == .horizontal ? max(plan.panels.count, 1) : max(plan.columns, 1)
        var rows: [(width: CGFloat, height: CGFloat, count: Int)] = []
        for start in stride(from: 0, to: plan.panels.count, by: columns) {
            let end = min(start + columns, plan.panels.count)
            let rowWidths = widths[start..<end]
            let rowHeights = heights[start..<end]
            let width = rowWidths.reduce(0, +) - overlap * CGFloat(max(rowWidths.count - 1, 0))
            rows.append((width: width, height: rowHeights.max() ?? 1, count: rowWidths.count))
        }
        return rows
    }

    private var palette: [Color] {
        [.blue, .green, .orange, .purple, .pink, .teal]
    }

    private struct LayoutPanel: Identifiable {
        var index: Int
        var frame: CGRect
        var color: Color

        var id: Int {
            index
        }
    }
}
