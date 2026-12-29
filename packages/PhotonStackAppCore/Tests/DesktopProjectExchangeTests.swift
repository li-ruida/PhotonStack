#if os(macOS)
import Foundation
import Testing
@testable import PhotonStackAppCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil))
func desktopAndSwiftExchangeProjectVersions() async throws {
    let worker = try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"])
    let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: parent) }
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("tests/desktop/project_exchange.py")
    func portable(_ action: String) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = ["python3", "-B", script.path, action, worker, parent.path]
        try task.run()
        task.waitUntilExit()
        try #require(task.terminationStatus == 0)
    }
    try portable("create")
    let package = parent.appendingPathComponent("深空.photonstack")
    try FileManager.default.removeItem(at: parent.appendingPathComponent("run"))
    try FileManager.default.removeItem(at: parent.appendingPathComponent("split"))
    let repository = ProjectRepository()
    var project = try await repository.load(from: package)
    #expect(project.assets.count == 6)
    #expect(project.workspaceState?.selectedAssetID == project.assets[2].id)
    let report = try #require(project.deepSkySettings?.lastReport)
    try report.validate()
    #expect(report.selectedCount == 5)
    #expect(report.master.contains("/Products/"))
    let master = try Data(contentsOf: URL(fileURLWithPath: report.master))
    #expect(master.starts(with: Data("SIMPLE".utf8)))
    let result = URL(fileURLWithPath: report.developed)
    #expect(project.editGraph.operations.first?.parameters["output"] == result.path)
    #expect(project.workspaceState?.previewURL == result)
    #expect(project.artifacts.last?.kind == .starLayer)
    let crop = try #require(project.artifacts.first { $0.parameters["singleImageOperation"] == "crop" })
    #expect(crop.kind == .editedImage)
    #expect(crop.parameters["width"] == "48")
    let cropped = try Data(contentsOf: #require(crop.outputURLs.first))
    #expect(cropped.starts(with: Data("SIMPLE".utf8)))
    project.layers = [ProcessingLayer(name: "原始图层", kind: .baseImage, inputURL: result, opacity: 0.3125)]
    project.editGraph.operations.append(EditOperation(kind: .preview, parameters: ["source": "swift"]))
    // The new branch starts at the archived stack, ignoring the unrelated
    // preview node above and bypassing the disabled sharpen step.
    project.editGraph.operations.append(EditOperation(kind: .denoise, parameters: [
        "input": result.path, "amount": "0.28", "chromaAmount": "0.45", "radius": "2"
    ]))
    project.editGraph.operations.append(EditOperation(kind: .sharpen,
        parameters: ["amount": "0.75", "radius": "2"], isEnabled: false))
    project.editGraph.operations.append(EditOperation(kind: .curves,
        parameters: ["points": "0:0,0.5:0.7,1:1", "channel": "rgb"]))
    try await repository.save(project, to: package)
    // Compare persisted snapshots. The native ISO 8601 writer drops the
    // subsecond part of the in-memory layer creation timestamp.
    let saved = try await repository.load(from: package, revision: 2)
    try portable("update")
    let final = try await repository.load(from: package)
    #expect(final.layers == saved.layers)
    #expect(final.editGraph == saved.editGraph)
    #expect(final.assets == saved.assets)
    let restoredCrop = try #require(final.artifacts.first { $0.id == crop.id })
    #expect(restoredCrop.parameters == crop.parameters)
    #expect(try Data(contentsOf: #require(restoredCrop.outputURLs.first)) == cropped)
    let branch = try #require(final.artifacts.first { $0.parameters["editStepsV1"] != nil })
    let expected = try Data(contentsOf: parent.appendingPathComponent("expected.tiff"))
    #expect(try Data(contentsOf: #require(branch.outputURLs.first)) == expected)
    #expect(branch.parameters["editInput"] == final.deepSkySettings?.lastReport?.developed)
    #expect(final.deepSkySettings?.values["develop.saturation"] == "0.8123456789012345")
    #expect(try Data(contentsOf: URL(fileURLWithPath: #require(final.deepSkySettings?.lastReport?.master))) == master)
    #expect(try await repository.history(in: package).map(\.id) == [3, 2, 1])
    #expect(try await repository.load(from: package, revision: 1).layers.isEmpty)
}
#endif
