import AppKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
import Testing
@testable import PhotonStackUI

private actor SidebarRestorationSettings: AppSettingsStoring {
    private var value = AppSettings(autosaveEnabled: false, language: .english)
    func load() -> AppSettings { value }
    func save(_ settings: AppSettings) { value = settings }
}

/// Mount the real SwiftUI List while the model is empty, then open a saved
/// project as Welcome does. Model-only restoration tests miss List writebacks.
/// The host is never shown and no events are sent to an installed application.
@Test(arguments: [WorkspaceCanvasMode.layerComposite, .sourcePreview]) @MainActor
func sidebarMountPreservesRestoredDenoiseAndExplicitSourceSelection(canvasMode: WorkspaceCanvasMode) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SidebarRestore-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("first-original.png")
    let second = root.appendingPathComponent("second-original.png")
    let preview = root.appendingPathComponent("cache-denoise.png")
    // The sidebar checks existence only; no processing/decoding is requested.
    for url in [input, second, preview] { try Data([0]).write(to: url) }
    var project = PhotonStackProject(name: "Restored denoise")
    project.addAssets(from: [input, second])
    let first = try #require(project.assets.first)
    let operation = EditOperation(kind: .denoise, parameters: ["input": input.path, "output": preview.path])
    project.appendOperation(operation)
    let layer = ProcessingLayer(name: "Denoise", kind: .adjustment, inputURL: preview)
    project.appendLayer(layer)
    project.workspaceState = ProjectWorkspaceState(selectedAssetID: first.id,
        activeLayerID: canvasMode == .layerComposite ? layer.id : nil,
        previewURL: preview, previewOperationID: operation.id,
        editGraphNeedsReplay: false, canvasMode: canvasMode)
    let directory = root.appendingPathComponent("project")
    let repository = ProjectRepository()
    try await repository.save(project, to: directory)
    let savedData = try Data(contentsOf: directory.appendingPathComponent("project.json"))
    let model = PhotonStackWorkspaceModel(language: .english, autosaveEnabled: false,
        processingService: UnavailableProcessingService(), settingsRepository: SidebarRestorationSettings(),
        previewDirectory: root.appendingPathComponent("previews"))
    let sidebar = AssetSidebar(model: model, onImportFiles: {}, onImportFolder: {})
    _ = NSApplication.shared
    let host = NSHostingView(rootView: sidebar.frame(width: 280, height: 620))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 620),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }
    host.layoutSubtreeIfNeeded()

    func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { table(in: $0) }.first
    }
    func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(predicate())
    }

    await model.loadProject(from: directory)
    try await waitFor { table(in: host).map { $0.numberOfRows >= 2 } == true }
    // Include the first native List render and delayed selection writebacks.
    for _ in 0..<5 {
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()
        #expect(model.previewURL == preview)
        #expect(model.previewOperationID == operation.id)
        #expect(model.canvasMode == canvasMode)
        #expect(model.activeLayerID == project.workspaceState?.activeLayerID)
    }
    #expect(sidebar.sidebarSelection == nil)
    let list = try #require(table(in: host))
    #expect(list.selectedRowIndexes.isEmpty)
    #expect(!model.hasUnsavedChanges)
    #expect(try Data(contentsOf: directory.appendingPathComponent("project.json")) == savedData)

    // A real native selection change still enters the List binding and opens
    // the first source, even though that asset already owns the edited preview.
    let firstAssetRow = try #require((0..<list.numberOfRows).first { row in
        guard let view = list.rowView(atRow: row, makeIfNecessary: true) else { return false }
        return !view.isGroupRowStyle
    })
    list.selectRowIndexes(IndexSet(integer: firstAssetRow), byExtendingSelection: false)
    try await waitFor { model.previewURL == input && model.canvasMode == .sourcePreview }
    #expect(model.selectedAssetID == first.id)
    #expect(model.activeLayerID == nil)
    #expect(model.previewOperationID == nil)
    #expect(sidebar.sidebarSelection == .asset(first.id))

    // Same-value selection publication must not perform source navigation.
    // A completed console job provides observable state selectSource would clear.
    await model.runConsoleCommand("inspect test")
    let output = model.commandOutput
    let error = model.errorMessage
    try #require(!output.isEmpty || error != nil)
    sidebar.select(.asset(first.id))
    #expect(model.commandOutput == output)
    #expect(model.errorMessage == error)
}
