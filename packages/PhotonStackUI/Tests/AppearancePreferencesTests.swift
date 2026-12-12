import Foundation
import Testing
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
@testable import PhotonStackUI
#if os(macOS)
import AppKit
#endif

@Test(arguments: [true, false]) @MainActor
func appearanceLoadMergesChangesMadeDuringLoad(changeAppearance: Bool) async {
    let store = SuspendedAppearanceSettingsStore(settings: AppSettings(
        autosaveEnabled: false, appearance: .light, canvasBackground: .darkGray,
        language: .english, stackWorkerCount: 3, computeBackend: .cpu))
    let model = PhotonStackWorkspaceModel(processingService: UnavailableProcessingService(), settingsRepository: store)
    let project = model.project
    let load = Task { await model.loadUserSettings() }
    await store.waitForLoad()
    if changeAppearance { model.setAppearance(.system) }
    else { model.setCanvasBackground(.middleGray) }
    await store.finishLoad()
    await load.value
    await model.waitForPendingUserSettingsPersistence()

    #expect(model.appearance == (changeAppearance ? .system : .light))
    #expect(model.canvasBackground == (changeAppearance ? .darkGray : .middleGray))
    #expect(model.applicationCommandSnapshot.appearance == model.appearance)
    #expect(model.applicationCommandSnapshot.canvasBackground == model.canvasBackground)
    #expect(model.project == project)
    #expect(!model.hasUnsavedChanges)
    let saved = await store.currentSettings()
    #expect(saved.appearance == model.appearance)
    #expect(saved.canvasBackground == model.canvasBackground)
    #expect(saved.stackWorkerCount == 3)
    #expect(saved.computeBackend == .cpu)
    #expect(saved.language == .english)
    #expect(!saved.autosaveEnabled)
}

@Test(arguments: [true, false], [true, false]) @MainActor
func appearanceLoadPreservesRoundTripSelection(changeAppearance: Bool, changeBeforeLoad: Bool) async {
    let store = SuspendedAppearanceSettingsStore(settings: AppSettings(
        autosaveEnabled: false, appearance: .light, canvasBackground: .darkGray,
        language: .english, stackWorkerCount: 3, computeBackend: .cpu))
    let model = PhotonStackWorkspaceModel(processingService: UnavailableProcessingService(), settingsRepository: store)
    let project = model.project
    func chooseInitialValueAgain() {
        if changeAppearance {
            model.setAppearance(.system)
            model.setAppearance(.darkroom)
        } else {
            model.setCanvasBackground(.middleGray)
            model.setCanvasBackground(.nearBlack)
        }
    }
    if changeBeforeLoad { chooseInitialValueAgain() }
    let load = Task { await model.loadUserSettings() }
    await store.waitForLoad()
    if !changeBeforeLoad { chooseInitialValueAgain() }
    await store.finishLoad()
    await load.value
    await model.waitForPendingUserSettingsPersistence()

    #expect(model.appearance == (changeAppearance ? .darkroom : .light))
    #expect(model.canvasBackground == (changeAppearance ? .darkGray : .nearBlack))
    #expect(model.project == project)
    #expect(!model.hasUnsavedChanges)
    let saved = await store.currentSettings()
    #expect(saved.appearance == model.appearance)
    #expect(saved.canvasBackground == model.canvasBackground)
    #expect(saved.stackWorkerCount == 3)
    #expect(saved.computeBackend == .cpu)
    #expect(saved.language == .english)
    #expect(!saved.autosaveEnabled)

    // A completed edit must not block a later explicit reload when there is no
    // new user choice while that reload is pending.
    let reload = Task { await model.loadUserSettings() }
    await store.waitForLoad()
    await store.finishLoad()
    await reload.value
    await model.waitForPendingUserSettingsPersistence()
    #expect(model.appearance == .light)
    #expect(model.canvasBackground == .darkGray)
}

@Test @MainActor func appearanceCommandStateRetainsPresentationPreferences() {
    let state = PhotonStackApplicationCommandState(language: .english)
    #expect(state.snapshot.appearance == .darkroom)
    #expect(state.snapshot.canvasBackground == .nearBlack)
    state.requestAppearance(.light)
    state.requestCanvasBackground(.middleGray)
    #expect(state.snapshot.appearance == .light)
    #expect(state.snapshot.canvasBackground == .middleGray)
    #expect(PhotonStackAppearance.darkroom.preferredColorScheme == .dark)
    #expect(PhotonStackAppearance.system.preferredColorScheme == nil)
    #expect(PhotonStackAppearance.light.preferredColorScheme == .light)
}

#if os(macOS)
@Test @MainActor func canvasColorsResolveInSRGBAndStayDarkInLightMode() throws {
    for (name, expected) in [(NSAppearance.Name.darkAqua, 14.0 / 255), (.aqua, 26.0 / 255)] {
        let appearance = try #require(NSAppearance(named: name))
        var color: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            color = PhotonStackTheme.canvasNSColor(for: .nearBlack).usingColorSpace(.sRGB)
        }
        let resolved = try #require(color)
        #expect(abs(resolved.redComponent - expected) < 0.0001)
        #expect(resolved.alphaComponent == 1)
    }
    let gray = try #require(PhotonStackTheme.canvasNSColor(for: .middleGray).usingColorSpace(.sRGB))
    #expect(abs(gray.redComponent - 89.0 / 255) < 0.0001)
    #expect(abs(PhotonStackTheme.nsOverlayStar.alphaComponent - 0.75) < 0.0001)
}
#endif

private actor SuspendedAppearanceSettingsStore: AppSettingsStoring {
    private let loaded: AppSettings
    private var saved: AppSettings
    private var loadContinuation: CheckedContinuation<AppSettings, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?

    init(settings: AppSettings) { loaded = settings; saved = settings }
    func load() async throws -> AppSettings {
        await withCheckedContinuation { continuation in
            loadContinuation = continuation
            startedContinuation?.resume()
            startedContinuation = nil
        }
    }
    func waitForLoad() async {
        if loadContinuation != nil { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }
    func finishLoad() {
        loadContinuation?.resume(returning: loaded)
        loadContinuation = nil
    }
    func save(_ settings: AppSettings) { saved = settings }
    func currentSettings() -> AppSettings { saved }
}
