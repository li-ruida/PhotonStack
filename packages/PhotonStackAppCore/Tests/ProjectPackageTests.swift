import Foundation
import Testing
import SQLite3
@testable import PhotonStackAppCore

private func fixture() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

@Test func packageMigratesWithoutTouchingLegacyAndKeepsHistoryAcrossMoves() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let repository = ProjectRepository()
    let legacy = root.appendingPathComponent("old")
    let folder = root.appendingPathComponent("new.photonstack", isDirectory: true)
    let source = root.appendingPathComponent("light.fit")
    let master = root.appendingPathComponent("stack-linear.fits")
    let preview = root.appendingPathComponent("developed.tiff")
    try Data([1]).write(to: source)
    try Data([2,3,4]).write(to: master)
    try Data([5,6,7]).write(to: preview)
    var project = PhotonStackProject(name: "First")
    project.addAssets(from: [source])
    project.artifacts = [ProcessingArtifact(kind: .stackMaster, name: "Stack", outputURLs: [master,preview])]
    project.editGraph.operations = [EditOperation(kind: .stack, parameters: ["output": preview.path])]
    project.workspaceState = ProjectWorkspaceState(previewURL: preview)
    try await repository.save(project, to: legacy)
    let original = try Data(contentsOf: legacy.appendingPathComponent("project.json"))
    let imported = try await repository.load(from: legacy)
    try await repository.save(imported, to: folder)
    project.name = "Second"
    try await repository.autosave(project, to: folder)
    try await repository.autosave(project, to: folder)
    let history = try await repository.history(in: folder)
    #expect(history.count == 2)
    #expect(history.first?.automatic == true)
    #expect(try Data(contentsOf: legacy.appendingPathComponent("project.json")) == original)
    try FileManager.default.removeItem(at: master)
    try FileManager.default.removeItem(at: preview)
    let moved = root.appendingPathComponent("renamed.photonstack")
    try FileManager.default.moveItem(at: folder, to: moved)
    let restored = try await ProjectRepository().load(from: moved)
    #expect(restored.name == "Second")
    #expect(restored.assets.first?.originalURL == source)
    let saved = try #require(restored.artifacts.first?.outputURLs.first)
    #expect(saved.path.contains("renamed.photonstack/Products/"))
    #expect(try Data(contentsOf: saved) == Data([2,3,4]))
    #expect(restored.workspaceState?.previewURL?.path == restored.editGraph.operations.first?.parameters["output"])
    let prior = try await repository.load(from: moved, revision: history.last?.id)
    #expect(prior.name == "First")
    try await repository.save(restored, to: moved)
    #expect(try await repository.history(in: moved).count == 3)
    try Data([99]).write(to: saved)
    await #expect(throws: (any Error).self) { try await repository.load(from: moved) }
}

@Test func journalRejectsFailedWritesAndSupportsExplicitRecovery() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("recover.photonstack")
    let repository = ProjectRepository()
    var project = PhotonStackProject(name: "Stable")
    try await repository.save(project, to: folder)
    let prior = try #require(try await repository.history(in: folder).first)
    await #expect(throws: (any Error).self) { try await repository.save(PhotonStackProject(), to: folder) }
    let limited = ProjectRepository(maximumDocumentBytes: 16)
    await #expect(throws: (any Error).self) { try await limited.save(project, to: folder) }
    project.name = "Latest"
    try await repository.save(project, to: folder)
    var db: OpaquePointer?
    let url = folder.appendingPathComponent(ProjectRepository.databaseName)
    try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    try #require(sqlite3_exec(db, "BEGIN IMMEDIATE; DELETE FROM revisions; ROLLBACK;", nil, nil, nil) == SQLITE_OK)
    #expect(try await repository.load(from: folder).name == "Latest")
    try #require(sqlite3_exec(db, "UPDATE revisions SET document=zeroblob(4) WHERE id=(SELECT max(id) FROM revisions)", nil, nil, nil) == SQLITE_OK)
    await #expect(throws: (any Error).self) { try await repository.load(from: folder) }
    let recovered = try await repository.load(from: folder, revision: prior.id)
    #expect(recovered.name == "Stable")
}

@Test(arguments: ["missing", "replaced", "regrouped"])
func packageAutosaveRejectsDamagedProducts(_ damage: String) async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("archive.photonstack")
    let master = root.appendingPathComponent("master.fits")
    let preview = root.appendingPathComponent("developed.tiff")
    try Data([1, 2, 3]).write(to: master)
    try Data([4]).write(to: preview)
    var project = PhotonStackProject(name: "Original")
    project.artifacts = [ProcessingArtifact(kind: .stackMaster, name: "Stack", outputURLs: [master, preview])]
    let repository = ProjectRepository()
    try await repository.save(project, to: folder)
    var reopened = try await repository.load(from: folder)
    let archived = try #require(reopened.artifacts.first?.outputURLs.first)
    if damage == "missing" {
        try FileManager.default.removeItem(at: archived)
    } else {
        try Data([7, 8, 9]).write(to: archived, options: .atomic)
    }
    if damage == "regrouped" {
        // A new sibling forces the old master to be copied alongside it.
        try Data([5]).write(to: preview)
        reopened = project
    }
    reopened.name = "Updated"
    await #expect(throws: (any Error).self) { try await repository.autosave(reopened, to: folder) }
    #expect(try await repository.history(in: folder).count == 1)
}

@Test func packageVerifiesLegacyProductsAndRebuildsMissingCopyFromSource() async throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = root.appendingPathComponent("archive.photonstack")
    let master = root.appendingPathComponent("master.fits")
    try Data([1, 2, 3]).write(to: master)
    var project = PhotonStackProject(name: "Original")
    project.artifacts = [ProcessingArtifact(kind: .stackMaster, name: "Stack", outputURLs: [master])]
    let repository = ProjectRepository()
    try await repository.save(project, to: folder)
    let reopened = try await repository.load(from: folder)
    let archived = try #require(reopened.artifacts.first?.outputURLs.first)
    let firstFolder = archived.deletingLastPathComponent().lastPathComponent
    let legacy = """
    {"project":{"id":"\(project.id)"},"products":{"\(archived.path)":{
    "folder":"\(firstFolder)","generation":"legacy",
    "digest":"039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81"}}}
    """
    let index = try JSONDecoder().decode(ProjectPackage.Index.self, from: Data(legacy.utf8))
    let verified = try ProjectPackage.archive(reopened, in: folder, previous: index)
    let product = try #require(verified.products[archived.path])
    #expect(product.archiveGeneration != nil)
    #expect(product.folder.uuidString == firstFolder)
    try FileManager.default.removeItem(at: archived)
    try await repository.autosave(project, to: folder)
    let repaired = try await repository.load(from: folder)
    let copy = try #require(repaired.artifacts.first?.outputURLs.first)
    #expect(copy != archived)
    #expect(try Data(contentsOf: copy) == Data([1, 2, 3]))
}
