import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI

private struct FITSRangeRequest: Equatable {
    let input: URL
    let format: WorkspaceExportFormat
    let bitDepth: ExportBitDepth
    let space: ExportColorSpace

    init?(_ plan: WorkspaceFITSExport?, format: WorkspaceExportFormat, options: ExportOptions) {
        guard let plan, !plan.isMaster, plan.transfer == .scientific, format != .fits else { return nil }
        input = plan.source
        self.format = format
        bitDepth = format == .jpeg ? .eight : options.bitDepth
        space = options.colorSpace
    }
}

struct WorkspaceExportSheet: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let onChooseDestination: (WorkspaceExportRequest) -> Void
    @AppStorage(WorkspaceExportRequest.reuseKey) private var reuseDirectory = false
    @AppStorage(WorkspaceExportRequest.directoryKey) private var lastDirectory = ""
    @Environment(\.dismiss) private var dismiss
    @State private var selected = WorkspaceExportFormat.defaults(
        from: UserDefaults.standard.string(forKey: WorkspaceExportFormat.defaultsKey))
    @State private var originalSource: URL?
    @State private var checked: [FITSRangeRequest] = []
    @State private var reports: [WorkspaceExportFormat: FITSIntegerPreflight] = [:]
    @State private var failure: String?
    @State private var approved: Set<WorkspaceExportFormat> = []
    private var chinese: Bool { model.language == .simplifiedChinese }
    private var formats: [WorkspaceExportFormat] { WorkspaceExportFormat.allCases.filter(selected.contains) }

    var body: some View {
        let canExport = model.canExportCurrentImage
        let images = formats.filter { $0 != .fits }
        let imagePlan = model.isProcessing || images.isEmpty ? nil : model.fitsExportPlan(outputIsFITS: false)
        let fitsPlan = model.isProcessing || !selected.contains(.fits) ? nil : model.fitsExportPlan(outputIsFITS: true)
        let requests = images.compactMap { FITSRangeRequest(imagePlan, format: $0, options: model.exportOptions) }
        let original = copyEnabled(fitsPlan)
        let ready = requests.isEmpty || (checked == requests && requests.allSatisfy { request in
            guard let range = reports[request.format]?.range, range.visible > 0 else { return false }
            return !range.needsConfirmation || approved.contains(request.format)
        })
        let help = selected.isEmpty ? (chinese ? "请至少选择一种格式" : "Select at least one format")
            : ready ? exportHelp(canExport: canExport)
            : (chinese ? "请先检查原值转换范围" : "Check the direct conversion range first")
        ToolSheetShell(id: "workspace-export", title: chinese ? "导出图像" : "Export image",
                       size: .compact, chinese: chinese, onClose: { dismiss() }) {
            if let input = imagePlan?.source ?? fitsPlan?.source ?? model.currentInputURL {
                Text(model.exportSourceTitle).font(.caption.weight(.medium))
                    .accessibilityIdentifier("export.source")
                Text(input.lastPathComponent)
                    .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(input.path)
            }
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ExportFormatCheckboxes(selection: $selected, settings: false, chinese: chinese)
                    if selected.count > 1 || preferredDirectory != nil {
                        Text(chinese ? "遇到同名文件自动编号，保留已有文件。" : "Existing files are kept. New files get a numbered suffix.")
                            .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                    }
                    if let format = images.first {
                        if selected.contains(.fits) { Text(images.map(\.title).joined(separator: " · ")).font(.headline) }
                        if let imagePlan { fitsOutput(imagePlan, format: format) }
                        encodingSettings(plan: imagePlan, format: format, includeValues: true)
                            .disabled(!model.canModifyProcessingConfiguration)
                        if !requests.isEmpty {
                            if checked != requests {
                                ProgressView(chinese ? "正在检查全分辨率数值…" : "Checking full-resolution values…")
                            } else if let failure {
                                Text(failure).foregroundStyle(.orange)
                            } else {
                                ForEach(images) { image in
                                    if let report = reports[image] {
                                        rangeDetails(format: image, range: report.range)
                                    }
                                }
                            }
                        }
                    }
                    if selected.contains(.fits) {
                        if !images.isEmpty { Divider(); Text("FITS").font(.headline) }
                        if let plan = fitsPlan {
                            if !plan.mode.requiresSpectralRecipe {
                                Toggle(chinese ? "原样复制整个 FITS" : "Copy the entire FITS file", isOn: Binding(
                                    get: { original }, set: { originalSource = $0 ? plan.source : nil }))
                                    .accessibilityIdentifier("export.fits-original")
                            }
                            if original {
                                Text(chinese ? "逐字节复制，校验 SHA-256。保留原始位深、全部文件头和扩展，不应用预览效果。"
                                     : "Copy the original bytes and verify SHA-256. Keep the original depth, headers and extensions without applying preview settings.")
                                    .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                fitsOutput(plan, format: .fits)
                            }
                        }
                        if !original {
                            encodingSettings(plan: fitsPlan, format: .fits, includeValues: images.isEmpty)
                                .disabled(!model.canModifyProcessingConfiguration)
                        }
                    }
                    if formats.count == 1, !original, let format = formats.first { sizeEstimate(format) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(chinese ? "默认导出到上次的目录" : "Export to the last folder by default", isOn: $reuseDirectory)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("export.reuse-directory")
                HStack(spacing: 10) {
                    Group {
                        if selected.isEmpty || !canExport || !ready {
                            Text(help).fixedSize(horizontal: false, vertical: true)
                        } else if let directory = preferredDirectory {
                            Label(directory.path, systemImage: "folder")
                                .lineLimit(1).truncationMode(.middle)
                                .help(directory.path)
                                .accessibilityIdentifier("export.last-directory")
                        } else if reuseDirectory {
                            Text(chinese ? "首次导出请选择保存位置" : "Choose a location for the first export")
                        } else {
                            Text(help)
                        }
                    }
                    .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                    Spacer(minLength: 4)
                    if preferredDirectory != nil {
                        Button(chinese ? "另选位置…" : "Save elsewhere…") {
                            submit(directory: nil, original: original, imagePlan: imagePlan, fitsPlan: fitsPlan, requests: requests)
                        }
                        .disabled(selected.isEmpty || !canExport || !ready)
                        .accessibilityIdentifier("export.choose-other-directory")
                    }
                    Button(destinationLabel) {
                        submit(directory: preferredDirectory, original: original, imagePlan: imagePlan, fitsPlan: fitsPlan, requests: requests)
                    }
                    .toolPrimaryAction()
                    .fixedSize()
                    .disabled(selected.isEmpty || !canExport || !ready)
                    .help(help)
                    .accessibilityIdentifier("export.choose-destination")
                }
            }
        }
        .onChange(of: selected) { _, value in if !value.contains(.fits) { originalSource = nil } }
        .task(id: requests) {
            checked = []
            reports = [:]
            failure = nil
            approved = []
            guard !requests.isEmpty else { return }
            let options = model.exportOptions
            do {
                try await Task.sleep(for: .milliseconds(120))
                for request in requests {
                    let result = try await model.processingService.preflightScientificFITS(
                        input: request.input, format: request.format.rawValue, options: options)
                    try Task.checkCancellation()
                    reports[request.format] = result
                }
            } catch {
                if Task.isCancelled { return }
                failure = model.processingErrorMessage(error)
            }
            checked = requests
        }
    }

    private var preferredDirectory: URL? {
        guard reuseDirectory, lastDirectory.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: lastDirectory, isDirectory: true)
    }

    private func submit(directory: URL?, original: Bool, imagePlan: WorkspaceFITSExport?,
                        fitsPlan: WorkspaceFITSExport?, requests: [FITSRangeRequest]) {
        let selections = formats.map { format in
            let copy = format == .fits && original
            var choice: FITSExportChoice?
            if let plan = format == .fits ? fitsPlan : imagePlan,
               copy || requests.contains(where: { $0.format == format }) {
                choice = FITSExportChoice(source: plan.source, format: format, options: model.exportOptions,
                    copyOriginal: copy, approvedSHA: approved.contains(format) ? reports[format]?.sourceSHA : nil)
            }
            return WorkspaceExportSelection(format: format, choice: choice)
        }
        onChooseDestination(WorkspaceExportRequest(selections: selections, preferredDirectory: directory))
    }

    private var destinationLabel: String {
        if preferredDirectory != nil {
            if selected.count > 1 {
                return chinese ? "导出 \(selected.count) 种格式" : "Export \(selected.count) formats"
            }
            return chinese ? "导出" : "Export"
        }
        if selected.count > 1 {
            return chinese ? "导出 \(selected.count) 种格式…" : "Export \(selected.count) formats…"
        }
        return chinese ? "选择保存位置…" : "Choose destination…"
    }

    private func copyEnabled(_ plan: WorkspaceFITSExport?) -> Bool {
        guard let plan, !plan.mode.requiresSpectralRecipe else { return false }
        return plan.source == originalSource
    }

    private func percent(_ count: Int, _ denominator: Int) -> String {
        guard denominator > 0 else { return "—" }
        let percentage = 100 * Double(count) / Double(denominator)
        if count > 0 && percentage < 0.01 { return "<0.01%" }
        if count != denominator && percentage > 99.99 { return ">99.99%" }
        return String(format: "%.2f%%", percentage)
    }

    private func rangeDetails(format: WorkspaceExportFormat, range: FITSIntegerPreflight.Range) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(format.title).font(.headline)
            let coverage = percent(range.covered, range.total)
            let clipping = percent(range.clipped, range.covered)
            let white = percent(range.nearWhite, range.visible)
            let black = percent(range.nearBlack, range.visible)
            Text(chinese ? "有效覆盖 \(coverage) · 超界 \(clipping)（\(range.clipped) 像素）"
                 : "Coverage \(coverage) · Out of range \(clipping) (\(range.clipped) pixels)")
                .font(.callout.weight(.medium))
            Text(chinese ? "近白 \(white) · 近黑 \(black)" : "Near white \(white) · Near black \(black)")
            if range.visible == 0 {
                Text(chinese ? "当前位深下没有可见像素，无法直接转换。" : "No visible pixels at this bit depth.")
                    .foregroundStyle(.orange)
            } else if range.needsConfirmation {
                Text(chinese ? "可能丢失亮部或暗部细节。建议选择「显示范围」导出预览效果，或另存为 FITS 保留信号。"
                     : "Highlights or shadows may be lost. Choose Display range for the preview or FITS to preserve signal.")
                    .foregroundStyle(.orange)
                Toggle(chinese ? "已了解风险，本次仍按原值转换" : "Proceed with direct conversion for this export",
                       isOn: Binding(get: { approved.contains(format) }, set: { value in
                           if value { approved.insert(format) } else { approved.remove(format) }
                       }))
                    .accessibilityIdentifier("export.confirm-clipping")
            }
            Text(chinese ? "超界按有效像素中任一 RGB 通道超出 0 到 1 统计。近白和近黑指压缩前可见像素的三个通道均距端点不超过 1/255。"
                 : "Clipping counts covered pixels with any RGB channel outside 0–1. Near white or black counts visible pixels with all three channels within 1/255 of the endpoint before compression.")
                .foregroundStyle(PhotonStackTheme.textSecondary)
        }
        .font(.caption).monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("export.range")
    }

    private func fitsOutput(_ plan: WorkspaceFITSExport, format: WorkspaceExportFormat) -> some View {
        let title: String
        let detail: String
        switch plan.transfer {
        case .review(let mode):
            let applied = model.canvas.reviews.cachedAppearance(plan.source, model: model, mode: mode)
            let appearance = applied ?? .review(mode)
            let prefix = applied == nil ? (chinese ? "预览设置" : "Preview setting") : (chinese ? "按预览导出" : "Rendered image")
            title = prefix + " · " + appearance.title(chinese: chinese)
            switch appearance {
            case .saved:
                detail = chinese ? "沿用已保存的显示效果，全分辨率导出。"
                    : "Export the saved appearance at full resolution."
            case .spectral, .spectralStructure, .spcc:
                detail = mode.detail(chinese: chinese)
            case .review(.auto) where mode == .neutral:
                detail = chinese ? "背景样本不足，画布和导出改用自动拉伸。线性数据保持不变。"
                    : "The sky estimate was unavailable. Canvas and export use auto stretch. Linear data stays intact."
            case .review:
                let scope = chinese ? "全分辨率导出，排除临时对照和星点标记。"
                    : "Full-resolution export excludes comparisons and star markers."
                detail = mode.detail(chinese: chinese) + (chinese ? "" : " ") + scope
            }
        case .scientific where plan.mode.requiresSpectralRecipe:
            title = chinese ? "SPCC 线性母片" : "SPCC linear master"
            detail = chinese ? "校验完整的 SPCC 校准目录，复制已校准的 FITS。预览拉伸与降噪不会写入母片。"
                : "Verify the complete SPCC package and copy the calibrated FITS without preview stretch or denoising."
        case .scientific where format == .fits:
            title = plan.isMaster ? (chinese ? "线性母片" : "Linear master") : (chinese ? "原始数值" : "Scientific values")
            detail = chinese ? "将主图像转换为 32 位浮点，保留支持的同网格 TAN、TAN-SIP 坐标和 BUNIT 单位。跳过预览，不复制全部头信息或扩展。"
                : "Convert the primary image to Float32. Retain supported same-grid TAN or TAN-SIP coordinates and BUNIT. Skip preview adjustments, other headers and extensions."
        case .scientific:
            title = chinese ? "直接转换原始数值" : "Direct conversion"
            detail = chinese ? "跳过画布预览。超出 0 到 1 的数值会被截断。若要导出预览效果，请选择「显示范围」。"
                : "Bypass the canvas preview. Values outside 0 to 1 will be clipped. Choose Display range to export the preview."
        case .normalized:
            title = chinese ? "归一化 FITS" : "Normalized FITS"
            detail = chinese ? "归一化主图像，跳过画布拉伸，不转存天球坐标和科学单位。选择「原始数值」可保留输入范围。"
                : "Normalize the primary image without canvas stretch, celestial coordinates or scientific units. Choose Scientific values to preserve input range."
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(detail).font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("export.fits-output")
    }

    private func encodingSettings(plan: WorkspaceFITSExport?, format: WorkspaceExportFormat, includeValues: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if format == .fits {
                LabeledContent(model.localized(.exportBitDepth), value: chinese ? "32 位浮点" : "32-bit float")
                if plan?.transfer == .scientific {
                    LabeledContent(model.localized(.exportColorSpace), value: chinese ? "沿用源数据编码" : "Source encoding")
                } else {
                    LabeledContent(model.localized(.exportColorSpace), value: "Linear sRGB")
                }
                if plan == nil {
                    Text(chinese ? "只使用最终图像自身的坐标信息。裁切、重采样或图层合成后，不会套用原片的坐标和单位。"
                         : "Only the final image’s own metadata is eligible. Source coordinates and units are not reapplied after cropping, resampling or compositing.")
                        .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Picker(model.localized(.exportBitDepth), selection: Binding(
                    get: { format == .jpeg ? .eight : model.exportOptions.bitDepth },
                    set: { model.setExportBitDepth($0) }
                )) {
                    ForEach(ExportBitDepth.allCases) { depth in
                        Text(model.exportBitDepthName(depth)).tag(depth)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(format == .jpeg)
                .help(format == .jpeg
                      ? (chinese ? "JPEG 固定为 8 位" : "JPEG uses 8-bit samples")
                      : (chinese ? "自动：TIFF 为 16 位，PNG 为 8 位" : "Automatic: 16-bit TIFF or 8-bit PNG"))
                .accessibilityIdentifier("export.bit-depth")

                Picker(model.localized(.exportColorSpace), selection: Binding(
                    get: { model.exportOptions.colorSpace },
                    set: { model.setExportColorSpace($0) }
                )) {
                    ForEach(ExportColorSpace.allCases) { colorSpace in
                        Text(model.exportColorSpaceName(colorSpace)).tag(colorSpace)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("export.color-space")
            }

            if format != .fits && selected.contains(.jpeg) {
                if format != .jpeg {
                    Text(chinese ? "JPEG 固定为 8 位" : "JPEG always uses 8-bit samples")
                        .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                }
                ParameterRow(title: model.localized(.jpegQuality), value: Binding(
                    get: { model.exportOptions.jpegQuality },
                    set: { model.setExportJPEGQuality($0) }
                ), range: 0.1...1, resetValue: ExportOptions().jpegQuality,
                             resetLabel: chinese ? "重置" : "Reset")
                .accessibilityIdentifier("export.jpeg-quality")
            }
            // Replaying an edit may also supply FITS to the final converter.
            // A generated master already has a fixed policy for each format.
            if includeValues && (plan.map { !$0.isMaster } ?? model.exportMayReadFITS) {
                Picker(chinese ? "FITS 输入数值" : "FITS input values", selection: Binding(
                    get: { model.exportOptions.fitsValueMode },
                    set: { model.setFITSValueMode($0) }
                )) {
                    Text(chinese ? "显示范围" : "Display range").tag(FITSValueMode.display)
                    Text(chinese ? "原始数值" : "Scientific values").tag(FITSValueMode.scientific)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("export.fits-values")
                if plan == nil {
                    Text(chinese ? "仅当最终转换以 FITS 为输入时生效。显示范围会归一化，原始数值保留科学数值。"
                         : "Applies when the final conversion reads FITS. Display range normalizes values. Choose Scientific values to retain the input range.")
                        .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                }
            }
        }
    }

    private func sizeEstimate(_ format: WorkspaceExportFormat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(chinese ? "预计文件大小" : "Estimated file size")
                .font(.caption.weight(.semibold)).foregroundStyle(PhotonStackTheme.textSecondary)
            if let bytes = uncompressedPixelBytes(format) {
                Text((chinese ? "未压缩像素约 " : "Uncompressed pixels: about ")
                     + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                    .monospacedDigit()
                Text(chinese ? "最终文件大小取决于编码、压缩和文件头。"
                     : "Final size depends on encoding, compression and headers.")
                    .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
            } else {
                Text(chinese ? "全分辨率重建与编码完成后确定" : "Available after full-resolution reconstruction and encoding")
                    .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
            }
        }
        .accessibilityIdentifier("export.size-estimate")
    }

    /// Never substitute preview dimensions for export dimensions. A simple,
    /// unchanged original with complete metadata permits only a pixel-payload
    /// reference; replay, crop, layer composition and RAW decoding do not.
    private func uncompressedPixelBytes(_ format: WorkspaceExportFormat) -> Int64? {
        guard model.canvasMode == .sourcePreview,
              model.project.editGraph.operations.isEmpty,
              model.photoDraft.settings.isNeutral,
              let asset = model.selectedAsset,
              model.currentInputURL?.standardizedFileURL == asset.originalURL.standardizedFileURL,
              asset.kind != .raw,
              let metadata = asset.metadata,
              let width = metadata.width, width > 0,
              let height = metadata.height, height > 0,
              let sourceChannels = metadata.channels, sourceChannels == 3 else { return nil }
        // Scientific conversion preserves native RGB planes. JPEG discards
        // alpha. Other converters encode the four-channel working image.
        let keepRGB = format == .fits && model.fitsExportPlan(outputIsFITS: true)?.transfer == .scientific
        let channels = format == .jpeg || keepRGB ? 3 : 4
        let bytesPerSample: Int64
        switch format {
        case .fits: bytesPerSample = 4
        case .jpeg: bytesPerSample = 1
        case .tiff: bytesPerSample = model.exportOptions.bitDepth == .eight ? 1 : 2
        case .png: bytesPerSample = model.exportOptions.bitDepth == .sixteen ? 2 : 1
        }
        let (pixels, pixelsOverflow) = Int64(width).multipliedReportingOverflow(by: Int64(height))
        let (samples, samplesOverflow) = pixels.multipliedReportingOverflow(by: Int64(channels))
        let (bytes, bytesOverflow) = samples.multipliedReportingOverflow(by: bytesPerSample)
        guard !pixelsOverflow, !samplesOverflow, !bytesOverflow else { return nil }
        return bytes
    }

    private func exportHelp(canExport: Bool) -> String {
        if model.isProcessing { return chinese ? "任务进行中" : "A task is running" }
        if !canExport && model.pendingPhotoInput != nil && model.pendingPhotoInput == model.currentInputURL {
            return chinese ? "请先应用或重置当前调整" : "Apply or reset the current adjustments first"
        }
        if model.editGraphNeedsReplay { return chinese ? "请先重放编辑历史" : "Replay the edit history first" }
        if !canExport {
            return chinese ? "请检查图像、图层来源与编辑历史是否可用" : "Check that image, layer sources and edit history are available"
        }
        return chinese ? "导出当前图像" : "Export the current image"
    }
}
