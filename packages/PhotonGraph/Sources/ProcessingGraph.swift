import Foundation
import CryptoKit

/// A value identity, independent of transient URLs, UI identifiers and graph insertion order.
/// Source nodes must supply the actual source generation and algorithm identity as fields.
public struct NodeKey: Hashable, Sendable {
    public let bytes: Data
    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined() }

    fileprivate init(operation: String, version: UInt64, fields: [String], inputs: [Self]) {
        var data = Data()
        func append(_ count: UInt64) {
            withUnsafeBytes(of: count.bigEndian) { data.append(contentsOf: $0) }
        }
        func field(_ value: String) {
            append(UInt64(value.utf8.count))
            data.append(contentsOf: value.utf8)
        }
        field("PhotonGraph/1")
        field(operation)
        append(version)
        append(UInt64(fields.count))
        for value in fields { field(value) }
        append(UInt64(inputs.count))
        for input in inputs { data.append(input.bytes) }
        bytes = Data(SHA256.hash(data: data))
    }
}

public enum GraphError: Error, Equatable {
    case duplicateNode, missingNode, cycle
}

public struct ProcessingGraph<ID: Hashable & Sendable>: Sendable {
    public struct Node: Sendable {
        public let id: ID
        public let operation: String
        public let version: UInt64
        public let inputs: [ID]
        public let fields: [String]

        public init(_ id: ID, operation: String, version: UInt64 = 1,
                    inputs: [ID] = [], fields: [String] = []) {
            self.id = id
            self.operation = operation
            self.version = version
            self.inputs = inputs
            self.fields = fields
        }
    }

    private let nodes: [ID: Node]
    public let order: [ID]
    public let keys: [ID: NodeKey]

    /// Kahn traversal also handles very long imported histories without recursive calls.
    public init(_ definitions: [Node]) throws {
        var indexed: [ID: Node] = [:]
        var queue: [ID] = []
        var consumers: [ID: [ID]] = [:]
        var pending: [ID: Int] = [:]
        for node in definitions {
            guard indexed.updateValue(node, forKey: node.id) == nil else { throw GraphError.duplicateNode }
            if node.inputs.isEmpty { queue.append(node.id) }
            pending[node.id] = node.inputs.count
            for input in node.inputs { consumers[input, default: []].append(node.id) }
        }
        guard consumers.keys.allSatisfy({ indexed[$0] != nil }) else { throw GraphError.missingNode }
        var computed: [ID: NodeKey] = [:]
        var cursor = 0
        while cursor < queue.count {
            let id = queue[cursor]
            cursor += 1
            let node = indexed[id]!
            computed[id] = NodeKey(operation: node.operation, version: node.version, fields: node.fields,
                                   inputs: node.inputs.map { computed[$0]! })
            for consumer in consumers[id] ?? [] {
                pending[consumer]! -= 1
                if pending[consumer] == 0 { queue.append(consumer) }
            }
        }
        guard queue.count == definitions.count else { throw GraphError.cycle }
        nodes = indexed
        order = queue
        keys = computed
    }

    /// Only verified hits terminate a branch. Independent outputs can share producers.
    public func plan(for targets: [ID], cached: (ID, NodeKey) throws -> Bool = { _, _ in false }) throws -> [Node] {
        var pending = targets
        var seen = Set<ID>()
        var needed = Set<ID>()
        while let id = pending.popLast() {
            guard seen.insert(id).inserted else { continue }
            guard let node = nodes[id], let key = keys[id] else { throw GraphError.missingNode }
            if try cached(id, key) { continue }
            needed.insert(id)
            pending.append(contentsOf: node.inputs)
        }
        return order.compactMap { needed.contains($0) ? nodes[$0] : nil }
    }
}
