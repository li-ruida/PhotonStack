import Foundation
import Testing
@testable import PhotonStackProcessing

@Test func cachedMosaicMasterRequiresAnIntactProductAndFrameGeneration() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source.fits")
    let output = root.appendingPathComponent("key.fits")
    var image = Data("SIMPLE  = ".utf8)
    image.append(Data(repeating: 32, count: 2880 - image.count))
    try image.write(to: source)
    try image.write(to: output)
    let inputs = [source]
    let plan = MosaicPanelProcessor(frames: inputs, root: root, key: "key",
                                    fingerprint: MosaicPanelProcessor.sourceKey(inputs))
    #expect(try await plan.cachedMaster() == nil)
    try CachedImage.digest(output).write(to: output.appendingPathExtension("sha256"), atomically: true, encoding: .utf8)
    #expect(try await plan.cachedMaster() == output)
    var corrupt = image
    corrupt[1000] ^= 1
    try corrupt.write(to: output)
    #expect(try await plan.cachedMaster() == nil)
    try image.write(to: output)
    try corrupt.write(to: source, options: .atomic)
    await #expect(throws: (any Error).self) { _ = try await plan.cachedMaster() }
}
