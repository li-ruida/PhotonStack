#if (DEBUG || PHOTONSTACK_QA) && os(macOS)
import AppKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing

/// Generated files are owned only by the staged QA application's case directory.
/// Real CLI/library operations create calibration and response-profile records.
@MainActor
final class SheetQAFixture {
    let root, display, source, rgb, jobDirectory, batchDirectory: URL
    let lights: [URL]
    let service: any ProcessingService
    let calibration: CalibrationLibrary
    let spectral: SpectralProfileLibrary
    let calibrationSession: CalibrationLibrarySession
    let layerID = UUID()
    var entries: [CalibrationLibrary.Entry] = []
    var jobReport: CalibrationJobReport?
    var profileEntry: SpectralProfileLibrary.Entry?
    var profileSelection: SpectralProfileLibrary.Selection?
    let backgroundReport: DeepSkyReport
    let seams: MosaicSeamReport

    private init(root: URL, display: URL) throws {
        self.root = root; self.display = display
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        service = CLIProcessingService(executableURL: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/photonstack"))
        source = root.appendingPathComponent("synthetic-linear-wcs.fits")
        rgb = root.appendingPathComponent("synthetic-linear-rgb-wcs.fits")
        lights = (0..<3).map { root.appendingPathComponent("synthetic-light-\($0).fits") }
        jobDirectory = root.appendingPathComponent("calibration-job")
        batchDirectory = root.appendingPathComponent("calibration-batch")
        calibration = CalibrationLibrary(root: root.appendingPathComponent("calibration-library"), service: service)
        spectral = SpectralProfileLibrary(root: root.appendingPathComponent("spectral-library"), service: service)
        calibrationSession = CalibrationLibrarySession(library: calibration, lights: lights)
        try Self.fits(source, width: 320, height: 240, role: "Light", frame: 0, wcs: true)
        try Self.fits(rgb, width: 320, height: 240, role: "Light", frame: 0, wcs: true, channels: 3)
        for (i, url) in lights.enumerated() { try Self.fits(url, width: 96, height: 80, role: "Light", frame: i) }
        let bitmap = NSBitmapImageRep(data: try Data(contentsOf: display))!
        let report: [String: Any] = ["version": 1, "success": true, "analysisOnly": false, "inputCount": 0,
            "selectedCount": 0, "referenceIndex": 0, "recipe": "QA synthetic UI fixture", "errorCode": "", "message": "",
            "master": source.path, "backgroundMaster": source.path, "developed": display.path, "rejectionLow": "", "rejectionHigh": "",
            "frames": [], "crop": ["x": 0, "y": 0, "width": bitmap.pixelsWide, "height": bitmap.pixelsHigh]]
        backgroundReport = try JSONDecoder().decode(DeepSkyReport.self, from: JSONSerialization.data(withJSONObject: report))
        // UI-only diagnostics, explicitly labelled as synthetic in the host/report.
        // Sixteen cells retain the same aggregate counts as the real schema.
        let statistics = MosaicSeamStatistics(samples: 16, firstMedian: [0.02, 0.02, 0.02], secondMedian: [0.021, 0.021, 0.021],
            medianDifference: [0.001, 0.001, 0.001], rmsDifference: [0.002, 0.002, 0.002], p95Absolute: [0.003, 0.003, 0.003], madDifference: [0.001, 0.001, 0.001])
        var cells: [MosaicSeamRegion] = []
        for index in 0..<16 {
            let x = Double(index % 4) * 80.0
            let y = Double(index / 4) * 60.0
            let bounds: [Double] = [x, y, x + 80.0, y + 60.0]
            cells.append(MosaicSeamRegion(bounds: bounds, candidates: 16, before: statistics, after: statistics))
        }
        var aggregate = statistics; aggregate.samples = 256
        seams = MosaicSeamReport(version: 1, width: 320, height: 240, channels: 3, gridLimit: 48, patchRadius: 1,
            preview: true, encoding: "linear", minimumCoverage: 0.99, inputs: ["Synthetic panel A", "Synthetic panel B"],
            corrections: [.init(gains: [1, 1, 1], offsets: [0, 0, 0]), .init(gains: [1, 1, 1], offsets: [0, 0, 0])],
            pairs: [.init(first: 0, second: 1, summary: .init(bounds: [0, 0, 320, 240], candidates: 256, before: aggregate, after: aggregate), cells: cells)])
    }

    static func prepare(root: URL, tool: String, display: URL) async throws -> SheetQAFixture {
        let f = try SheetQAFixture(root: root.appendingPathComponent("sheet-fixtures-" + UUID().uuidString), display: display)
        if tool.hasPrefix("calibration-") {
            if tool == "calibration-construction" {
                let raw = (0..<3).map { f.root.appendingPathComponent("synthetic-dark-\($0).fits") }
                for (i, url) in raw.enumerated() { try fits(url, width: 96, height: 80, role: "Dark", frame: i) }
                let draft = try await f.calibration.buildMaster(.init(frames: raw))
                _ = try await f.calibration.saveDraft(draft.id, label: "Synthetic dark · QA", notes: "Generated UI fixture")
            } else {
                let bias = f.root.appendingPathComponent("synthetic-bias.fits")
                try fits(bias, width: 96, height: 80, role: "Bias", frame: 0)
                _ = try await f.calibration.importMaster(bias, label: "Synthetic bias · QA", role: "bias", biasState: "included", notes: "Generated UI fixture")
            }
            f.entries = try await f.calibration.list()
            try await f.calibrationSession.reload()
            if ["calibration-job", "calibration-stack", "calibration-batch"].contains(tool) {
                let review = try await f.calibration.plan(lights: f.lights, entries: f.entries, tolerance: 1)
                var draft = try CalibrationJobDraft(review: review, entries: f.entries)
                draft.fillUniqueCandidates()
                for role in [1, 2] { draft.assign(CalibrationJobDraft.omitted, role: role, frames: Array(draft.choices.indices)) }
                let report = try await f.calibration.runCalibration(draft, to: f.jobDirectory)
                f.jobReport = report
                if tool == "calibration-batch" {
                    _ = try await f.calibration.createBatch(calibration: f.jobDirectory, expected: report, destination: f.batchDirectory, backend: .automatic)
                }
            }
        }
        if ["spcc-library", "spcc-narrowband"].contains(tool) {
            let profile = f.root.appendingPathComponent("synthetic-response.txt")
            var text = "PhotonStack-SpectralProfile-1\n\"Synthetic QA response\" \"broadband\" \"synthetic\" \"Analytic UI fixture\" \"CC0\"\n"
            for low in [600, 500, 400] { text += "1\n2\n\(low) 1\n\(low + 100) 1\n" }
            text += "\"Flat white\" \"Analytic constant F_lambda\" \"CC0\"\n2\n350 2\n750 2\n"
            try Data(text.utf8).write(to: profile)
            _ = try await f.spectral.importProfile(profile)
            f.profileEntry = try await f.spectral.list().first
            if let entry = f.profileEntry { f.profileSelection = try await f.spectral.select(entry) }
        }
        return f
    }

    private static func fits(_ url: URL, width: Int, height: Int, role: String, frame: Int, wcs: Bool = false, channels: Int = 1) throws {
        var cards: [(String, String)] = [("SIMPLE", "T"), ("BITPIX", "-32"), ("NAXIS", channels == 1 ? "2" : "3"),
            ("NAXIS1", String(width)), ("NAXIS2", String(height))]
        if channels > 1 { cards.append(("NAXIS3", String(channels))) }
        cards += [("INSTRUME", "'QA synthetic camera'"), ("CAM-SER", "'QA-ONLY'"), ("CCD-TEMP", "-10"),
            ("GAIN", "100"), ("OFFSET", "20"), ("READMODE", "'normal'"), ("EXPTIME", role == "Bias" ? "0" : "60"),
            ("XBINNING", "1"), ("YBINNING", "1"), ("XORGSUBF", "0"), ("YORGSUBF", "0"), ("BUNIT", "'ADU'"),
            ("PSCOLOR", "'Linear'"), ("PSOPTICS", "'QA synthetic optics'"), ("FILTER", "'L'"), ("OBJECT", "'Synthetic QA'"),
            ("DATE-OBS", "'2026-11-28T00:0\(frame):00'"), ("IMAGETYP", "'\(role)'")]
        if !wcs { cards.append(("BAYERPAT", "'RGGB'")) }
        if wcs { cards += [("CTYPE1", "'RA---TAN'"), ("CTYPE2", "'DEC--TAN'"), ("CRVAL1", "10.6847"), ("CRVAL2", "41.269"),
            ("CRPIX1", String(Double(width + 1) / 2)), ("CRPIX2", String(Double(height + 1) / 2)),
            ("CD1_1", "-0.001"), ("CD1_2", "0"), ("CD2_1", "0"), ("CD2_2", "0.001"), ("RADESYS", "'ICRS'")] }
        var header = cards.map { ($0.0.padding(toLength: 8, withPad: " ", startingAt: 0) + "= " + $0.1).padding(toLength: 80, withPad: " ", startingAt: 0) }.joined()
        header += "END".padding(toLength: 80, withPad: " ", startingAt: 0)
        header = header.padding(toLength: ((header.utf8.count + 2879) / 2880) * 2880, withPad: " ", startingAt: 0)
        var data = Data(header.utf8)
        for channel in 0..<channels {
            for y in 0..<height {
                for x in 0..<width {
                    let dx = Double(x - width / 2), dy = Double(y - height / 2)
                    let cloud = exp(-(dx * dx + dy * dy) / Double(width * height) * 12)
                    let level = (role == "Bias" ? 10.0 : role == "Dark" ? 15.0 : 100.0) + Double(frame) + Double((x * 13 + y * 17) % 19) / 100
                    let sample = Float(wcs ? 0.01 + cloud * (0.15 - Double(channel) * 0.02) : level + cloud * 20)
                    var bits = sample.bitPattern.bigEndian
                    withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
                }
            }
        }
        data.append(Data(repeating: 0, count: (2880 - data.count % 2880) % 2880))
        try data.write(to: url)
    }
}
#endif
