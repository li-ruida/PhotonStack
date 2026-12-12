import AppKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
import Testing
@testable import PhotonStackUI

@MainActor private final class SettingsHostState: ObservableObject {
    @Published var expanded: Set<String> = ["selection"]
}

private struct MountedSettings: View {
    let model: PhotonStackWorkspaceModel
    @ObservedObject var state: SettingsHostState
    var body: some View {
        DeepSkySettingsView(model: model, expandedGroups: $state.expanded, onEditProtection: {})
            .padding(16).frame(width: 1000, height: 700)
    }
}

/// Exercise the actual AppKit fields created by SwiftUI, in a never-shown host.
/// This catches stale Binding captures/Equatable boundaries that pure getters
/// and projections cannot detect. No installed app or external AX is involved.
@Test @MainActor func deepSkySettingsHostSearchExpansionAndEditsRemainLive() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("DeepSkySettingsHost-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let fields: [[String: Any]] = [
        ["key": "selection.apply", "label": "Apply selection", "chineseLabel": "应用筛片", "group": "selection", "type": "bool", "defaultValue": "on", "minimum": 0, "maximum": 1, "choices": []],
        ["key": "develop.brightness", "label": "Brightness", "chineseLabel": "亮度", "group": "develop", "type": "number", "defaultValue": "1", "minimum": 0, "maximum": 4, "choices": []],
        ["key": "denoise.private-test", "label": "Advanced test", "chineseLabel": "高级测试", "group": "denoise", "type": "number", "defaultValue": "0", "minimum": 0, "maximum": 4, "choices": []]
    ]
    try JSONSerialization.data(withJSONObject: ["version": 1, "fields": fields]).write(to: root.appendingPathComponent("schema.json"))
    let engine = root.appendingPathComponent("schema-engine")
    try "#!/bin/sh\ncat \"$PWD/schema.json\"\n".write(to: engine, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
    let model = PhotonStackWorkspaceModel(language: .english, autosaveEnabled: false,
        processingService: CLIProcessingService(executableURL: engine), previewDirectory: root)
    await model.loadDeepSkySchema()
    try #require(model.deepSkySchema != nil)
    _ = NSApplication.shared
    let state = SettingsHostState()
    let host = NSHostingView(rootView: MountedSettings(model: model, state: state))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }

    func textFields(_ view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(textFields)
    }
    func field(_ placeholder: String) -> NSTextField? {
        textFields(host).first { $0.isEditable && $0.placeholderString == placeholder && !$0.isHiddenOrHasHiddenAncestor }
    }
    func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(predicate())
    }
    func edit(_ field: NSTextField, _ value: String) {
        field.stringValue = value
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
    let searchTitle = "Find a setting: background, stars, denoise"
    try await waitFor { field(searchTitle) != nil }
    let search = try #require(field(searchTitle))
    edit(search, "develop.brightness")
    try await waitFor { field("Brightness") != nil }
    edit(try #require(field("Brightness")), "1.25")
    try await waitFor { model.project.deepSkySettings?.values["develop.brightness"] == "1.25" }
    model.setDeepSkyValue("1.5", for: "develop.brightness")
    try await waitFor { field("Brightness")?.stringValue == "1.5" }
    // An unrelated project update must retain local search and live controls.
    model.setBatchMaxConcurrentTasks(2)
    try await waitFor { field(searchTitle)?.stringValue == "develop.brightness" && field("Brightness")?.stringValue == "1.5" }
    edit(try #require(field(searchTitle)), "Advanced test")
    try await waitFor { field("Advanced test") != nil && field("Brightness") == nil }
    edit(try #require(field("Advanced test")), "0.75")
    try await waitFor { model.project.deepSkySettings?.values["denoise.private-test"] == "0.75" }
    edit(try #require(field(searchTitle)), "")
    state.expanded = ["develop", "denoise"]
    try await waitFor { field("Brightness") != nil && field("Advanced test") != nil }
    #expect(field("Brightness")?.stringValue == "1.5")
    #expect(field("Advanced test")?.stringValue == "0.75")
}
