import Foundation

package struct EditOperationBranch: Sendable {
    package let operationIDs: [EditOperation.ID]
    package let rootInputPath: String?
}

package extension EditGraph {
    /// Build this index per action so relinks and symlink changes take effect.
    /// Only a single chain may be reordered. Unrelated branches stay editable.
    func linearBranch(containing id: EditOperation.ID) -> EditOperationBranch? {
        guard let start = operations.firstIndex(where: { $0.id == id }) else { return nil }
        var identities = [String: String]()
        func identity(_ path: String?) -> String? {
            guard let path else { return nil }
            if let value = identities[path] { return value }
            guard let value = ProjectResourcePath.identity(path) else { return nil }
            identities[path] = value
            return value
        }
        var producers = [String: [Int]](), consumers = [String: [Int]]()
        var uniqueIDs = Set<UUID>()
        for (index, op) in operations.enumerated() {
            guard uniqueIDs.insert(op.id).inserted else { return nil }
            if let input = identity(op.upstreamInputPath) { consumers[input, default: []].append(index) }
            if let output = identity(op.parameters["output"]) { producers[output, default: []].append(index) }
        }
        var root = start
        var seen = Set<Int>()
        while let input = identity(operations[root].upstreamInputPath), let parents = producers[input] {
            guard seen.insert(root).inserted, parents.count == 1 else { return nil }
            root = parents[0]
        }
        var ids = [UUID]()
        seen.removeAll(keepingCapacity: true)
        var cursor = root
        while seen.insert(cursor).inserted {
            let op = operations[cursor]
            ids.append(op.id)
            let output = identity(op.parameters["output"])
            if let output, producers[output]?.count != 1 { return nil }
            guard let output, let children = consumers[output] else {
                return EditOperationBranch(operationIDs: ids, rootInputPath: operations[root].parameters["input"])
            }
            guard children.count == 1 else { return nil }
            cursor = children[0]
        }
        return nil
    }

    func rewiredOperations(operationIDs: [EditOperation.ID], rootInputPath: String?) -> [EditOperation]? {
        let byID = Dictionary(operations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard byID.count == operations.count, Set(operationIDs).count == operationIDs.count else { return nil }
        var result: [EditOperation] = []
        var input = rootInputPath
        for (index, id) in operationIDs.enumerated() {
            guard var op = byID[id], index == 0 || input != nil else { return nil }
            op.parameters["input"] = input
            result.append(op)
            input = op.parameters["output"]
        }
        return result
    }
}
