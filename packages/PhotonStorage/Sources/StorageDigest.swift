import CryptoKit
import Foundation

/// SQLite stores the raw 32 bytes. Product catalogs and result graphs store
/// lowercase hexadecimal strings. Keep the encodings independent of the host.
package enum StorageDigest {
    static func document(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    package static func hex(_ data: Data) -> String {
        hexString(SHA256.hash(data: data))
    }

    package static func fileHex(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 1 << 20), !part.isEmpty {
            try Task.checkCancellation()
            hash.update(data: part)
        }
        return hexString(hash.finalize())
    }

    private static func hexString(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
