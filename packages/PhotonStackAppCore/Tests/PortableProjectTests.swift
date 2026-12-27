import Foundation
import Testing
@testable import PhotonStackAppCore

@Test func portablePathsKeepVolumesAndRejectTraversal() throws {
    let root = URL(fileURLWithPath: "/relinked")
    let a = try #require(URL(string: "file:///D:/M31/Ha/light%201.fit"))
    let b = try #require(URL(string: "file:///D:/M31/OIII/light%201.fit"))
    let remote = try #require(URL(string: "file://NAS/share/M31/Ha/light%201.fit"))
    #expect(ProjectResourcePath(a)?.key == ProjectResourcePath(#"d:\M31\Ha\light 1.fit"#)?.key)
    #expect(ProjectResourcePath(remote)?.key == ProjectResourcePath(#"\\nas\share\M31\Ha\light 1.fit"#)?.key)
    #expect(ProjectResourcePath.referenceURL(#"\\NAS\share\M31\Ha\light 1.fit"#).flatMap { ProjectResourcePath($0)?.key } == ProjectResourcePath(remote)?.key)
    #expect(AssetRootMapping(originals: [a,b], destination: root).candidates(for: a).map(\.path) ==
            ["/relinked/Ha/light 1.fit", "/relinked/light 1.fit"])
    #expect(AssetRootMapping(originals: [a,remote], destination: root).candidates(for: remote).map(\.path) ==
            ["/relinked/light 1.fit"])
    #expect(ProjectResourcePath(#"/tmp/a\b.fit"#)?.name == #"a\b.fit"#)
    for invalid in [#"C:light.fit"#, #"C:\..\bad.tif"#, #"\\nas\share"#, #"\\?\D:\x"#,
                    #"E:\a:alt"#, "/a/../x", "a/../file", "/tmp/.", "/tmp/a\0b", "/"] {
        #expect(throws: (any Error).self) { try ProjectPackage.productURL(invalid, folder: UUID(), in: root) }
    }
}

@Test func foreignPackageResolvesOnlyVerifiedProductsAndRejectsAliases() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = UUID()
    let stored = #"c:\work\L 1.tiff"#
    let archived = try ProjectPackage.productURL(stored, folder: folder, in: root)
    try FileManager.default.createDirectory(at: archived.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data([1,2,3]).write(to: archived)
    let product = ProjectPackage.Product(folder: folder, digest: try ProjectPackage.digest(archived),
                                         generation: "legacy", archiveGeneration: nil)
    let original = try #require(URL(string: "file:///C:/work/L%201.tiff"))
    var project = PhotonStackProject()
    project.workspaceState = ProjectWorkspaceState(previewURL: original)
    project.artifacts = [ProcessingArtifact(kind: .editedImage, name: "L", outputURLs: [original])]
    project.editGraph.operations = [EditOperation(kind: .crop, parameters: ["output": "C:/work/L 1.tiff",
        "input": #"C:\source\L.fit"#, "aspect": "3:2", "futureKey": "unchanged"])]
    let package = ProjectPackage(project: project, products: [stored: product])
    let copy = try package.restore(in: root)
    #expect(copy.workspaceState?.previewURL == archived)
    #expect(copy.artifacts.first?.outputURLs == [archived])
    #expect(copy.editGraph.operations[0].parameters["output"] == archived.path)
    #expect(copy.editGraph.operations[0].parameters["futureKey"] == "unchanged")
    #expect(copy.editGraph.operations[0].parameters["input"] == #"C:\source\L.fit"#)
    #if !os(Windows)
    #expect(try EditDependencyGraph(copy.editGraph, assets: [], fallback: nil).replay(through: 0) == nil)
    #endif
    let conflict = ProjectPackage(project: project, products: [stored: product, "C:/work/L 1.tiff": product])
    #expect(throws: (any Error).self) { try conflict.restore(in: root) }
    try Data([9]).write(to: archived)
    #expect(throws: (any Error).self) { try package.restore(in: root) }
}

@Test func sharedEditRulesAndBranchRewiringPreserveLegacyInputs() throws {
    let a = EditOperation(kind: .crop, parameters: ["input": "/source", "output": "/a",
        "aspect": "2:1", "margin": "0.1", "futureKey": "opaque"])
    let b = EditOperation(kind: .preview, parameters: ["input": "/a", "output": "/b", "width": "640"])
    var graph = EditGraph(operations: [a,b])
    #expect(a.definition.editableParameters.map(\.key) == ["aspect", "margin"])
    #expect(a.definition.replacement(key: "margin", value: " 0.45 ") == "0.45")
    #expect(a.definition.replacement(key: "margin", value: "nan") == nil)
    #expect(a.definition.replacement(key: "futureKey", value: "new") == nil)
    #expect(b.definition.replacement(key: "width", value: "4097") == nil)
    var invalid = b
    invalid.parameters["width"] = "4192"
    #expect(invalid.definition.invalidParameter == "width")
    #expect(graph.linearBranch(containing: b.id)?.operationIDs == [a.id,b.id])
    let reordered = try #require(graph.rewiredOperations(operationIDs: [b.id,a.id], rootInputPath: "/source"))
    #expect(reordered[1].parameters["input"] == "/b" && reordered[1].parameters["futureKey"] == "opaque")
    graph.operations.append(EditOperation(kind: .sharpen, parameters: ["input": "/a"]))
    #expect(graph.linearBranch(containing: b.id) == nil)
    graph.operations = [a,b,EditOperation(kind: .stretch, parameters: ["output": "/a"])]
    #expect(graph.linearBranch(containing: a.id) == nil)
    graph.operations = [a,b]
    graph.operations[0].parameters["input"] = "/b"
    #expect(graph.linearBranch(containing: b.id) == nil)
}

@Test func legacyEditParametersKeepFallbacksAndProcessingLimits() {
    let options = EditParameters(["rawExposureBias": "20", "rawLinear": " YES ", "rawTint": "nan",
                                  "rawTemperature": " 1870 ", "rawBlackValue": "-0.5"])
    let defaults = RawProcessingOptions()
    let raw = options.rawOptions(defaults: defaults)
    #expect(raw.linearOutput)
    #expect(raw.manualWhiteBalanceTint == defaults.manualWhiteBalanceTint)
    #expect(raw.manualWhiteBalanceTemperature == 2000 && raw.exposureBias == 2 && raw.manualBlackLevel == 0)
    #expect(options.integer("rawTemperature", defaultValue: 0) == 1870)
    #expect(EditParameters(["rawLinear": "invalid"]).bool("rawLinear", defaultValue: true))
}
