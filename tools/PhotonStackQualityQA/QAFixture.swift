import AppKit
import PhotonStackAppCore

enum QAFixture {
    /// Procedural display-domain fixture, deliberately not a scientific quality reference.
    static func project(configuration: QAConfiguration, directory: URL) throws -> PhotonStackProject {
        if configuration.scenario == "master" {
            var project = PhotonStackProject(name: "PhotonStack QA")
            if let input = configuration.master, [.fits, .tiff].contains(AssetKind.detect(from: input)),
               FileManager.default.isReadableFile(atPath: input.path) {
                project.addAssets(from: [input])
            }
            return project
        }
        let title = configuration.language == .simplifiedChinese ? "暗房 QA · 合成星野" : "Darkroom QA · Synthetic star field"
        var project = PhotonStackProject(name: title)
        if configuration.mosaicWorkflow { project.mosaicWorkflow = true }
        guard let scene = configuration.scenario, scene != "welcome" else { return project }
        let fixtures = directory.appendingPathComponent("fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
        if scene == "error" {
            project.assets = [PhotonStackAsset(originalURL: fixtures.appendingPathComponent("missing-light-frame-0042.fits"), kind: .fits)]
            return project
        }
        let multiple = ["review", "imported", "sidebar-selection"].contains(scene) ||
            (scene == "basic" && configuration.workspaceInteractions)
        let count = configuration.mosaicWorkflow ? 2 : (multiple ? 7 : 1)
        let scientific = scene == "review" || configuration.verifyFITSCurve
        let data = try starField()
        for index in 1...count {
            let suffix = scientific ? "fits" : "png"
            let url = fixtures.appendingPathComponent(String(format: "Synthetic-Nebula-Session-20261128-Light-%04d.", index) + suffix)
            try (scientific ? scientificFrame(png: data, frame: index) : data).write(to: url)
            project.assets.append(PhotonStackAsset(originalURL: url, kind: scientific ? .fits : .png, role: configuration.mosaicWorkflow ? .mosaic : .light))
        }
        return project
    }

    private static func scientificFrame(png: Data, frame: Int) throws -> Data {
        guard let bitmap = NSBitmapImageRep(data: png), let pixels = bitmap.bitmapData,
              bitmap.bitsPerSample == 8, bitmap.samplesPerPixel >= 3, !bitmap.isPlanar else { throw NSError(domain: "PhotonStackQA", code: 3) }
        func card(_ key: String, _ value: String) -> String {
            (key.padding(toLength: 8, withPad: " ", startingAt: 0) + "= " + value).padding(toLength: 80, withPad: " ", startingAt: 0)
        }
        var header = card("SIMPLE", "T") + card("BITPIX", "-32") + card("NAXIS", "2")
        header += card("NAXIS1", String(bitmap.pixelsWide)) + card("NAXIS2", String(bitmap.pixelsHigh)) + card("EXPTIME", "60.0")
        header += "END".padding(toLength: 80, withPad: " ", startingAt: 0)
        header = header.padding(toLength: 2880, withPad: " ", startingAt: 0)
        var data = Data(header.utf8)
        var samples = [Float](); samples.reserveCapacity(bitmap.pixelsWide * bitmap.pixelsHigh)
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                let offset = y * bitmap.bytesPerRow + x * bitmap.samplesPerPixel
                let luminance = (Double(pixels[offset]) * 0.2126 + Double(pixels[offset + 1]) * 0.7152 + Double(pixels[offset + 2]) * 0.0722) / 255
                let noise = Double((x * 13 + y * 17 + frame * 11) % 19) * 0.00004
                samples.append(Float(luminance + noise))
            }
        }
        for sample in samples {
            var word = sample.bitPattern.bigEndian
            withUnsafeBytes(of: &word) { data.append(contentsOf: $0) }
        }
        data.append(Data(repeating: 0, count: (2880 - data.count % 2880) % 2880))
        return data
    }

    private static func starField() throws -> Data {
        let width = 960, height = 640
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32), let pixels = bitmap.bitmapData else {
            throw NSError(domain: "PhotonStackQA", code: 1)
        }
        for y in 0..<height {
            for x in 0..<width {
                let dx = (Double(x) - 510) / 260, dy = (Double(y) - 310) / 140
                let cloud = exp(-(dx * dx + dy * dy)) * (0.66 + 0.34 * sin(dx * 9 + sin(dy * 7)))
                let background = 8 + Double((x * 13 + y * 17) % 9) * 0.3
                let rgb = [background + 105 * cloud, background + 40 * cloud, background + 72 * cloud]
                let offset = (y * width + x) * 4
                for channel in 0..<3 { pixels[offset + channel] = UInt8(min(255, max(0, rgb[channel]))) }
                pixels[offset + 3] = 255
            }
        }
        for index in 0..<170 {
            let centerX = (index * 137 + 43) % width
            let centerY = (index * 251 + 71) % height
            let radius = 0.7 + Double(index % 6) * 0.26
            let strength = 110.0 + Double(index % 7) * 22
            let twiceVariance = 2 * radius * radius
            for y in max(0, centerY - 12)...min(height - 1, centerY + 12) {
                for x in max(0, centerX - 12)...min(width - 1, centerX + 12) {
                    let sx = Double(x - centerX), sy = Double(y - centerY)
                    let distanceSquared = sx * sx + sy * sy
                    let light = strength * exp(-distanceSquared / twiceVariance)
                    let offset = (y * width + x) * 4
                    for channel in 0..<3 {
                        pixels[offset + channel] = UInt8(min(255, Double(pixels[offset + channel]) + light * (1 - Double(channel) * 0.05)))
                    }
                }
            }
        }
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw NSError(domain: "PhotonStackQA", code: 2) }
        return data
    }
}
