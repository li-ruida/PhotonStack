import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

private actor CurrentResultSettings: AppSettingsStoring {
    func load() -> AppSettings { AppSettings(autosaveEnabled: false, language: .english) }
    func save(_ settings: AppSettings) {}
}

@MainActor private struct CurrentResultFixture {
    let root: URL
    let original: URL
    let second: URL
    let edited: URL
    let operation: EditOperation
    let project: PhotonStackProject
    let model: PhotonStackWorkspaceModel

    init(missingResult: Bool = false, composite: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("CurrentResult-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        original = root.appendingPathComponent("original.fits")
        second = root.appendingPathComponent("second.fits")
        edited = root.appendingPathComponent("denoise.png")
        for url in [original, second] + (missingResult ? [] : [edited]) { try Data([0]).write(to: url) }
        var project = PhotonStackProject(name: "Result navigation")
        project.addAssets(from: [original, second])
        operation = EditOperation(kind: .denoise, parameters: ["input": original.path,
            "output": edited.path, "amount": "0.614733244243421", "chromaAmount": "0.55", "radius": "1"])
        project.appendOperation(operation)
        let layer = ProcessingLayer(name: "Edited", kind: .adjustment, inputURL: edited)
        if composite { project.appendLayer(layer) }
        project.workspaceState = ProjectWorkspaceState(selectedAssetID: project.assets[0].id,
            activeLayerID: composite ? layer.id : nil, previewURL: edited,
            previewOperationID: operation.id, editGraphNeedsReplay: false,
            canvasMode: composite ? .layerComposite : .sourcePreview)
        self.project = project
        model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
            processingService: UnavailableProcessingService(), settingsRepository: CurrentResultSettings(),
            previewDirectory: root.appendingPathComponent("previews"))
    }
}

@Test(arguments: [false, true]) @MainActor
func currentResultReturnsAfterSourceBrowsingAndProjectReopen(composite: Bool) async throws {
    let fixture = try CurrentResultFixture(composite: composite)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = fixture.model
    #expect(model.currentResultURL == fixture.edited)
    model.select(fixture.project.assets[1])
    #expect(model.previewURL == fixture.second)
    #expect(model.currentResultURL == fixture.edited)
    #expect(!model.isShowingCurrentResult)
    let saved = fixture.root.appendingPathComponent("saved")
    await model.saveProject(to: saved)
    let repository = ProjectRepository()
    let project = try await repository.load(from: saved)
    #expect(project.workspaceState?.lastResult?.previewURL == fixture.edited)
    let reopened = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false,
        processingService: UnavailableProcessingService(), settingsRepository: CurrentResultSettings())
    #expect(reopened.previewURL == fixture.second)
    reopened.showCurrentResult()
    #expect(reopened.previewURL == fixture.edited)
    #expect(reopened.previewOperationID == fixture.operation.id)
    #expect(reopened.selectedAssetID == fixture.project.assets[0].id)
    #expect(reopened.canvasMode == (composite ? .layerComposite : .sourcePreview))
    #expect(reopened.activeLayerID == fixture.project.workspaceState?.activeLayerID)
    #expect(!reopened.editGraphNeedsReplay)
    #expect(reopened.isShowingCurrentResult)
    #expect(reopened.project.editGraph == fixture.project.editGraph)
}

@Test @MainActor func currentResultDoesNotLabelMissingPreviewFallbackAsEdited() throws {
    let fixture = try CurrentResultFixture(missingResult: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    #expect(fixture.model.previewURL == fixture.original)
    #expect(fixture.model.editGraphNeedsReplay)
    #expect(fixture.model.currentResultURL == nil)
}

@Test @MainActor func currentResultDetectsHistoryChangesWhileBrowsingSources() throws {
    let fixture = try CurrentResultFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = fixture.model
    model.select(fixture.project.assets[1])
    #expect(model.updateEditOperationParameter(fixture.operation.id, key: "amount", value: "0.4"))
    model.showCurrentResult()
    #expect(model.previewURL == fixture.edited)
    #expect(model.previewOperationID == fixture.operation.id)
    #expect(model.editGraphNeedsReplay)
}

@Test(arguments: [false, true]) @MainActor func currentResultDoesNotLeakIntoNewProjects(reuseAssets: Bool) throws {
    let fixture = try CurrentResultFixture(composite: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    fixture.model.createProject(template: .singleFrame, reuseCurrentAssets: reuseAssets)
    #expect(fixture.model.currentResultURL == nil)
    #expect(fixture.model.project.workspaceState?.lastResult == nil)
}

@Test @MainActor func currentResultMissingFileLeavesSourceCanvasIntact() throws {
    let fixture = try CurrentResultFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    fixture.model.select(fixture.project.assets[1])
    try FileManager.default.removeItem(at: fixture.edited)
    fixture.model.showCurrentResult()
    #expect(fixture.model.previewURL == fixture.second)
    #expect(fixture.model.errorMessage != nil)
}

@Test @MainActor func currentResultDoesNotCertifyOldPixelsWhileLayersAreRendering() throws {
    let fixture = try CurrentResultFixture(composite: true)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let model = fixture.model
    let layer = try #require(fixture.project.layers.first)
    // No suspension: navigation happens while the deferred layer render is
    // pending, so its previous pixels must retain the previous fingerprint.
    model.setLayerOpacity(layer.id, opacity: 0.5)
    #expect(model.project.layers.first?.opacity == 0.5)
    model.select(fixture.project.assets[1])
    model.showCurrentResult()
    #expect(model.previewURL == fixture.edited)
    #expect(model.editGraphNeedsReplay)
}
