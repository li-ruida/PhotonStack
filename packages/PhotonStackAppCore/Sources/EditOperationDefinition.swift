import Foundation

package enum EditOperationParameterEditor: Equatable, Sendable {
    case decimal(ClosedRange<Double>)
    case integer(ClosedRange<Int>)
    case toggle
    case options([String])
    case text
}

package struct EditableEditOperationParameter: Identifiable, Equatable, Sendable {
    package var id: String { key }

    package let key: String
    package let value: String
    package let editor: EditOperationParameterEditor
}

private enum EditOperationParameterRule {
    case decimal(ClosedRange<Double>)
    case integer(ClosedRange<Int>)
    case toggle
    case options([String])
    case aspectRatio
    case curvePoints

    var editor: EditOperationParameterEditor {
        switch self {
        case let .decimal(range):
            return .decimal(range)
        case let .integer(range):
            return .integer(range)
        case .toggle:
            return .toggle
        case let .options(values):
            return .options(values)
        case .aspectRatio, .curvePoints:
            return .text
        }
    }

    func normalizedValue(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case let .decimal(range):
            guard let number = Double(trimmed), number.isFinite, range.contains(number) else {
                return nil
            }
            return String(number)
        case let .integer(range):
            guard let number = Int(trimmed), range.contains(number) else {
                return nil
            }
            return String(number)
        case .toggle:
            return EditParameters.toggle(trimmed).map(String.init)
        case let .options(values):
            return values.contains(trimmed) ? trimmed : nil
        case .aspectRatio:
            let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2,
                  let width = Double(parts[0]), width.isFinite, width > 0,
                  let height = Double(parts[1]), height.isFinite, height > 0
            else {
                return nil
            }
            return trimmed
        case .curvePoints:
            let rawPoints = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            guard rawPoints.count >= 2 else {
                return nil
            }
            var previousInput = -Double.infinity
            for rawPoint in rawPoints {
                let parts = rawPoint.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2,
                      let input = Double(parts[0]), input.isFinite, (0...1).contains(input),
                      let output = Double(parts[1]), output.isFinite, (0...1).contains(output),
                      input > previousInput
                else {
                    return nil
                }
                previousInput = input
            }
            return trimmed
        }
    }
}

package extension EditOperation {
    var definition: EditOperationDefinition { EditOperationDefinition(operation: self) }
}

/// One interpretation of the existing wire kind and its historical modes.
/// Keep unknown fields verbatim. Editors validate the edited field and its
/// relationships, while replay also checks structural fields in stable order.
package struct EditOperationDefinition: Sendable {
    let operation: EditOperation

    package var identifier: String { operation.kind.rawValue }
    package var editableParameters: [EditableEditOperationParameter] {
        let rules = editOperationParameterRules(for: operation)
        return operation.parameters.compactMap { key, value in
            guard let rule = rules[key] else {
                return nil
            }
            return EditableEditOperationParameter(key: key, value: value, editor: rule.editor)
        }
        .sorted { $0.key < $1.key }
    }

    package func replacement(key: String, value: String) -> String? {
        guard let rule = editOperationParameterRules(for: operation)[key],
              let normalized = rule.normalizedValue(value) else { return nil }
        var candidate = operation.parameters
        candidate[key] = normalized
        return editOperationParametersAreValid(candidate, for: operation.kind) ? normalized : nil
    }

    // Input edges, the external root and bypass are represented separately
    // by the dependency graph. Do not add an implementation version to keys
    // that are persisted by older projects.
    func dependencyFields(root: String) -> [String] {
        var fields = [root]
        if operation.isEnabled {
            for key in operation.parameters.keys.sorted() where key != "input" && key != "output" && key != "previewOutput" {
                fields.append(key)
                fields.append(operation.parameters[key]!)
            }
        }
        return fields
    }

    private func editOperationParameterRules(
        for operation: EditOperation
    ) -> [String: EditOperationParameterRule] {
        let alignment = EditOperationParameterRule.options(AlignmentMethod.allCases.map(\.rawValue))
        let stackMethod = EditOperationParameterRule.options(StackMethod.allCases.map(\.rawValue))
        let masterMethod = EditOperationParameterRule.options([
            StackMethod.average.rawValue,
            StackMethod.median.rawValue,
        ])
        let calibrationBiasState = EditOperationParameterRule.options(CalibrationBiasState.allCases.map(\.rawValue))
        let rawRules: [String: EditOperationParameterRule] = [
            "rawWhiteBalance": .options(RawWhiteBalanceMode.allCases.map(\.rawValue)),
            "rawExposureBias": .decimal(-2...2),
            "rawBlackLevel": .options(RawBlackLevelMode.allCases.map(\.rawValue)),
            "rawDemosaic": .options(RawDemosaicQuality.allCases.map(\.rawValue)),
            "rawLinear": .toggle,
        ]

        switch operation.kind {
        case .rawDecode:
            return rawRules.merging(["width": .integer(320...4096)]) { current, _ in current }
        case .preview:
            return ["width": .integer(320...4096)]
        case .crop:
            return [
                "aspect": .aspectRatio,
                "margin": .decimal(0...0.45),
            ]
        case .calibrate:
            return [
                "masterMethod": masterMethod,
                "darkBiasState": calibrationBiasState,
                "flatBiasState": calibrationBiasState,
            ]
        case .register:
            return ["alignment": alignment]
        case .stack:
            return rawRules.merging([
                "masterMethod": masterMethod,
                "stackMethod": stackMethod,
                "method": stackMethod,
                "alignment": alignment,
            ]) { current, _ in current }
        case .drizzle:
            return [
                "scale": .integer(1...4),
                "pixfrac": .decimal(0.1...1),
                "alignment": alignment,
            ]
        case .cloudRemove:
            return ["strength": .decimal(0...1)]
        case .background:
            return [
                "model": .options(["global", "grid"]),
                "mode": .options(["subtract", "divide"]),
                "strength": .decimal(0...1),
                "preserveBrightness": .toggle,
                "protectBrightTargets": .toggle,
            ]
        case .normalize:
            return [
                "targetBackground": .decimal(0.02...0.6),
                "targetScale": .decimal(0.5...2),
            ]
        case .stretch:
            if operation.isFITSReviewCopy { return [:] }
            if operation.parameters["mode"] == "astro-v1" {
                return ["mode": .options(["astro-v1"]), "linearDisplayColor": .toggle, "stellarBalance": .toggle,
                        "toneCurve": .options(["rational", "asinh"]), "toneScale": .decimal(0...1_000_000_000), "whitePoint": .decimal(0...1_000_000_000),
                        "brightness": .decimal(0.3...4), "background": .decimal(0.01...0.12), "starExposure": .decimal(0.1...1), "starPeakThreshold": .decimal(0...1), "starColorCleanup": .decimal(0...1),
                        "saturation": .decimal(0...1.5), "redGain": .decimal(0.6...1.4), "blueGain": .decimal(0.6...1.4)]
            }
            return ["targetBackground": .decimal(0.05...0.65)]
        case .curves:
            return [
                "black": .decimal(0...1),
                "midInput": .decimal(0...1),
                "midOutput": .decimal(0...1),
                "white": .decimal(0...1),
                "channel": .options(CurveChannel.allCases.map(\.rawValue)),
                "points": .curvePoints,
            ]
        case .localContrast:
            if operation.parameters["mode"] == "continuum-v1" {
                return ["amount": .decimal(0...2), "fineRadius": .integer(1...63), "radius": .integer(2...64),
                        "starChroma": .decimal(0...1), "points": .curvePoints]
            }
            return [
                "amount": .decimal(0...1),
                "radius": .integer(1...64),
            ]
        case .denoise:
            if operation.parameters["mode"] == "display-grid-v1" {
                return ["amount": .decimal(0...1)]
            }
            return [
                "amount": .decimal(0...1),
                "chromaAmount": .decimal(0...1),
                "radius": .integer(1...8),
            ]
        case .sharpen:
            return [
                "amount": .decimal(0...1),
                "radius": .integer(1...8),
            ]
        case .deconvolve:
            return [
                "iterations": .integer(1...32),
                "radius": .integer(1...8),
                "sigma": .decimal(0.5...3.5),
            ]
        case .colorNeutralize:
            if operation.parameters["mode"] == "removeGreen" {
                if operation.parameters["greenMethod"] != nil {
                    return ["amount": .decimal(0...1), "backgroundLimit": .decimal(0...1),
                            "greenMethod": .options(GreenCastSettings.Method.allCases.map(\.rawValue)),
                            "greenThreshold": .decimal(0...1), "preserveLightness": .toggle]
                }
                return [
                    "amount": .decimal(0...1),
                    "backgroundLimit": .decimal(0...1),
                ]
            }
            return ["strength": .decimal(0...1)]
        case .photoAdjust:
            var rules = Dictionary(uniqueKeysWithValues: PhotoAdjustments.Control.allCases.map {
                ($0.rawValue, EditOperationParameterRule.decimal($0.range))
            })
            rules["aspect"] = .options(PhotoAdjustments.Aspect.allCases.map(\.rawValue))
            rules["quarterTurns"] = .integer(0...3)
            rules["cropScale"] = .decimal(1...3)
            rules["mirror"] = .toggle
            rules["horizontalPosition"] = .decimal(0...1)
            rules["verticalPosition"] = .decimal(0...1)
            return rules
        case .colorSaturate:
            return ["amount": .decimal(-0.5...1.5)]
        case .starDetect:
            return [
                "sigmaThreshold": .decimal(0.1...20),
                "minPeak": .decimal(0...1),
                "maxStars": .integer(1...100_000),
            ]
        case .starMask:
            return [
                "radius": .integer(1...32),
                "largeRadius": .integer(1...64),
                "layered": .toggle,
                "sigmaThreshold": .decimal(0.1...20),
                "minPeak": .decimal(0...1),
                "maxStars": .integer(1...100_000),
            ]
        case .starReduce:
            return [
                "amount": .decimal(0...1),
                "profileAware": .toggle,
                "edgeAware": .toggle,
            ]
        case .comaReduce:
            return [
                "amount": .decimal(0...1),
                "radius": .integer(2...16),
                "eccentricity": .decimal(0.1...0.9),
                "edgeAware": .toggle,
            ]
        case .artifactRemove:
            if operation.parameters["mode"] == "cleanSequence" {
                return [
                    "outputFormat": .options(["png", "tiff"]),
                    "minWeight": .decimal(0...1),
                    "recurrenceThreshold": .integer(1...64),
                ]
            }
            return [
                "removeAirplanes": .toggle,
                "removeDrones": .toggle,
                "removeSatellites": .toggle,
                "removeMeteors": .toggle,
            ]
        case .mosaic:
            return [
                "overlapPixels": .integer(0...4096),
                "projection": .options(MosaicProjection.allCases.map(\.rawValue)),
                "layout": .options(MosaicLayoutMode.allCases.map(\.rawValue)),
                "alignment": .options(MosaicAlignmentMode.allCases.map(\.rawValue)),
                "blend": .options(MosaicBlendMode.allCases.map(\.rawValue)),
                "exposureMatching": .toggle,
                "adaptiveBackground": .toggle,
                "columns": .integer(1...12),
            ]
        case .inspect, .meteorRestore, .histogram, .artifactDetect, .cloudDetect, .export:
            return [:]
        }
    }

    private func editOperationParametersAreValid(
        _ parameters: [String: String],
        for kind: ProcessingOperationKind
    ) -> Bool {
        switch kind {
        case .photoAdjust:
            return PhotoAdjustments(operationParameters: parameters) != nil
        case .denoise:
            return parameters["mode"] == nil || DisplayGridSettings(operationParameters: parameters) != nil
        case .localContrast:
            if parameters["mode"] != nil {
                return ContinuumToneSettings(operationParameters: parameters) != nil
            }
            return true
        case .starMask:
            guard let radiusValue = parameters["radius"],
                  let largeRadiusValue = parameters["largeRadius"],
                  let radius = Int(radiusValue),
                  let largeRadius = Int(largeRadiusValue)
            else {
                return true
            }
            return largeRadius >= radius
        default:
            return true
        }
    }

    package var invalidParameter: String? {
        let rules = editOperationParameterRules(for: operation).merging(
            structuralEditOperationParameterRules(for: operation)
        ) { visible, _ in visible }
        for key in rules.keys.sorted() {
            guard let value = operation.parameters[key],
                  rules[key]?.normalizedValue(value) == nil
            else {
                continue
            }
            return key
        }
        guard editOperationParametersAreValid(operation.parameters, for: operation.kind) else {
            return operation.kind == .starMask ? "largeRadius" : "parameters"
        }
        return nil
    }

    private func structuralEditOperationParameterRules(
        for operation: EditOperation
    ) -> [String: EditOperationParameterRule] {
        switch operation.kind {
        case .register:
            return ["batch": .toggle]
        case .denoise:
            return operation.parameters["mode"] == nil ? [:] : ["mode": .options(["display-grid-v1"])]
        case .localContrast:
            return operation.parameters["mode"] == nil ? [:] : ["mode": .options(["continuum-v1"])]
        case .stack:
            return [
                "calibrationApplied": .toggle,
                "inputs": .integer(1...100_000),
            ]
        case .drizzle:
            return ["alignTranslation": .toggle]
        case .colorNeutralize:
            return operation.parameters["mode"] == nil
                ? [:]
                : ["mode": .options(["removeGreen"])]
        case .artifactRemove:
            return operation.parameters["mode"] == nil
                ? [:]
                : ["mode": .options(["cleanSequence"])]
        case .meteorRestore:
            return [
                "mode": .options(["extract", "restore", "restoreSequence"]),
                "sources": .integer(1...100_000),
            ]
        default:
            return [:]
        }
    }
}
