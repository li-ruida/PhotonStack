import Foundation
import PhotonGraph

public extension EditOperation {
    static let fitsReviewCopyMode = "fits-review-v1"
    var isFITSReviewCopy: Bool { kind == .stretch && parameters["mode"] == Self.fitsReviewCopyMode }

    /// An editable display copy starts at the saved FITS file. Regenerating an
    /// upstream mosaic would both change the source and return a display proxy.
    var upstreamInputPath: String? { isFITSReviewCopy ? nil : parameters["input"] }
}

public struct EditGraphReplayPlan: Sendable {
    public let input: URL
    public let operations: [EditOperation]
    public let anchorOperationID: EditOperation.ID?
    public let fingerprints: [EditOperation.ID: String]

    public init(input: URL, operations: [EditOperation], anchorOperationID: EditOperation.ID?,
                fingerprints: [EditOperation.ID: String] = [:]) {
        self.input = input
        self.operations = operations
        self.anchorOperationID = anchorOperationID
        self.fingerprints = fingerprints
    }
}

/// Compile legacy output references into ordered edges once, including branches.
/// Paths locate a producer only among preceding operations. Duplicate producers
/// make that branch ambiguous, without preventing replay of independent outputs.
public struct EditDependencyGraph: Sendable {
    private let graph: ProcessingGraph<Int>
    private let operations: [EditOperation]
    private let roots: [Int: URL]
    private let invalid: Set<Int>

    public init(_ edits: EditGraph, assets: [PhotonStackAsset], fallback: URL?) throws {
        let operations = edits.operations
        var assetURLs: [UUID: URL] = [:]
        var duplicateAssets = Set<UUID>()
        for asset in assets {
            if assetURLs.updateValue(asset.originalURL, forKey: asset.id) != nil {
                duplicateAssets.insert(asset.id)
            }
        }
        var identities: [String: String] = [:]
        func identity(_ path: String) -> String {
            if let existing = identities[path] { return existing }
            let resolved = ProjectResourcePath.identity(path) ?? path
            identities[path] = resolved
            return resolved
        }
        var producers: [String: Int] = [:]
        var ambiguous = Set<String>()
        var nodes: [ProcessingGraph<Int>.Node] = []
        var roots: [Int: URL] = [:]
        var invalid = Set<Int>()
        for (index, operation) in operations.enumerated() {
            let parameters = operation.parameters
            var inputs: [Int] = []
            if operation.kind == .rawDecode, let id = parameters["assetID"].flatMap(UUID.init(uuidString:)),
               let url = assetURLs[id] {
                if duplicateAssets.contains(id) || ProjectResourcePath.isForeign(url) { invalid.insert(index) }
                roots[index] = url
            } else if operation.isFITSReviewCopy {
                if let path = parameters["input"], path.hasPrefix("/"), let local = ProjectResourcePath.localInput(path) {
                    roots[index] = local
                } else {
                    invalid.insert(index)
                }
            } else if let path = parameters["input"] {
                let key = identity(path)
                if ambiguous.contains(key) { invalid.insert(index) }
                if let producer = producers[key] { inputs.append(producer) }
                else if let local = ProjectResourcePath.localInput(path) { roots[index] = local }
                else { invalid.insert(index) }
            } else if index > 0 {
                inputs.append(index - 1)
            } else {
                roots[index] = fallback.flatMap { ProjectResourcePath.isForeign($0) ? nil : $0 }
            }
            if let output = parameters["output"], output.hasPrefix("/") || ProjectResourcePath(output) != nil {
                let key = identity(output)
                if producers.updateValue(index, forKey: key) != nil { ambiguous.insert(key) }
            }
            let definition = operation.definition
            nodes.append(.init(index, operation: operation.isEnabled ? definition.identifier : "bypass",
                               inputs: inputs, fields: definition.dependencyFields(root: roots[index]?.path ?? "")))
        }
        self.operations = operations
        self.roots = roots
        self.invalid = invalid
        graph = try ProcessingGraph(nodes)
    }

    public func replay(through target: Int) -> EditGraphReplayPlan? {
        guard let lineage = try? graph.plan(for: [target]),
              let root = lineage.first, let input = roots[root.id] else { return nil }
        var enabled: [EditOperation] = []
        var fingerprints: [UUID: String] = [:]
        for node in lineage {
            guard !invalid.contains(node.id) else { return nil }
            let operation = operations[node.id]
            guard operation.isEnabled else { continue }
            guard fingerprints[operation.id] == nil else { return nil }
            enabled.append(operation)
            fingerprints[operation.id] = graph.keys[node.id]?.hex
        }
        return EditGraphReplayPlan(input: input, operations: enabled,
                                   anchorOperationID: operations[target].id, fingerprints: fingerprints)
    }
}
