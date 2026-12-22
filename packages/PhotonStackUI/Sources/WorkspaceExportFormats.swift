import SwiftUI

enum WorkspaceExportFormat: String, CaseIterable, Identifiable, Sendable {
    case tiff, png, jpeg, fits
    var id: String { rawValue }
    var title: String { rawValue.uppercased() }
    var filenameExtension: String { rawValue }
}

// Keep the preference separate from the temporary selection in each sheet.
extension WorkspaceExportFormat {
    static let defaultsKey = "PhotonStack.defaultExportFormats"

    static func defaults(from value: String?) -> Set<Self> {
        let formats = Set((value ?? "").split(separator: ",").compactMap { Self(rawValue: String($0)) })
        return formats.isEmpty ? [.tiff] : formats
    }

    static func storedValue(_ selection: Set<Self>) -> String {
        allCases.filter(selection.contains).map(\.rawValue).joined(separator: ",")
    }
}

struct ExportFormatCheckboxes: View {
    @Binding var selection: Set<WorkspaceExportFormat>
    let settings: Bool
    let chinese: Bool

    var body: some View {
        HStack(spacing: 16) {
            ForEach(WorkspaceExportFormat.allCases) { format in
                let last = settings && selection == [format]
                Toggle(format.title, isOn: Binding(
                    get: { selection.contains(format) },
                    set: { enabled in
                        var updated = selection
                        if enabled { updated.insert(format) } else { updated.remove(format) }
                        if !settings || !updated.isEmpty { selection = updated }
                    }
                ))
                .toggleStyle(.checkbox)
                .disabled(last)
                .help(last ? (chinese ? "请先勾选另一种默认格式" : "Select another default format first") : format.title)
                .accessibilityIdentifier((settings ? "settings.export." : "export.format.") + format.rawValue)
            }
        }
        .fixedSize()
    }
}

struct ExportDefaultsSection: View {
    let chinese: Bool
    @AppStorage(WorkspaceExportFormat.defaultsKey) private var stored = WorkspaceExportFormat.tiff.rawValue

    var body: some View {
        Section {
            LabeledContent(chinese ? "默认勾选" : "Preselected") {
                ExportFormatCheckboxes(selection: Binding(
                    get: { WorkspaceExportFormat.defaults(from: stored) },
                    set: { stored = WorkspaceExportFormat.storedValue($0) }
                ), settings: true, chinese: chinese)
            }
        } header: {
            Label(chinese ? "导出格式" : "Export formats", systemImage: "square.and.arrow.up")
        } footer: {
            Text(chinese ? "至少保留一种格式。导出时可以临时更改，不影响这里的默认选择。"
                 : "Keep at least one format selected. Changes in the export sheet apply only to that export.")
        }
    }
}
