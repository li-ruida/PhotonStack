#if os(macOS)
import AppKit
import Foundation
import PhotonStackAppCore
import UniformTypeIdentifiers

@MainActor
enum NativeFilePanels {
    static let importFileExtensions = [
        "nef", "arw", "cr2", "cr3", "dng", "orf", "raf", "rw2", "srw",
        "fits", "fit", "fts",
        "tif", "tiff", "png", "jpg", "jpeg", "heic", "heif",
    ]

    static var importFileContentTypes: [UTType] {
        let fileTypes = importFileExtensions.compactMap { UTType(filenameExtension: $0) }
        return [.image] + fileTypes
    }

    static func makeImportFilesPanel(message: String, multiple: Bool = true) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = multiple
        panel.allowedContentTypes = importFileContentTypes
        panel.message = message
        return panel
    }

    static func importAssetURLs(message: String, multiple: Bool = true) -> [URL]? {
        let panel = makeImportFilesPanel(message: message, multiple: multiple)
        return panel.runModal() == .OK ? panel.urls : nil
    }

    static func makeRelinkAssetPanel(message: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = importFileContentTypes
        panel.message = message
        return panel
    }

    static func relinkAssetURL(message: String) -> URL? {
        let panel = makeRelinkAssetPanel(message: message)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func makeImportFolderPanel(message: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.directory]
        panel.message = message
        return panel
    }

    static func importAssetFolderURL(message: String) -> URL? {
        let panel = makeImportFolderPanel(message: message)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func mosaicInputs(chinese: Bool) -> [URL]? {
        let panel = makeImportFilesPanel(message: chinese
            ? "选择天区文件夹、包含多个天区的总目录，或已堆栈的母片。"
            : "Select panel folders, their parent directory, or previously stacked masters.")
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.directory] + importFileContentTypes
        return panel.runModal() == .OK ? panel.urls : nil
    }

    static func mosaicFolders(chinese: Bool) -> [URL]? {
        workflowTargetFolders(message: chinese
            ? "选择多个天区文件夹，或选择包含这些子文件夹的总目录。每个天区将单独堆栈。"
            : "Select several panel folders or their parent. Each panel is stacked separately.")
    }

    static func workflowTargetFolders(message: String) -> [URL]? {
        let panel = makeImportFolderPanel(message: message)
        panel.allowsMultipleSelection = true
        return panel.runModal() == .OK ? panel.urls : nil
    }

    static func exportWorkflowURL(message: String) -> URL? {
        let panel = makeExportCurvePresetLibraryPanel(message: message)
        panel.nameFieldStringValue = "photonstack-workflow.json"
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func makeOpenProjectPanel(message: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = message
        return panel
    }

    static func openProjectDirectory(message: String) -> URL? {
        let panel = makeOpenProjectPanel(message: message)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func makeSaveProjectPanel(message: String) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "PhotonStack Project." + ProjectRepository.packageExtension
        panel.message = message
        return panel
    }

    static func saveProjectDirectory(message: String) -> URL? {
        let panel = makeSaveProjectPanel(message: message)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        if url.pathExtension.lowercased() == ProjectRepository.packageExtension { return url }
        let destination = url.appendingPathExtension(ProjectRepository.packageExtension)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            let alert = NSAlert()
            alert.messageText = destination.lastPathComponent
            alert.informativeText = CocoaError(.fileWriteFileExists).localizedDescription
            alert.runModal()
            return nil
        }
        return destination
    }

    static func makeExportImagePanel(message: String, format: WorkspaceExportFormat? = nil,
                                     baseName: String = "photonstack-export") -> NSSavePanel {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        if let format {
            switch format {
            case .tiff: panel.allowedContentTypes = [.tiff]
            case .png: panel.allowedContentTypes = [.png]
            case .jpeg: panel.allowedContentTypes = [.jpeg]
            case .fits: panel.allowedContentTypes = [UTType(filenameExtension: "fits") ?? .data]
            }
            panel.allowsOtherFileTypes = false
        } else {
            panel.allowedContentTypes = [.tiff, .png, .jpeg]
        }
        panel.nameFieldStringValue = baseName + "." + (format ?? .tiff).filenameExtension
        panel.message = message
        return panel
    }

    static func exportImageURL(message: String, format: WorkspaceExportFormat, baseName: String) -> URL? {
        let panel = makeExportImagePanel(message: message, format: format, baseName: baseName)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func makeOpenCurvePresetLibraryPanel(message: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.message = message
        return panel
    }

    static func openCurvePresetLibraryURL(message: String) -> URL? {
        let panel = makeOpenCurvePresetLibraryPanel(message: message)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func makeExportCurvePresetLibraryPanel(message: String) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "photonstack-curve-presets.json"
        panel.allowedContentTypes = [.json]
        panel.message = message
        return panel
    }

    static func exportCurvePresetLibraryURL(message: String) -> URL? {
        let panel = makeExportCurvePresetLibraryPanel(message: message)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func makeBatchOutputDirectoryPanel(message: String) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = message
        return panel
    }

    static func openBatchOutputDirectory(message: String) -> URL? {
        let panel = makeBatchOutputDirectoryPanel(message: message)
        return panel.runModal() == .OK ? panel.url : nil
    }
}
#endif
