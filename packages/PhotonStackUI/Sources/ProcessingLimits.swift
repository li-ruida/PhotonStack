import Foundation
import PhotonStackAppCore

enum ProcessingLimits {
    static func normalizedFinite(
        _ value: Double,
        in range: ClosedRange<Double>,
        fallback: Double
    ) -> Double {
        guard value.isFinite else {
            return min(max(fallback, range.lowerBound), range.upperBound)
        }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    static func normalizedProcessingParameters(
        _ value: ProcessingParameters
    ) -> ProcessingParameters {
        let defaults = ProcessingParameters()
        var normalized = value

        if normalized.mosaicAlignment == .wcs { normalized.mosaicProjection = .planar }
        normalized.previewWidth = min(max(value.previewWidth, 320), 4096)
        normalized.stretchTargetBackground = normalizedFinite(
            value.stretchTargetBackground,
            in: 0.05...0.65,
            fallback: defaults.stretchTargetBackground
        )
        normalized.starReductionAmount = normalizedFinite(
            value.starReductionAmount,
            in: 0...1,
            fallback: defaults.starReductionAmount
        )
        normalized.comaReductionAmount = normalizedFinite(
            value.comaReductionAmount,
            in: 0...1,
            fallback: defaults.comaReductionAmount
        )
        normalized.comaReductionRadius = min(max(value.comaReductionRadius, 2), 16)
        normalized.comaReductionEccentricity = normalizedFinite(
            value.comaReductionEccentricity,
            in: 0.1...0.9,
            fallback: defaults.comaReductionEccentricity
        )
        normalized.localContrastAmount = normalizedFinite(
            value.localContrastAmount,
            in: 0...1,
            fallback: defaults.localContrastAmount
        )
        normalized.localContrastRadius = min(max(value.localContrastRadius, 1), 64)
        normalized.denoiseAmount = normalizedFinite(
            value.denoiseAmount,
            in: 0...1,
            fallback: defaults.denoiseAmount
        )
        normalized.denoiseChromaAmount = normalizedFinite(
            value.denoiseChromaAmount,
            in: 0...1,
            fallback: defaults.denoiseChromaAmount
        )
        normalized.denoiseRadius = min(max(value.denoiseRadius, 1), 8)
        normalized.sharpenAmount = normalizedFinite(
            value.sharpenAmount,
            in: 0...1,
            fallback: defaults.sharpenAmount
        )
        normalized.sharpenRadius = min(max(value.sharpenRadius, 1), 8)
        normalized.cloudRemovalStrength = normalizedFinite(
            value.cloudRemovalStrength,
            in: 0...1,
            fallback: defaults.cloudRemovalStrength
        )
        normalized.mosaicOverlapPixels = min(max(value.mosaicOverlapPixels, 0), 4096)
        normalized.mosaicColumns = min(max(value.mosaicColumns, 1), 12)
        normalized.mosaicPreviewWidth = min(max(value.mosaicPreviewWidth, 320), 4096)
        normalized.rawProcessingOptions.exposureBias = normalizedFinite(
            value.rawProcessingOptions.exposureBias,
            in: -2...2,
            fallback: defaults.rawProcessingOptions.exposureBias
        )
        normalized.rawProcessingOptions.manualWhiteBalanceTemperature = normalizedFinite(
            value.rawProcessingOptions.manualWhiteBalanceTemperature,
            in: 2000...50000,
            fallback: defaults.rawProcessingOptions.manualWhiteBalanceTemperature
        )
        normalized.rawProcessingOptions.manualWhiteBalanceTint = normalizedFinite(
            value.rawProcessingOptions.manualWhiteBalanceTint,
            in: -150...150,
            fallback: defaults.rawProcessingOptions.manualWhiteBalanceTint
        )
        normalized.rawProcessingOptions.manualBlackLevel = normalizedFinite(
            value.rawProcessingOptions.manualBlackLevel,
            in: 0...1,
            fallback: defaults.rawProcessingOptions.manualBlackLevel
        )
        if normalized.rawProcessingOptions.demosaicQuality == .balanced {
            normalized.rawProcessingOptions.demosaicQuality = .high
        }

        var seenCurvePointIDs = Set<CurveEditorPoint.ID>()
        let finiteCurvePoints = value.curvePoints.compactMap { point -> CurveEditorPoint? in
            guard point.input.isFinite, point.output.isFinite else {
                return nil
            }
            let id = seenCurvePointIDs.insert(point.id).inserted ? point.id : UUID()
            return CurveEditorPoint(id: id, input: point.input, output: point.output)
        }
        normalized.replaceCurvePoints(finiteCurvePoints)
        return normalized
    }
}
