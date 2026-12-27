import Foundation

/// Typed reads from legacy string dictionaries. Decoding never rewrites
/// spelling, missing fields, or fields owned by a newer application.
package struct EditParameters: Sendable {
    private let values: [String: String]
    package init(_ values: [String: String]) { self.values = values }

    private func text(_ key: String) -> String {
        values[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    package func double(_ name: String, defaultValue: Double) -> Double {
        guard let number = Double(text(name)), number.isFinite else { return defaultValue }
        return number
    }

    package func integer(_ name: String, defaultValue: Int) -> Int {
        Int(text(name)) ?? defaultValue
    }

    static func toggle(_ text: String) -> Bool? {
        switch text.lowercased() {
        case "true", "1", "yes", "on": true
        case "false", "0", "no", "off": false
        default: nil
        }
    }

    package func bool(_ name: String, defaultValue: Bool) -> Bool {
        Self.toggle(text(name)) ?? defaultValue
    }

    package func rawOptions(defaults: RawProcessingOptions) -> RawProcessingOptions {
        var options = RawProcessingOptions(
            whiteBalanceMode: RawWhiteBalanceMode(rawValue: values["rawWhiteBalance"] ?? "") ?? defaults.whiteBalanceMode,
            manualWhiteBalanceTemperature: double(
                "rawTemperature",
                defaultValue: defaults.manualWhiteBalanceTemperature
            ),
            manualWhiteBalanceTint: double(
                "rawTint",
                defaultValue: defaults.manualWhiteBalanceTint
            ),
            exposureBias: double("rawExposureBias", defaultValue: defaults.exposureBias),
            blackLevelMode: RawBlackLevelMode(rawValue: values["rawBlackLevel"] ?? "") ?? defaults.blackLevelMode,
            manualBlackLevel: double(
                "rawBlackValue",
                defaultValue: defaults.manualBlackLevel
            ),
            demosaicQuality: RawDemosaicQuality(rawValue: values["rawDemosaic"] ?? "") ?? defaults.demosaicQuality,
            linearOutput: bool("rawLinear", defaultValue: defaults.linearOutput)
        )
        options.manualWhiteBalanceTemperature = ProcessingLimits.normalizedFinite(
            options.manualWhiteBalanceTemperature,
            in: 2000...50000,
            fallback: defaults.manualWhiteBalanceTemperature
        )
        options.manualWhiteBalanceTint = ProcessingLimits.normalizedFinite(
            options.manualWhiteBalanceTint,
            in: -150...150,
            fallback: defaults.manualWhiteBalanceTint
        )
        options.exposureBias = ProcessingLimits.normalizedFinite(
            options.exposureBias,
            in: -2...2,
            fallback: defaults.exposureBias
        )
        options.manualBlackLevel = ProcessingLimits.normalizedFinite(
            options.manualBlackLevel,
            in: 0...1,
            fallback: defaults.manualBlackLevel
        )
        return options
    }

    package func indices(_ name: String) -> [Int]? {
        guard let value = self.values[name] else {
            return []
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            return []
        }
        let tokens = trimmed.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let values = tokens.compactMap(Int.init)
        guard values.count == tokens.count,
              values.allSatisfy({ $0 >= 0 }),
              Set(values).count == values.count
        else {
            return nil
        }
        return values
    }

    package var curvePoints: [CurveEditorPoint]? {
        guard let encoded = values["points"], encoded.isEmpty == false else {
            return nil
        }
        let tokens = encoded.split(separator: ",", omittingEmptySubsequences: false)
        let points = tokens.compactMap { token -> CurveEditorPoint? in
            let parts = token.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  let input = Double(parts[0]),
                  input.isFinite,
                  let output = Double(parts[1]),
                  output.isFinite else {
                return nil
            }
            return CurveEditorPoint(input: input, output: output)
        }
        return points.count == tokens.count && points.count >= 2 ? points : nil
    }

    package static func encodedCurvePoints(_ points: [CurveEditorPoint]) -> String {
        points
            .map { "\($0.input):\($0.output)" }
            .joined(separator: ",")
    }
}
