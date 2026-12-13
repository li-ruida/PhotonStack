import Foundation
import PhotonStackAppCore
import CoreImage
import ImageIO
import UniformTypeIdentifiers

enum AtomicLocalImageWriter {
    static func write(
        to destinationURL: URL,
        validate: (URL) throws -> Bool,
        body: (URL) throws -> Void
    ) throws {
        let fileManager = FileManager.default
        let directory = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let extensionSuffix = destinationURL.pathExtension.isEmpty
            ? ""
            : ".\(destinationURL.pathExtension)"
        let baseName = destinationURL.deletingPathExtension().lastPathComponent
        let temporaryURL = directory.appendingPathComponent(
            ".\(baseName).photonstack-render-\(UUID().uuidString)\(extensionSuffix)"
        )
        defer {
            try? fileManager.removeItem(at: temporaryURL)
        }

        try body(temporaryURL)
        guard try validate(temporaryURL) else {
            throw AtomicLocalImageWriterError.invalidOutput
        }

        if fileManager.fileExists(atPath: destinationURL.path) {
            _ = try fileManager.replaceItemAt(
                destinationURL,
                withItemAt: temporaryURL,
                backupItemName: nil,
                options: .usingNewMetadataOnly
            )
        } else {
            try fileManager.moveItem(at: temporaryURL, to: destinationURL)
        }
    }
}

enum AtomicLocalImageWriterError: LocalizedError {
    case invalidOutput

    var errorDescription: String? {
        "生成的图像不完整或无法读取 / Rendered image output is incomplete or unreadable"
    }
}

extension AtomicLocalImageWriter {
    // Only used after our encoder has successfully finalized a new image.
    // Cache reuse still decodes below, so an externally damaged cache is not
    // accepted just because it has a valid header.
    static func hasCompleteRenderedImageHeader(_ output: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(output as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return false }
        return width.intValue > 0 && height.intValue > 0
    }
}
