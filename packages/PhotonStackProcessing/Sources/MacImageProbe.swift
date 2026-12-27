#if os(macOS)
import Foundation
import ImageIO

enum MacImageProbe {
    static func readable(_ url: URL, external: Bool) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0
        else {
            return false
        }
        if !external, CGImageSourceGetStatus(source) == .statusComplete,
           CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
           let width = properties[kCGImagePropertyPixelWidth as String] as? NSNumber, width.intValue > 0,
           let height = properties[kCGImagePropertyPixelHeight as String] as? NSNumber, height.intValue > 0 {
            return true
        }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 8,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options) != nil
    }
}
#endif
