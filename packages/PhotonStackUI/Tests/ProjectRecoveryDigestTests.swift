import Foundation
import PhotonStackAppCore
import Testing
@testable import PhotonStackUI

@Test func recoverySeparateFoldersKeepPendingDigestsAfterPackageReopen() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let missing = ["night-1", "night-2", "unmeasured"].map {
        root.appendingPathComponent($0).appendingPathComponent("Light.fit")
    }
    let files = ["A", "B", "wrong"].map {
        root.appendingPathComponent($0).appendingPathComponent("Light.fit")
    }
    for (index, file) in files.enumerated() {
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([UInt8(index)]).write(to: file)
    }
    var project = PhotonStackProject(name: "Moved nights")
    project.addAssets(from: missing)
    let frames = try missing.enumerated().map { i, old -> [String: Any] in
        var frame: [String: Any] = [
            "index": i, "input": old.path, "bytes": 1, "modifiedTicks": 0, "reference": i == 0,
            "usable": true, "selected": true, "recommendedKeep": true, "temporalAvailable": false,
            "sky": 20, "noise": 2, "noiseRatio": 1, "coverage": 1, "fwhm": 3, "eccentricity": 0.4,
            "starCount": 80, "starsMeasured": true, "matches": 50, "positiveFraction": 0, "negativeFraction": 0,
            "residualRms": 1, "rejectedLowSamples": 0, "rejectedHighSamples": 0, "stackComparedSamples": 0,
            "errorCode": "", "message": "", "reasons": [], "warnings": []
        ]
        if i < 2 { frame["sha256"] = try CalibrationLibrary.fileDigest(files[i]).uppercased() }
        return frame
    }
    let data = try JSONSerialization.data(withJSONObject: [
        "version": 1, "success": true, "analysisOnly": true, "inputCount": 3, "selectedCount": 3,
        "referenceIndex": 0, "recipe": "", "errorCode": "", "message": "", "master": "",
        "backgroundMaster": "", "developed": "", "rejectionLow": "", "rejectionHigh": "", "frames": frames
    ])
    let report = try JSONDecoder().decode(DeepSkyReport.self, from: data)
    try report.validate()
    project.deepSkySettings = DeepSkySettings()
    project.deepSkySettings?.lastReport = report
    // Historical projects have no per-asset recovery digest.
    let oldData = try JSONEncoder().encode(project)
    #expect(!String(decoding: oldData, as: UTF8.self).contains("recoverySHA256"))
    let old = try JSONDecoder().decode(PhotonStackProject.self, from: oldData)
    let first = try ProjectRecovery.propose(old, folder: files[0].deletingLastPathComponent())
    #expect(first.changes == [missing[0]: files[0]])
    #expect(first.updated.deepSkySettings?.lastReport == nil)
    let package = root.appendingPathComponent("nights.photonstack", isDirectory: true)
    try await ProjectRepository().save(first.updated, to: package)
    let reopened = try await ProjectRepository().load(from: package)
    #expect(reopened.deepSkySettings?.lastReport == nil)
    #expect(reopened.assets[1].recoverySHA256 == (try CalibrationLibrary.fileDigest(files[1])))
    #expect(reopened.assets[2].recoverySHA256 == nil)
    let wrong = try ProjectRecovery.propose(reopened, folder: files[2].deletingLastPathComponent())
    #expect(wrong.changes.isEmpty)
    let second = try ProjectRecovery.propose(reopened, folder: files[1].deletingLastPathComponent())
    #expect(second.changes == [missing[1]: files[1]])
    #expect(second.updated.assets.map(\.originalURL) == [files[0], files[1], missing[2]])
    #expect(second.updated.assets.map(\.id) == project.assets.map(\.id))

    var refreshed = reopened
    refreshed.deepSkySettings?.lastReport = report
    refreshed.deepSkySettings?.lastReport?.frames[1].sha256 = nil
    let withoutProof = try ProjectRecovery.propose(refreshed, folder: files[1].deletingLastPathComponent())
    #expect(withoutProof.changes.isEmpty)

    var manual = reopened
    let changed = manual.relinkAsset(manual.assets[1].id, to: files[2])
    #expect(changed)
    #expect(manual.assets[1].recoverySHA256 == nil)
    try fm.removeItem(at: files[2])
    let stale = try ProjectRecovery.propose(manual, folder: files[1].deletingLastPathComponent())
    #expect(stale.changes.isEmpty)
}
