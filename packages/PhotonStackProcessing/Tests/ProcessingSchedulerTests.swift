import Foundation
import os
import Testing
@testable import PhotonStackProcessing

private actor ExecutionOrder {
    var entries: [String] = []
    func append(_ label: String) { entries.append(label) }
}

@Test(.timeLimit(.minutes(1))) func schedulerReservesInteractiveAccessAndCancelsQueuedWork() async throws {
    let scheduler = ProcessingScheduler(cores: 6, memory: 8 << 30)
    let order = ExecutionOrder()
    let (started, signal) = AsyncStream<Void>.makeStream()
    let (gate, release) = AsyncStream<Void>.makeStream()
    let holder = Task {
        try await scheduler.run(.sequence) {
            signal.finish()
            for await _ in gate {}
        }
    }
    defer { release.finish() }
    for await _ in started {}
    let cancelled = Task {
        try await scheduler.run(.image) { await order.append("cancelled") }
    }
    while await scheduler.queuedCount != 1 { try await Task.sleep(for: .milliseconds(2)) }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    let background = Task {
        try await scheduler.run(.image, priority: .background) { await order.append("background") }
    }
    while await scheduler.queuedCount != 1 { try await Task.sleep(for: .milliseconds(2)) }
    let urgent = Task {
        try await scheduler.run(.sequence, priority: .high) { await order.append("urgent") }
    }
    while await scheduler.queuedCount != 2 { try await Task.sleep(for: .milliseconds(2)) }
    try await scheduler.run(.interactive) { await order.append("preview") }
    #expect(await scheduler.queuedCount == 2)
    release.finish()
    try await holder.value
    try await urgent.value
    try await background.value
    #expect(await order.entries == ["preview", "urgent", "background"])
    #expect(await scheduler.queuedCount == 0)
}

@Test(.timeLimit(.minutes(1))) func schedulerSharesLiveMemoryAndReturnsItOnCancellation() async throws {
    let gib: UInt64 = 1 << 30
    let budget = OSAllocatedUnfairLock(initialState: 6 * gib)
    let scheduler = ProcessingScheduler(cores: 9, memory: 16 * gib, memoryBudget: { budget.withLock { $0 } })
    let (started, signal) = AsyncStream<Void>.makeStream()
    let holder = Task {
        try await scheduler.runAdmitted(.image) { share in
            #expect(share == 2 * gib)
            signal.finish()
            try await Task.sleep(for: .seconds(30))
        }
    }
    defer { holder.cancel() }
    for await _ in started {}
    #expect(try await scheduler.runAdmitted(.image) { $0 } == 2 * gib)
    // A concurrent job would exceed the reduced budget. Cancelling a waiting
    // job must leave the holder's reservation intact.
    budget.withLock { $0 = 2 * gib }
    let cancelled = Task { try await scheduler.runAdmitted(.image) { $0 } }
    while await scheduler.queuedCount != 1 { try await Task.sleep(for: .milliseconds(2)) }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    let queued = Task { try await scheduler.runAdmitted(.image) { $0 } }
    while await scheduler.queuedCount != 1 { try await Task.sleep(for: .milliseconds(2)) }
    try await scheduler.run(.interactive) {}
    try await scheduler.run(.review) {}
    #expect(await scheduler.queuedCount == 1)
    holder.cancel()
    await #expect(throws: CancellationError.self) { try await holder.value }
    #expect(try await queued.value == gib)
    budget.withLock { $0 = 0 }
    #expect(try await scheduler.runAdmitted(.image) { $0 } == 0)
    budget.withLock { $0 = 6 * gib }
    #expect(try await scheduler.runAdmitted(.image) { $0 } == 2 * gib)
    #expect(try await scheduler.runAdmitted(.sequence) { $0 } == nil)
}

@Test func schedulerDistinguishesReadOnlyPreflightFromStacking() {
    let arguments = ["deep-sky", "--recipe", "r", "--output-dir", "out"]
    let preflight = ProcessingTask(arguments + ["--preflight"])
    #expect(preflight.work == .interactive && preflight.ownsOutput && !preflight.pauseAtCheckpoints)
    let analysis = ProcessingTask(arguments + ["--analyze-only"])
    #expect(analysis.work == .sequence && analysis.ownsOutput && analysis.pauseAtCheckpoints)
    let path = ProcessingTask(["deep-sky", "--recipe", "--preflight", "--output-dir", "out"])
    #expect(path.work == .sequence && path.pauseAtCheckpoints)
}

#if os(macOS)
@Test func schedulerPassesOptionalMemoryToImageWorker() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let executable = dir.appendingPathComponent("worker")
    try """
    #!/bin/sh
    [ -n "$PHOTONSTACK_OPTIONAL_MEMORY_BYTES" ] || exit 3
    echo "$PHOTONSTACK_OPTIONAL_MEMORY_BYTES" > allowance
    printf '%s\\n%s' "$PHOTONSTACK_SOURCE_STORAGE" "$PHOTONSTACK_WORK_STORAGE" > profiles
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let service = CLIProcessingService(executableURL: executable, workingDirectoryURL: dir)
    _ = try await service.runCLI(arguments: ["develop"])
    let value = try String(contentsOf: dir.appendingPathComponent("allowance"), encoding: .utf8)
    #expect(UInt64(value.trimmingCharacters(in: .whitespacesAndNewlines)) != nil)
    let profiles = try String(contentsOf: dir.appendingPathComponent("profiles"), encoding: .utf8)
    let environment = ProcessInfo.processInfo.environment
    let expected = ["PHOTONSTACK_SOURCE_STORAGE", "PHOTONSTACK_WORK_STORAGE"]
        .map { environment[$0] ?? "" }.joined(separator: "\n")
    #expect(profiles == expected)
}

@Test func workerControlBuffersBeforeLaunchAndDisconnectsCleanly() throws {
    let control = WorkerPauseControl()
    #expect(control.requestPause(true))
    let input = try control.connect()
    defer { try? input.close() }
    #expect(try input.read(upToCount: 1) == Data("P".utf8))
    #expect(control.requestPause(true))
    #expect(control.requestPause(false))
    #expect(try input.read(upToCount: 1) == Data("R".utf8))
    control.disconnect()
    #expect(try input.read(upToCount: 1) == nil)
}

@Test(.timeLimit(.minutes(1))) func cancelledPausedCLIReleasesAdmission() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let executable = dir.appendingPathComponent("worker")
    try """
    #!/bin/sh
    [ "$PHOTONSTACK_WORKER_CONTROL" = stdin-v1 ] || exit 3
    [ "$(dd bs=1 count=1 2>/dev/null)" = P ] || exit 4
    touch started
    read waiting
    """.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let service = CLIProcessingService(executableURL: executable, workingDirectoryURL: dir)
    let control = WorkerPauseControl()
    #expect(control.requestPause(true))
    let task = Task {
        try await WorkerPauseControl.$current.withValue(control) {
            try await service.runCLI(arguments: ["deep-sky", "--recipe", "r", "--output-dir", "result"])
        }
    }
    defer { task.cancel() }
    let marker = dir.appendingPathComponent("started").path
    for _ in 0..<300 {
        if FileManager.default.fileExists(atPath: marker) { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(FileManager.default.fileExists(atPath: marker))
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    try await ProcessingScheduler.shared.run(.sequence) {}
}
#endif

@Test func sequenceAdmissionUsesRealCommandAndSubcommandNames() {
    typealias Work = ProcessingScheduler.Work
    for command in ["frequency-stack", "mosaic", "master", "sensor-master-build", "calibration-resume",
                    "ser-extract", "time-series", "narrowband-stack"] {
        #expect(Work([command]) == .sequence)
    }
    #expect(Work(["artifacts", "clean-sequence"]) == .sequence)
    #expect(Work(["artifacts", "detect"]) == .image)
    #expect(Work(["develop"]) == .image)
    #expect(Work(["ser-inspect"]) == .interactive)
    #expect(Work(["review-preview"]) == .review)
    #expect(Work(["spcc-preview"]) == .review)
}

#if os(macOS)
@Test func rawReviewMemoryIsSingleUseAndDropsUnrelatedWork() throws {
    let memory = RawReviewMemory()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let review = ["deep-sky", "--recipe", "r", "--output-dir", dir.path, "--analyze-only"]
    let consume = ["deep-sky", "--recipe", "r", "--output-dir", "other", "--analysis-cache",
                   dir.appendingPathComponent("analysis-cache.bin").path]
    let transfer = try #require(memory.prepare(review))
    #expect(memory.prepare(consume) == nil)
    // A failed or unsupported analysis never allocates the object.
    memory.publish(transfer)
    #expect(memory.prepare(consume) == nil)
    #expect(memory.prepare(["deep-sky", "--preflight"]) == nil)
    #expect(memory.prepare(["deep-sky", "--from-master", "m", "--output-dir", "out"]) == nil)
    #expect(memory.prepare(["stack"]) == nil)
    #expect(ftruncate(transfer.file.fileDescriptor, 65536) == 0)
    memory.publish(transfer)
    #expect(memory.prepare(consume + ["--analysis-cache", "different"]) == nil)
    #expect(memory.prepare(consume) == nil)
    memory.publish(transfer)
    memory.discard()
    #expect(memory.prepare(consume) == nil)
    memory.publish(transfer)
    if let taken = memory.prepare(consume) {
        #expect(taken.file === transfer.file)
        #expect(taken.publishAt == nil)
        #expect(memory.prepare(consume) == nil)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_TEST_RAW_RECIPE"] != nil))
func bundledWorkerReusesSelectedRawPixelsAfterReview() async throws {
    let env = ProcessInfo.processInfo.environment
    let worker = URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_CLI"]))
    let recipe = URL(fileURLWithPath: try #require(env["PHOTONSTACK_TEST_RAW_RECIPE"]))
    let service = CLIProcessingService(bundledWorker: worker)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let review = root.appendingPathComponent("review")
    defer { try? FileManager.default.removeItem(at: root) }
    let control = WorkerPauseControl()
    #expect(control.requestPause(true))
    let task = Task {
        try await WorkerPauseControl.$current.withValue(control) {
            try await service.deepSky(recipe: recipe, outputDirectory: review, analyzeOnly: true, computeBackend: .automatic)
        }
    }
    defer { task.cancel() }
    try await Task.sleep(for: .milliseconds(350))
    #expect(control.requestPause(false))
    let assessed = try await task.value
    let cache = URL(fileURLWithPath: try #require(assessed.analysisCache))
    let output = root.appendingPathComponent("stack")
    let result = try await service.deepSky(recipe: recipe, outputDirectory: output, analyzeOnly: false,
                                           computeBackend: .automatic, analysisCache: cache)
    #expect(result.analysisReused == true)
    #expect(result.selectedCount == assessed.selectedCount)
    let profile = try JSONSerialization.jsonObject(with: Data(contentsOf: output.appendingPathComponent("performance.json")))
    let io = try #require((profile as? [String: Any])?["io"] as? [String: Any])
    let hits = try #require(io["reviewHits"] as? Int)
    let reads = try #require(io["lightReads"] as? Int)
    #expect(hits > 0)
    #expect(hits + reads == result.selectedCount)
    #expect(!FileManager.default.fileExists(atPath: output.appendingPathComponent(".aligned-work").path))
    print("RAW review reused", hits, "decoded", reads, "selected", result.selectedCount)
}
#endif
