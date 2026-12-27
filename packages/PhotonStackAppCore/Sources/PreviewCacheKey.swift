import Foundation

/// Preserve the v5 key bytes. A graph fingerprint scopes reuse to one branch.
/// A cache key only locates a candidate. The host must still validate its receipt.
package enum PreviewCacheKey {
    package static func digest(schema: String, build: String, projectID: UUID, prefix: String,
                               inputPath: String, inputSignature: String, parameters: [String: String],
                               editGraph: EditGraph?, replayFingerprint: String?, backend: String) -> String {
        let parameterText = parameters
            .map { "\($0.key)=\($0.value)" }
            .sorted()
            .joined(separator: "|")
        var keyParts = [
            "schema=\(schema)",
            "build=\(build)",
            "project=\(projectID.uuidString)",
            "prefix=\(prefix)",
            "input=\(inputPath)",
            "source=\(inputSignature)",
            "parameters=\(parameterText)",
        ]
        if let replayFingerprint {
            keyParts.append("lineage=\(replayFingerprint)")
            keyParts.append("backend=\(backend)")
        } else if let editGraph {
            keyParts.append("editGraph=\(editGraphCacheSignature(editGraph))")
        }
        let key = keyParts.joined(separator: "|")
        return stableDigest(key)
    }

    private static func editGraphCacheSignature(_ editGraph: EditGraph) -> String {
        let text = editGraph.operations.map { operation in
            let parameters = operation.parameters
                .filter { $0.key != "output" }
                .map { "\($0.key)=\($0.value)" }
                .sorted()
                .joined(separator: ",")
            return "\(operation.id.uuidString):\(operation.kind.rawValue):\(operation.isEnabled):\(parameters)"
        }
        .joined(separator: ";")
        return stableDigest(text)
    }

    package static func stableDigest(_ text: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}
