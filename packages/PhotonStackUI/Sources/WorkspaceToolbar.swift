import SwiftUI

struct WorkspaceToolbar: ToolbarContent {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @State private var showSERImport=false
    @State private var showXisfExchange=false
    let onNewProject: () -> Void
    let onImportFiles: () -> Void
    let onImportFolder: () -> Void
    let onOpenProject: () -> Void
    let onSaveProject: () -> Void
    let onOpenWorkflows: () -> Void
    let onOpenCalibrationLibrary: () -> Void

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            Button(action: onNewProject) {
                Label(model.localized(.newProject), systemImage: "doc.badge.plus")
                    .labelStyle(.titleAndIcon)
            }
            .help(model.localized(.newProject))
            .keyboardShortcut("n", modifiers: [.command])
            .accessibilityIdentifier("workspace.newProject")
            .disabled(model.hasActiveProcessing)

            Menu {
                Button(action: onImportFiles) {
                    Label(model.localized(.importFilesAction), systemImage: "photo.on.rectangle.angled")
                }
                .keyboardShortcut("i", modifiers: [.command])

                Button(action: onImportFolder) {
                    Label(model.localized(.importFolderAction), systemImage: "folder.badge.plus")
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                Button(model.language == .simplifiedChinese ? "导入 SER 视频…":"Import SER video…") {showSERImport=true}
                    .accessibilityIdentifier("workspace.import-ser")
                Button(model.language == .simplifiedChinese ? "XISF 文件交换…":"XISF exchange…") {showXisfExchange=true}
                    .accessibilityIdentifier("workspace.xisf")
            } label: {
                Label(model.localized(.importAction), systemImage: "plus")
            }
            .labelStyle(.titleAndIcon)
            // Native popup labels round CJK fitting widths down; leave room
            // for the title, symbol and disclosure without truncating a glyph.
            .frame(minWidth: 84)
            .fixedSize(horizontal: true, vertical: false)
            .help(model.localized(.importAction))
            .accessibilityIdentifier("workspace.import")
            .sheet(isPresented:$showSERImport) {SerImportView(model:model)}
            .sheet(isPresented:$showXisfExchange) {XisfExchangeView(model:model)}
            .disabled(model.hasActiveProcessing)

            Button(action: onOpenWorkflows) {
                Label(model.localized(.workflowsAction), systemImage: "point.3.connected.trianglepath.dotted")
                    .labelStyle(.titleAndIcon)
            }
            .help(model.localized(.workflowsHelp))
            .keyboardShortcut("w", modifiers: [.command, .option])
            .accessibilityIdentifier("workspace.workflows")

            Button(action: onOpenCalibrationLibrary) {
                Label(model.language == .simplifiedChinese ? "校准库" : "Calibration", systemImage: "externaldrive")
                    .labelStyle(.titleAndIcon)
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .accessibilityIdentifier("workspace.calibration")
            .disabled(model.hasActiveProcessing)

            Menu {
                Button(action: onOpenProject) {
                    Label(model.localized(.openAction), systemImage: "folder")
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button(action: onSaveProject) {
                    Label(model.localized(.saveAction), systemImage: "square.and.arrow.down")
                }
                .keyboardShortcut("s", modifiers: [.command])
            } label: {
                Label(model.localized(.projectMenu), systemImage: "folder")
            }
            .labelStyle(.titleAndIcon)
            .frame(minWidth: 84)
            .fixedSize(horizontal: true, vertical: false)
            .help(model.localized(.projectMenu))
            .accessibilityIdentifier("workspace.projectMenu")
            .disabled(model.hasActiveProcessing)
        }
    }
}
