import Foundation
import Testing
import PhotonStackAppCore

@Test func deepSkyDependenciesAreScopedToTheEarliestAffectedStage() throws {
    let base = "input a\ninput b\nstack.sigma-high 3\n"
    let graph = DeepSkyGraph(recipe: base)
    func stages(_ row: String) throws -> [DeepSkyGraph.Stage] {
        try DeepSkyGraph(recipe: base + row).required(for: .output, reusing: graph)
    }
    #expect(try stages("output.save-denoise-stages on") == [.output])
    #expect(try stages("develop.brightness 1.1") == [.develop, .output])
    #expect(try stages("denoise.blend 0.6") == [.denoise, .develop, .output])
    #expect(try stages("develop.align-channels on").first == .channels)
    #expect(try stages("selection.overrides reject,keep").first == .selection)
    #expect(try stages("future.option 2").first == .sources)
    let adjusted = DeepSkyGraph(recipe: base.replacingOccurrences(of: "high 3", with: "high 2"))
    #expect(try adjusted.required(for: .stack, reusing: graph) == [.stack])
    #expect(!DeepSkyGraph(recipe: "input b\ninput a\nstack.sigma-high 3").matches(.stack, in: graph))
    let previous = DeepSkyGraph(recipe: base, policy: .receipt)
    let reordered = DeepSkyGraph(recipe: "stack.sigma-high 3\ninput a\ninput b", policy: .receipt)
    #expect(!reordered.matches(.stack, in: previous))
    let legacy = base + #"calibration.sensor-pattern "off""#
    #expect(DeepSkyGraph(recipe: legacy).matches(.stack, in: graph))
    #expect(!DeepSkyGraph(recipe: legacy, policy: .receipt).matches(.stack, in: previous))
}
