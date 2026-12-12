import CryptoKit
import Foundation
import PhotonStackAppCore
import Testing
@testable import PhotonStackProcessing

private struct RunDigestFixture {
    let root: URL
    let light: URL
    let engine: URL
    let output: URL
    let recipe: String
    let pending: DeepSkyResultReuse.PendingRun

    init(alias: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonStackRunDigests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = root.appendingPathComponent("original.fits")
        try Data("original pixels".utf8).write(to: original)
        light = alias ? root.appendingPathComponent("alias.fits") : original
        if alias { try FileManager.default.createSymbolicLink(at: light, withDestinationURL: original) }
        engine = root.appendingPathComponent("engine")
        output = root.appendingPathComponent("developed.tiff")
        try Data("engine".utf8).write(to: engine)
        try Data("image".utf8).write(to: output)
        recipe = "PHOTONSTACK_DEEP_SKY_RECIPE 1\ninput \"\(light.path)\"\noutput.save-denoise-stages \"off\"\n"
        pending = try DeepSkyResultReuse.prepareRun(recipe: recipe, paths: [light.path], inputs: [light.path],
                                                   buildIdentity: "test-build", engine: engine)
    }

    func report(hash: String? = nil, input: String? = nil) throws -> DeepSkyReport {
        let source = try #require(pending.sources.first)
        var frame: [String: Any] = [
            "index": 0, "input": input ?? source.canonicalPath,
            "bytes": source.version.size, "modifiedTicks": try #require(source.version.modifiedTicks),
            "reference": true, "usable": true, "selected": true, "recommendedKeep": true, "temporalAvailable": true,
            "sky": 1, "noise": 1, "noiseRatio": 1, "coverage": 1, "fwhm": 2, "eccentricity": 0.1,
            "starCount": 10, "starsMeasured": true, "matches": 10, "positiveFraction": 0,
            "negativeFraction": 0, "residualRms": 0, "rejectedLowSamples": 0, "rejectedHighSamples": 0,
            "stackComparedSamples": 1, "errorCode": "", "message": "", "reasons": [], "warnings": [], "trails": []
        ]
        if let hash { frame["sha256"] = hash }
        return try JSONDecoder().decode(DeepSkyReport.self, from: JSONSerialization.data(withJSONObject: [
            "version": 1, "success": true, "analysisOnly": false, "inputCount": 1, "selectedCount": 1,
            "referenceIndex": 0, "recipe": recipe, "errorCode": "", "message": "", "master": "",
            "backgroundMaster": "", "developed": output.path, "rejectionLow": "", "rejectionHigh": "", "frames": [frame]
        ]))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func runDigest(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
}

@Test func deepSkyRunDigestsReuseFreshEngineHashesAndPublishVerifiedReceipt() async throws {
    let fixture = try RunDigestFixture(alias: true)
    defer { fixture.remove() }
    let hash = try runDigest(fixture.light)
    let report = try fixture.report(hash: hash)
    let prepared = try await DeepSkyResultReuse.completeRun(fixture.pending, report: report) { _ in
        Issue.record("A fresh engine hash must avoid reading the light's contents again")
        throw DeepSkyRecipeError.invalidReport
    }
    #expect(prepared.sources.first?.sha256 == hash)
    #expect(prepared.sources.first?.path == fixture.light.path)
    #expect(prepared.sources.first?.resolvedPath == fixture.light.resolvingSymlinksInPath().path)
    let reportURL = fixture.root.appendingPathComponent("app-report.json")
    try JSONEncoder().encode(report).write(to: reportURL)
    try await DeepSkyResultReuse.publish(prepared, report: report, reportURL: reportURL)
    #expect(try await DeepSkyResultReuse.validatedOutput(reportURL: reportURL, recipe: fixture.recipe,
        output: fixture.output, buildIdentity: "test-build", engine: fixture.engine) == fixture.output)
    // Seeding the digest cache must not conceal a later same-size content change.
    let original = try Data(contentsOf: fixture.light)
    let date = try #require(FileManager.default.attributesOfItem(atPath: fixture.light.path)[.modificationDate] as? Date)
    var changed = original; changed[0] ^= 1
    try changed.write(to: fixture.light)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: fixture.light.path)
    #expect(try await DeepSkyResultReuse.validatedOutput(reportURL: reportURL, recipe: fixture.recipe,
        output: fixture.output, buildIdentity: "test-build", engine: fixture.engine) == nil)
}

@Test(arguments: [false, true])
func deepSkyRunDigestsFallBackForOlderEnginesAndEmptyHashes(empty: Bool) async throws {
    let fixture = try RunDigestFixture()
    defer { fixture.remove() }
    let report = try fixture.report(hash: empty ? "" : nil)
    let prepared = try await DeepSkyResultReuse.completeRun(fixture.pending, report: report)
    #expect(try prepared.sources.first?.sha256 == runDigest(fixture.light))
}

@Test(arguments: ["content", "alias", "replacement", "engine"])
func deepSkyRunDigestsRejectFileGenerationChanges(change: String) async throws {
    let fixture = try RunDigestFixture(alias: change == "alias")
    defer { fixture.remove() }
    let report = try fixture.report(hash: runDigest(fixture.light))
    let target = change == "engine" ? fixture.engine : fixture.light
    let date = try #require(FileManager.default.attributesOfItem(atPath: target.path)[.modificationDate] as? Date)
    let data = try Data(contentsOf: target)
    if change == "alias" {
        let other = fixture.root.appendingPathComponent("other.fits")
        try data.write(to: other)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: other.path)
        try FileManager.default.removeItem(at: target)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: other)
    } else if change == "replacement" {
        try data.write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
    } else {
        var changed = data; changed[0] ^= 1
        try changed.write(to: target)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
    }
    await #expect(throws: DeepSkyRecipeError.inputsChanged) {
        _ = try await DeepSkyResultReuse.completeRun(fixture.pending, report: report)
    }
}

@Test(arguments: ["unknown", "duplicate", "malformed", "size", "mtime", "recipe"])
func deepSkyRunDigestsRejectUnmatchedEngineEvidence(change: String) async throws {
    let fixture = try RunDigestFixture()
    defer { fixture.remove() }
    var report = try fixture.report(hash: runDigest(fixture.light))
    switch change {
    case "unknown": report.frames[0].input = fixture.root.appendingPathComponent("other.fits").path
    case "duplicate": report.frames.append(report.frames[0]); report.inputCount = 2; report.selectedCount = 2
    case "malformed": report.frames[0].sha256 = String(repeating: "z", count: 64)
    case "size": report.frames[0].bytes += 1
    case "mtime": report.frames[0].modifiedTicks += 1
    default: report.recipe = report.recipe.replacingOccurrences(of: fixture.light.path, with: fixture.engine.path)
    }
    await #expect(throws: DeepSkyRecipeError.invalidReport) {
        _ = try await DeepSkyResultReuse.completeRun(fixture.pending, report: report)
    }
}

@Test func deepSkyRunDigestsCheckGenerationAfterFallbackReads() async throws {
    let fixture = try RunDigestFixture()
    defer { fixture.remove() }
    let report = try fixture.report()
    await #expect(throws: DeepSkyRecipeError.inputsChanged) {
        _ = try await DeepSkyResultReuse.completeRun(fixture.pending, report: report) { url in
            let hash = try runDigest(url)
            try Data("changed pixels!".utf8).write(to: url)
            return hash
        }
    }
}

@Test func deepSkyRunDigestsStillReadCalibrationSourcesWithoutEngineHashes() async throws {
    let fixture = try RunDigestFixture()
    defer { fixture.remove() }
    let dark = fixture.root.appendingPathComponent("dark.fits")
    try Data("calibration pixels".utf8).write(to: dark)
    let recipe = fixture.recipe + "calibration.darks \"\\\"\(dark.path)\\\"\"\n"
    let pending = try DeepSkyResultReuse.prepareRun(recipe: recipe, paths: [fixture.light.path, dark.path],
        inputs: [fixture.light.path], buildIdentity: "test-build", engine: fixture.engine)
    var report = try fixture.report(hash: runDigest(fixture.light))
    report.recipe = recipe
    let prepared = try await DeepSkyResultReuse.completeRun(pending, report: report) { url in
        #expect(url == dark)
        return try runDigest(url)
    }
    #expect(try prepared.sources.first(where: { $0.path == dark.path })?.sha256 == runDigest(dark))
}

@Test(arguments: [false, true])
func deepSkyRunDigestsServicePublishesReceiptWithCurrentAndOlderEngineReports(hasHash: Bool) async throws {
    let fixture = try RunDigestFixture()
    defer { fixture.remove() }
    let output = fixture.root.appendingPathComponent("run")
    let recipeURL = fixture.root.appendingPathComponent("recipe.txt")
    try fixture.recipe.write(to: recipeURL, atomically: true, encoding: .utf8)
    var report = try fixture.report(hash: hasHash ? runDigest(fixture.light) : nil)
    report.master = output.appendingPathComponent("master.fits").path
    report.backgroundMaster = output.appendingPathComponent("background.fits").path
    report.developed = output.appendingPathComponent("developed.tiff").path
    try JSONEncoder().encode(report).write(to: fixture.root.appendingPathComponent("reply.json"))
    let script = """
    #!/bin/sh
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "--output-dir" ]; then output="$2"; shift; fi
      shift
    done
    mkdir -p "$output"
    printf master > "$output/master.fits"
    printf background > "$output/background.fits"
    printf developed > "$output/developed.tiff"
    cat "$PWD/reply.json"
    """
    try script.write(to: fixture.engine, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.engine.path)
    let service = CLIProcessingService(executableURL: fixture.engine)
    let completed = try await service.deepSky(recipe: recipeURL, outputDirectory: output, analyzeOnly: false,
                                              buildIdentity: "test-build")
    let reportURL = output.appendingPathComponent("app-report.json")
    #expect(FileManager.default.fileExists(atPath: output.appendingPathComponent(DeepSkyResultReuse.receiptFileName).path))
    #expect(try await service.reusableDeepSkyResult(reportURL: reportURL, recipe: completed.recipe,
        output: URL(fileURLWithPath: completed.developed), buildIdentity: "test-build") != nil)
}

@Test func deepSkyRunDigestsRequirePOSIXCanonicalInputEvenWhenFoundationUsesAnotherSpelling() async throws {
    let fixture = try RunDigestFixture(alias: true)
    defer { fixture.remove() }
    let hash = try runDigest(fixture.light)
    let report = try fixture.report(hash: hash)
    let prepared = try await DeepSkyResultReuse.completeRun(fixture.pending, report: report)
    // Temporary files exercise /private/var versus /var on macOS. The stored
    // receipt keeps Foundation's spelling; the fresh CLI evidence stays POSIX.
    #expect(prepared.sources.first?.resolvedPath == fixture.light.resolvingSymlinksInPath().standardizedFileURL.path)
    let aliasedReport = try fixture.report(hash: hash, input: fixture.light.path)
    await #expect(throws: DeepSkyRecipeError.invalidReport) {
        _ = try await DeepSkyResultReuse.completeRun(fixture.pending, report: aliasedReport)
    }
}
