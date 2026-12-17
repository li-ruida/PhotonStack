import Foundation
import PhotonGraph

/// Recipe dependencies only. A recipe match never authenticates a file or an engine build.
public struct DeepSkyGraph: Sendable {
    public enum Stage: String, CaseIterable, Sendable {
        case sources, calibration, registration, analysis, selection, stack
        case crop, channels, background, denoise, develop, output
    }
    public enum Policy: Sendable {
        case display, receipt
    }

    private let graph: ProcessingGraph<Stage>

    public init(recipe: String, policy: Policy = .display) {
        var arguments: [Stage: [String]] = [:]
        var stackOrder = ""
        for row in recipe.split(separator: "\n") {
            let key = row.prefix { $0 != " " }
            let stage: Stage
            switch key {
            case "selection.overrides": stage = .selection
            case "selection.measure-stars", "selection.sample-side": stage = .registration
            case "develop.enabled", "develop.align-channels": stage = .channels
            case "output.save-denoise-stages": stage = .output
            case "stack.method", "stack.normalize-background", "stack.median-mad",
                 "stack.sigma-low", "stack.sigma-high", "stack.iterations", "stack.percentile-low",
                 "stack.percentile-high", "stack.weights", "stack.rejection-maps": stage = .stack
            default:
                if key.hasPrefix("registration.") { stage = .registration }
                else if key.hasPrefix("calibration.") { stage = .calibration }
                else if key.hasPrefix("selection.") { stage = .analysis }
                else if key.hasPrefix("crop.") { stage = .crop }
                else if key.hasPrefix("background.") { stage = .background }
                else if key.hasPrefix("denoise.") { stage = .denoise }
                else if key.hasPrefix("develop.") { stage = .develop }
                else { stage = .sources }
            }
            if policy == .display && Self.isLegacyDefault(row) { continue }
            arguments[stage, default: []].append(String(row))
            // A receipt requires the exact interleaving of stack lines as well as their values.
            if policy == .receipt {
                switch stage {
                case .sources, .calibration, .registration, .analysis, .selection, .stack:
                    stackOrder += stage.rawValue + "\n"
                default: break
                }
            }
        }
        arguments[.stack, default: []].append(stackOrder)
        // The schema is a fixed acyclic graph. Recipe contents can only populate fields.
        func node(_ id: Stage, _ inputs: Stage...) -> ProcessingGraph<Stage>.Node {
            .init(id, operation: "deepSky." + id.rawValue, inputs: inputs, fields: arguments[id] ?? [])
        }
        graph = try! ProcessingGraph([
            node(.sources), node(.calibration, .sources), node(.registration, .calibration),
            node(.analysis, .registration), node(.selection, .analysis),
            node(.stack, .registration, .selection), node(.crop, .stack),
            node(.channels, .crop), node(.background, .channels),
            node(.denoise, .background), node(.develop, .denoise, .background),
            node(.output, .develop, .denoise)
        ])
    }

    public func fingerprint(_ stage: Stage) -> String {
        // The fixed schema above contains every Stage.
        graph.keys[stage]!.hex
    }

    public func matches(_ stage: Stage, in other: Self) -> Bool {
        graph.keys[stage] == other.graph.keys[stage]
    }

    public func required(for target: Stage, reusing previous: Self) throws -> [Stage] {
        try graph.plan(for: [target]) { stage, key in previous.graph.keys[stage] == key }.map(\.id)
    }

    private static func isLegacyDefault(_ row: Substring) -> Bool {
        switch row {
        case #"develop.enabled "on""#, #"calibration.sensor-pattern "off""#, #"denoise.noise-model "scene""#,
             #"develop.sky-percentile "0.5""#, #"develop.lock-denoise-stretch "off""#,
             #"develop.color-transfer "legacy-code""#, #"background.polynomial-degree "2""#:
            return true
        default:
            let prefix = "selection.overrides "
            guard row.hasPrefix(prefix) else { return false }
            let value = row.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            return value.isEmpty || value.split(separator: ",", omittingEmptySubsequences: false).allSatisfy { $0 == "auto" }
        }
    }
}
