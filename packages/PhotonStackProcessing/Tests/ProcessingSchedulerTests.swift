import Foundation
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

#if os(macOS)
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
