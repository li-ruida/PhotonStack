import Foundation
import Testing
import PhotonStackAppCore

@Test func replayGraphSelectsOneBranchAndRestoresKeysAfterUndo() throws {
    let source = URL(fileURLWithPath: "/fixtures/input.fits")
    let base = EditOperation(kind: .background, parameters: ["input": source.path, "output": "/fixtures/base"])
    let a = EditOperation(kind: .stretch, parameters: ["input": "/fixtures/base", "output": "/fixtures/a"])
    let b = EditOperation(kind: .normalize, parameters: ["input": "/fixtures/base", "targetScale": "1"])
    var edits = EditGraph(operations: [base, a, b])
    func plan(_ index: Int) throws -> EditGraphReplayPlan {
        let dependencies = try EditDependencyGraph(edits, assets: [], fallback: nil)
        return try #require(dependencies.replay(through: index))
    }
    let original = try plan(2)
    #expect(original.input == source)
    #expect(original.operations == [base,b])
    let first = try plan(1)
    edits.operations[2].parameters["targetScale"] = "2"
    #expect(try plan(1).fingerprints == first.fingerprints)
    #expect(try plan(2).fingerprints[b.id] != original.fingerprints[b.id])
    edits.operations[2] = b
    #expect(try plan(2).fingerprints == original.fingerprints)
    edits.operations[0].isEnabled = false
    #expect(try plan(2).operations == [b])
    #expect(try plan(2).fingerprints[b.id] != original.fingerprints[b.id])
}

@Test func ambiguousProducersOnlyInvalidateReachableHistory() throws {
    let edits = EditGraph(operations: [
        EditOperation(kind: .stretch, parameters: ["input": "/a", "output": "/same"]),
        EditOperation(kind: .sharpen, parameters: ["input": "/b", "output": "/same"]),
        EditOperation(kind: .normalize, parameters: ["input": "/same"]),
        EditOperation(kind: .denoise, parameters: ["input": "/c"])
    ])
    let graph = try EditDependencyGraph(edits, assets: [], fallback: nil)
    #expect(graph.replay(through: 2) == nil)
    #expect(graph.replay(through: 3)?.operations.count == 1)
    #expect(graph.replay(through: 4) == nil)
}
