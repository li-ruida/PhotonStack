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
