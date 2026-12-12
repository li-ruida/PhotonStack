import AppKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
import Testing
@testable import PhotonStackUI

private actor HistoryPrecisionSettings: AppSettingsStoring {
    func load() -> AppSettings { AppSettings(autosaveEnabled: false, language: .english) }
    func save(_ settings: AppSettings) {}
}

/// Rounded presentation must not become an edit when a user only enters and
/// leaves the field. Exercise the real field/editor in a hidden host, since a
/// formatter unit test cannot catch Binding/focus writebacks.
@Test @MainActor func historyParameterFocusPreservesPrecisionWithoutReplaying() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("HistoryPrecision-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("original.png")
    let output = root.appendingPathComponent("denoised.png")
    for url in [input, output] { try Data([0]).write(to: url) }
    let amount = "0.614733244243421"
    let operation = EditOperation(kind: .denoise, parameters: ["input": input.path, "output": output.path,
        "amount": amount, "chromaAmount": "0.55", "radius": "1"])
    var project = PhotonStackProject(name: "History precision")
    project.addAssets(from: [input])
    project.appendOperation(operation)
    project.workspaceState = ProjectWorkspaceState(selectedAssetID: project.assets.first?.id,
        activeLayerID: nil, previewURL: output, previewOperationID: operation.id,
        editGraphNeedsReplay: false, canvasMode: .sourcePreview)
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        processingService: UnavailableProcessingService(), settingsRepository: HistoryPrecisionSettings(),
        previewDirectory: root.appendingPathComponent("previews"))
    let parameter = try #require(model.editableEditOperationParameters(for: operation).first { $0.key == "amount" })
    var replayRequests = 0
    _ = NSApplication.shared
    let host = NSHostingView(rootView: EditOperationParameterControl(model: model, operation: operation,
        parameter: parameter, onCommit: {
            replayRequests += 1
            if model.editGraphNeedsReplay { model.startReplayEditGraph() }
        })
        .padding(16).frame(width: 360, height: 140, alignment: .topLeading)
        .background(PhotonStackTheme.chrome).environment(\.colorScheme, .dark))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 140),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }

    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func amountField() -> NSTextField? {
        descendants(host).compactMap { $0 as? NSTextField }.first {
            $0.isEditable && $0.placeholderString == model.language.parameterTitle("amount", kind: .denoise)
                && !$0.isHiddenOrHasHiddenAncestor
        }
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

    // The native editor always holds the exact value; only the noninteractive
    // visual overlay is shortened while the control is not being edited.
    try await waitFor { amountField()?.stringValue == amount }

    // Optional review artifact requested by the developer running this test.
    if let path = ProcessInfo.processInfo.environment["PHOTONSTACK_HISTORY_REVIEW_IMAGE"] {
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }

    let originalOperations = model.project.editGraph.operations
    let originalJobCount = model.jobs.count
    let field = try #require(amountField())
    try #require(window.makeFirstResponder(field))
    try await waitFor { amountField()?.currentEditor() != nil && amountField()?.stringValue == amount }
    try #require(window.makeFirstResponder(nil))
    try await waitFor { amountField()?.currentEditor() == nil && amountField()?.stringValue == amount }
    // Allow focus onChange and any accidentally scheduled replay to execute.
    for _ in 0..<5 {
        try await Task.sleep(for: .milliseconds(30))
        host.layoutSubtreeIfNeeded()
        #expect(model.project.editGraph.operations == originalOperations)
        #expect(model.jobs.count == originalJobCount)
        #expect(replayRequests == 0)
        #expect(!model.editGraphNeedsReplay)
        #expect(!model.isProcessing)
        #expect(model.errorMessage == nil)
    }
    #expect(model.parameterValue(operation.id, key: "amount") == amount)
}
