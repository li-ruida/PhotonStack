import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

@Test @MainActor
func deepSkyDisplayCachePreservesLiveRecipeValidation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("DeepSkyDisplayCache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appendingPathComponent("first.fits")
    let second = root.appendingPathComponent("second.fits")
    let alias = root.appendingPathComponent("light.fits")
    try Data([1]).write(to: first)
    try Data([2]).write(to: second)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
    let fields = ["selection.apply", "selection.overrides", "develop.saturation", "calibration.darks"].map { key in
        ["key": key, "label": key, "chineseLabel": key, "group": String(key.split(separator: ".")[0]),
         "type": "text", "defaultValue": key == "selection.apply" ? "on" : "", "minimum": 0,
         "maximum": 1, "choices": []] as [String: Any]
    }
    let schema = try JSONSerialization.data(withJSONObject: ["version": 1, "fields": fields])
    try schema.write(to: root.appendingPathComponent("schema.json"))
    let engine = root.appendingPathComponent("schema-engine")
    try "#!/bin/sh\ncat \"$PWD/schema.json\"\n".write(to: engine, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
    let asset = PhotonStackAsset(originalURL: alias, kind: .fits)
    let model = PhotonStackWorkspaceModel(project: PhotonStackProject(assets: [asset]), autosaveEnabled: false,
        processingService: CLIProcessingService(executableURL: engine), previewDirectory: root)
    // A display request before the asynchronous schema arrives must not poison it.
    #expect(model.displayedDeepSkyRecipe() == nil)
    await model.loadDeepSkySchema()
    let original = try #require(model.displayedDeepSkyRecipe())
    #expect(original.contains(PhotonStackProject.assetIdentityPath(for: first)))

    try FileManager.default.removeItem(at: alias)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
    model.setBatchMaxConcurrentTasks(2) // Updates the project, but not the deep-sky inputs/settings.
    #expect(model.displayedDeepSkyRecipe() == original)
    // Rendering may reuse its snapshot; starting processing must see the live target.
    let fresh = try model.deepSkyRecipeText()
    #expect(fresh != original)
    #expect(fresh.contains(PhotonStackProject.assetIdentityPath(for: second)))

    model.setDeepSkyValue("0.7", for: "develop.saturation")
    let edited = try #require(model.displayedDeepSkyRecipe())
    #expect(edited.contains("develop.saturation \"0.7\""))
    #expect(edited.contains(PhotonStackProject.assetIdentityPath(for: second)))
    model.setDeepSkyOverride("reject", path: alias.path)
    #expect(model.displayedDeepSkyRecipe()?.contains("selection.overrides \"reject\"") == true)
    #expect(model.displayedDeepSkySettings.overrides == model.deepSkySettings.overrides)
    model.setRole(.dark, for: asset)
    #expect(model.displayedDeepSkyRecipe()?.contains("\ninput ") == false)
    #expect(model.displayedDeepSkySettings.values["calibration.darks"]?.contains(second.lastPathComponent) == true)
}

@Test func deepSkyRecipeMatchSeparatesFinishingFromSelectionChanges() {
    let base = "PHOTONSTACK_DEEP_SKY_RECIPE 1\nselection.apply \"on\"\nselection.overrides \"auto,auto\"\ndevelop.saturation \"0.6\"\ninput \"/a.fits\"\ninput \"/b.fits\"\n"
    let finish = DeepSkyRecipeMatch(current: base.replacingOccurrences(of: "0.6", with: "0.8"), previous: base)
    #expect(finish.analysis && finish.stack && !finish.result)
    let override = DeepSkyRecipeMatch(current: base.replacingOccurrences(of: "auto,auto", with: "reject,auto"), previous: base)
    #expect(override.analysis && !override.stack && !override.result)
    let inputs = DeepSkyRecipeMatch(current: base.replacingOccurrences(of: "/a.fits", with: "/c.fits"), previous: base)
    #expect(!inputs.analysis && !inputs.stack && !inputs.result)
}
