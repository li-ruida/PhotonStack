import Foundation

/// Parse paths in a saved project without asking the host filesystem to
/// interpret another platform's drive letters or network shares. A match
/// locates an archive entry or a relink candidate, never authorizes a read.
package struct ProjectResourcePath: Sendable {
    private let volume: String
    private let components: [String]

    var parts: [String] { [volume] + components }
    package var name: String { components.last! }
    var key: String { (volume == "/" ? "" : volume) + "/" + components.joined(separator: "/") }
    var isWindows: Bool { volume != "/" }

    private static func drivePrefix(_ path: Substring) -> Bool {
        guard let letter = path.first, letter.isASCII, letter.isLetter else { return false }
        return path.dropFirst().first == ":"
    }

    private static func drive(_ path: Substring) -> Bool {
        guard drivePrefix(path) else { return false }
        let separator = path.dropFirst(2).first
        return separator == "/" || separator == "\\"
    }

    package static func storedPath(_ url: URL) -> String {
        if isForeign(url), let path = ProjectResourcePath(url) { return path.key }
        return rawPath(url)
    }

    private static func rawPath(_ url: URL) -> String {
        let path = url.path
        if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
            return "//" + host + path
        }
        if path.hasPrefix("/"), drive(path.dropFirst()) { return String(path.dropFirst()) }
        return path
    }

    package init?(_ url: URL) {
        guard url.isFileURL else { return nil }
        self.init(Self.rawPath(url))
    }

    init?(_ stored: String) {
        var path = stored
        if stored.hasPrefix("file:") {
            guard let url = URL(string: stored), url.isFileURL, url.baseURL == nil,
                  url.path.hasPrefix("/"), url.query == nil, url.fragment == nil else { return nil }
            path = Self.rawPath(url)
        }
        guard path.hasPrefix("/") || path.hasPrefix(#"\\"#) || Self.drive(path[...]),
              !path.utf8.contains(0) else { return nil }
        if path.hasPrefix("/"), Self.drive(path.dropFirst()) { path.removeFirst() }
        let unc = path.hasPrefix(#"\\"#) || (path.hasPrefix("//") && !path.hasPrefix("///"))
        if unc || Self.drive(path[...]) {
            let fields = path.split { $0 == "/" || $0 == "\\" }.map(String.init)
            if unc {
                guard fields.count >= 3, fields[0] != "?", fields[0] != ".", fields[0] != "..",
                      fields[1] != ".", fields[1] != "..", !fields[0].contains(":"), !fields[1].contains(":")
                else { return nil }
                volume = "//" + fields[0].lowercased() + "/" + fields[1]
                components = Array(fields.dropFirst(2))
            } else {
                volume = String(path.prefix(2)).uppercased()
                components = Array(fields.dropFirst())
            }
            guard !components.contains(where: { $0.contains(":") }) else { return nil }
        } else {
            guard path.hasPrefix("/") else { return nil }
            volume = "/"
            components = path.split(separator: "/").map(String.init)
        }
        guard !components.isEmpty, !components.contains("."), !components.contains("..") else { return nil }
    }

    // Do not use URL(fileURLWithPath:) to make a Windows path relative to
    // the process working directory, or discard the host of a UNC URL.
    package static func isForeign(_ url: URL) -> Bool {
        #if os(Windows)
        return url.isFileURL && ProjectResourcePath(url)?.isWindows != true
        #else
        guard url.isFileURL else { return false }
        if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" { return true }
        let path = url.path
        return path.hasPrefix("/") && drive(path.dropFirst())
        #endif
    }

    static func identity(_ path: String) -> String? {
        if path.hasPrefix("/"), !path.hasPrefix("//"), !drive(path.dropFirst()) {
            return PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: path))
        }
        return ProjectResourcePath(path)?.key
    }

    package static func referenceURL(_ path: String) -> URL? {
        if let local = localInput(path) { return local }
        guard let reference = ProjectResourcePath(path), reference.isWindows else { return nil }
        var parts = URLComponents()
        parts.scheme = "file"
        if reference.volume.hasPrefix("//") {
            let server = reference.volume.split(separator: "/")[0]
            parts.host = String(server)
            parts.path = String(reference.key.dropFirst(server.count + 2))
        } else {
            parts.host = ""
            parts.path = "/" + reference.key
        }
        return parts.url
    }

    package static func localInput(_ path: String) -> URL? {
        guard !path.utf8.contains(0) else { return nil }
        #if !os(Windows)
        if drivePrefix(path[...]) || path.hasPrefix(#"\\"#) || path.hasPrefix("//") ||
            (path.hasPrefix("/") && drive(path.dropFirst())) { return nil }
        #endif
        if path.hasPrefix("file:") {
            guard let url = URL(string: path), url.isFileURL, !isForeign(url) else { return nil }
            return url
        }
        return URL(fileURLWithPath: path)
    }
}
