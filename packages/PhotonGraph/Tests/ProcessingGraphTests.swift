import Testing
import PhotonGraph

private typealias Graph = ProcessingGraph<String>

@Test func graphValidatesAndOrdersMultipleBranches() throws {
    let nodes: [Graph.Node] = [
        .init("out", operation: "merge", inputs: ["a","b"]),
        .init("a", operation: "denoise", inputs: ["source"]),
        .init("source", operation: "read", fields: ["photo"]),
        .init("b", operation: "mask", inputs: ["source"]),
        .init("unused", operation: "inspect")
    ]
    let graph = try Graph(nodes)
    #expect(try graph.plan(for: ["out", "a"]).map(\.id) == ["source","a","b","out"])
    #expect(try graph.plan(for: ["out"]) { id, _ in id == "b" }.map(\.id) == ["source","a","out"])
    #expect(try graph.plan(for: ["out"]) { id, _ in id == "out" }.isEmpty)
    #expect(try Graph(nodes.reversed()).keys == graph.keys)
    #expect(throws: GraphError.duplicateNode) { try Graph(nodes + [nodes[0]]) }
    #expect(throws: GraphError.missingNode) { try Graph([nodes[0]]) }
    #expect(throws: GraphError.missingNode) { try graph.plan(for: ["absent"]) }
    #expect(throws: GraphError.cycle) {
        try Graph([.init("x", operation: "one", inputs: ["y"]), .init("y", operation: "two", inputs: ["x"])])
    }
}

@Test func graphKeysIncludeVersionFieldBoundariesAndInputPorts() throws {
    func key(_ fields: [String], _ inputs: [String], _ version: UInt64 = 1) throws -> NodeKey {
        let graph = try Graph([
            .init("a", operation: "read", fields: fields),
            .init("b", operation: "read", fields: ["other"]),
            .init("c", operation: "compose", version: version, inputs: inputs)
        ])
        return try #require(graph.keys["c"])
    }
    let original = try key(["a,b","c"], ["a","b"])
    #expect(try key(["a","b,c"], ["a","b"]) != original)
    #expect(try key(["a,b","c"], ["b","a"]) != original)
    #expect(try key(["a,b","c"], ["a","b"], 2) != original)
    #expect(original.hex.count == 64)
}
