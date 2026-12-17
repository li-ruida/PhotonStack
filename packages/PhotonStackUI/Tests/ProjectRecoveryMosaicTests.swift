import Darwin
import Foundation
import Testing
import PhotonStackAppCore
@testable import PhotonStackUI

private func withPanelBackup(_ test: (URL, PhotonStackProject, [[URL]], URL) throws -> Void) throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    var project = PhotonStackProject(name: "Panel evidence")
    var groups = [[URL]]()
    for panel in ["T1", "T2"] {
        let dir = root.appendingPathComponent(panel, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let frames = (1...3).map { dir.appendingPathComponent("Light \($0).fit") }
        for (index, source) in frames.enumerated() { try Data("\(panel) #\(index)".utf8).write(to: source) }
        let selection = try MosaicPanelFolder.discover(in: [dir])
        let folder = try #require(selection.first)
        #expect(folder.frames == frames)
        var asset = PhotonStackAsset(originalURL: frames[0], kind: .fits, role: .mosaic)
        asset.mosaicFolder = folder
        project.assets.append(asset)
        groups.append(frames)
    }
    // T1 frame 3 now exists only in the historical stitch. A different
    // frame is also present as an individual asset. Store one copy of each.
    let signature = "prior-panel-signature"
    let saved = try MosaicPanelFolder.encodeSelection(project.assets)
    project.editGraph.operations.append(EditOperation(kind: .mosaic, parameters: [
        "panelSources": saved, "panelSignature": signature,
        "panelIDs": project.assets.map { $0.id.uuidString }.joined(separator: ",")
    ]))
    project.assets[0].mosaicFolder?.frames.removeLast()
    project.addAssets(from: [groups[1][1]])
    let inventory = try ProjectRecovery(project, preview: nil)
    #expect(inventory.files.count == 6)
    let backup = try inventory.backup(project, to: root, includeOriginals: true)
    let moved = root.appendingPathComponent("moved", isDirectory: true)
    try fm.moveItem(at: backup, to: moved)
    let manifest = try JSONDecoder().decode(ProjectRecovery.Manifest.self,
        from: Data(contentsOf: moved.appendingPathComponent("sources.json")))
    #expect(manifest.panelFiles?.count == 6)
    #expect(manifest.digests.count == 6)
    #expect(try fm.contentsOfDirectory(atPath: moved.path).count == 7)
    try test(root, project, groups, moved)
}

@Test func recoveryMosaicIncludesHistoricalFramesAndReusesSeparateAssets() throws {
    try withPanelBackup { root, project, groups, backup in
        let fm = FileManager.default
        let inputs = groups.flatMap { $0 }
        let content = try inputs.map { try Data(contentsOf: $0) }
        for url in inputs { try fm.removeItem(at: url) }
        let match = try ProjectRecovery.propose(project, folder: backup)
        #expect(match.changes.count == 6)
        #expect(match.missing == 6)
        for (index, source) in inputs.enumerated() {
            let dest = try #require(match.changes[source])
            #expect(try Data(contentsOf: dest) == content[index])
            #expect(match.versions[dest] == FileVersionStamp(dest.path))
            #expect(dest.lastPathComponent == source.lastPathComponent)
        }
        let updated = match.updated
        #expect(updated.assets.map(\.id) == project.assets.map(\.id))
        for asset in project.assets {
            let relocated = try #require(updated.assets.first { $0.id == asset.id })
            #expect(relocated.originalURL == match.changes[asset.originalURL])
            #expect(relocated.mosaicFolder?.directory == asset.mosaicFolder?.directory)
            #expect(relocated.mosaicFolder?.frames == asset.mosaicFolder?.frames.compactMap { match.changes[$0] })
        }
        let record = updated.editGraph.operations[0].parameters
        #expect(record["panelSignature"] == project.editGraph.operations[0].parameters["panelSignature"])
        #expect(record["panelIDs"] == project.editGraph.operations[0].parameters["panelIDs"])
        let data = try #require(record["panelSources"])
        let selections = try MosaicPanelFolder.decodeSelection(data)
        for (index, group) in groups.enumerated() {
            let key = project.assets[index].id.uuidString
            #expect(selections[key]?.frames == group.compactMap { match.changes[$0] })
        }
        let second = root.appendingPathComponent("moved again", isDirectory: true)
        try fm.moveItem(at: backup, to: second)
        let repeated = try ProjectRecovery.propose(updated, folder: second)
        #expect(repeated.changes.count == 6)
        #expect(try ProjectRecovery(repeated.updated, preview: nil).files.allSatisfy { $0.size != nil })
    }
}

@Test func recoveryMosaicRejectsPartialSnapshotsAndSubstitutions() throws {
    try withPanelBackup { _, project, groups, backup in
        let fm = FileManager.default
        let offline = groups[0][1]
        try fm.removeItem(at: offline)
        let single = try ProjectRecovery.propose(project, folder: backup)
        #expect(single.changes.count == 1)
        #expect(single.updated.assets[0].originalURL == project.assets[0].originalURL)
        #expect(single.updated.assets[0].mosaicFolder?.frames[1] == single.changes[offline])
        let other = groups[0][2]
        try Data("different live generation".utf8).write(to: other)
        let mixed = try ProjectRecovery.propose(project, folder: backup)
        #expect(mixed.changes.isEmpty)
        #expect(mixed.updated == project)
        for url in groups.flatMap({ $0 }) where url != offline { try fm.removeItem(at: url) }
        let copy = try #require(single.changes[offline])
        try Data("different copy".utf8).write(to: copy)
        let damaged = try ProjectRecovery.propose(project, folder: backup)
        #expect(damaged.changes.isEmpty)
        #expect(damaged.updated == project)
        try fm.removeItem(at: copy)
        let incomplete = try ProjectRecovery.propose(project, folder: backup)
        #expect(incomplete.changes.isEmpty)
        #expect(incomplete.missing == 6)
        #expect(incomplete.updated == project)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_MOSAIC_ROOT"] != nil))
func recoveryMosaicRealLightFoldersFromIsolatedClones() throws {
    let fm = FileManager.default
    let source = try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_MOSAIC_ROOT"])
    let panels = try MosaicPanelFolder.discover(in: [URL(fileURLWithPath: source)])
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
    let clones = root.appendingPathComponent("clones", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: clones, withIntermediateDirectories: true)
    for (index, panel) in panels.enumerated() {
        let folder = clones.appendingPathComponent("panel-\(index)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        for frame in panel.frames {
            let copy = folder.appendingPathComponent(frame.lastPathComponent)
            // Only the clones go offline. Never move the requested inputs.
            guard clonefile(frame.path, copy.path, 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }
    let groups = try MosaicPanelFolder.discover(in: [clones])
    #expect(groups.map { $0.frames.count } == panels.map { $0.frames.count })
    var project = PhotonStackProject(name: "Mosaic recovery")
    for group in groups {
        let representative = try #require(group.frames.first)
        var asset = PhotonStackAsset(originalURL: representative, kind: .fits, role: .mosaic)
        asset.mosaicFolder = group
        project.assets.append(asset)
    }
    let inventory = try ProjectRecovery(project, preview: nil)
    let backup = try inventory.backup(project, to: root, includeOriginals: true)
    try fm.moveItem(at: clones, to: root.appendingPathComponent("disconnected"))
    let recovered = try ProjectRecovery.propose(project, folder: backup)
    let expected = Set(groups.flatMap(\.frames))
    let live = try ProjectRecovery(recovered.updated, preview: nil)
    #expect(expected.count > project.assets.count)
    #expect(recovered.missing == expected.count)
    #expect(Set(recovered.changes.keys) == expected)
    #expect(live.files.allSatisfy { $0.size != nil })
    #expect(live.files.count == expected.count)
    print("Mosaic recovery · panel frames \(groups.map { $0.frames.count }) · verified files \(live.files.count) · bytes \(live.files.compactMap(\.size).reduce(0,+))")
}
