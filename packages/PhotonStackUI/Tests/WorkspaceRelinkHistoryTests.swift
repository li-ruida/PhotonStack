import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

@Test @MainActor func relinkingSingleAssetRetiresBothHistoryDirectionsOnlyAfterSuccess() throws {
    let fm = FileManager.default
    let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: directory) }
    let input = directory.appendingPathComponent("source.tiff")
    let moved = directory.appendingPathComponent("moved.tiff")
    try Data([1]).write(to: input)
    var project = PhotonStackProject(name: "Relink after editing")
    project.addAssets(from: [input])
    let asset = try #require(project.assets.first)
    let operation = EditOperation(kind: .sharpen, parameters: [
        "input": input.path, "output": directory.appendingPathComponent("sharpened.tiff").path
    ])
    project.appendOperation(operation)
    project.appendLayer(ProcessingLayer(name: "Source", kind: .baseImage, inputURL: input,
                                        parameters: ["assetID": asset.id.uuidString]))
    let model = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false,
        processingService: CLIProcessingService(executableURL: URL(fileURLWithPath: "/usr/bin/false")),
        previewDirectory: directory)
    model.select(asset)
    model.toggleEditOperation(operation.id)
    model.toggleEditOperation(operation.id)
    model.stepBackPreview()
    try #require(model.canStepBack && !model.history.forward.isEmpty)
    try #require(model.canUndoEditGraph && model.canRedoEditGraph)

    try fm.moveItem(at: input, to: moved)
    #expect(!model.relinkAsset(asset, to: input))
    #expect(model.canStepBack && !model.history.forward.isEmpty)
    #expect(model.canUndoEditGraph && model.canRedoEditGraph)
    try #require(model.relinkAsset(asset, to: moved))
    #expect(!model.canStepBack && model.history.forward.isEmpty)
    #expect(!model.canUndoEditGraph && !model.canRedoEditGraph)
    #expect(!model.changeWorkspaceHistory(redo: false))
    #expect(!model.changeWorkspaceHistory(redo: true))
    #expect(model.project.assets.first?.originalURL == moved)
    #expect(model.project.layers.first?.inputURL == moved)
    #expect(model.project.editGraph.operations.first?.parameters["input"] == moved.path)
    #expect(model.project.editGraph.operations.first?.isEnabled == false)

    model.toggleEditOperation(operation.id)
    model.stepBackPreview()
    #expect(model.project.layers.first?.inputURL == moved)
    #expect(model.project.editGraph.operations.first?.parameters["input"] == moved.path)
    #expect(model.project.editGraph.operations.first?.isEnabled == false)
}
