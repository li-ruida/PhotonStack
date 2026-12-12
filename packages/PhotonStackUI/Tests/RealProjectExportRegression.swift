import CryptoKit
import Foundation
import ImageIO
import PhotonStackAppCore
import PhotonStackProcessing
import PhotonStackUI
import Testing

private actor RealExportSettingsStore: AppSettingsStoring {
    private var settings = AppSettings(autosaveEnabled: false, language: .english)
    private(set) var saves = 0
    func load() -> AppSettings { settings }
    func save(_ value: AppSettings) { settings = value; saves += 1 }
}

private func realExportDigest(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var digest = SHA256()
    while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty { digest.update(data: bytes) }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
}

private func realExportImageProperties(_ url: URL) throws -> [String: Int] {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw CocoaError(.fileReadCorruptFile) }
    return ["width": width, "height": height, "depth": properties[kCGImagePropertyDepth] as? Int ?? 0]
}

/// Opt-in export of a saved real project. It never opens/saves the source project
/// in the model. All replay products use a new explicit directory; a guarded CLI
/// rejects deep-sky entirely so a cache miss cannot silently restack the source.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_REAL_EXPORT_PROJECT"] != nil)) @MainActor
func savedRealProjectExportsDenoisedFullResolutionWithoutRestacking() async throws {
    let environment = ProcessInfo.processInfo.environment
    let projectURL = URL(fileURLWithPath: try #require(environment["PHOTONSTACK_REAL_EXPORT_PROJECT"]))
    let root = URL(fileURLWithPath: try #require(environment["PHOTONSTACK_REAL_EXPORT_ROOT"]))
    let cli = URL(fileURLWithPath: try #require(environment["PHOTONSTACK_TEST_CLI"]))
    let outputRootAlreadyExists = FileManager.default.fileExists(atPath: root.path)
    try #require(!outputRootAlreadyExists)
    let project = try await ProjectRepository().load(from: projectURL.deletingLastPathComponent())
    let stack = try #require(project.editGraph.operations.first { $0.kind == .stack && $0.parameters["mode"] == "deepSkyRecipe" })
    let denoise = try #require(project.editGraph.operations.last { $0.kind == .denoise && $0.isEnabled })
    let reportURL = URL(fileURLWithPath: try #require(stack.parameters["report"]))
    let developed = URL(fileURLWithPath: try #require(stack.parameters["output"]))
    let preview = try #require(project.workspaceState?.previewURL)
    let recipe = reportURL.deletingLastPathComponent().appendingPathComponent("recipe.txt")
    let receipt = reportURL.deletingLastPathComponent().appendingPathComponent(DeepSkyResultReuse.receiptFileName)
    let receiptData = try Data(contentsOf: receipt)
    let receiptObject = try #require(JSONSerialization.jsonObject(with: receiptData) as? [String: Any])
    let receiptSources = try #require(receiptObject["sources"] as? [[String: Any]])
    let report = try JSONDecoder().decode(DeepSkyReport.self, from: Data(contentsOf: reportURL))
    let sampleIndices = Set([0, project.assets.count / 2, project.assets.count - 1])
    var sourceKeys = [projectURL, reportURL, recipe, receipt, developed, preview]
    if !report.master.isEmpty { sourceKeys.append(URL(fileURLWithPath: report.master)) }
    sourceKeys += sampleIndices.sorted().filter { project.assets.indices.contains($0) }.map { project.assets[$0].originalURL }
    let protectedURLs = Array(Set(sourceKeys)).sorted { $0.path < $1.path }
    let before = try await Task.detached(priority: .utility) {
        try Dictionary(uniqueKeysWithValues: protectedURLs.map { ($0.path, try realExportDigest($0)) })
    }.value
    let expected = try realExportImageProperties(developed)
    let previewDimensions = try realExportImageProperties(preview)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let guardedCLI = root.appendingPathComponent("guarded-cli.py")
    let commandLog = root.appendingPathComponent("cli-commands.jsonl")
    let configuration: [String: Any] = ["cli": cli.path, "root": root.path, "log": commandLog.path]
    try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys])
        .write(to: root.appendingPathComponent("cli-guard.json"), options: .atomic)
    let wrapper = """
    #!/usr/bin/python3
    import json, os, sys, time
    with open(os.path.join(os.path.dirname(__file__), "cli-guard.json")) as f:
        config = json.load(f)
    args = sys.argv[1:]
    reason = None
    if not args or "deep-sky" in args:
        reason = "deep-sky is forbidden: never restack the real source project"
    elif args[0] not in {"denoise", "convert", "inspect", "histogram", "preview"}:
        reason = "command not allowed by real-project export regression"
    root = os.path.realpath(config["root"])
    for i, arg in enumerate(args):
        if arg in {"--output", "--output-dir"}:
            if i + 1 >= len(args) or os.path.commonpath([root, os.path.realpath(args[i + 1])]) != root:
                reason = "output is outside the isolated regression directory"
    with open(config["log"], "a") as f:
        f.write(json.dumps({"argv": args, "allowed": reason is None, "reason": reason,
                            "startedAtUnix": time.time()}) + "\\n")
    if reason:
        print(reason, file=sys.stderr)
        sys.exit(73)
    os.execv(config["cli"], [config["cli"], *args])
    """
    try wrapper.write(to: guardedCLI, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: guardedCLI.path)
    let settings = RealExportSettingsStore()
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        exportOptions: ExportOptions(bitDepth: .sixteen, colorSpace: .srgb),
        processingService: CLIProcessingService(executableURL: guardedCLI), settingsRepository: settings,
        previewDirectory: root.appendingPathComponent("isolated-previews"), cacheBuildIdentity: "real-export-regression-current-build")
    try #require(model.previewURL == preview && model.currentInputURL == preview)
    let eligible = model.canExportCurrentImage
    try #require(eligible)
    let output = root.appendingPathComponent("M31-denoised-full-resolution.tiff")
    var ticks: [ContinuousClock.Instant] = [.now]
    let heartbeat = Task { @MainActor in
        while !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
            ticks.append(.now)
        }
    }
    await Task.yield()
    let start = ContinuousClock.now
    await model.exportCurrentImage(to: output)
    let finish = ContinuousClock.now
    ticks.append(finish)
    heartbeat.cancel()
    await heartbeat.value
    func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1e15
    }
    let gaps = zip(ticks, ticks.dropFirst()).map { milliseconds($0.duration(to: $1)) }
    let elapsed = milliseconds(start.duration(to: finish)) / 1_000
    let after = try await Task.detached(priority: .utility) {
        try Dictionary(uniqueKeysWithValues: protectedURLs.map { ($0.path, try realExportDigest($0)) })
    }.value
    let commands: [[String: Any]] = try String(contentsOf: commandLog, encoding: .utf8)
        .split(separator: "\n").map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
    let argumentLists = commands.compactMap { $0["argv"] as? [String] }
    let noRestacking = argumentLists.allSatisfy { !$0.contains("deep-sky") } && commands.allSatisfy { ($0["allowed"] as? Bool) == true }
    let sidecarURL = output.appendingPathExtension("photonstack.json")
    let sidecar = (try? Data(contentsOf: sidecarURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let sidecarOperations = sidecar?["operations"] as? [[String: Any]] ?? []
    let outputProperties = (try? realExportImageProperties(output)) ?? [:]
    let outputHash = try? realExportDigest(output)
    let settingsSaves = await settings.saves
    let summary: [String: Any] = [
        "project": projectURL.path, "assetCount": project.assets.count, "receiptSourceCount": receiptSources.count,
        "output": output.path, "elapsedSeconds": elapsed, "mainActorHeartbeatIntervalMs": 20,
        "mainActorHeartbeatMaxGapMs": gaps.max() ?? 0, "mainActorHeartbeatGapsMs": gaps,
        "heartbeatScope": "20 ms MainActor scheduling probe during export; not native click-to-frame latency",
        "sourceImage": expected, "previewImage": previewDimensions, "exportedImage": outputProperties,
        "error": model.errorMessage ?? "", "commands": commands, "noDeepSkyCommand": noRestacking,
        "sourceKeysBeforeSHA256": before, "sourceKeysAfterSHA256": after, "sourceKeysUnchanged": before == after,
        "outputSHA256": outputHash ?? "", "engineSHA256": try realExportDigest(cli),
        "sidecarExists": sidecar != nil, "settingsSaveCount": settingsSaves,
        "editGraphUnchanged": model.project.editGraph == project.editGraph,
        "previewUnchanged": model.previewURL == preview, "currentInputUnchanged": model.currentInputURL == preview]
    try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        .write(to: root.appendingPathComponent("verification.json"), options: .atomic)
    print("REAL_PROJECT_EXPORT elapsed=\(elapsed)s heartbeatMaxGap=\(gaps.max() ?? 0)ms commands=\(argumentLists.map { $0.first ?? "" })")
    #expect(model.errorMessage == nil)
    #expect(noRestacking)
    #expect(argumentLists.contains { $0.first == "denoise" })
    #expect(argumentLists.contains { $0.first == "convert" })
    #expect(outputProperties["width"] == expected["width"] && outputProperties["height"] == expected["height"])
    #expect(outputProperties["depth"] == 16)
    #expect(sidecar?["projectID"] as? String == project.id.uuidString)
    #expect(sidecarOperations.contains { $0["id"] as? String == denoise.id.uuidString && $0["kind"] as? String == "denoise" })
    #expect(before == after)
    #expect(settingsSaves == 0)
    #expect(model.project.editGraph == project.editGraph && model.previewURL == preview && model.currentInputURL == preview)
    if let source = CGImageSourceCreateWithURL(output as CFURL, nil) {
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == expected["width"] && decoded.height == expected["height"] && decoded.bitsPerComponent == 16)
    } else { Issue.record("Exported TIFF could not be decoded") }
}
