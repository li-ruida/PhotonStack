import AppKit
import Foundation
import SwiftUI
import Testing
@testable import PhotonStackUI

private typealias Report = SpectralCalibrationReport

private func validationStar(_ id: String, _ status: String = "validation",
                            red: Double = 0, blue: Double = 0,
                            observed: [Double?] = [100, 100, 100], expected: [Double?] = [100, 100, 100]) -> Report.Star {
    let aperture = Report.Photometry(valid: true, status: "ok", x: 9, y: 8, area: 15,
                                     flux: observed, snr: [50, 50, 50], backgroundNoise: [1, 1, 1])
    return Report.Star(id: id, status: status, predictedX: 9, predictedY: 8, predictedFlux: expected,
                       spectralErrorBound: [0, 0, 0], apertureColorChange: [0, 0, 0],
                       residual: [red, 0, blue], heldOut: status == "validation",
                       photometry: aperture, expandedPhotometry: aperture)
}

private func validationFit(_ count: Int = 10) -> Report.Fit {
    Report.Fit(valid: true, reason: "", training: 12, validation: count, rejected: 1, regions: 4,
               gains: [exp(0.1), 1, exp(-0.2)], instrumentGains: [2 * exp(0.1), 1, 2 * exp(-0.2)],
               whiteRatios: [2, 1, 2], trainingScatter: [0, 0, 0], validationMedian: [0, 0, 0],
               validationP90: [0.018, 0, 0.016])
}

private func validationRows() -> [Report.Star] {
    var rows = [validationStar("R", red: 0.18), validationStar("B", blue: -0.16)]
    rows += (0..<8).map { validationStar(String($0)) }
    rows += [validationStar("training", "fit", red: 2), validationStar("reject", "fit-outlier", blue: -3)]
    return rows
}

@Test func spectralValidationUsesPairedWhiteNormalizedRatiosAndRanksByErrorOrIncrease() throws {
    let comparison = try #require(SpectralValidationComparison(fit: validationFit(), stars: validationRows()))
    #expect(comparison.smallSample && comparison.byError.count == 10)
    #expect(comparison.byError.first?.id == "R")
    #expect(comparison.byIncrease.map(\.id) == ["B", "R"])
    #expect(comparison.byID["training"] == nil && comparison.byID["reject"] == nil)
    let r = try #require(comparison.byID["R"])
    #expect(abs(r.red.before - 0.08) < 1e-12)
    #expect(!r.rms.increased && r.red.increased)
    #expect(abs(comparison.redRMS.before - sqrt(0.00964)) < 1e-12)
    #expect(abs(comparison.blueRMS.before - sqrt(0.03616)) < 1e-12)
    #expect(abs(comparison.overallRMS.before - sqrt(0.0229)) < 1e-12)
    #expect(abs(comparison.overallRMS.after - sqrt(0.0029)) < 1e-12)
    #expect(abs(comparison.redP90.before - 0.1) < 1e-12)
    #expect(abs(comparison.blueP90.before - 0.2) < 1e-12)
    #expect(comparison.redP90.after == 0.018 && comparison.blueP90.after == 0.016)
}

@Test func spectralValidationReportsARegressionWithoutChangingFitEligibility() throws {
    var fit = validationFit(11)
    fit.gains = [exp(0.2), 1, exp(-0.03)]
    fit.validationP90 = [0.01, 0, 0.04]
    let rows = (0..<11).map { validationStar(String($0), red: 0.01, blue: -0.04) }
    let comparison = try #require(SpectralValidationComparison(fit: fit, stars: rows))
    #expect(!comparison.smallSample)
    #expect(!comparison.overallRMS.increased && !comparison.redRMS.increased)
    #expect(comparison.blueRMS.increased && comparison.blueP90.increased)
    #expect(comparison.byIncrease.count == 11 && fit.valid)
}

@Test func spectralValidationAvoidsPartialOrFailedComparisons() {
    var fit = validationFit()
    var rows = validationRows()
    fit.valid = false
    #expect(SpectralValidationComparison(fit: fit, stars: rows) == nil)
    fit.valid = true
    rows[0].heldOut = false
    #expect(SpectralValidationComparison(fit: fit, stars: rows) == nil)
    rows[0].heldOut = true
    rows[0].residual = [nil, 0, 0.01]
    #expect(SpectralValidationComparison(fit: fit, stars: rows) == nil)
    rows[0].residual = [0, 0, .infinity]
    #expect(SpectralValidationComparison(fit: fit, stars: rows) == nil)
}

@Test func spectralValidationFluxUsesOnlyTrainingBaselineAndEligibleBrightStars() throws {
    var training = (0..<11).map { validationStar(String($0), "fit") }
    let low = validationStar("held", observed: [150, 150, 400], expected: [200, 200, 200])
    #expect(SpectralFluxDiagnostics(stars: training + [low]) == nil)
    training.append(validationStar("outlier", "fit-outlier", observed: [140, 140, 140], expected: [200, 200, 200]))
    var invalid = validationStar("invalid", observed: [150, 150, 150], expected: [200, 200, 200])
    invalid.photometry.valid = false
    let other = [invalid,
        validationStar("faint", observed: [10, 100, 10]),
        validationStar("excluded", "excluded", observed: [150, 150, 150], expected: [200, 200, 200]),
        validationStar("bad-flux", observed: [nil, 110, 110], expected: [200, 200, 200]),
        validationStar("bad-reference", observed: [150, 150, 150], expected: [0, 200, 200]),
        validationStar("near", observed: [199, 199, 199], expected: [200, 200, 200])]
    let diagnostic = try #require(SpectralFluxDiagnostics(stars: training + other + [low]))
    #expect(diagnostic.trainingCount == 12)
    #expect(diagnostic.ranked.map(\.id) == ["outlier", "held"])
    let deficit = try #require(diagnostic.deficitPercent["held"])
    #expect(abs(deficit - 25) < 1e-10)
}

@Test(arguments: [true, false]) @MainActor
func spectralValidationSummaryFitsCompactInspector(chinese: Bool) throws {
    _ = NSApplication.shared
    let data = try #require(SpectralValidationComparison(fit: validationFit(), stars: validationRows()))
    let panel = SpectralValidationSummary(comparison: data, p90Limit: 0.2, chinese: chinese) { _ in }
    let size = NSHostingView(rootView: panel.frame(width: 300)).fittingSize
    #expect(size.height > 0 && size.height < 280)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_SPCC_BUNDLE"] != nil))
func spectralValidationRealBundleChecksIndependentColorAndFluxMeasurements() throws {
    let folder = try #require(ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_SPCC_BUNDLE"])
    let results = URL(fileURLWithPath: folder).appendingPathComponent("校准结果")
    let expected = [("M31", 14, 0.2671, 0.0316, 1, 3, 1),
                    ("NGC7293", 8, 0.2575, 0.0571, 0, 0, 0),
                    ("Veil", 20, 0.0814, 0.0258, 0, 1, 0)]
    for (target, count, before, after, training, outliers, held) in expected {
        let file = results.appendingPathComponent(target).appendingPathComponent("report.json")
        let report = try JSONDecoder().decode(Report.self, from: Data(contentsOf: file))
        try #require(report.isValid)
        let review = SpectralStarReview(report: report)
        let comparison = try #require(review.comparison)
        #expect(review.initialFilter == .validation && review[.validation].count == count)
        #expect(abs(comparison.overallRMS.before - before) < 0.00005)
        #expect(abs(comparison.overallRMS.after - after) < 0.00005)
        #expect(review[.lowFlux].filter { $0.status == "fit" }.count == training)
        #expect(review[.lowFlux].filter { $0.status == "fit-outlier" }.count == outliers)
        #expect(review[.lowFlux].filter(\.heldOut).count == held)
        #expect(review[.all].count == review[.used].count + review[.rejected].count)
        for flagged in review[.lowFlux] {
            #expect(review.star(flagged.id)?.status == flagged.status)
        }
    }
}
