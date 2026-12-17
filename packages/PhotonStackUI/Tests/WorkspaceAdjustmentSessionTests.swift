import AppKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
import Testing
@testable import PhotonStackUI

@MainActor
private struct AdjustmentFixture {
    let root: URL
    let a: URL
    let b: URL
    let model: PhotonStackWorkspaceModel

    init(real: Bool = false, invalidCLI: Bool = false) throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("Draft-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        a = root.appendingPathComponent("A.tiff")
        b = root.appendingPathComponent("B.tiff")
        if real {
            let input = try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_INTERACTION_NGC"])
            try fm.copyItem(at: URL(fileURLWithPath: input), to: a)
        } else {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
            let bytes = try #require(bitmap.bitmapData)
            for y in 0..<128 {
                for x in 0..<128 {
                    let pixel = bytes.advanced(by: y * bitmap.bytesPerRow + x * 3)
                    pixel[0] = UInt8(10 + x); pixel[1] = UInt8(15 + y); pixel[2] = UInt8(20 + x / 2)
                }
            }
            try #require(bitmap.representation(using: .tiff, properties: [:])).write(to: a)
        }
        try fm.copyItem(at: a, to: b)
        var project = PhotonStackProject(name: "Independent adjustments")
        project.addAssets(from: [a, b], role: .other)
        let cli = invalidCLI ? "/usr/bin/false" : (ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] ?? "/usr/bin/false")
        model = PhotonStackWorkspaceModel(project: project, language: .simplifiedChinese, autosaveEnabled: false,
            exportOptions: ExportOptions(bitDepth: .sixteen), processingService: CLIProcessingService(executableURL: URL(fileURLWithPath: cli)),
            previewDirectory: root.appendingPathComponent("work"))
        model.select(project.assets[0])
    }

    func waitForCompletion() async throws {
        for _ in 0..<1200 {
            if !model.hasActiveProcessing && !model.liveTone.busy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await Task.yield()
        try #require(!model.hasActiveProcessing && !model.liveTone.busy)
    }

    func delete() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func draftRoundTripSeparatesInputsAndProtectsSourceReplacements() async throws {
    let fixture = try AdjustmentFixture()
    defer { fixture.delete() }
    let m = fixture.model
    let first = m.project.assets[0], second = m.project.assets[1]
    let initial = m.project.editGraph
    m.photoDraft.settings[.exposure] = 1.5
    m.markPhotoDraft(for: fixture.a)
    #expect(m.canRequestImageExport && !m.canExportCurrentImage)
    #expect(!m.requestWindowClose())
    m.cancelPendingProjectTransition()
    #expect(m.hasPendingPhotoEdit)
    m.select(second)
    #expect(m.photoDraft.settings.isNeutral && !m.hasPendingPhotoEdit)
    m.photoDraft.settings[.saturation] = -0.15
    m.markPhotoDraft(for: fixture.b)
    m.select(first)
    #expect(m.hasPendingPhotoEdit && m.photoDraft.settings[.exposure] == 1.5)
    #expect(m.photoDraft.settings[.saturation] == 0)
    #expect(m.project.editGraph == initial)
    m.select(second)
    #expect(m.photoDraft.settings[.saturation] == -0.15)
    let stamp = try #require(FileManager.default.attributesOfItem(atPath: fixture.a.path)[.modificationDate] as? Date)
    var bytes = try Data(contentsOf: fixture.a)
    bytes[bytes.count - 1] ^= 1
    try bytes.write(to: fixture.a)
    try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: fixture.a.path)
    m.select(first)
    #expect(m.photoDraft.settings.isNeutral && !m.hasPendingPhotoEdit)
    #expect(m.errorMessage == m.adjustmentChangedMessage)
    m.select(second)
    m.applyPendingAdjustment()
    try await fixture.waitForCompletion()
    #expect(m.pendingTool == nil)
    #expect(m.project.editGraph.operations.last?.kind == .photoAdjust)
    m.select(second)
    #expect(m.photoDraft.settings.isNeutral)
}

@Test @MainActor func draftScopeSurvivesRootViewNavigationWithoutLeakingToNextProject() async throws {
    let fixture = try AdjustmentFixture()
    defer { fixture.delete() }
    let model = fixture.model
    let host = NSHostingView(rootView: PhotonStackRootView(workspaceModel: model,
        workflowRepository: WorkflowRepository(url: fixture.root.appendingPathComponent("flows.json"))))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }
    func settle() async throws {
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
    }
    try await settle()
    model.photoDraft.settings[.exposure] = 1
    model.markPhotoDraft(for: fixture.a)
    try await settle()
    model.select(model.project.assets[1])
    try await settle()
    #expect(model.photoDraft.settings.isNeutral)
    model.select(model.project.assets[0])
    try await settle()
    #expect(model.photoDraft.settings[.exposure] == 1 && model.hasPendingPhotoEdit)
    #expect(!model.requestCreateProject(template: .deepSky, reuseCurrentAssets: true))
    _ = model.discardChangesAndPerformPendingProjectTransition()
    try await settle()
    #expect(!model.hasWorkspaceDrafts && model.photoDraft.settings.isNeutral)
}

@Test @MainActor func draftExportRefusesUnresolvedToneAndCurveEvenBeforeFirstFrame() async throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    let m = f.model
    let output = f.root.appendingPathComponent("should-not-exist.tiff")
    m.liveTone.request(.stretch(0.14), model: m)
    #expect(m.pendingTool == .stretch && !m.canExportCurrentImage)
    m.startExportCurrentImage(to: output)
    #expect(!m.hasActiveProcessing && m.liveTone.active)
    await m.exportCurrentImage(to: output)
    #expect(!FileManager.default.fileExists(atPath: output.path))
    try await f.waitForCompletion()
    #expect(m.interactiveCurve.frame != nil)
    #expect(m.chooseCommittedExport() && m.canExportCurrentImage)
    m.endExportChoice()
    #expect(!m.canExportCurrentImage && m.liveTone.active)
    m.liveTone.cancel(m)
    var points = m.parameters.curveEditorPoints
    points[1].output = 0.2
    m.scheduleCurvePreview(points: points)
    #expect(m.pendingTool == .curve && m.canRequestImageExport && !m.canExportCurrentImage)
    m.startExportCurrentImage(to: output)
    #expect(m.pendingTool == .curve && !m.hasActiveProcessing)
    #expect(m.chooseCommittedExport())
    points[1].output = 0.7
    m.scheduleCurvePreview(points: points)
    #expect(!m.canExportCurrentImage && !m.validateExportVersion())
    m.select(m.project.assets[1])
    #expect(m.pendingTool == nil)
    m.select(m.project.assets[0])
    #expect(m.pendingTool == .curve && m.parameters.curveEditorPoints[1].output == 0.7)
    m.discardPendingAdjustment()
    #expect(m.canExportCurrentImage && m.project.editGraph.operations.isEmpty)
}

@Test @MainActor func draftFailedApplicationKeepsParametersAndDoesNotOpenSavePanel() async throws {
    let f = try AdjustmentFixture(invalidCLI: true)
    defer { f.delete() }
    let m = f.model
    m.liveTone.request(.stretch(0.24), model: m)
    try await f.waitForCompletion()
    var proceeded = false
    m.applyPendingAdjustment { proceeded = true }
    try await f.waitForCompletion()
    #expect(!proceeded && m.project.editGraph.operations.isEmpty)
    #expect(m.adjustments.current?.values == .tone(.stretch(0.24)))
    #expect(m.latestJob?.status == .failed)
    m.discardPendingAdjustment()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil &&
              ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_INTERACTION_NGC"] != nil))
@MainActor func draftNGC7293ExportChoicePreservesLivePreviewAndCommitsLatestFullSize() async throws {
    let f = try AdjustmentFixture(real: true)
    defer { f.delete() }
    let m = f.model
    let original = try Data(contentsOf: f.a)
    let base = f.root.appendingPathComponent("base.tiff")
    let committed = f.root.appendingPathComponent("committed.tiff")
    let applied = f.root.appendingPathComponent("applied.tiff")
    m.startExportCurrentImage(to: base)
    try await f.waitForCompletion()
    let prior = try Data(contentsOf: base)
    m.liveTone.request(.stretch(0.12), model: m)
    try await f.waitForCompletion()
    let low = try #require(m.interactiveCurve.frame?.image?.dataProvider?.data) as Data
    m.liveTone.request(.stretch(0.50), model: m)
    try await f.waitForCompletion()
    let high = try #require(m.interactiveCurve.frame?.image?.dataProvider?.data) as Data
    #expect(low != high)
    #expect(m.chooseCommittedExport())
    m.startExportCurrentImage(to: committed)
    try await f.waitForCompletion()
    #expect(try Data(contentsOf: committed) == prior)
    #expect(m.pendingTool == .stretch && m.liveTone.active && m.committedExportChoice == nil)
    #expect(m.project.editGraph.operations.isEmpty)
    #expect(try #require(m.interactiveCurve.frame?.image?.dataProvider?.data) as Data == high)
    var proceeded = false
    m.applyPendingAdjustment { proceeded = true }
    try await f.waitForCompletion()
    try #require(proceeded && m.pendingTool == nil && m.canExportCurrentImage)
    #expect(m.project.editGraph.operations.last?.parameters["targetBackground"] == "0.5")
    m.startExportCurrentImage(to: applied)
    try await f.waitForCompletion()
    let result = try Data(contentsOf: applied)
    #expect(result != prior)
    let bitmap = try #require(NSBitmapImageRep(data: result))
    #expect(bitmap.pixelsWide == 900 && bitmap.pixelsHigh == 900 && bitmap.bitsPerSample == 16)
    #expect(try Data(contentsOf: f.a) == original)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil))
@MainActor func draftUndoRedoRestoresAppliedPreviewAndDropsOnlyAbandonedBranch() async throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    let m = f.model
    m.photoDraft.settings[.exposure] = 0.7
    m.markPhotoDraft(for: f.a)
    m.applyPendingAdjustment()
    try await f.waitForCompletion()
    let first = try #require(m.previewURL)
    let initialGraph = m.project.editGraph
    var points = m.parameters.curveEditorPoints
    points[1].output = 0.6
    m.scheduleCurvePreview(points: points)
    #expect(!m.canUndoWorkspaceChange)
    m.startApplyCurve()
    try await f.waitForCompletion()
    let second = try #require(m.previewURL)
    let finalGraph = m.project.editGraph
    let finalLayers = m.project.layers
    #expect(second != first && finalGraph.operations.count == 2)
    #expect(m.changeWorkspaceHistory(redo: false))
    #expect(m.previewURL == first && m.project.editGraph == initialGraph)
    #expect(m.changeWorkspaceHistory(redo: false))
    #expect(m.previewURL == f.a && m.project.editGraph.operations.isEmpty)
    #expect(m.changeWorkspaceHistory(redo: true))
    #expect(m.previewURL == first && m.project.editGraph == initialGraph)
    #expect(m.changeWorkspaceHistory(redo: true))
    #expect(m.previewURL == second && m.project.editGraph == finalGraph)
    #expect(m.project.layers == finalLayers && !m.canRedoWorkspaceChange)
    let count = m.history.previews.count
    m.showSelectedOriginal()
    #expect(m.isShowingSelectedOriginal && m.exportActionTitle.contains("单张原片"))
    #expect(m.history.previews.count == count)
    m.showCurrentResult()
    #expect(m.previewURL == second && m.history.previews.count == count)
    m.select(m.project.assets[1])
    #expect(m.history.previews.count == count && m.previewURL == f.b)
    #expect(m.changeWorkspaceHistory(redo: false))
    #expect(m.previewURL == first && m.project.editGraph == initialGraph && m.selectedAssetID == m.project.assets[0].id)
    m.select(m.project.assets[1])
    #expect(m.changeWorkspaceHistory(redo: true))
    #expect(m.previewURL == second && m.project.editGraph == finalGraph)
    #expect(m.selectedAssetID == m.project.assets[0].id)
    m.resetCurveControlPoints()
    #expect(m.previewURL == second && m.project.editGraph == finalGraph)
    m.photoDraft.settings[.saturation] = 0.31
    m.markPhotoDraft(for: second)
    m.showSelectedOriginal()
    #expect(m.pendingTool == nil && m.history.previews.count == count)
    m.showCurrentResult()
    #expect(m.pendingTool == .photo && m.photoDraft.settings[.saturation] == 0.31)
    m.discardPendingAdjustment()
    #expect(m.changeWorkspaceHistory(redo: false))
    m.photoDraft.settings[.exposure] = -0.5
    m.markPhotoDraft(for: first)
    m.applyPendingAdjustment()
    try await f.waitForCompletion()
    #expect(!m.canRedoWorkspaceChange && m.project.editGraph.operations.count == 2)
    #expect(m.project.editGraph != finalGraph)
}

@Test @MainActor func draftSingleImageImportAndCancelledWelcomeDoNotChangeWorkflow() throws {
    let panels = NativeFilePanels.makeImportFilesPanel(message: "", multiple: false)
    #expect(!panels.allowsMultipleSelection)
    #expect(NativeFilePanels.makeImportFilesPanel(message: "").allowsMultipleSelection)
    let m = PhotonStackWorkspaceModel(autosaveEnabled: false, processingService: CLIProcessingService(executableURL: URL(fileURLWithPath: "/usr/bin/false")))
    let initial = m.project
    #expect(!m.importWelcomeAssets([], mosaic: true))
    #expect(m.project == initial)
}

@Test @MainActor func draftComparisonFollowsDirectInputAndRejectsUnalignedOrReframedSources() throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    func comparison(_ kind: ProcessingOperationKind, _ values: [String: String]) -> URL? {
        var parameters = values
        parameters["input"] = f.a.path
        parameters["output"] = f.b.path
        let node = EditOperation(kind: kind, parameters: parameters)
        let other = EditOperation(kind: .sharpen, parameters: ["input": f.b.path, "output": "unrelated"])
        return ResultComparisonHistory.finishingInput(current: f.b, operations: [node, other])
    }
    var edits = PhotoAdjustments()
    edits[.exposure] = 0.25
    #expect(comparison(.photoAdjust, edits.operationParameters) == f.a)
    #expect(comparison(.curves, ["points": "0:0,1:1"]) == f.a)
    #expect(comparison(.denoise, ["amount": "0.2"]) == f.a)
    #expect(comparison(.sharpen, ["amount": "0.2"]) == f.a)
    edits.mirror = true
    #expect(comparison(.photoAdjust, edits.operationParameters) == nil)
    edits.mirror = false
    edits.cropScale = 1.5
    #expect(comparison(.photoAdjust, edits.operationParameters) == nil)
    edits.cropScale = 1
    edits.rotate(clockwise: true)
    #expect(comparison(.photoAdjust, edits.operationParameters) == nil)
    let thumbnail = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
        bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    try #require(thumbnail.representation(using: .tiff, properties: [:])).write(to: f.b)
    #expect(comparison(.curves, ["points": "0:0,1:1"]) == nil)
}

@Test @MainActor func draftResultFollowsStackAndMosaicAcrossFramesWithoutSharingTheProxy() throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    let m = f.model
    let a = m.project.assets[0], b = m.project.assets[1]
    let display = f.root.appendingPathComponent("result.tiff")
    let mosaic = f.root.appendingPathComponent("mosaic.tiff")
    try FileManager.default.copyItem(at: f.a, to: display)
    try FileManager.default.copyItem(at: f.b, to: mosaic)
    let stack = EditOperation(kind: .stack, parameters: ["mode": "deepSkyRecipe", "output": display.path])
    let panels = EditOperation(kind: .mosaic, parameters: ["previewOutput": display.path, "output": mosaic.path])
    m.project.appendOperation(stack)
    m.project.appendOperation(panels)
    m.photoDraft.settings[.exposure] = -0.25
    m.markPhotoDraft(for: f.a)
    m.showLatestDeepSkyResult()
    try #require(m.previewOperationID == stack.id && m.pendingTool == nil)
    m.photoDraft.settings[.exposure] = 0.25
    m.markPhotoDraft(for: display)
    m.select(b)
    #expect(m.pendingTool == nil)
    m.photoDraft.settings[.exposure] = -0.5
    m.markPhotoDraft(for: f.b)
    m.showLatestMosaicResult()
    try #require(m.previewOperationID == panels.id && m.pendingTool == nil)
    m.photoDraft.settings[.exposure] = 0.5
    m.markPhotoDraft(for: display)
    m.showLatestDeepSkyResult()
    #expect(m.selectedAssetID == b.id && m.pendingTool == .photo)
    #expect(m.photoDraft.settings[.exposure] == 0.25)
    m.showSelectedOriginal()
    #expect(m.currentInputURL == f.b && m.photoDraft.settings[.exposure] == -0.5)
    m.select(a)
    #expect(m.currentInputURL == f.a && m.photoDraft.settings[.exposure] == -0.25)
    m.showLatestMosaicResult()
    #expect(m.selectedAssetID == a.id && m.pendingTool == .photo)
    #expect(m.photoDraft.settings[.exposure] == 0.5)
    #expect(m.adjustments.parked.count == 3 && !m.canStepBack)
    m.discardPendingAdjustment()
    try Data([0]).write(to: display, options: .atomic)
    m.showLatestDeepSkyResult()
    #expect(m.pendingTool == nil && m.errorMessage == m.adjustmentChangedMessage)
}

@Test @MainActor func draftResultKeepsLayerEditsDistinctFromEachOtherAndTheSameStackFile() async throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    let m = f.model
    let display = f.root.appendingPathComponent("stack.tiff")
    try FileManager.default.copyItem(at: f.a, to: display)
    let first = ProcessingLayer(name: "Sky", kind: .baseImage, inputURL: display)
    let second = ProcessingLayer(name: "Stars", kind: .stars, inputURL: display)
    m.project.appendLayer(first)
    m.project.appendLayer(second)
    m.project.appendOperation(EditOperation(kind: .stack, parameters: ["mode": "deepSkyRecipe", "output": display.path]))
    func selectLayer(_ layer: ProcessingLayer) async throws {
        m.selectLayer(layer)
        await m.waitForLayerStackPreview()
        m.synchronizeAdjustmentTarget()
        try #require(m.canvasMode == .layerComposite && m.currentInputURL == display)
    }
    m.showLatestDeepSkyResult()
    m.photoDraft.settings[.exposure] = 0.25
    m.markPhotoDraft(for: display)
    try await selectLayer(first)
    #expect(m.pendingTool == nil)
    m.photoDraft.settings[.exposure] = 0.5
    m.markPhotoDraft(for: display)
    try await selectLayer(second)
    #expect(m.pendingTool == nil)
    m.photoDraft.settings[.exposure] = -0.5
    m.markPhotoDraft(for: display)
    m.select(m.project.assets[1])
    try await selectLayer(first)
    #expect(m.photoDraft.settings[.exposure] == 0.5)
    try await selectLayer(second)
    #expect(m.photoDraft.settings[.exposure] == -0.5)
    m.showLatestDeepSkyResult()
    #expect(m.photoDraft.settings[.exposure] == 0.25)
    #expect(m.adjustments.parked.count == 2 && !m.canStepBack)

    // Return to the same frame while its layer composite is still queued.
    // A guard on the selected asset alone cannot tell these two views apart.
    m.select(m.project.assets[1])
    m.photoDraft.settings[.exposure] = -0.75
    m.markPhotoDraft(for: f.b)
    m.selectLayer(first)
    let queued = try #require(m.layerPreviewTask)
    m.select(m.project.assets[1])
    await queued.value
    #expect(m.canvasMode == .sourcePreview && m.currentInputURL == f.b)
    #expect(m.pendingTool == .photo && m.photoDraft.settings[.exposure] == -0.75)
}

@Test @MainActor func draftResultApplyAndExportResumesAfterSelectingAnotherFrame() async throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    let m = f.model
    let display = f.root.appendingPathComponent("stack.tiff")
    try FileManager.default.copyItem(at: f.a, to: display)
    m.project.appendOperation(EditOperation(kind: .stack, parameters: ["mode": "deepSkyRecipe", "output": display.path]))
    m.showLatestDeepSkyResult()
    m.photoDraft.settings[.exposure] = 0.5
    m.markPhotoDraft(for: display)
    m.select(m.project.assets[1])
    m.showLatestDeepSkyResult()
    try #require(m.pendingTool == .photo && m.canApplyPendingAdjustment)
    var proceeded = false
    m.applyPendingAdjustment { proceeded = true }
    try await f.waitForCompletion()
    #expect(proceeded && m.pendingTool == nil)
    #expect(m.project.editGraph.operations.last?.kind == .photoAdjust)
    #expect(m.project.editGraph.operations.last?.parameters["input"] == display.path)
}

@Test @MainActor func draftMissingOriginalOffersRelinkOnlyForTheBrokenSource() throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    let m = f.model
    let moved = f.root.appendingPathComponent("Moved.tiff")
    #expect(m.missingOriginal(for: f.a) == nil)
    try FileManager.default.moveItem(at: f.a, to: moved)
    #expect(m.missingOriginal(for: f.b) == nil)
    let missing = try #require(m.missingOriginal(for: f.a))
    #expect(m.relinkAsset(missing, to: moved))
    #expect(m.missingOriginal(for: f.a) == nil && m.currentInputURL == moved)
}

@Test func draftBackgroundCenterUsesUncroppedCoordinatesAndHonorsPixelCenters() throws {
    let geometry = BackgroundProtectionGeometry(crop: CGRect(x: 80, y: 40, width: 900, height: 300),
                                                size: CGSize(width: 500, height: 500))
    let region = try #require(BackgroundProtectionEllipse.centered(in: geometry.crop))
    #expect(region.valid && region.x == 529.5 && region.y == 189.5)
    #expect(geometry.canvasPoint(CGPoint(x: region.x, y: region.y)) == CGPoint(x: 250, y: 250))
    #expect(BackgroundProtectionEllipse.centered(in: .zero) == nil)
}

@MainActor
private struct BrushFixture {
    let model: PhotonStackWorkspaceModel
    let session: MaskBrushSession
    let stroke = MaskBrushStroke(mode: .hide, points: [.init(x: 0.5, y: 0.25)], diameterFraction: 0.1)
    let work: URL
    let companion: URL
    init(_ fixture: AdjustmentFixture, invalidLayer: Bool = false) throws {
        var project = PhotonStackProject(name: "Brush")
        let artifact = ProcessingArtifact(kind: .mask, name: "Shared", outputURLs: [fixture.b])
        let layer = ProcessingLayer(name: "Reference", kind: .adjustment, inputURL: fixture.a, maskArtifactID: artifact.id)
        companion = fixture.root.appendingPathComponent("other-layer.tiff")
        work = fixture.root.appendingPathComponent("brush")
        if invalidLayer { try Data([1, 2, 3]).write(to: companion) }
        else { try FileManager.default.copyItem(at: fixture.a, to: companion) }
        project.appendArtifact(artifact)
        project.appendLayer(ProcessingLayer(name: "Other", kind: .baseImage, inputURL: companion))
        project.appendLayer(layer)
        model = PhotonStackWorkspaceModel(project: project, language: .simplifiedChinese, autosaveEnabled: false,
                                          processingService: CLIProcessingService(executableURL: URL(fileURLWithPath: "/usr/bin/false")),
                                          previewDirectory: work)
        session = try #require(MaskBrushSession(model: model, layerID: layer.id, maskURL: fixture.b))
    }
    func save() async -> Bool { await model.saveMaskBrushEdits([stroke], session: session) }
}

@Test @MainActor func maskBrushBackgroundCommitRechecksBothPreviewFilesAndCanRetry() async throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    let b = try BrushFixture(f, invalidLayer: true)
    let m = b.model
    let layerID = b.session.layer.id
    let initial = m.project.layers
    let mask = try Data(contentsOf: f.b)
    #expect(b.session.canOverlay)
    #expect(await b.save() == false)
    #expect(m.project.layers == initial && m.project.artifacts.count == 1 && !m.canStepBack)
    #expect(m.errorMessage != nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: b.work.path).isEmpty)
    try mask.write(to: b.companion)
    #expect(await b.save())
    let edited = try #require(m.layerMaskArtifact(layerID))
    #expect(edited.id != b.session.layer.maskArtifactID && edited.parameters["source"] == "manualBrush")
    #expect(try LayerRenderer.decodeMaskBrushStrokes(edited.parameters) == [b.stroke])
    #expect(m.project.artifacts.count == 2 && m.history.previews.count == 1 && m.errorMessage == nil)
    #expect(try Data(contentsOf: f.b) == mask)
    #expect(m.changeWorkspaceHistory(redo: false))
    #expect(m.project.layers == initial)
    #expect(m.changeWorkspaceHistory(redo: true))
    #expect(m.layerMaskArtifact(layerID)?.id == edited.id)
    #expect(await b.save() == false)
    #expect(m.project.artifacts.count == 2)
}

@Test @MainActor func maskBrushRefusesReplacedSourceAndCancelledSave() async throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    let b = try BrushFixture(f)
    let task = Task { await b.save() }
    task.cancel()
    #expect(await task.value == false)
    #expect(!b.model.canStepBack && b.model.project.artifacts.count == 1)
    let stamp = try #require(FileManager.default.attributesOfItem(atPath: f.b.path)[.modificationDate] as? Date)
    let data = try Data(contentsOf: f.b)
    try data.write(to: f.b, options: .atomic)
    try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: f.b.path)
    #expect(!b.session.filesMatch)
    #expect(await b.save() == false)
    #expect(!b.model.canStepBack && b.model.project.artifacts.count == 1)
    #expect(b.model.errorMessage?.contains("已更改") == true)
    #expect(try Data(contentsOf: f.b) == data)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_INTERACTION_NGC"] != nil))
@MainActor func maskBrushNGC7293AlignedReferenceAndFullResolutionSave() async throws {
    let f = try AdjustmentFixture(real: true)
    defer { f.delete() }
    let b = try BrushFixture(f)
    let original = try Data(contentsOf: f.a)
    #expect(b.session.canOverlay)
    #expect(await b.save())
    let mask = try #require(b.model.layerMaskArtifact(b.session.layer.id)?.previewURL)
    let rendered = try #require(b.model.previewURL)
    #expect(RasterGeometry(mask) == RasterGeometry(f.a))
    #expect(RasterGeometry(rendered) == RasterGeometry(f.a))
    #expect(try Data(contentsOf: f.a) == original)
    #expect(try Data(contentsOf: f.b) == original)
}

@Test @MainActor func maskBrushOverlayIsTransparentForBlackAndProportionalForGray() throws {
    let samples = Data([0, 0, 0, 255, 128, 128, 128, 255, 255, 255, 255, 255])
    let source = try #require(CGDataProvider(data: samples as CFData))
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let image = try #require(CGImage(width: 3, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 12,
        space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: source,
        decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let red = try #require(LayerRenderer.brushOverlay(image))
    let context = try #require(CGContext(data: nil, width: 3, height: 1, bitsPerComponent: 8,
        bytesPerRow: 12, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setBlendMode(.copy)
    context.draw(red, in: CGRect(x: 0, y: 0, width: 3, height: 1))
    let pixel = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
    #expect(pixel[3] == 0)
    #expect(abs(Int(pixel[7]) - 128) <= 1)
    #expect(Array(UnsafeBufferPointer(start: pixel + 8, count: 4)) == [255, 0, 0, 255])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil &&
              ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_INTERACTION_NGC"] != nil))
@MainActor func draftNGC7293CurveBeforeUsesMatchedPreviewWithoutResizingExport() async throws {
    let f = try AdjustmentFixture(real: true)
    defer { f.delete() }
    let model = f.model
    model.parameters.previewWidth = 1_200
    var points = model.parameters.curveEditorPoints
    points[1].output = 0.62
    model.scheduleCurvePreview(points: points)
    model.applyPendingAdjustment()
    try await f.waitForCompletion()
    let proxy = try #require(model.previewURL)
    let size = try #require(RasterGeometry(proxy))
    let graph = model.project.editGraph
    #expect(size.width == 600 && size.height == 600 && graph.operations.last?.kind == .curves)
    let reference = await ResultComparisonHistory.curvePreviewReference(
        current: proxy, operations: graph.operations, service: model.processingService)
    let before = try #require(reference)
    #expect(before.0 == f.a && before.1.width == size.width && before.1.height == size.height)
    #expect(model.previewURL == proxy && model.project.editGraph == graph && model.pendingTool == nil)
    let output = f.root.appendingPathComponent("full.tiff")
    model.startExportCurrentImage(to: output)
    try await f.waitForCompletion()
    #expect(RasterGeometry(output) == RasterGeometry(f.a))
}

@Test @MainActor func draftDeletingAnAssetRetiresOnlyItsOwnEdits() throws {
    let f = try AdjustmentFixture()
    defer { f.delete() }
    let m = f.model
    let first = m.project.assets[0]
    let second = m.project.assets[1]
    m.photoDraft.settings[.exposure] = 0.2
    m.markPhotoDraft(for: f.a)
    m.select(second)
    m.photoDraft.settings[.contrast] = -0.15
    m.markPhotoDraft(for: f.b)
    m.removeAsset(first)
    #expect(m.adjustments.parked.isEmpty && m.pendingTool == .photo)
    #expect(m.photoDraft.settings[.contrast] == -0.15)
    m.removeAsset(second)
    #expect(!m.hasWorkspaceDrafts && m.photoDraft.settings.isNeutral)
}

@Test func draftProxyViewportKeepsRelativeTargetThroughIntegerRounding() {
    let original = CGSize(width: 960, height: 640)
    let proxy = CGSize(width: 800, height: 533)
    let rectangle = CGRect(x: 620, y: 110, width: 200, height: 100)
    let origin = NativePreviewZoom.replacementOrigin(visible: rectangle, from: original, to: proxy)
    let next = CGRect(origin: origin, size: rectangle.size)
    #expect(next.midX == 600 && next.midY == 133.25)
    let restored = NativePreviewZoom.replacementOrigin(visible: next, from: proxy, to: original)
    #expect(abs(restored.x - rectangle.minX) < 1e-8 && abs(restored.y - rectangle.minY) < 1e-8)
    let crop = CGSize(width: 600, height: 320)
    #expect(NativePreviewZoom.replacementOrigin(visible: rectangle, from: original, to: crop) == rectangle.origin)
}
