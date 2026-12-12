import AppKit
import SwiftUI

struct CalibrationDeclarationView: View {
    let library: CalibrationLibrary
    let chinese: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var inputs: [URL] = []
    @State private var key = "CAM-SER"
    @State private var value = ""
    @State private var declarations: [String: String] = [:]
    @State private var reason = ""
    @State private var busy = false
    @State private var error: String?
    @State private var saved: URL?
    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    var body: some View {
        ToolSheetShell(
            id: "calibration-declaration", title: t("补充或修正拍摄参数", "Declare acquisition metadata"),
            size: .standard, chinese: chinese, busy: busy, onClose: { dismiss() }
        ) {
            HStack {
                Button(t("选择原片…", "Choose source frames…")) {
                    let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK { inputs = panel.urls }
                }
                Text("\(inputs.count) " + t("张", "frames"))
            }.disabled(busy).help(busy ? t("正在保存修正副本", "Saving declared copies") : "")
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker(t("字段", "Field"), selection: $key) {
                        ForEach(CalibrationDeclaration.fields, id: \.key) { field in Text(chinese ? field.zh : field.en).tag(field.key) }
                    }.frame(width: 230)
                    TextField(t("新值", "New value"), text: $value).accessibilityIdentifier("calibration.declaration-value")
                    Button(declarations[key] == nil ? t("添加", "Add") : t("更新", "Update")) {
                        declarations[key] = value; value = ""
                    }.disabled(value.isEmpty).help(value.isEmpty ? t("请填写新值", "Enter a new value") : t("添加或更新修正", "Add or update the correction"))
                }.disabled(busy).help(busy ? t("正在保存修正副本", "Saving declared copies") : "")
                List(declarations.keys.sorted(), id: \.self) { field in
                    HStack {
                        Text(CalibrationDeclaration.fields.first(where: { $0.key == field }).map { chinese ? $0.zh : $0.en } ?? field)
                        Spacer(); Text(declarations[field] ?? "").textSelection(.enabled)
                        Button {
                            declarations.removeValue(forKey: field)
                        } label: {
                            Image(systemName: "minus.circle")
                        }.buttonStyle(.borderless).disabled(busy)
                            .help(busy ? t("正在保存修正副本", "Saving declared copies") : t("移除这项修正", "Remove this correction"))
                            .accessibilityLabel(t("移除这项修正", "Remove this correction"))
                    }
                }.frame(minHeight: 120)
                TextField(t("修正原因（必填）", "Reason (required)"), text: $reason).disabled(busy)
                    .help(busy ? t("正在保存修正副本", "Saving declared copies") : "")
                DisclosureGroup(t("关于此方法", "About this method")) {
                    Text(t("修改会应用到所有选中照片，并保存为副本。只改拍摄信息，不改像素。", "Declarations apply to every selected frame. Choose matching acquisition settings. Saves copies and an audit record; original files and pixel data remain unchanged. Declarations do not change actual exposure or binning."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 8) {
                if let saved {
                    HStack {
                        Label(t("副本已保存", "Declared copies saved"), systemImage: "checkmark.circle")
                        Button(t("在访达中显示", "Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                    }
                    Text(saved.path).font(.caption).textSelection(.enabled)
                }
                if let error {
                    let summary = ProcessingFailureSummary.message(error, chinese: chinese)
                    StatusBanner(kind: .error, message: summary, chinese: chinese, details: summary == error ? nil : error)
                }
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(t("保存修正副本…", "Save declared copies…")) { save() }
                        .disabled(busy || inputs.isEmpty || declarations.isEmpty || !CalibrationLibrary.validLabel(reason))
                        .toolPrimaryAction().accessibilityIdentifier("calibration.declaration-save")
                        .help(busy ? t("正在保存修正副本", "Saving declared copies") : inputs.isEmpty ? t("请先选择原片", "Choose source frames first") : declarations.isEmpty ? t("请添加至少一项修正", "Add at least one correction") : !CalibrationLibrary.validLabel(reason) ? t("请填写有效的修正原因", "Enter a valid reason") : t("保存修正副本（Return）", "Save declared copies (Return)"))
                }
            }
        }.interactiveDismissDisabled(busy)
    }
    private func save() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "Declared acquisition"
        if panel.runModal() == .OK, let target = panel.url {
            busy = true; error = nil; saved = nil
            Task {
                do { _ = try await library.declareAcquisition(inputs, fields: declarations, reason: reason, to: target); saved = target }
                catch { self.error = error.localizedDescription }
                busy = false
            }
        }
    }
}
