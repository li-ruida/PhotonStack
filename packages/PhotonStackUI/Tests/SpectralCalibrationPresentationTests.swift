import AppKit
import Foundation
import SwiftUI
import Testing
@testable import PhotonStackUI

@Test func spectralFinishingOffersCalibrationOnlyBeforeDisplayEdits() {
    for mode in [FITSPreviewMode.neutral, .linear, .auto] {
        #expect(SpectralFinishingAction(appearance: .review(mode)) == .offerCalibration)
    }
    #expect(SpectralFinishingAction(appearance: .spcc) == .continueEditing)
    #expect(SpectralFinishingAction(appearance: .spectral) == .continueEditing)
    #expect(SpectralFinishingAction(appearance: .saved) == .none)
    #expect(SpectralFinishingAction(appearance: nil) == .none)
}

@Test func spectralReviewGuidanceTracksInputsAndRetiresOutdatedValidation() {
    func state(_ filename: String = "field.fits", profile: Bool = true, catalog: Bool = true,
               settings: Bool = true, passed: Bool? = nil, current: Bool = false) -> SpectralReviewGuidance {
        SpectralReviewGuidance(source: URL(fileURLWithPath: "/fixture/" + filename), hasProfile: profile,
                               hasCatalog: catalog, validSettings: settings, passed: passed, current: current)
    }
    #expect(state("stack-preview.tiff") == .chooseMaster)
    #expect(state(profile: false, catalog: false) == .chooseProfile)
    #expect(state("image.FTS", catalog: false) == .chooseCatalog)
    #expect(state(settings: false) == .checkSettings)
    #expect(state() == .ready)
    #expect(state(passed: false, current: true) == .failed)
    #expect(state(passed: true, current: true) == .passed)
    #expect(state(passed: true) == .outdated)
    #expect(state(settings: false, passed: true) == .checkSettings)
    #expect(SpectralReviewGuidance.passed.message(chinese: true).contains("继续调色"))
    #expect(SpectralReviewGuidance.passed.message(chinese: false).contains("Edit from current preview"))
}

@Test func spectralReviewDistinguishesResponseQualityAndWhiteReferenceFromValidation() {
    let quality = SpectralResponseDescription.quality
    #expect(quality("measured", true).contains("声明"))
    #expect(quality("synthetic", true) == "模拟响应")
    #expect(quality("approximate", true) == "近似响应")
    #expect(quality("measured", false) != quality("approximate", false))
    #expect(quality("unknown", true) != quality("measured", true))
    #expect(SpectralResponseDescription.white("Sun", chinese: true) == "白参考 · Sun")
    let sparse = "At least 12 fitting and 6 held-out stars are required"
    let reason = SpectralReviewGuidance.explanation(for: sparse, chinese: true)
    #expect(reason.contains("12") && reason.contains("6") && reason.contains("验证星"))
    #expect(SpectralReviewGuidance.explanation(for: sparse, chinese: false) == sparse)
    #expect(SpectralReviewGuidance.explanation(for: "Unrecognized", chinese: true) == "Unrecognized")
}

@Test(arguments: [true, false]) @MainActor
func spectralResponseLabelWrapsLongWhiteReferenceInTheSheetColumn(chinese: Bool) {
    _ = NSApplication.shared
    func height(for white: String) -> CGFloat {
        let profile = SpectralProfileMetadata(name: "RGB", mode: "broadband", quality: "approximate",
            provenance: "Test", license: "CC0", sha: String(repeating: "a", count: 64),
            whiteName: white, whiteProvenance: "Test", whiteLicense: "CC0")
        let label = SpectralResponseLabel(profile: profile, chinese: chinese).frame(width: 300)
        return NSHostingView(rootView: label).fittingSize.height
    }
    let short = height(for: "Sun")
    let long = height(for: String(repeating: "Solar reference spectrum ", count: 8))
    #expect(short > 0 && long > short)
}
