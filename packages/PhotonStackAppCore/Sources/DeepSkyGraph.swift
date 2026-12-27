import Foundation
import PhotonGraph
import PhotonWorkflow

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
            let stage = key.withCString { bytes in
                Stage(rawValue: String(cString: ps_workflow_field_stage(bytes, key.utf8.count)))!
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
        graph = try! ProcessingGraph(Self.schema.map { stage, inputs in
            .init(stage, operation: "deepSky." + stage.rawValue, inputs: inputs, fields: arguments[stage] ?? [])
        })
    }

    private static let schema: [(Stage, [Stage])] = (0..<ps_workflow_stage_count()).map { index in
        let stage = Stage(rawValue: String(cString: ps_workflow_stage(index)))!
        var inputs: [Stage] = []
        while let input = ps_workflow_dependency(index, inputs.count) {
            inputs.append(Stage(rawValue: String(cString: input))!)
        }
        return (stage, inputs)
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
