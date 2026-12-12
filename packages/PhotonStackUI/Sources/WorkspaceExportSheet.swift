import Foundation
import PhotonStackAppCore
import SwiftUI

/// Presentation choice only. The root presents the save panel after dismissing
/// this sheet; the existing workspace export transaction owns all file writes.
enum WorkspaceExportFormat: String, CaseIterable, Identifiable {
    case tiff, png, jpeg, fits
    var id: String { rawValue }
    var title: String { rawValue.uppercased() }
    var filenameExtension: String { rawValue }
}

struct WorkspaceExportSheet: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let onChooseDestination: (WorkspaceExportFormat) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var format: WorkspaceExportFormat = .tiff
    private var chinese: Bool { model.language == .simplifiedChinese }

    var body: some View {
        let canExport = model.canExportCurrentImage
        let help = exportHelp(canExport: canExport)
        ToolSheetShell(id: "workspace-export", title: chinese ? "导出图像" : "Export image",
                       size: .compact, chinese: chinese, onClose: { dismiss() }) {
            if let input = model.currentInputURL {
                Text(input.lastPathComponent)
                    .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                    .lineLimit(1).truncationMode(.middle)
                    .help(input.path)
            }
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker(chinese ? "格式" : "Format", selection: $format) {
                        ForEach(WorkspaceExportFormat.allCases) { format in
                            Text(format.title).tag(format)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("export.format")

                    encodingSettings
                        .disabled(!model.canModifyProcessingConfiguration)
                        .help(model.canModifyProcessingConfiguration
                              ? (chinese ? "设置当前导出选项" : "Set export options")
                              : (chinese ? "任务进行中" : "A task is running"))
                    sizeEstimate
                    DisclosureGroup(chinese ? "溯源文件" : "Provenance sidecar") {
                        Text(chinese
                             ? "图像旁会保存 <文件名>.photonstack.json，记录来源、导出设置、RAW 设置和编辑操作。图像不会覆盖受保护的原片。"
                             : "A <filename>.photonstack.json file is saved beside the image with its source, export options, RAW settings and edit operations. Protected originals are not overwritten.")
                            .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("export.sidecar")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            HStack(spacing: 12) {
                Text(help)
                    .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(chinese ? "选择保存位置…" : "Choose destination…") {
                    onChooseDestination(format)
                }
                .toolPrimaryAction()
                .fixedSize()
                .disabled(!canExport)
                .help(help + (canExport ? " (Return)" : ""))
                .accessibilityIdentifier("export.choose-destination")
            }
        }
    }

    private var encodingSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            if format == .fits {
                LabeledContent(model.localized(.exportBitDepth), value: chinese ? "32 位浮点" : "32-bit float")
                LabeledContent(model.localized(.exportColorSpace), value: "Linear sRGB")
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

            if format == .jpeg {
                ParameterRow(title: model.localized(.jpegQuality), value: Binding(
                    get: { model.exportOptions.jpegQuality },
                    set: { model.setExportJPEGQuality($0) }
                ), range: 0.1...1, resetValue: ExportOptions().jpegQuality,
                             resetLabel: chinese ? "重置" : "Reset")
                .accessibilityIdentifier("export.jpeg-quality")
            }
            // This is an input decoding policy, including FITS produced by
            // full-resolution replay. Keep it visible for every output format.
            Picker(chinese ? "FITS 输入数值" : "FITS input values", selection: Binding(
                get: { model.exportOptions.fitsValueMode },
                set: { model.setFITSValueMode($0) }
            )) {
                Text(chinese ? "显示范围" : "Display range").tag(FITSValueMode.display)
                Text(chinese ? "原始数值" : "Scientific values").tag(FITSValueMode.scientific)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("export.fits-values")
            Text(chinese
                 ? "此选项决定 FITS 源图的读取方式，适用于所有导出格式。显示范围会归一化；原始数值保留科学数值。"
                 : "Controls how FITS sources are read for every output format. Display range normalizes values; Scientific values preserves the original numerical values.")
                .font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
        }
    }

    private var sizeEstimate: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(chinese ? "预计文件大小" : "Estimated file size")
                .font(.caption.weight(.semibold)).foregroundStyle(PhotonStackTheme.textSecondary)
            if let bytes = uncompressedPixelBytes {
                Text((chinese ? "未压缩像素约 " : "Uncompressed pixels: about ")
                     + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                    .monospacedDigit()
                Text(chinese ? "最终文件大小取决于编码、压缩和文件头；此估算不含溯源文件。"
                     : "Final size depends on encoding, compression and headers; this estimate excludes the sidecar.")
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
    private var uncompressedPixelBytes: Int64? {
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
        // The current ImageIO and RGB FITS readers produce RGBA; TIFF,
        // PNG and FITS preserve those four channels. JPEG discards alpha.
        let channels = format == .jpeg ? 3 : 4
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
        if model.pendingPhotoInput != nil && model.pendingPhotoInput == model.currentInputURL {
            return chinese ? "请先应用或重置当前调整" : "Apply or reset the current adjustments first"
        }
        if model.editGraphNeedsReplay { return chinese ? "请先重放编辑历史" : "Replay the edit history first" }
        if !canExport {
            return chinese ? "请检查图像、图层来源与编辑历史是否可用" : "Check that image, layer sources and edit history are available"
        }
        return chinese ? "导出当前图像" : "Export the current image"
    }
}
