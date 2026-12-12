import Foundation
import PhotonStackAppCore
import Testing
@testable import PhotonStackProcessing

@Test func deepSkyRecordedExportPreservesHistoryAcrossEngineBuildAndBackendChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonStackRecordedExport-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let light = root.appendingPathComponent("light.fits"), dark = root.appendingPathComponent("dark.fits")
    let engine = root.appendingPathComponent("engine"), output = root.appendingPathComponent("developed.tiff")
    let reportURL = root.appendingPathComponent("app-report.json")
    for file in [light, dark, engine, output] { try Data("original".utf8).write(to: file) }
    let recipe = "PHOTONSTACK_DEEP_SKY_RECIPE 1\n"
    let inspected = try JSONDecoder().decode(DeepSkyInspectedRecipe.self, from: JSONSerialization.data(withJSONObject: [
        "version": 1, "inputs": [light.path], "recipe": recipe,
        "values": ["calibration.darks": "\"\(dark.path)\""]
    ]))
    let report = try JSONDecoder().decode(DeepSkyReport.self, from: JSONSerialization.data(withJSONObject: [
        "version": 1, "success": true, "analysisOnly": false, "inputCount": 0, "selectedCount": 0, "referenceIndex": 0,
        "recipe": recipe, "errorCode": "", "message": "", "master": "", "backgroundMaster": "", "developed": output.path,
        "rejectionLow": "", "rejectionHigh": "", "frames": []
    ]))
    var prepared = try await DeepSkyResultReuse.prepare(inspected, buildIdentity: "build-a", engine: engine)
    prepared.computeBackend = .cpu
    try JSONEncoder().encode(report).write(to: reportURL)
    try await DeepSkyResultReuse.publish(prepared, report: report, reportURL: reportURL)
    func strict(build: String = "build-a", backend: DeepSkyComputeBackend = .cpu) async throws -> URL? {
        try await DeepSkyResultReuse.validatedOutput(reportURL: reportURL, recipe: recipe, output: output,
            buildIdentity: build, engine: engine, computeBackend: backend)
    }
    func exported(recipe requested: String? = nil) async throws -> URL? {
        try await DeepSkyResultReuse.validatedOutput(reportURL: reportURL, recipe: requested ?? recipe, output: output,
            buildIdentity: "build-b", engine: engine, computeBackend: .metal, validationMode: .recordedExport)
    }
    #expect(try await strict() == output)
    #expect(try await strict(build: "build-b") == nil)
    #expect(try await strict(backend: .metal) == nil)
    try Data("newbuild".utf8).write(to: engine)
    #expect(try await strict() == nil)
    #expect(try await exported() == output)
    #expect(try await exported(recipe: recipe + "changed") == nil)
    // File-version cache entries cannot mask same-size mutations with restored mtimes.
    for file in [light, dark, output, reportURL] {
        let original = try Data(contentsOf: file)
        let date = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
        var changed = original; changed[0] ^= 1
        try changed.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        #expect(try await exported() == nil, "Recorded export must reject changed \(file.lastPathComponent)")
        try original.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        #expect(try await exported() == output)
    }
    let receiptURL = root.appendingPathComponent(DeepSkyResultReuse.receiptFileName)
    let originalReceipt = try Data(contentsOf: receiptURL)
    for bytes in [Data("broken".utf8), Data(#"{"version":1}"#.utf8)] {
        try bytes.write(to: receiptURL)
        #expect(try await exported() == nil)
    }
    try originalReceipt.write(to: receiptURL)
    try FileManager.default.removeItem(at: receiptURL)
    #expect(try await exported() == nil)
}

@Test func deepSkyRecordedExportRejectsRetargetedSourceWithIdenticalBytes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PhotonStackRecordedExportAlias-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = root.appendingPathComponent("first.fits"), second = root.appendingPathComponent("second.fits")
    let alias = root.appendingPathComponent("source.fits"), engine = root.appendingPathComponent("engine")
    let output = root.appendingPathComponent("developed.tiff"), reportURL = root.appendingPathComponent("app-report.json")
    for file in [first, second, engine, output] { try Data("unchanged".utf8).write(to: file) }
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)
    let recipe = "PHOTONSTACK_DEEP_SKY_RECIPE 1\n"
    let prepared = try await DeepSkyResultReuse.prepare(recipe: recipe, paths: [alias.path], buildIdentity: "old", engine: engine)
    let report = try JSONDecoder().decode(DeepSkyReport.self, from: JSONSerialization.data(withJSONObject: [
        "version": 1, "success": true, "analysisOnly": false, "inputCount": 0, "selectedCount": 0, "referenceIndex": 0,
        "recipe": recipe, "errorCode": "", "message": "", "master": "", "backgroundMaster": "", "developed": output.path,
        "rejectionLow": "", "rejectionHigh": "", "frames": []
    ]))
    try JSONEncoder().encode(report).write(to: reportURL)
    try await DeepSkyResultReuse.publish(prepared, report: report, reportURL: reportURL)
    func exported() async throws -> URL? {
        try await DeepSkyResultReuse.validatedOutput(reportURL: reportURL, recipe: recipe, output: output,
            buildIdentity: "new", engine: engine, validationMode: .recordedExport)
    }
    #expect(try await exported() == output)
    try FileManager.default.removeItem(at: alias)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: second)
    #expect(try await exported() == nil)
}
