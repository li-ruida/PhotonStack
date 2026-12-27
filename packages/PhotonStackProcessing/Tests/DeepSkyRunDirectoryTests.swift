import Foundation
import Testing
@testable import PhotonStackProcessing

@Test func interruptedWorkerRecoveryIsBoundedAndIgnoresUnrelatedOrLinkedRuns() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let recipe = "input \"A\"\nregistration.model \"affine\"\n"
    let first = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe, backend: .cpu, previous: nil)
    #expect(first.candidate == nil)
    let files = FileManager.default
    try files.createDirectory(at: first.output, withIntermediateDirectories: false)
    let cache = first.output.appendingPathComponent("analysis-cache.bin")
    try Data(repeating: 1, count: 80).write(to: cache)
    let partial = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe, backend: .cpu, previous: nil)
    #expect(partial.candidate == nil)
    try Data(repeating: 1, count: 65).write(to: cache.appendingPathExtension("sha256"))
    let retry = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe + "stack.sigma-low \"3\"\n",
                                                     backend: .cpu, previous: nil)
    #expect(retry.output != first.output)
    #expect(retry.candidate?.resolvingSymlinksInPath().path == cache.resolvingSymlinksInPath().path)
    let fresh = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe, backend: .cpu,
                                                     previous: cache.path, forceFresh: true)
    #expect(fresh.candidate == nil && fresh.output != first.output)
    #expect(files.fileExists(atPath: cache.path))
    let changed = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe + "input \"B\"\n",
                                                       backend: .cpu, previous: nil)
    #expect(changed.candidate == nil)
    let other = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe, backend: .metal, previous: nil)
    #expect(other.candidate == nil)
    try files.moveItem(at: first.output, to: changed.output)
    try files.createSymbolicLink(at: first.output, withDestinationURL: changed.output)
    let linked = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe, backend: .cpu, previous: nil)
    #expect(linked.candidate == nil)
    try files.createDirectory(at: retry.output, withIntermediateDirectories: false)
    try files.createSymbolicLink(at: retry.output.appendingPathComponent("analysis-cache.bin"), withDestinationURL: cache)
    let symlink = try await DeepSkyRunDirectory.prepare(in: root, recipe: recipe, backend: .cpu, previous: nil)
    #expect(symlink.candidate == nil)
}
