import Foundation
import Testing
@testable import PhotonStackAppCore
@testable import PhotonStackUI

@Test func projectRecoveryForeignOriginalRequiresMatchingBytes() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("L 1.fit")
    try Data([2,3,4]).write(to: file)
    for path in [#"D:\lights\L 1.fit"#, #"\\NAS\share\L 1.fit"#] {
        let source = try #require(ProjectResourcePath.referenceURL(path))
        var project = PhotonStackProject()
        var light = PhotonStackAsset(originalURL: source, kind: .fits)
        light.recoverySHA256 = try CalibrationLibrary.fileDigest(file)
        project.assets = [light]
        project.editGraph.operations = [EditOperation(kind: .crop, parameters: ["input": path, "aspect": "3:2"])]
        let proposal = try ProjectRecovery.propose(project, folder: root)
        #expect(proposal.updated.assets.first?.originalURL == file)
        #expect(proposal.updated.editGraph.operations.first?.parameters["input"] == file.path)
        #expect(project.assets.first?.originalURL == source)
        try Data([5,6,7]).write(to: file)
        #expect(try ProjectRecovery.propose(project, folder: root).changes.isEmpty)
        try Data([2,3,4]).write(to: file)
    }
}
