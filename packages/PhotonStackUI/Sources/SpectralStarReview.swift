import Foundation

enum SpectralStarFilter: String, Hashable {
    case all, used, rejected, validation, increased, lowFlux
}

/// Measured aperture flux can be depressed even when a stacked peak is
/// below saturation. This independent diagnostic never edits fit membership.
struct SpectralFluxDiagnostics: Sendable {
    typealias Star = SpectralCalibrationReport.Star
    let trainingCount: Int
    let deficitPercent: [String: Double]
    let ranked: [Star]

    private struct Sample {
        let star: Star
        let greenFlux: Double
        let logRatio: SIMD3<Double>

        init?(_ star: Star) {
            guard ["fit", "fit-outlier", "validation"].contains(star.status), star.photometry.valid,
                  let flux = Self.positive(star.photometry.flux),
                  let predicted = Self.positive(star.predictedFlux) else { return nil }
            self.star = star
            greenFlux = flux.y
            logRatio = SIMD3(log(flux.x) - log(predicted.x), log(flux.y) - log(predicted.y),
                             log(flux.z) - log(predicted.z))
        }

        private static func positive(_ values: [Double?]) -> SIMD3<Double>? {
            guard values.count == 3, let r = values[0], let g = values[1], let b = values[2],
                  r > 0, g > 0, b > 0, r.isFinite, g.isFinite, b.isFinite else { return nil }
            return SIMD3(r, g, b)
        }

        func score(relativeTo center: SIMD3<Double>) -> Double {
            let v = logRatio - center
            // Median of three channels.
            return max(min(v.x, v.y), min(v.z, max(v.x, v.y)))
        }
    }

    init?(stars: [Star]) {
        let eligible = stars.compactMap(Sample.init)
        let training = eligible.filter { !$0.star.heldOut && $0.star.status != "validation" }
        guard training.count >= 12 else { return nil }
        trainingCount = training.count
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted(), i = sorted.count / 2
            return sorted.count.isMultiple(of: 2) ? sorted[i - 1] * 0.5 + sorted[i] * 0.5 : sorted[i]
        }
        let center = SIMD3(median(training.map(\.logRatio.x)), median(training.map(\.logRatio.y)),
                           median(training.map(\.logRatio.z)))
        let greenMedian = median(training.map(\.greenFlux))
        let scores = training.map { $0.score(relativeTo: center) }
        let baseline = median(scores)
        let spread = max(0.005, 1.4826 * median(scores.map { abs($0 - baseline) }))
        var flags = [(star: Star, percent: Double)]()
        for sample in eligible where sample.greenFlux > greenMedian {
            let deficit = baseline - sample.score(relativeTo: center)
            if deficit > 4.685 * spread {
                flags.append((sample.star, -100 * expm1(-deficit)))
            }
        }
        flags.sort { $0.percent == $1.percent ? $0.star.id < $1.star.id : $0.percent > $1.percent }
        ranked = flags.map { $0.star }
        deficitPercent = Dictionary(uniqueKeysWithValues: flags.map { ($0.star.id, $0.percent) })
    }
}

/// Index only when a report changes. The inspector, list and canvas all
/// resolve their selection against the same immutable evidence.
struct SpectralStarReview {
    typealias Star = SpectralCalibrationReport.Star
    let comparison: SpectralValidationComparison?
    let flux: SpectralFluxDiagnostics?
    private let groups: [SpectralStarFilter: [Star]]
    private let indices: [String: Int]

    init(report: SpectralCalibrationReport? = nil) {
        let stars = report?.stars ?? []
        comparison = report.flatMap { SpectralValidationComparison(fit: $0.fit, stars: stars) }
        flux = SpectralFluxDiagnostics(stars: stars)
        indices = Dictionary(uniqueKeysWithValues: stars.indices.map { (stars[$0].id, $0) })
        groups = [.all: stars, .used: stars.filter(\.used), .rejected: stars.filter { !$0.used },
                  .validation: comparison?.byError ?? [], .increased: comparison?.byIncrease ?? [],
                  .lowFlux: flux?.ranked ?? []]
    }

    var initialFilter: SpectralStarFilter { comparison == nil ? .all : .validation }
    subscript(_ scope: SpectralStarFilter) -> [Star] { groups[scope] ?? [] }
    func star(_ id: String?) -> Star? {
        guard let id, let index = indices[id] else { return nil }
        return self[.all][index]
    }
}
