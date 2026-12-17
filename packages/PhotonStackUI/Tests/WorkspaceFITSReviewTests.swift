import AppKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
import Testing
@testable import PhotonStackUI

@Test func fitsReviewUsesAppliedAppearanceIncludingFallbackAndSavedDisplay() {
    #expect(FITSReviewAppearance(report: ["appliedMode": "auto"], requested: .neutral) == .review(.auto))
    #expect(FITSReviewAppearance(report: ["appliedMode": "saved"], requested: .auto) == .saved)
    #expect(FITSReviewAppearance(report: ["command": "spcc-preview"], requested: .linear) == .spcc)
    #expect(FITSReviewAppearance(report: [:], requested: .linear) == .review(.linear))
    #expect(FITSPreviewMode.neutral.comparison == .auto)
    #expect(FITSPreviewMode.auto.comparison == .neutral)
    #expect(FITSPreviewMode.linear.comparison == .neutral)
}

@Test(arguments: FITSPreviewMode.allCases)
func fitsReviewVersionsOnlyAdvanceForStructureTransfers(mode: FITSPreviewMode) {
    let structure = mode == .structure || mode == .spectralStructure
    #expect(mode.displayCacheKey == "\(mode.rawValue)-v\(structure ? 4 : 2)")
    #expect(mode.supportsRenderVersion("2"))
    #expect(mode.supportsRenderVersion("3") == structure)
    #expect(mode.supportsRenderVersion("4") == structure)
    for invalid: String? in [nil, "1", "03", "5"] {
        #expect(!mode.supportsRenderVersion(invalid))
    }
}

@Test(arguments: FITSPreviewMode.allCases)
func fitsReviewExportPlanSeparatesGeneratedMastersAndExplicitConversions(mode: FITSPreviewMode) {
    let url = URL(fileURLWithPath: "/fixtures/master.fits")
    func plan(master: Bool, fits: Bool, values: FITSValueMode) -> WorkspaceFITSExport {
        WorkspaceFITSExport(source: url, isMaster: master, outputIsFITS: fits, values: values, mode: mode)
    }
    for values in FITSValueMode.allCases {
        let photo = plan(master: true, fits: false, values: values)
        #expect(photo.transfer == .review(mode))
        #expect(photo.effectiveValues == .display)
        let linear = plan(master: true, fits: true, values: values)
        #expect(linear.transfer == .scientific)
        #expect(linear.effectiveValues == .scientific)
    }
    #expect(plan(master: false, fits: true, values: .display).transfer == .normalized)
    #expect(plan(master: false, fits: false, values: .display).transfer == .review(mode))
    #expect(plan(master: false, fits: false, values: .scientific).transfer == .scientific)
    #expect(plan(master: false, fits: true, values: .scientific).transfer == .scientific)
}

/// RGB gradient, structured noise and a compact peak make the two transfers
/// distinct. Keep enough pixels for a real scroll offset on a Retina display.
private func writeReviewMaster(_ url: URL, invalidTopRows: Int = 0, saved: Bool = false) throws {
    let cards = ["SIMPLE  = T", "BITPIX  = -32", "NAXIS   = 3", "NAXIS1  = 768", "NAXIS2  = 512",
                 "NAXIS3  = 3", saved ? "PSCOLOR = 'SRGB-DISPLAY'" : "PSCOLOR = 'LINEAR-SRGB'", "END"]
    let header = cards.map { $0.padding(toLength: 80, withPad: " ", startingAt: 0) }.joined()
    var data = Data(header.padding(toLength: 2880, withPad: " ", startingAt: 0).utf8)
    for channel in 0...2 {
        var samples = [UInt32](repeating: 0, count: 768 * 512)
        for i in samples.indices {
            let value = Float(1000 + (i % 768) / 4 + (i % 17) + 30 * channel) / 4096
            samples[i] = value.bitPattern.bigEndian
        }
        samples[256 * 768 + 380] = Float(0.95).bitPattern.bigEndian
        for i in 0..<(768 * invalidTopRows) { samples[i] = Float.nan.bitPattern.bigEndian }
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
    }
    data.append(Data(repeating: 0, count: (2880 - data.count % 2880) % 2880))
    try data.write(to: url)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil),
      arguments: WorkspaceExportFormat.allCases) @MainActor
func photoExportWritesOnlyTheSuggestedImage(format: WorkspaceExportFormat) async throws {
    let cli = try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"])
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("photos")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("面纱星云 01.v2.FITS")
    try writeReviewMaster(source)
    let original = try Data(contentsOf: source)
    var project = PhotonStackProject()
    project.addAssets(from: [source])
    let model = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false,
        processingService: CLIProcessingService(executableURL: URL(fileURLWithPath: cli)),
        previewDirectory: root.appendingPathComponent("work"))
    let panel = NativeFilePanels.makeExportImagePanel(message: "Export", format: format,
        baseName: model.exportBaseName(for: format))
    let output = folder.appendingPathComponent(panel.nameFieldStringValue)
    await model.exportCurrentImage(to: output)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    let stem = format == .fits ? "面纱星云 01.v2-export" : "面纱星云 01.v2"
    let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    #expect(files == [stem + "." + format.filenameExtension])
    #expect(try !Data(contentsOf: output).isEmpty)
    #expect(try Data(contentsOf: source) == original)
}

@Test(arguments: ["fits", "tiff"]) @MainActor
func fitsReviewStandaloneImageLabelDistinguishesSingleFrameAndMosaic(_ ext: String) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("image." + ext)
    try Data([1]).write(to: input)
    for language in [AppLanguage.simplifiedChinese, .english] {
        let zh = language == .simplifiedChinese
        let model = PhotonStackWorkspaceModel(language: language, autosaveEnabled: false,
                                              processingService: UnavailableProcessingService())
        model.importAssets(from: [input])
        try #require(model.isShowingSelectedOriginal)
        #expect(model.selectedSourceTitle == (zh ? "当前图像" : "Current image"))
        #expect(model.exportSourceTitle == model.selectedSourceTitle)
        #expect(model.exportActionTitle == (zh ? "导出当前图像…" : "Export current image…"))
        model.project.mosaicWorkflow = true
        #expect(model.exportSourceTitle == (zh ? "单张原片" : "Single frame"))
        model.project.mosaicWorkflow = false
        model.project.addAssets(from: [root.appendingPathComponent("second." + ext)])
        #expect(model.selectedSourceTitle == (zh ? "单张原片" : "Single frame"))
        #expect(model.exportActionTitle == (zh ? "导出单张原片…" : "Export single frame…"))
    }
}

/// Replaying the same copy ID and source at each supported revision must
/// address a separate cache entry and match the CLI for that revision.
@MainActor
func verifyLegacyStructureCopy(model: PhotonStackWorkspaceModel, master: URL, copy: URL,
                               operation: EditOperation, directory: URL) async throws {
    let mode = try #require(operation.parameters["fitsPreviewMode"])
    var outputs = [copy]
    for version in [2, 3] {
        let reference = directory.appendingPathComponent("v\(version)-reference.tiff")
        let command = ["review-preview", "--input", master.path, "--output", reference.path,
                       "--fits-preview", mode, "--preview-depth", "16", "--render-version", String(version)]
        let result = try await model.processingService.runCLI(arguments: command + model.fitsReviewDecode.arguments)
        let report = try #require(JSONSerialization.jsonObject(with: Data(result.standardOutput.utf8)) as? [String: Any])
        try #require(report["renderVersion"] as? Int == version)
        var legacy = operation
        legacy.parameters["renderVersion"] = String(version)
        let old = try await model.replayFITSReviewCopy(legacy, input: master)
        #expect(!outputs.contains(old))
        outputs.append(old)
        #expect(try Data(contentsOf: old) == Data(contentsOf: reference))
        #expect(try WorkflowStep.capture(legacy).parameters["renderVersion"] == nil)
    }
    let cached = try await model.replayFITSReviewCopy(operation, input: master)
    #expect(cached == copy)
    var unsupported = operation
    unsupported.parameters["renderVersion"] = "99"
    await #expect(throws: (any Error).self) {
        try await model.replayFITSReviewCopy(unsupported, input: master)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil),
      arguments: [false, true]) @MainActor
func fitsReviewStructureVersionSurvivesCopyExportAndSavedDisplay(saved: Bool) async throws {
    let cli = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"]))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let input = root.appendingPathComponent("source.fits")
    try writeReviewMaster(input, saved: saved)
    var project = PhotonStackProject(name: "Display version")
    project.addAssets(from: [input])
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        exportOptions: ExportOptions(bitDepth: .sixteen), processingService: CLIProcessingService(executableURL: cli),
        previewDirectory: root.appendingPathComponent("work"))
    model.fitsMode = .structure
    let store = model.canvas.reviews
    let frame = try await store.loadPreview(input.path, model: model, mode: .structure)
    let mode = saved ? "saved" : "structure"
    let version = saved ? 2 : 4
    try #require(frame.appearance.identifier == mode)
    model.canvas.displayedFITSReview = store.key(input.path, model: model, mode: .structure)
    let export = root.appendingPathComponent("export.tiff")
    await model.exportCurrentImage(to: export)
    try #require(model.errorMessage == nil)
    let record = try exportedImageCLIReport(model, at: export)
    #expect(record["renderVersion"] as? Int == version)
    #expect(record["appliedMode"] as? String == mode)
    let expected = try Data(contentsOf: frame.url)
    #expect(try Data(contentsOf: export) == expected)
    await model.createFITSReviewCopy()
    let operation = try #require(model.project.editGraph.operations.last)
    try #require(operation.parameters["renderVersion"] == String(version))
    #expect(operation.parameters["appliedMode"] == mode)
    #expect(model.isNeutralFinishingBase == !saved)
    let copy = try #require(model.currentInputURL)
    try #require(copy != input)
    #expect(try Data(contentsOf: copy) == expected)
    if !saved {
        try await verifyLegacyStructureCopy(model: model, master: input, copy: copy, operation: operation, directory: root)
    }
    try FileManager.default.removeItem(at: copy)
    await model.replayEditGraph()
    try #require(model.errorMessage == nil)
    #expect(try Data(contentsOf: copy) == expected)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil)) @MainActor
func fitsReviewMasterHoldRetainsViewportAndDoesNotChangeExportOrEditHistory() async throws {
    let cli = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"]))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("MasterReview-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let master = root.appendingPathComponent("mosaic.fits")
    let proxy = root.appendingPathComponent("mosaic-developed.tiff")
    try writeReviewMaster(master, invalidTopRows: 12)
    let original = try Data(contentsOf: master)
    try Data([0]).write(to: proxy) // A proxy cannot stand in for the scientific master.
    var project = PhotonStackProject(name: "Mosaic", template: .mosaic)
    let panels = ["east", "west"].map { root.appendingPathComponent($0 + ".fits") }
    for panel in panels { try Data([0]).write(to: panel) }
    project.addAssets(from: panels, role: .mosaic)
    let panelIDs = project.assets.map { $0.id.uuidString }.joined(separator: ",")
    let operation = EditOperation(kind: .mosaic, parameters: ["output": master.path, "previewOutput": proxy.path,
                                                             "panelIDs": panelIDs])
    project.appendOperation(operation)
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        exportOptions: ExportOptions(fitsValueMode: .scientific),
        processingService: CLIProcessingService(executableURL: cli), previewDirectory: root.appendingPathComponent("work"))
    model.setPreview(proxy, trackHistory: false, operationID: operation.id)
    let history = model.project.editGraph
    let plan = try #require(model.fitsExportPlan(outputIsFITS: false))
    #expect(plan.source == master && plan.transfer == .review(.neutral))
    #expect(model.fitsExportPlan(outputIsFITS: true)?.transfer == .scientific)
    let host = NSHostingView(rootView: PhotonStackPreview(model: model, externallyComparing: false))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 210),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }

    func image(in view: NSView) -> NativePreviewImageView? {
        if let view = view as? NativePreviewImageView { return view }
        return view.subviews.lazy.compactMap { image(in: $0) }.first
    }
    func loaded(_ mode: FITSPreviewMode) async throws -> NativePreviewImageView {
        let deadline = ContinuousClock.now + .seconds(10)
        let title = mode.title(chinese: model.language == .simplifiedChinese)
        repeat {
            host.layoutSubtreeIfNeeded()
            if let view = image(in: host), view.displayedPixels != nil,
               view.canvasInteraction?.displayedInfo?.domain == title { return view }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        let view = try #require(image(in: host))
        try #require(view.canvasInteraction?.displayedInfo?.domain == title)
        return view
    }
    let first = try await loaded(.neutral)
    #expect(model.canCreateFITSReviewCopy)
    let scroll = try #require(first.enclosingScrollView)
    // Simulate a native pinch, then pan to a noncentral detail.
    let fitPixels = try #require(first.displayedPixels)
    let zoom = CGFloat(2)
    scroll.magnification = zoom
    (scroll as? NativePreviewScrollView)?.userMagnificationChanged?(zoom)
    let deadline = ContinuousClock.now + .seconds(5)
    while first.displayedPixels === fitPixels && ContinuousClock.now < deadline {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(first.displayedPixels?.width == 768 && first.displayedPixels !== fitPixels)
    scroll.contentView.scroll(to: CGPoint(x: 87, y: 53))
    scroll.reflectScrolledClipView(scroll.contentView)
    let origin = scroll.contentView.bounds.origin
    try #require(origin.x > 0 && origin.y > 0)
    let pixels = try #require(first.displayedPixels)
    host.rootView = PhotonStackPreview(model: model, externallyComparing: true)
    let held = try await loaded(.auto)
    #expect(held === first)
    #expect(!model.canCreateFITSReviewCopy)
    #expect(held.displayedPixels !== pixels)
    #expect(scroll.contentView.bounds.origin == origin && scroll.magnification == zoom)
    let review = ResultComparisonReview(model: model, mode: .neutral)
    let cache = model.canvas.reviews
    #expect(cache.cachedAppearance(master, model: model, mode: .neutral) == .review(.neutral))
    #expect(cache.cachedAppearance(master, model: model, mode: .auto) == .review(.auto))
    let a = try await review.preview(master, reference: false)
    let b = try await review.preview(master, reference: true)
    #expect(a?.url != b?.url && a?.appearance == .review(.neutral) && b?.appearance == .review(.auto))
    #expect(model.fitsMode == .neutral)
    #expect(model.fitsExportPlan(outputIsFITS: false) == plan)
    host.rootView = PhotonStackPreview(model: model, externallyComparing: false)
    let restored = try await loaded(.neutral)
    #expect(restored === first)
    #expect(model.canCreateFITSReviewCopy)
    #expect(restored.displayedPixels === pixels)
    #expect(scroll.contentView.bounds.origin == origin && scroll.magnification == zoom)
    #expect(model.project.editGraph == history)
    #expect(model.currentInputURL == proxy)

    let output = root.appendingPathComponent("mosaic-photo.tiff")
    await model.exportCurrentImage(to: output)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    let report = try exportedImageCLIReport(model, at: output)
    #expect(report["command"] as? String == "review-preview")
    #expect(report["appliedMode"] as? String == "neutral")
    #expect(report["hasIncompleteCoverage"] as? Bool == true)
    #expect(plan.effectiveValues == .display)
    #expect(model.exportOptions.fitsValueMode == .scientific)
    #expect(try Data(contentsOf: master) == original)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil)) @MainActor
func coverageTrimBelongsOnlyToTheDisplayCopyAndReplaysWithoutCache() async throws {
    let cli = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"]))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Coverage-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let master = root.appendingPathComponent("mask.fits")
    try writeReviewMaster(master, invalidTopRows: 12)
    let bytes = try Data(contentsOf: master)
    var project = PhotonStackProject(name: "Masked field")
    project.addAssets(from: [master])
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        processingService: CLIProcessingService(executableURL: cli), previewDirectory: root.appendingPathComponent("work"))
    model.showSelectedOriginal()
    _ = try await model.canvas.reviews.load(master.path, model: model)
    model.canvas.displayedFITSReview = model.canvas.reviews.key(master.path, model: model)
    #expect(model.hasAlternateFITSReview(master))
    try #require(model.canTrimFITSReview && model.canCreateFITSReviewCopy)
    await model.createFITSReviewCopy(trimCoverage: true)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    let copy = try #require(model.currentInputURL)
    try #require(copy != master)
    let edit = try #require(model.project.editGraph.operations.last)
    #expect(edit.parameters["trimCoverage"] == "full")
    #expect(edit.parameters["coverageCrop"] == "0,12,768,500")
    try #require(model.isNeutralFinishingBase)
    await model.applySkyFinishing(.filaments, to: copy)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    #expect(model.project.editGraph.operations.last?.parameters["mode"] == "continuum-v1")
    model.stepBackPreview()
    #expect(model.currentInputURL == copy)
    let pixels = try Data(contentsOf: copy)
    try FileManager.default.removeItem(at: copy)
    await model.replayEditGraph()
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    #expect(try Data(contentsOf: copy) == pixels)
    model.stepBackPreview()
    #expect(model.fitsReviewSource == master)
    #expect(try Data(contentsOf: master) == bytes)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil),
      arguments: ["stack", "mosaic", "original"]) @MainActor
func fitsReviewEditingUsesMasterAndRecordedTransferAcrossReplayExportAndUndo(kind: String) async throws {
    let cli = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"]))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("FITS-Copy-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let original = root.appendingPathComponent("source.fits")
    try writeReviewMaster(original)
    var project = PhotonStackProject(name: "Copy", template: kind == "mosaic" ? .mosaic : .deepSky)
    let proxy = root.appendingPathComponent("mosaic-developed.tiff")
    if kind == "mosaic" {
        // A regenerated mosaic or a read of the bookmark must fail.
        let panels = ["left", "right"].map { root.appendingPathComponent($0 + ".fits") }
        for file in panels + [proxy] { try Data([0]).write(to: file) }
        project.addAssets(from: panels, role: .mosaic)
        let ids = project.assets.map { $0.id.uuidString }.joined(separator: ",")
        project.appendOperation(EditOperation(kind: .mosaic, parameters: ["output": original.path,
            "previewOutput": proxy.path, "panelIDs": ids]))
    } else if kind == "stack" {
        let lights = (0..<3).map { root.appendingPathComponent("light-\($0).fits") }
        for input in lights { try FileManager.default.copyItem(at: original, to: input) }
        project.addAssets(from: lights)
        var settings = DeepSkySettings()
        settings.values = ["registration.mode": "none", "selection.apply": "off", "selection.measure-stars": "off"]
        project.deepSkySettings = settings
    } else {
        project.addAssets(from: [original])
    }
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        processingService: CLIProcessingService(executableURL: cli), previewDirectory: root.appendingPathComponent("work"))
    if kind == "mosaic" {
        model.setPreview(proxy, trackHistory: false, operationID: project.editGraph.operations.last?.id)
    } else if kind == "stack" {
        await model.loadDeepSkySchema()
        await model.runDeepSkyWorkflow(analyzeOnly: false)
        try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
        #expect(model.currentInputURL?.lastPathComponent == "stack-preview.tiff")
    } else {
        model.showSelectedOriginal()
    }
    let master = try #require(model.fitsReviewSource)
    let bookmark = try #require(model.currentInputURL)
    let prior = model.project.editGraph
    let sourceData = try Data(contentsOf: master)
    let bookmarkData = try Data(contentsOf: bookmark)
    model.fitsMode = kind == "mosaic" ? .auto : .neutral
    model.setDeepSkyValue("1.25", for: "decode.cfa-red")
    let mode = model.fitsMode
    let expected = root.appendingPathComponent("expected.tiff")
    let render = try await model.makeDeepSkyReviewPreview(input: master, output: expected, mode: mode, fullPrecision: true)
    let report = try #require(JSONSerialization.jsonObject(with: Data(render.standardOutput.utf8)) as? [String: Any])
    func pixels(_ file: URL) throws -> Data {
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.bitsPerComponent == 16)
        return try #require(image.dataProvider?.data) as Data
    }
    let reference = try pixels(expected)
    await model.applySkyFinishing(.dust, to: bookmark)
    #expect(model.errorMessage?.contains("16-bit TIFF") == true)
    model.errorMessage = nil
    model.startCurvePreview()
    #expect(model.errorMessage?.contains("16-bit TIFF") == true)
    model.errorMessage = nil
    await model.applyCurvePreview(inputOverride: bookmark)
    #expect(model.errorMessage?.contains("16-bit TIFF") == true)
    #expect(model.project.editGraph == prior && model.currentInputURL == bookmark)
    model.errorMessage = nil

    // A transfer change must wait for the corresponding native frame.
    let actual = model.canvas.reviews.key(master.path, model: model, mode: mode)
    model.canvas.displayedFITSReview = model.canvas.reviews.key(master.path, model: model, mode: .linear)
    await model.createFITSReviewCopy()
    #expect(model.currentInputURL == bookmark)
    model.canvas.displayedFITSReview = actual
    try #require(model.canCreateFITSReviewCopy)
    await model.createFITSReviewCopy()
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    let copy = try #require(model.currentInputURL)
    try #require(copy != bookmark && copy != master && model.fitsReviewSource == nil)
    #expect(try pixels(copy) == reference)
    let step = try #require(model.project.editGraph.operations.last)
    #expect(step.isFITSReviewCopy && step.parameters["input"] == master.path)
    #expect(step.parameters["fitsCFAGains"] == "1.25,1,1")
    #expect(step.parameters["fitsPreviewMode"] == mode.rawValue)
    #expect(step.parameters["appliedMode"] == report["appliedMode"] as? String)
    #expect(step.parameters["renderVersion"] == String(try #require(report["renderVersion"] as? Int)))
    let plan = try #require(model.fullResolutionExportReplayPlan())
    #expect(plan.input == master && plan.operations == [step])
    #expect(model.fitsExportPlan(outputIsFITS: false) == nil)
    let version = PreviewFileVersion(copy.path)
    model.undoEditGraphChange()
    #expect(!model.editGraphNeedsReplay && model.currentInputURL == bookmark && model.project.editGraph == prior)
    model.redoEditGraphChange()
    try #require(model.editGraphNeedsReplay)
    await model.replayEditGraph()
    try #require(model.currentInputURL == copy && model.errorMessage == nil)
    model.fitsMode = .linear
    model.setDeepSkyValue("0.8", for: "decode.cfa-red")
    let exported = root.appendingPathComponent("copy-export.tiff")
    await model.exportCurrentImage(to: exported)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    #expect(try pixels(exported) == reference)
    #expect(PreviewFileVersion(copy.path) == version)

    // A cold replay after cache loss must reconstruct from recorded settings.
    try FileManager.default.removeItem(at: copy)
    await model.replayEditGraph()
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    #expect(try pixels(copy) == reference)
    #expect(model.currentInputURL == copy)
    if kind == "mosaic" {
        await model.applySkyFinishing(.filaments, to: copy)
        try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
        let finishing = try #require(model.fullResolutionExportReplayPlan())
        #expect(finishing.input == master)
        #expect(!model.canMoveEditOperation(step.id, direction: .down))
        #expect(!model.canMoveEditOperation(finishing.operations[1].id, direction: .up))
        model.toggleEditOperation(step.id)
        model.deleteEditOperation(step.id)
        #expect(model.project.editGraph.operations.contains(step))
        #expect(finishing.operations.map(\.kind) == [.stretch, .denoise, .curves, .localContrast, .colorSaturate])
        let finished = root.appendingPathComponent("finished.tiff")
        await model.exportCurrentImage(to: finished)
        try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
        #expect(try pixels(finished) != reference)
        for _ in SkyFinishing.filaments.operations { model.stepBackPreview() }
    }
    #expect(model.currentInputURL == copy)
    model.stepBackPreview()
    #expect(model.currentInputURL == bookmark && model.fitsReviewSource == master)
    #expect(model.project.editGraph == prior)
    #expect(try Data(contentsOf: master) == sourceData)
    #expect(try Data(contentsOf: bookmark) == bookmarkData)
    if kind == "original" {
        // Same size and modification time do not identify the same source.
        let modified = try #require(FileManager.default.attributesOfItem(atPath: master.path)[.modificationDate] as? Date)
        var replacement = sourceData
        replacement[2881] ^= 1
        try replacement.write(to: master, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: master.path)
        model.fitsMode = mode
        model.setDeepSkyValue("1.25", for: "decode.cfa-red")
        #expect(!model.canCreateFITSReviewCopy)
        await #expect(throws: EditGraphReplayError.self) {
            try await model.replayFITSReviewCopy(step, input: master)
        }
        #expect(try Data(contentsOf: master) == replacement)
    }
}
