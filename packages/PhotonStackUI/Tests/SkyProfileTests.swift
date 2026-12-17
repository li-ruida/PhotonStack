import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import Testing
@testable import PhotonStackUI

@Test(arguments: SkyFinishing.allCases)
func neutralFinishingPresetsHaveReplayableProtectedCurves(_ preset: SkyFinishing) throws {
    let adjustment = preset.neutralAdjustment
    #expect(adjustment.kind == .localContrast)
    let tone = try #require(ContinuumToneSettings(operationParameters: adjustment.parameters))
    #expect(tone.isValid)
    #expect(tone.starChroma >= 0.9)
}

@Test
func milkyWayDustUsesOneProtectedContrastPassWithoutLiftingTheSky() throws {
    let steps = SkyFinishing.wide.operations
    try #require(steps.count == 1)
    #expect(steps[0].kind == .localContrast)
    #expect(steps[0].parameters == SkyFinishing.wide.neutralAdjustment.parameters)
    let tone = try #require(ContinuumToneSettings(operationParameters: steps[0].parameters))
    #expect(tone.curvePoints == "0:0,1:1")
    #expect(tone.starChroma == 1)
    #expect(tone.amount > 0 && tone.fineRadius < tone.radius)

    // A saved operation must still carry its own curve and star treatment.
    let previous = ["mode": "continuum-v1", "amount": "0.27", "fineRadius": "4", "radius": "24",
                    "starChroma": "0.9", "points": "0:0,0.055:0.055,0.095:0.10,0.145:0.165,0.23:0.294,0.4:0.50,0.62:0.71,0.81:0.85,1:1"]
    let saved = try WorkflowStep.capture(EditOperation(kind: .localContrast, parameters: previous))
    #expect(ContinuumToneSettings(operationParameters: saved.parameters)?.operationParameters == previous)
}

@Test
func deepSkyProfileLimitsSkyContrastToWideField() throws {
    let wide = SkyProfile.wideField.values
    #expect(wide["develop.star-wing-recovery"] == "on")
    #expect(wide["develop.star-restoration"] == "0.8")
    let strength = try #require(wide["develop.sky-contrast"].flatMap(Double.init))
    #expect(strength > 0 && strength <= 1)
    for profile in [SkyProfile.galaxy, .nebula] {
        #expect(profile.values["develop.star-wing-recovery"] == "off")
        #expect(profile.values["develop.sky-contrast"] == "0")
        #expect(Set(profile.values.keys) == Set(wide.keys))
    }
}

@Test(.enabled(if: ["PHOTONSTACK_TEST_CLI", "PHOTONSTACK_TEST_WIDE_MASTER", "PHOTONSTACK_TEST_WIDE_TIFF"]
    .allSatisfy { ProcessInfo.processInfo.environment[$0] != nil })) @MainActor
func wideFieldProfileDevelopsMasterWithoutFinishing() async throws {
    let env = ProcessInfo.processInfo.environment
    let service = CLIProcessingService(executableURL: URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_CLI"])))
    let master = try #require(env["PHOTONSTACK_TEST_WIDE_MASTER"])
    let expected = try #require(env["PHOTONSTACK_TEST_WIDE_TIFF"])
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Milky Way \(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let model = PhotonStackWorkspaceModel(project: PhotonStackProject(name: "Milky Way"), language: .english,
        autosaveEnabled: false, processingService: service, previewDirectory: dir)
    await model.loadDeepSkySchema()
    let schema = try #require(model.deepSkySchema)
    model.applySkyProfile(.wideField)
    #expect(model.deepSkySettings.effectiveValue("develop.enabled", schema: schema) == "off")
    model.setDeepSkyValue("on", for: "develop.enabled")
    let recipe = dir.appendingPathComponent("profile.txt")
    try model.deepSkyRecipeText().write(to: recipe, atomically: true, encoding: .utf8)
    let output = dir.appendingPathComponent("result")
    _ = try await service.runCLI(arguments: ["deep-sky", "--from-master", master, "--recipe", recipe.path,
                                              "--output-dir", output.path])
    let developed = output.appendingPathComponent("developed.tiff")
    #expect(FileManager.default.contentsEqual(atPath: developed.path, andPath: expected))
}
