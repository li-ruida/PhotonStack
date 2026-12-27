import Foundation

/// Build candidates without enumerating the destination or opening any image.
/// Components are relative to the common directory of offline originals.
/// A candidate is never evidence of identity. Recovery must verify its content.
public struct AssetRootMapping: Sendable {
    private let root: URL
    private let prefix: [String]

    public init(originals: [URL], destination: URL) {
        root = destination.standardizedFileURL
        var common = originals.first.map { Array(Self.parts($0).dropLast()) } ?? []
        for url in originals.dropFirst() {
            let directory = Self.parts(url).dropLast()
            let shared = zip(common, directory).prefix { $0 == $1 }.count
            common.removeLast(common.count - shared)
            if common.count <= 1 { break }
        }
        prefix = common
    }

    private static func parts(_ url: URL) -> [String] {
        guard url.isFileURL else { return [] }
        return ProjectResourcePath(ProjectResourcePath.isForeign(url) ? url : url.standardizedFileURL)?.parts ?? []
    }

    public func candidates(for original: URL) -> [URL] {
        let parts = Self.parts(original)
        guard original.isFileURL, root.isFileURL, let name = parts.last,
              name != "/", name != ".", name != "..", !name.isEmpty else { return [] }
        #if os(Windows)
        guard parts.dropFirst().allSatisfy({ !$0.contains("\\") && !$0.contains(":") }) else { return [] }
        #endif
        let flat = root.appendingPathComponent(name, isDirectory: false)
        guard prefix.count > 1, parts.starts(with: prefix), parts.count > prefix.count + 1 else { return [flat] }
        var nested = root
        for component in parts.dropFirst(prefix.count) {
            guard component != ".", component != "..", !component.contains("/") else { return [flat] }
            nested.appendPathComponent(component, isDirectory: false)
        }
        return [nested, flat]
    }
}
