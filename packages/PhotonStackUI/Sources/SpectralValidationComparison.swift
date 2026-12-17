import Foundation

/// Descriptive statistics for the two displays of the same held-out stars.
/// The native fit remains the sole authority on whether calibration passed.
struct SpectralValidationComparison: Sendable {
    typealias Star = SpectralCalibrationReport.Star

    struct Change: Sendable {
        let before, after: Double
        var increased: Bool { after > before }
    }

    struct Measurement: Sendable {
        let star: Star
        let red, blue: Change
        var rms: Change {
            Change(before: hypot(red.before, blue.before) / sqrt(2),
                   after: hypot(red.after, blue.after) / sqrt(2))
        }
        var largestIncrease: Double { max(red.after - red.before, blue.after - blue.before) }
    }

    let overallRMS, redRMS, blueRMS, redP90, blueP90: Change
    let byID: [String: Measurement]
    let byError, byIncrease: [Star]
    // With at most ten measurements the interpolated P90 falls between
    // the two largest values. This notice does not alter fit eligibility.
    var smallSample: Bool { byError.count <= 10 }

    init?(fit: SpectralCalibrationReport.Fit, stars: [Star]) {
        guard fit.valid, fit.validation >= 2, fit.gains.count == 3,
              let r = fit.gains[0], let g = fit.gains[1], let b = fit.gains[2],
              [r, g, b].allSatisfy({ $0.isFinite && $0 > 0 }),
              fit.validationP90.count == 3, let rp = fit.validationP90[0], let bp = fit.validationP90[2],
              rp.isFinite, bp.isFinite, rp >= 0, bp >= 0 else { return nil }
        let redShift = log(r) - log(g), blueShift = log(b) - log(g)
        var measurements = [String: Measurement]()
        for star in stars where star.status == "validation" {
            // Missing measurements must not quietly shrink the paired sample.
            guard star.heldOut, measurements[star.id] == nil,
                  let values = star.residual, values.count == 3,
                  let red = values[0], let blue = values[2], red.isFinite, blue.isFinite else { return nil }
            // The residual is a signed natural-log ratio relative to the
            // white-normalized prediction. Undo the *applied* gain before abs.
            measurements[star.id] = Measurement(star: star,
                red: Change(before: abs(red - redShift), after: abs(red)),
                blue: Change(before: abs(blue - blueShift), after: abs(blue)))
        }
        guard measurements.count == fit.validation else { return nil }
        // Use report order for accumulation and ID as a stable tie-breaker.
        let values = stars.compactMap { measurements[$0.id] }
        let red = values.map(\.red), blue = values.map(\.blue)
        func rms(_ errors: [Change]) -> Change {
            let n = Double(errors.count)
            return Change(before: sqrt(errors.reduce(0) { $0 + $1.before * $1.before } / n),
                          after: sqrt(errors.reduce(0) { $0 + $1.after * $1.after } / n))
        }
        func previousP90(_ errors: [Change]) -> Double {
            // Match the linear interpolation in fitSpectralColors.
            let ordered = errors.map(\.before).sorted()
            let p = 0.9 * Double(ordered.count - 1), i = Int(p)
            return ordered[i] + (p - Double(i)) * (ordered[i + 1] - ordered[i])
        }
        overallRMS = rms(red + blue)
        redRMS = rms(red)
        blueRMS = rms(blue)
        redP90 = Change(before: previousP90(red), after: rp)
        blueP90 = Change(before: previousP90(blue), after: bp)
        byID = measurements
        byError = values.sorted {
            let a = $0.rms.after, b = $1.rms.after
            return a == b ? $0.star.id < $1.star.id : a > b
        }.map(\.star)
        byIncrease = values.filter { $0.largestIncrease > 0 }.sorted {
            let a = $0.largestIncrease, b = $1.largestIncrease
            return a == b ? $0.star.id < $1.star.id : a > b
        }.map(\.star)
    }
}
