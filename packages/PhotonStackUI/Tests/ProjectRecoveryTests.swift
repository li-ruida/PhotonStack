import Foundation
import Testing
import PhotonStackAppCore
import PhotonStackProcessing
@testable import PhotonStackUI

@Test func recoveryBackupMatchesContentRejectsSubstitutionsAndSurvivesMoving() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let input = (1...3).map { root.appendingPathComponent("light \($0).fits") }
    for (n, url) in input.enumerated() { try Data([UInt8(n)]).write(to: url) }
    var project = PhotonStackProject(name: "Offline session")
    project.addAssets(from: input)
    let display = root.appendingPathComponent("result.tiff")
    try Data([20]).write(to: display)
    let inventory = try ProjectRecovery(project, preview: display)
    let backup = try inventory.backup(project, to: root, includeOriginals: true)
    let relocated = root.appendingPathComponent("moved", isDirectory: true)
    try fm.moveItem(at: backup, to: relocated)
    for file in input { try fm.removeItem(at: file) }
    let offline = try ProjectRecovery(project, preview: display)
    #expect(offline.files.filter { $0.purpose == .rebuild && $0.size == nil }.count == 3)
    #expect(offline.files.first { $0.purpose == .display }?.size == 1)
    let match = try ProjectRecovery.propose(project, folder: relocated)
    #expect(match.changes.count == 3)
    let revised = try #require(match.changes[input[1]])
    try Data([99]).write(to: revised)
    let partial = try ProjectRecovery.propose(project, folder: relocated)
    #expect(partial.changes.count == 2 && partial.changes[input[1]] == nil)
    #expect(partial.updated.assets[1].originalURL == input[1])
    #expect(throws: (any Error).self) { try ProjectRecovery.propose(PhotonStackProject(), folder: relocated) }
}

@Test(.enabled(if: ["PHOTONSTACK_TEST_CLI", "PHOTONSTACK_TEST_SPCC_INPUT", "PHOTONSTACK_TEST_SPCC_SOURCE"]
    .allSatisfy { ProcessInfo.processInfo.environment[$0] != nil }))
func recoveryPortableSpectralEvidenceIsVerifiedWithOriginalOffline() async throws {
    let env = ProcessInfo.processInfo.environment, fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let src = root.appendingPathComponent("original solved.fits")
    let input = URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_SPCC_INPUT"]))
    try fm.copyItem(at: URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_SPCC_SOURCE"])), to: src)
    let service = CLIProcessingService(executableURL: URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_CLI"])))
    let result = root.appendingPathComponent("calibration")
    _ = try await service.runCLI(arguments: ["spcc", "--input", src.path,
        "--profile", input.appendingPathComponent("profile.txt").path, "--catalog", input.appendingPathComponent("catalog.txt").path,
        "--output-dir", result.path])
    let original = result.appendingPathComponent("calibrated.fits")
    let bytes = try Data(contentsOf: original)
    var project = PhotonStackProject(name: "Portable")
    project.addAssets(from: [original])
    let audit = try ProjectRecovery(project, preview: original)
    let backup = try audit.backup(project, to: root, includeOriginals: false)
    let recipe = try Data(contentsOf: result.appendingPathComponent("recipe.txt"))
    try fm.removeItem(at: result)
    try fm.removeItem(at: src)
    let match = try ProjectRecovery.propose(project, folder: backup)
    let product = try #require(match.changes[original])
    let folder = product.deletingLastPathComponent()
    let savedRecipe = folder.appendingPathComponent("recipe.txt")
    #expect(try Data(contentsOf: savedRecipe) == recipe)
    #expect(try ProjectRecovery(match.updated, preview: product).files.allSatisfy { $0.size != nil })
    func export(_ name: String) async throws -> URL {
        let output = root.appendingPathComponent(name)
        _ = try await service.runCLI(arguments: ["spcc-export", "--recipe", savedRecipe.path, "--output", output.path])
        return output
    }
    let output = try await export("copy.fits")
    #expect(try Data(contentsOf: output) == bytes)
    try fm.removeItem(at: savedRecipe)
    #expect(try ProjectRecovery.propose(project, folder: backup).changes.isEmpty)
    try recipe.write(to: savedRecipe)
    #expect(try ProjectRecovery.propose(project, folder: backup).changes.count == 1)
    try Data([1]).write(to: folder.appendingPathComponent("source-master.fits"))
    #expect(try ProjectRecovery.propose(project, folder: backup).changes.isEmpty)
    await #expect(throws: (any Error).self) { try await export("bad.fits") }
    #expect(!fm.fileExists(atPath: root.appendingPathComponent("bad.fits").path))
    let catalog = folder.appendingPathComponent("catalog.txt")
    try fm.removeItem(at: catalog)
    let broken = try ProjectRecovery(match.updated, preview: product)
    #expect(broken.files.contains { $0.url.path == catalog.standardizedFileURL.path && $0.size == nil })
}
