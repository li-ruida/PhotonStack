import Foundation
import Testing
@testable import PhotonStackAppCore

@Test func appearanceSettingsDecodeLegacyAndUnknownValues() throws {
    for json in ["{}", #"{"appearance":"future-mode","canvasBackground":"future-background","stackWorkerCount":3}"#] {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
        #expect(settings.appearance == .darkroom)
        #expect(settings.canvasBackground == .nearBlack)
    }
    let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"language":"en","promptToSaveOnExit":true,"stackWorkerCount":3}"#.utf8))
    #expect(old.promptToSaveOnExit)
    #expect(old.stackWorkerCount == 3)
    #expect(old.appearance == .darkroom)
}

@Test func appearanceSettingsRepositoryRoundTripPreservesOtherPreferences() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AppearanceSettings-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let repository = AppSettingsRepository(settingsURL: directory.appendingPathComponent("settings.json"))
    for appearance in PhotonStackAppearance.allCases {
        for background in PhotonStackCanvasBackground.allCases {
            let settings = AppSettings(autosaveEnabled: false, promptToSaveOnExit: true,
                                       appearance: appearance, canvasBackground: background,
                                       language: .english, analysisWorkerCount: 3, computeBackend: .cpu)
            try await repository.save(settings)
            #expect(try await repository.load() == settings)
        }
    }
}
