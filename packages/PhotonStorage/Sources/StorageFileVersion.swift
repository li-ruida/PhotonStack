import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Identity of one generation of a regular file, including replacements that
/// preserve the modification date. Mirrors photonstack::regularFileVersion.
/// Never use the stamp alone to attest the content of a scientific product.
public struct StorageFileVersion: Hashable, Sendable {
    public let device: dev_t
    public let inode: ino_t
    public let size: off_t
    public let modifiedSeconds: Int
    public let modifiedNanos: Int
    public let changedSeconds: Int
    public let changedNanos: Int

    public init?(_ path: String, followSymlinks: Bool = true) {
        var info = stat()
        let status = followSymlinks ? stat(path, &info) : lstat(path, &info)
        guard status == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        #if canImport(Darwin)
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
        #elseif canImport(Glibc)
        modifiedSeconds = info.st_mtim.tv_sec
        modifiedNanos = info.st_mtim.tv_nsec
        changedSeconds = info.st_ctim.tv_sec
        changedNanos = info.st_ctim.tv_nsec
        #endif
    }

    // Persisted archive generation predates the v2 source signature.
    package var archiveSignature: String {
        "\(device):\(inode):\(size):\(changedSeconds):\(changedNanos)"
    }

    public var reviewSignature: String {
        "\(device):\(inode):\(size):\(modifiedSeconds):\(modifiedNanos):\(changedSeconds):\(changedNanos)"
    }
}
