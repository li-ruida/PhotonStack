import AppKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

@Test @MainActor func nativeMaskExportCopiesWeightsAndProtectsInputs() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("PhotonStack蒙版-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let original = root.appendingPathComponent("input.png")
    let mask = root.appendingPathComponent("weights.png")
    let output = root.appendingPathComponent("export.png")
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 32,
        bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    let bytes = try #require(bitmap.bitmapData)
    for y in 0..<32 {
        for x in 0..<48 {
            let p = bytes.advanced(by: y * bitmap.bytesPerRow + x * 3)
            p[0] = 130
            p[1] = UInt8(y * 8)
            p[2] = UInt8(x * 5)
        }
    }
    let data = try #require(bitmap.representation(using: .png, properties: [:]))
    try data.write(to: original)
    try data.write(to: mask)
    var project = PhotonStackProject(name: "Mask export")
    let image = ProcessingArtifact(kind: .mask, name: "Paint", outputURLs: [mask])
    let layer = ProcessingLayer(name: "Base", kind: .baseImage, inputURL: original, maskArtifactID: image.id,
                                parameters: ["maskDensity": "0.3", "maskInverted": "true", "maskFeatherFraction": "0.01"])
    project.appendArtifact(image)
    project.appendLayer(layer)
    let service = CLIProcessingService(executableURL: URL(fileURLWithPath: "/usr/bin/false"))
    let model = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false, processingService: service,
                                         previewDirectory: root.appendingPathComponent("cache"))
    await model.exportLayerMask(layer.id) { _ in nil }
    #expect(!fm.fileExists(atPath: output.path))
    await model.exportLayerMask(layer.id) { format in
        #expect(format == .png)
        return output
    }
    #expect(model.errorMessage == nil)
    #expect(try Data(contentsOf: output) == data)
    try Data([1, 2, 3]).write(to: output)
    await model.exportLayerMask(layer.id) { _ in output }
    #expect(model.errorMessage != nil)
    #expect(try Data(contentsOf: output) == Data([1, 2, 3]))
    await model.exportLayerMask(layer.id) { _ in original }
    #expect(model.errorMessage != nil)
    #expect(try Data(contentsOf: original) == data)
    #expect(try Data(contentsOf: mask) == data)
    #expect(model.project.layers == project.layers)
    try fm.removeItem(at: output)
    await model.exportLayerMask(layer.id) { _ in
        try? Data([4, 5, 6]).write(to: mask)
        return output
    }
    #expect(model.errorMessage != nil)
    #expect(!fm.fileExists(atPath: output.path))
    #expect(try !fm.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".photonstack-mask-") })
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"] != nil))
@MainActor func nativeMaskExportRegeneratesPaintedStarsWithoutPreviewCache() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("Mask-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let cache = root.appendingPathComponent("previews")
    let cli = try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_CLI"])
    let service = CLIProcessingService(executableURL: URL(fileURLWithPath: cli), workingDirectoryURL: root)
    let original = root.appendingPathComponent("stars.png")
    let preview = root.appendingPathComponent("proxy.png")
    let reference = root.appendingPathComponent("expected.tiff")
    let painted = root.appendingPathComponent("expected.png")
    let output = root.appendingPathComponent("mask.png")
    for (path, size) in [(original, 96), (preview, 48)] {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try #require(bitmap.bitmapData)
        memset(bytes, 0, size * bitmap.bytesPerRow)
        memset(bytes.advanced(by: (size / 2) * (bitmap.bytesPerRow + 3)), 255, 3)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: path)
    }
    let strokes = [MaskBrushStroke(mode: .reveal, points: [.init(x: 0.25, y: 0.25)], diameterFraction: 0.2)]
    var project = PhotonStackProject(name: "Export star brush")
    let artifact = ProcessingArtifact(kind: .mask, name: "Stars", operationKind: .starMask, outputURLs: [preview],
        parameters: ["radius": "2", "largeRadius": "5", "brushStrokes": try LayerRenderer.encodeMaskBrushStrokes(strokes)])
    let layer = ProcessingLayer(name: "Image", kind: .baseImage, inputURL: original, maskArtifactID: artifact.id)
    project.appendArtifact(artifact)
    project.appendLayer(layer)
    let model = PhotonStackWorkspaceModel(project: project, autosaveEnabled: false,
                                         processingService: service, previewDirectory: cache)
    #expect(!fm.fileExists(atPath: cache.path))
    await model.exportLayerMask(layer.id) { format in
        #expect(format == .png)
        return output
    }
    try #require(model.errorMessage == nil)
    _ = try await service.createStarMask(input: original, output: reference, radius: 4, largeRadius: 10, minPeak: 0.02)
    try LayerRenderer.renderMaskBrushStrokes(strokes, input: reference, output: painted)
    #expect(try Data(contentsOf: output) == Data(contentsOf: painted))
    #expect(model.imagePixelSize(at: output)?.width == 96)
}
