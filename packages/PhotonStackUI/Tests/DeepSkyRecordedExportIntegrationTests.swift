import AppKit
import Foundation
import ImageIO
import PhotonStackAppCore
import Testing
@testable import PhotonStackProcessing
@testable import PhotonStackUI

private func recordedExportTIFF(_ url: URL) throws {
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 24,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 32 * 4, bitsPerPixel: 32))
    let pixels = try #require(bitmap.bitmapData)
    for i in 0..<(32 * 24) {
        pixels[i * 4] = UInt8(i % 251); pixels[i * 4 + 1] = 70
        pixels[i * 4 + 2] = 120; pixels[i * 4 + 3] = 255
    }
    try #require(bitmap.representation(using: .tiff, properties: [:])).write(to: url)
}

/// The stub only converts an already verified image. Any deep-sky launch is
/// recorded and fails, so success proves export did not silently restack.
@Test(arguments: ["unchanged", "source", "output", "report", "recipe"]) @MainActor
func deepSkyRecordedExportUsesHistoricalEngineWithoutRestacking(change: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonStackHistoricalExport-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let light = root.appendingPathComponent("light.tiff"), developed = root.appendingPathComponent("developed.tiff")
    let engine = root.appendingPathComponent("engine"), reportURL = root.appendingPathComponent("app-report.json")
    let log = root.appendingPathComponent("commands.txt")
    try recordedExportTIFF(light); try recordedExportTIFF(developed)
    let script = """
    #!/bin/sh
    printf '%s\\n' "$1" >> "$PWD/commands.txt"
    if [ "$1" != "convert" ]; then echo 'Unexpected deep-sky rebuild' >&2; exit 73; fi
    shift
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "--input" ]; then input="$2"; shift; fi
      if [ "$1" = "--output" ]; then output="$2"; shift; fi
      shift
    done
    /bin/cp "$input" "$output" || exit 74
    printf '{"type":"complete","command":"convert"}\\n'
    """
    try script.write(to: engine, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
    let recipe = "PHOTONSTACK_DEEP_SKY_RECIPE 1\ninput \"\(light.path)\"\n"
    var prepared = try await DeepSkyResultReuse.prepare(recipe: recipe, paths: [light.path], buildIdentity: "historical-build", engine: engine)
    prepared.computeBackend = .cpu
    let report = try JSONDecoder().decode(DeepSkyReport.self, from: JSONSerialization.data(withJSONObject: [
        "version": 1, "success": true, "analysisOnly": false, "inputCount": 0, "selectedCount": 0, "referenceIndex": 0,
        "recipe": recipe, "errorCode": "", "message": "", "master": "", "backgroundMaster": "", "developed": developed.path,
        "rejectionLow": "", "rejectionHigh": "", "frames": []
    ]))
    try JSONEncoder().encode(report).write(to: reportURL)
    try await DeepSkyResultReuse.publish(prepared, report: report, reportURL: reportURL)
    // A newly installed engine, app build and preferred backend differ from
    // the historical run. This must not change the image the user exports.
    try (script + "\n# upgraded engine\n").write(to: engine, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
    let service = CLIProcessingService(executableURL: engine)
    #expect(try await service.reusableDeepSkyResult(reportURL: reportURL, recipe: recipe, output: developed,
        buildIdentity: "current-build", computeBackend: .metal) == nil)
    if let altered = ["source": light, "output": developed, "report": reportURL][change] {
        var bytes = try Data(contentsOf: altered); bytes[bytes.count - 1] ^= 1
        try bytes.write(to: altered)
    }
    let requestedRecipe = change == "recipe" ? recipe + "develop.saturation \"0.9\"\n" : recipe
    var project = PhotonStackProject(name: "Historical completed result")
    project.addAssets(from: [light])
    let operation = EditOperation(kind: .stack, parameters: ["mode": "deepSkyRecipe", "recipe": requestedRecipe,
        "report": reportURL.path, "input": light.path, "output": developed.path])
    project.editGraph = EditGraph(operations: [operation])
    project.workspaceState = ProjectWorkspaceState(selectedAssetID: project.assets.first?.id,
        previewURL: developed, previewOperationID: operation.id, canvasMode: .sourcePreview)
    let model = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false, computeBackend: .metal,
        processingService: service, previewDirectory: root.appendingPathComponent("previews"), cacheBuildIdentity: "current-build")
    let export = root.appendingPathComponent("export.tiff")
    await model.exportCurrentImage(to: export)
    let commands = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    if change == "unchanged" {
        #expect(model.errorMessage == nil)
        #expect(commands == ["convert"])
        #expect(try Data(contentsOf: export) == Data(contentsOf: developed))
        let source = try #require(CGImageSourceCreateWithURL(export as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 32 && image.height == 24)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("export.tiff.photonstack.json").path))
    } else {
        #expect(commands == ["deep-sky"])
        #expect(model.errorMessage != nil)
        #expect(!FileManager.default.fileExists(atPath: export.path))
    }
    #expect(model.project.editGraph == project.editGraph)
}
