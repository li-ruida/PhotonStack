import Foundation
import Testing
import PhotonStackAppCore
@testable import PhotonStackProcessing

@Test func reviewRequestsPreserveRecordedTransferAndSpectralConstraints() throws {
    let input = URL(fileURLWithPath: "/source/light.fit")
    let output = URL(fileURLWithPath: "/export/out.tiff")
    let recipe = URL(fileURLWithPath: "/source/recipe.txt")
    let fits = FITSReviewDecode(debayer: "on", demosaic: "malvar", gains: "1,1,1")
    let decode = ReviewDecode(input: input, fits: fits, value: { _, value in value })
    func request(_ mode: ReviewTransferMode, _ recipe: URL?, trim: Bool = false) throws -> [String] {
        try ReviewRenderRequest(input: input, output: output, mode: mode, recipe: recipe,
                                decode: decode, fullPrecision: false, trimCoverage: trim, structureVersion: 2).arguments
    }
    let expected = ["review-preview", "--input", input.path, "--output", output.path] + fits.arguments
        + ["--fits-preview","structure","--preview-depth","16","--trim-coverage","full","--render-version","2"]
    #expect(try request(.structure, nil, trim: true) == expected)
    #expect(try request(.spcc, recipe) == ["spcc-preview","--recipe",recipe.path,"--output",output.path,"--full-resolution","1"])
    #expect(throws: ReviewRenderError.missingRecipe) { try request(.spectral, nil) }
    #expect(throws: ReviewRenderError.calibratedStructure) { try request(.structure, recipe) }
    #expect(throws: CocoaError.self) { try request(.spcc, recipe, trim: true) }
}

@Test func stagedImagesRequireTheHostProbeAndFITSRequiresItsOwnHeader() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("result.tiff")
    let probe = StagedOutputValidator(command: "review-preview", external: true) { url, external in
        url.standardizedFileURL.path == file.standardizedFileURL.path && external
    }
    #expect(probe.validate(file, directory: false) == .missing)
    try Data([1]).write(to: file)
    #expect(probe.validate(root, directory: true) == .valid)
    let fits = root.appendingPathComponent("master.fit")
    try Data([1]).write(to: fits)
    #expect(probe.validate(root, directory: true) == .invalid)
    try Data(("SIMPLE  =" + String(repeating: " ", count: 2871)).utf8).write(to: fits)
    #expect(probe.validate(root, directory: true) == .valid)
}
