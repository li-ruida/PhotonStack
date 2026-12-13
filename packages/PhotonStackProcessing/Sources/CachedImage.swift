import Foundation
import CryptoKit
import ImageIO

package enum CachedImage {
    package static func isUsable(_ output: URL) -> Bool {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: output.path, isDirectory: &isDirectory),
              isDirectory.boolValue == false,
              let resourceValues = try? output.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              resourceValues.isRegularFile == true,
              resourceValues.isSymbolicLink != true,
              let attributes = try? FileManager.default.attributesOfItem(atPath: output.path),
              ((attributes[.size] as? NSNumber)?.int64Value ?? 0) > 0
        else {
            return false
        }

        let pathExtension = output.pathExtension.lowercased()
        if ["fit", "fits", "fts"].contains(pathExtension) {
            return isReadableFITS(output)
        }
        let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff", "heic", "heif", "hif"]
        guard imageExtensions.contains(pathExtension) else {
            return true
        }
        guard let source = CGImageSourceCreateWithURL(output as CFURL, nil),
              CGImageSourceGetCount(source) > 0
        else {
            return false
        }
        let validationOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 8,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, validationOptions) else {
            return false
        }
        return thumbnail.width > 0 && thumbnail.height > 0
    }

    private static func isReadableFITS(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        let header: Data
        let fileSize: UInt64
        do {
            guard let data = try handle.read(upToCount: 80) else {
                return false
            }
            header = data
            fileSize = try handle.seekToEnd()
        } catch {
            return false
        }
        guard header.count == 80, fileSize >= 2_880 else {
            return false
        }
        let keyword = String(decoding: header.prefix(10), as: UTF8.self)
        return keyword.hasPrefix("SIMPLE  =") || keyword.hasPrefix("XTENSION=")
    }

    static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let data = try file.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            digest.update(data: data)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
