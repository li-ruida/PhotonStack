import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CalibrationMasterImportView: View {
    @ObservedObject var session: CalibrationLibrarySession
    let chinese: Bool
    let close: () -> Void
    @State private var source: URL?
    @State private var name = ""
    @State private var role = "dark"
    @State private var biasState = "unknown"
    @State private var notes = ""
    @State private var construction = false
    @State private var report: CalibrationMasterReport?
    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    var body: some View {
        ToolSheetShell(
            id: "calibration-import", title: t("添加校准母片", "Add calibration master"),
            size: .standard, chinese: chinese,
            onClose: {
                session.cancel(); close()
            }
        ) {
            HStack {
                Button(t("选择 FITS…", "Choose FITS…")) {
                    let panel = NativeFilePanels.makeRelinkAssetPanel(message: t("选择尚未去马赛克的单通道母片。", "Choose a single-plane master before debayering."))
                    panel.allowedContentTypes = ["fit", "fits", "fts"].compactMap { UTType(filenameExtension: $0) }
                    if panel.runModal() == .OK, let url = panel.url {
                        session.clearError(); construction = false; report = nil
                        source = url; name = url.deletingPathExtension().lastPathComponent
                    }
                }.accessibilityIdentifier("calibration.import-file")
                Button(t("选择制作目录…", "Choose construction folder…")) {
                    let panel = NSOpenPanel(); panel.canChooseFiles = false; panel.canChooseDirectories = true
                    if panel.runModal() == .OK, let url = panel.url {
                        source = url; name = url.lastPathComponent; construction = true; report = nil
                        session.perform {
                            let value = try await session.library.inspectConstructionFiles(url)
                            try Task.checkCancellation(); report = value
                        }
                    }
                }.accessibilityIdentifier("calibration.import-construction")
                Text(source?.lastPathComponent ?? t("未选择", "No file chosen")).lineLimit(1)
            }.disabled(session.busy).help(session.busy ? t("正在检查或保存母片", "Inspecting or saving the master") : "")
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Form {
                        TextField(t("名称", "Name"), text: $name).accessibilityIdentifier("calibration.import-name")
                        if construction {
                            if let report {
                                Text(CalibrationPresentation.role(report.role, chinese: chinese) + " · \(report.sources.count) " + t("帧", "frames"))
                                Text(report.biasState == "removed" ? t("已扣除偏置", "Bias removed") : t("仍含偏置", "Bias included"))
                            }
                        } else {
                            Picker(t("用途", "Role"), selection: $role) {
                                ForEach(CalibrationLibrary.roles, id: \.self) { Text(CalibrationPresentation.role($0, chinese: chinese)).tag($0) }
                            }.accessibilityIdentifier("calibration.import-role")
                            if role != "bias" {
                                Picker(t("偏置状态", "Bias state"), selection: $biasState) {
                                    Text(t("尚未确认", "Not confirmed")).tag("unknown")
                                    Text(t("仍含偏置", "Bias included")).tag("included")
                                    Text(t("已扣除偏置", "Bias removed")).tag("removed")
                                }.accessibilityIdentifier("calibration.import-bias")
                            }
                        }
                        TextField(t("制作说明（可选）", "Preparation notes (optional)"), text: $notes, axis: .vertical).lineLimit(2...4)
                            .accessibilityIdentifier("calibration.import-notes")
                    }.disabled(session.busy).help(session.busy ? t("正在检查或保存母片", "Inspecting or saving the master") : "")
                    DisclosureGroup(t("关于此方法", "About this method")) {
                        if construction {
                            Text(t("完整保留母片、有效样本图、原始路径、摘要与制作参数。用途和偏置状态从已核对的制作记录读取；导入时不要求原片仍在原路径。", "Preserves the master, sample-count map, source paths, digests and parameters. Role and bias state come from the verified record; original files need not remain at their recorded paths."))
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(t("母片会复制到校准库。请按制作过程填写用途和偏置状态；不确定可选“未知”，使用前需确认。", "Stores an independent copy; duplicate files retain their existing record. Role and bias state are your preparation record, never inferred from brightness. Explicit bias tags in the file must agree; untagged files can retain an unknown state for later review."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if let error = session.error {
                    let summary = ProcessingFailureSummary.message(error, chinese: chinese)
                    StatusBanner(kind: .error, message: summary, chinese: chinese, details: summary == error ? nil : error)
                }
                HStack {
                    if session.busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(t("保存到母片库", "Save to library")) {
                        guard let source else { return }
                        let state = role == "bias" ? "included" : biasState
                        session.perform {
                            let id: String
                            if construction {
                                guard let report else { return }
                                id = try await session.library.importConstruction(source, label: name, notes: notes, expected: report)
                            } else {
                                id = try await session.library.importMaster(source, label: name, role: role, biasState: state, notes: notes)
                            }
                            try await session.reload(); session.selection = id; close()
                        }
                    }.toolPrimaryAction().disabled(session.busy || source == nil || (construction && report == nil) || !CalibrationLibrary.validLabel(name) || notes.utf8.count > 4096)
                        .accessibilityIdentifier("calibration.import-save")
                        .help(saveHelp)
                }
            }
        }.interactiveDismissDisabled(session.busy)
    }
    private var saveHelp: String {
        if session.busy { return t("正在检查或保存母片", "Inspecting or saving the master") }
        if source == nil { return t("请先选择母片或制作目录", "Choose a master or construction folder first") }
        if construction && report == nil { return t("请先完成制作记录核验", "Verify the construction record first") }
        if !CalibrationLibrary.validLabel(name) { return t("请填写有效的母片名称", "Enter a valid master name") }
        if notes.utf8.count > 4096 { return t("制作说明不能超过 4096 字节", "Preparation notes must not exceed 4096 bytes") }
        return t("保存到母片库（Return）", "Save to library (Return)")
    }
}
