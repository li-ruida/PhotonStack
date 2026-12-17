import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

@Test func fitsExportConsentAppliesOnlyToOneOrdinarySourceAndEncoding() {
    let input = URL(fileURLWithPath: "/tmp/ordinary.fits")
    let options = ExportOptions(bitDepth: .sixteen, fitsValueMode: .scientific)
    let choice = FITSExportChoice(source: input, format: .tiff, options: options,
                                  copyOriginal: false, approvedSHA: String(repeating: "c", count: 64))
    let copy = FITSExportChoice(source: input, format: .fits, options: options, copyOriginal: true, approvedSHA: nil)
    let jpeg = input.deletingPathExtension().appendingPathExtension("jpeg")
    let tiff = input.deletingPathExtension().appendingPathExtension("tif")
    let fits = input.deletingLastPathComponent().appendingPathComponent("saved.fits")
    func plan(_ source: URL, master: Bool = false, mode: FITSPreviewMode = .neutral, outputFITS: Bool = false) -> WorkspaceFITSExport {
        .init(source: source, isMaster: master, outputIsFITS: outputFITS, values: .scientific, mode: mode)
    }
    #expect(choice.matches(plan(input), output: tiff, requested: options))
    #expect(!choice.matches(plan(input), output: jpeg, requested: options))
    #expect(!choice.matches(plan(fits), output: tiff, requested: options))
    #expect(!choice.matches(plan(input), output: tiff, requested: ExportOptions()))
    #expect(!choice.matches(nil, output: tiff, requested: options))
    #expect(!choice.matches(plan(input, master: true), output: tiff, requested: options))
    #expect(copy.matches(plan(input, outputFITS: true), output: fits, requested: options))
    #expect(!copy.matches(plan(input, master: true, mode: .spectral, outputFITS: true), output: fits, requested: options))
}

/// Check the image on disk and read the engine's in-memory report. The workspace
/// appends its timing summary after the CLI's (possibly multiline) JSON object.
@MainActor
func exportedImageCLIReport(_ model: PhotonStackWorkspaceModel, at output: URL) throws -> [String: Any] {
    #expect(model.latestJob?.outputURL == output)
    #expect(FileManager.default.fileExists(atPath: output.path))
    #expect(!FileManager.default.fileExists(atPath: output.appendingPathExtension("photonstack.json").path))
    let message = model.commandOutput
    let end = try #require(message.lastIndex(of: "}"))
    let data = Data(message.prefix(through: end).utf8)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil)) @MainActor
func fitsExportThroughWorkspaceProtectsSourceAndUsesExpectedTransfer() async throws {
    let service = CLIProcessingService(executableURL: URL(fileURLWithPath:
        try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"])))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FITS saves \(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appendingPathComponent("source.fits")
    var original = Data(["SIMPLE  = T", "BITPIX  = 16", "NAXIS   = 2", "NAXIS1  = 3", "NAXIS2  = 1",
                         "BUNIT   = 'ADU'", "CTYPE1  = 'RA---TAN'", "CTYPE2  = 'DEC--TAN'",
                         "CRPIX1  = 2", "CRPIX2  = 1", "CRVAL1  = 11", "CRVAL2  = -30",
                         "CD1_1   = -0.003", "CD2_2   = 0.003", "END"]
        .map { $0.padding(toLength: 80, withPad: " ", startingAt: 0) }
        .joined().padding(toLength: 2880, withPad: " ", startingAt: 0).utf8)
    original.append(contentsOf: [0, 5, 0, 11, 0, 20])
    original.append(Data(repeating: 0, count: 2874))
    try original.write(to: input)

    var project = PhotonStackProject(name: "FITS exports")
    project.addAssets(from: [input], role: .other)
    let options = ExportOptions(bitDepth: .sixteen, fitsValueMode: .scientific)
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        exportOptions: options, processingService: service, previewDirectory: directory.appendingPathComponent("work"))
    model.showSelectedOriginal()
    let duplicate = directory.appendingPathComponent("copy.fits")
    for _ in 0..<2 {
        model.pendingFITSExportChoice = FITSExportChoice(source: input, format: .fits, options: options,
                                                        copyOriginal: true, approvedSHA: nil)
        await model.exportCurrentImage(to: duplicate)
        try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
        #expect(try Data(contentsOf: duplicate) == original)
        #expect(model.pendingFITSExportChoice == nil)
        let saved = try exportedImageCLIReport(model, at: duplicate)
        #expect(saved["fitsTransfer"] as? String == "original")
    }
    let changed = directory.appendingPathComponent("science.fits")
    await model.exportCurrentImage(to: changed)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    let science = try exportedImageCLIReport(model, at: changed)
    #expect(science["fitsTransfer"] as? String == "same-grid")
    #expect(science["wcs"] as? String == "TAN")
    #expect(science["unit"] as? String == "ADU")
    #expect(science["primaryOnly"] as? Bool == true)

    let report = try await service.preflightScientificFITS(input: input, format: "tiff", options: options)
    #expect(report.range.needsConfirmation && report.range.nearWhite == 3 && report.range.clipped == 3)
    let direct = directory.appendingPathComponent("direct.tiff")
    model.pendingFITSExportChoice = FITSExportChoice(source: input, format: .tiff, options: options,
                                                    copyOriginal: false, approvedSHA: report.sourceSHA)
    await model.exportCurrentImage(to: direct)
    try #require(model.errorMessage == nil, "\(model.errorMessage ?? "")")
    let conversion = try exportedImageCLIReport(model, at: direct)
    #expect(conversion["fitsTransfer"] as? String == "direct")
    #expect(conversion["sourceSHA"] as? String == report.sourceSHA)
    #expect(conversion["clippingApproved"] as? Bool == true)
    #expect((conversion["range"] as? [String: Any])?["nearWhite"] as? Int == 3)
    #expect(model.pendingFITSExportChoice == nil)
    let blocked = directory.appendingPathComponent("blocked.tiff")
    await model.exportCurrentImage(to: blocked)
    #expect(model.errorMessage != nil)
    #expect(!FileManager.default.fileExists(atPath: blocked.path))
    #expect(!FileManager.default.fileExists(atPath: blocked.appendingPathExtension("photonstack.json").path))
    #expect(try Data(contentsOf: input) == original)
}
