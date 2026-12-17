import Foundation
import ImageIO
import os
import PhotonStackAppCore

#if os(macOS)
import Darwin

struct AtomicOutputTransaction: Sendable {
    let destinationURL: URL
    let temporaryURL: URL
    let processArguments: [String]
    let isDirectory: Bool
    let requiresNewDestination: Bool
    private let mayCleanStaging = OSAllocatedUnfairLock(initialState: true)

    init?(arguments: [String], workingDirectory: URL, externalOutputIndex: Int? = nil) {
        // These workflows own their new directories and durable journals.
        // Moving generic staging directories breaks stored paths; deleting
        // them on failure/cancellation also destroys resumable completed work.
        if externalOutputIndex == nil && (arguments.first == "deep-sky" || arguments.first == "calibration-run") { return nil }
        let outputIndex: Int
        let isDirectory: Bool
        if let externalOutputIndex, arguments.indices.contains(externalOutputIndex) {
            outputIndex = externalOutputIndex - 1
            isDirectory = false
        } else if let index = arguments.firstIndex(of: "--output"),
           arguments.indices.contains(index + 1) {
            outputIndex = index
            isDirectory = false
        } else if let index = arguments.firstIndex(of: "--output-dir"),
                  arguments.indices.contains(index + 1) {
            outputIndex = index
            isDirectory = true
        } else {
            return nil
        }

        let destinationURL = URL(
            fileURLWithPath: arguments[outputIndex + 1],
            relativeTo: workingDirectory
        ).standardizedFileURL
        let extensionSuffix = destinationURL.pathExtension.isEmpty
            ? ""
            : ".\(destinationURL.pathExtension)"
        let baseName = destinationURL.deletingPathExtension().lastPathComponent
        let temporaryURL = destinationURL.deletingLastPathComponent().appendingPathComponent(
            ".\(baseName).photonstack-output-\(UUID().uuidString)\(extensionSuffix)"
        )
        var processArguments = arguments
        processArguments[outputIndex + 1] = temporaryURL.path

        self.destinationURL = destinationURL
        self.temporaryURL = temporaryURL
        self.processArguments = processArguments
        self.isDirectory = isDirectory
        self.requiresNewDestination = externalOutputIndex != nil || Self.requiresNewOutput(arguments)
    }

    private static func requiresNewOutput(_ arguments: [String]) -> Bool {
        guard let command = arguments.first else { return false }
        if command == "convert" && arguments.contains("--fits-original") { return true }
        if command == "develop" { return arguments.contains("--statistics-reference") }
        if ["spcc", "star-layers", "background-review", "frequency-stack", "suppress-grid",
            "review-preview", "denoise-nonlocal", "calibration-declare", "sensor-quality",
            "ser-extract", "plugin-run", "time-series"].contains(command) { return true }
        return ["spcc-", "sky-annotat", "plate-solve", "ghs-", "psf-", "channel-",
                "narrowband-", "sensor-master-", "xisf-"].contains { command.hasPrefix($0) }
    }

    func commit() throws {
        var prior = stat()
        if isDirectory, lstat(destinationURL.path, &prior) == 0 {
            guard prior.st_mode & S_IFMT == S_IFDIR else {
                throw ProcessingServiceError.outputCommitFailed(path: destinationURL.path, reason: "Expected a directory")
            }
            if requiresNewDestination {
                throw ProcessingServiceError.outputCommitFailed(path: destinationURL.path, reason: "Output already exists")
            }
            var staged = stat()
            guard lstat(temporaryURL.path, &staged) == 0, staged.st_mode & S_IFMT == S_IFDIR else {
                throw ProcessingServiceError.outputCommitFailed(path: temporaryURL.path, reason: "Expected a staged directory")
            }
            func swapped() -> Bool {
                Darwin.renamex_np(temporaryURL.path, destinationURL.path, UInt32(RENAME_SWAP)) == 0
            }
            func matches(_ url: URL, _ expected: stat) -> Bool {
                var actual = stat()
                return lstat(url.path, &actual) == 0 && actual.st_dev == expected.st_dev &&
                    actual.st_ino == expected.st_ino && actual.st_mode & S_IFMT == S_IFDIR
            }
            guard swapped() else {
                throw ProcessingServiceError.outputCommitFailed(path: destinationURL.path, reason: String(cString: strerror(errno)))
            }
            guard matches(temporaryURL, prior) else {
                // The object displaced by the swap changed after validation.
                let restored = matches(destinationURL, staged) && swapped()
                if !restored { mayCleanStaging.withLock { $0 = false } }
                throw ProcessingServiceError.outputCommitFailed(path: destinationURL.path, reason: restored
                    ? "Destination changed during publication" : "Destination changed. Displaced entry preserved at \(temporaryURL.path)")
            }
            try? FileManager.default.removeItem(at: temporaryURL)
            return
        }

        let result = temporaryURL.withUnsafeFileSystemRepresentation { temporaryPath in
            destinationURL.withUnsafeFileSystemRepresentation { destinationPath in
                guard let temporaryPath, let destinationPath else {
                    errno = EINVAL
                    return Int32(-1)
                }
                // Preserve commands' explicit new-output contract after
                // staging, including files created while the CLI was running.
                if requiresNewDestination || isDirectory {
                    return Darwin.renamex_np(temporaryPath, destinationPath, UInt32(RENAME_EXCL))
                }
                return Darwin.rename(temporaryPath, destinationPath)
            }
        }
        guard result == 0 else {
            let error = String(cString: strerror(errno))
            throw ProcessingServiceError.outputCommitFailed(path: destinationURL.path, reason: error)
        }
    }

    func cleanUp() {
        guard mayCleanStaging.withLock({ $0 }) else { return }
        try? FileManager.default.removeItem(at: temporaryURL)
    }

    func restoreDestinationPath(in text: String) -> String {
        text.replacingOccurrences(of: temporaryURL.path, with: destinationURL.path)
    }
}

private enum ExpectedOutputValidation {
    case valid
    case missing
    case invalid
}

private final class ProcessBox: @unchecked Sendable {
    private static let forceTerminationDelay: DispatchTimeInterval = .seconds(1)

    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false
    private var terminationRequested = false
    private var forceTerminationWorkItem: DispatchWorkItem?

    func set(_ process: Process) {
        lock.lock()
        self.process = process
        let shouldTerminate = terminationRequested
        lock.unlock()

        if shouldTerminate {
            terminate(markCancelled: false)
        }
    }

    func clear() {
        lock.lock()
        process = nil
        let workItem = forceTerminationWorkItem
        forceTerminationWorkItem = nil
        lock.unlock()

        workItem?.cancel()
    }

    func terminate(markCancelled: Bool = true) {
        lock.lock()
        cancelled = cancelled || markCancelled
        terminationRequested = true
        let process = process
        let workItem: DispatchWorkItem?
        // A cancellation can arrive before Process.run() launches the child.
        // Start the grace period only once it is running; run() checks the
        // request again, so a slow launch cannot consume the escalation timer.
        if let process, process.isRunning, forceTerminationWorkItem == nil {
            let newWorkItem = DispatchWorkItem { [weak self, weak process] in
                guard let self, let process else {
                    return
                }
                self.forceTerminateIfNeeded(process)
            }
            forceTerminationWorkItem = newWorkItem
            workItem = newWorkItem
        } else {
            workItem = nil
        }
        lock.unlock()

        if process?.isRunning == true {
            process?.terminate()
        }
        if let workItem {
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + Self.forceTerminationDelay,
                execute: workItem
            )
        }
    }

    func isCancelled() -> Bool {
        lock.lock()
        let result = cancelled
        lock.unlock()
        return result
    }

    func shouldTerminate() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return terminationRequested
    }

    private func forceTerminateIfNeeded(_ expectedProcess: Process) {
        lock.lock()
        let shouldTerminate = terminationRequested && process === expectedProcess
        lock.unlock()

        if shouldTerminate, expectedProcess.isRunning {
            Darwin.kill(expectedProcess.processIdentifier, SIGKILL)
        }
    }
}

public final class CLIProcessingService: ProcessingService {
    public let executableURL: URL

    private let workingDirectoryURL: URL?
    private let embeddedPreviews: Bool

    public init(executableURL: URL, workingDirectoryURL: URL? = nil) {
        self.executableURL = executableURL
        self.workingDirectoryURL = workingDirectoryURL
        self.embeddedPreviews = false
    }

    init(bundledWorker: URL) {
        executableURL = bundledWorker
        workingDirectoryURL = nil
        embeddedPreviews = true
    }

    /// Run a user-selected image tool directly, with a staged, validated output.
    /// Placeholders are expanded by ExternalImageTool; no shell is involved.
    public func runExternalImage(arguments: [String], outputIndex: Int) async throws -> ProcessingCommandResult {
        guard arguments.indices.contains(outputIndex) else {
            throw ProcessingServiceError.invalidArguments("Invalid external output argument")
        }
        return try await run(arguments, externalOutputIndex: outputIndex)
    }

    public static func makeDefault(fileManager: FileManager = .default) -> any ProcessingService {
        // Only the app's own worker and linked bridge are built as a pair.
        if let worker = bundledExecutableURL(fileManager: fileManager),
           worker.deletingLastPathComponent().path == Bundle.main.executableURL?.deletingLastPathComponent().path,
           Bundle.main.bundleURL.pathExtension == "app" {
            return CLIProcessingService(bundledWorker: worker)
        }
        guard let executableURL = defaultExecutableURL(fileManager: fileManager) else {
            return UnavailableProcessingService()
        }
        return CLIProcessingService(executableURL: executableURL)
    }

    public static func defaultExecutableURL(fileManager: FileManager = .default) -> URL? {
        if let bundledURL = bundledExecutableURL(fileManager: fileManager) {
            return bundledURL
        }

        if let override = ProcessInfo.processInfo.environment["PHOTONSTACK_CLI"], override.isEmpty == false {
            let url = URL(fileURLWithPath: override)
            return fileManager.isExecutableFile(atPath: url.path) ? url : nil
        }

        let currentDirectory = URL(fileURLWithPath: fileManager.currentDirectoryPath, isDirectory: true)
        let candidates = [
            currentDirectory.appendingPathComponent("build/debug/apps/PhotonStackCLI/photonstack"),
            currentDirectory.appendingPathComponent("build/release/apps/PhotonStackCLI/photonstack"),
            currentDirectory.appendingPathComponent("build/apps/PhotonStackCLI/photonstack"),
        ]

        return candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    public static func bundledExecutableURL(bundle: Bundle = .main, fileManager: FileManager = .default) -> URL? {
        let bundleURL = bundle.bundleURL
        let candidates = [
            bundleURL.appendingPathComponent("Contents/MacOS/photonstack"),
            bundleURL.appendingPathComponent("Contents/Resources/photonstack"),
            bundleURL.deletingLastPathComponent().appendingPathComponent("photonstack"),
        ]

        return candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    public func inspect(_ asset: PhotonStackAsset) async throws -> ProcessingCommandResult {
        try await run(["inspect", asset.originalURL.path])
    }

    public func convert(input: URL, output: URL, options: ExportOptions, rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult {
        try await run([
            "convert",
            "--input", input.path,
            "--output", output.path,
        ] + options.conversionArguments + Self.rawArguments(for: rawOptions))
    }

    public func createMaster(output: URL, method: StackMethod, inputs: [URL], rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult {
        try Self.validateCompatibleDecodedColorEncodings(inputs, command: "master")
        return try await run([
            "master",
            "--output", output.path,
            "--method", method.rawValue,
        ] + Self.rawArguments(for: rawOptions) + inputs.map(\.path))
    }

    public func calibrate(
        light: URL,
        output: URL,
        dark: URL?,
        bias: URL?,
        flat: URL?,
        darkBiasState: CalibrationBiasState,
        flatBiasState: CalibrationBiasState,
        rawOptions: RawProcessingOptions
    ) async throws -> ProcessingCommandResult {
        try Self.validateCompatibleDecodedColorEncodings(
            [light, dark, bias, flat].compactMap { $0 },
            command: "calibrate"
        )
        var arguments = [
            "calibrate",
            "--light", light.path,
            "--output", output.path,
        ]

        if let dark {
            arguments.append(contentsOf: ["--dark", dark.path])
        }
        if let bias {
            arguments.append(contentsOf: ["--bias", bias.path])
        }
        if let flat {
            arguments.append(contentsOf: ["--flat", flat.path])
        }
        if dark != nil {
            arguments.append(contentsOf: ["--dark-bias", darkBiasState.rawValue])
        }
        if flat != nil {
            arguments.append(contentsOf: ["--flat-bias", flatBiasState.rawValue])
        }

        return try await run(arguments + Self.rawArguments(for: rawOptions))
    }

    public func quality(input: URL) async throws -> ProcessingCommandResult {
        try await run([
            "quality",
            "--input", input.path,
        ])
    }

    public func register(reference: URL, moving: URL, output: URL, alignment: AlignmentMethod) async throws -> ProcessingCommandResult {
        let mode = alignment == .none ? AlignmentMethod.translation : alignment
        return try await run([
            "register",
            "--reference", reference.path,
            "--moving", moving.path,
            "--output", output.path,
            "--mode", mode.rawValue,
        ])
    }

    public func registerBatch(
        reference: URL,
        inputs: [URL],
        outputDirectory: URL,
        alignment: AlignmentMethod,
        outputFormat: String
    ) async throws -> ProcessingCommandResult {
        let mode = alignment == .none ? AlignmentMethod.distortion : alignment
        var arguments = [
            "register-batch",
            "--reference", reference.path,
            "--output-dir", outputDirectory.path,
            "--mode", mode.rawValue,
            "--output-format", outputFormat,
            "--include-reference", "on",
        ]
        arguments.append(contentsOf: inputs.map(\.path))
        return try await run(arguments)
    }

    public func stack(inputs: [URL], output: URL, method: StackMethod, alignment: AlignmentMethod) async throws -> ProcessingCommandResult {
        try Self.validateCompatibleDecodedColorEncodings(inputs, command: "stack")
        var arguments = [
            "stack",
            "--output", output.path,
            "--method", method.rawValue,
        ]

        if alignment != .none {
            arguments.append(contentsOf: ["--align", alignment.rawValue])
        }

        arguments.append(contentsOf: inputs.map(\.path))
        return try await run(arguments)
    }

    public func mosaic(
        inputs: [URL],
        output: URL,
        overlapPixels: Int = 0,
        projection: MosaicProjection = .planar,
        layout: MosaicLayoutMode = .horizontal,
        alignment: MosaicAlignmentMode = .manual,
        blendMode: MosaicBlendMode = .feather,
        exposureMatching: Bool = true,
        adaptiveBackground: Bool = true,
        columns: Int = 1,
        previewWidth: Int? = nil
    ) async throws -> ProcessingCommandResult {
        try Self.validateCompatibleDecodedColorEncodings(inputs, command: "mosaic")
        var arguments = [
            "mosaic",
            "--output", output.path,
            "--overlap-pixels", String(overlapPixels),
            "--projection", projection.rawValue,
            "--layout", layout.rawValue,
            "--columns", String(columns),
            "--alignment", alignment.rawValue,
            "--blend", blendMode.rawValue,
            "--exposure-match", exposureMatching ? "on" : "off",
            "--background-match", adaptiveBackground ? "adaptive" : "constant",
        ]
        if let previewWidth {
            arguments.append(contentsOf: ["--preview-width", String(previewWidth)])
        }
        arguments.append(contentsOf: inputs.map(\.path))
        return try await run(arguments)
    }

    public func makePreview(input: URL, output: URL, width: Int = 1600, rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult {
        // Keep full-resolution jobs in a disposable process. Bounded
        // interactive requests use exactly the same C entry point as preview.
        if embeddedPreviews, (1...4096).contains(width) {
            let result = try await ProcessingScheduler.shared.run(.interactive) {
                try await EngineCurvePreview.runIfAvailableAsync(using: self, input: input, output: output,
                    width: width, rawOptions: rawOptions, points: [], channel: .rgb)
            }
            if let result { return result }
        }
        return try await run([
            "preview",
            "--input", input.path,
            "--output", output.path,
            "--width", String(width),
        ] + Self.rawArguments(for: rawOptions))
    }

    public func makeCurvePreview(
        input: URL,
        output: URL,
        width: Int = 1600,
        rawOptions: RawProcessingOptions,
        points: [(Double, Double)],
        channel: CurveChannel
    ) async throws -> ProcessingCommandResult {
        let encodedPoints = points
            .map { "\($0.0):\($0.1)" }
            .joined(separator: ",")
        return try await run([
            "preview",
            "--input", input.path,
            "--output", output.path,
            "--width", String(width),
            "--curve-points", encodedPoints,
            "--curve-channel", channel.rawValue,
        ] + Self.rawArguments(for: rawOptions))
    }

    public func adjustRawPreview(input: URL, output: URL, rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult {
        try await run([
            "raw",
            "adjust",
            "--input", input.path,
            "--output", output.path,
        ] + Self.rawArguments(for: rawOptions))
    }

    public func histogram(input: URL, bins: Int = 64) async throws -> ProcessingCommandResult {
        try await run([
            "histogram",
            "--input", input.path,
            "--bins", String(bins),
        ])
    }

    public func background(
        input: URL,
        output: URL,
        model: String = "grid",
        mode: String = "subtract",
        strength: Double = 0.35,
        preserveBrightness: Bool = true,
        protectBrightTargets: Bool = true
    ) async throws -> ProcessingCommandResult {
        try await run([
            "background",
            "--input", input.path,
            "--output", output.path,
            "--model", model,
            "--mode", mode,
            "--strength", String(strength),
            "--preserve-brightness", preserveBrightness ? "on" : "off",
            "--protect-bright-targets", protectBrightTargets ? "on" : "off",
        ])
    }

    public func detectClouds(input: URL) async throws -> ProcessingCommandResult {
        try await run([
            "clouds",
            "detect",
            "--input", input.path,
        ])
    }

    public func removeClouds(
        input: URL,
        output: URL,
        selectedIndices: [Int]? = nil,
        strength: Double = 0.65
    ) async throws -> ProcessingCommandResult {
        var arguments = [
            "clouds",
            "remove",
            "--input", input.path,
            "--output", output.path,
            "--strength", String(strength),
        ]
        if let selectedIndices, selectedIndices.isEmpty == false {
            arguments.append(contentsOf: [
                "--selected-indices",
                selectedIndices.map(String.init).joined(separator: ","),
            ])
        }
        return try await run(arguments)
    }

    public func normalize(input: URL, output: URL, targetBackground: Double = 0.25, targetScale: Double = 1.0) async throws -> ProcessingCommandResult {
        try await run([
            "normalize",
            "--input", input.path,
            "--output", output.path,
            "--target-background", String(targetBackground),
            "--target-scale", String(targetScale),
        ])
    }

    public func curves(input: URL, output: URL, points: [(Double, Double)], channel: CurveChannel) async throws -> ProcessingCommandResult {
        try await curves(input: input, output: output, points: points, channel: channel,
                         rawOptions: RawProcessingOptions(linearOutput: false))
    }

    public func curves(input: URL, output: URL, points: [(Double, Double)], channel: CurveChannel, rawOptions: RawProcessingOptions) async throws -> ProcessingCommandResult {
        let encodedPoints = points
            .map { "\($0.0):\($0.1)" }
            .joined(separator: ",")

        return try await run([
            "curves",
            "--input", input.path,
            "--output", output.path,
            "--points", encodedPoints,
            "--channel", channel.rawValue,
        ] + Self.rawArguments(for: rawOptions))
    }

    public func localContrast(input: URL, output: URL, amount: Double = 0.25, radius: Int = 8) async throws -> ProcessingCommandResult {
        try await run([
            "local-contrast",
            "--input", input.path,
            "--output", output.path,
            "--amount", String(amount),
            "--radius", String(radius),
        ])
    }

    public func denoise(input: URL, output: URL, amount: Double = 0.4, chromaAmount: Double = 0.55, radius: Int = 1) async throws -> ProcessingCommandResult {
        try await run([
            "denoise",
            "--input", input.path,
            "--output", output.path,
            "--amount", String(amount),
            "--chroma-amount", String(chromaAmount),
            "--radius", String(radius),
        ])
    }

    public func sharpen(input: URL, output: URL, amount: Double = 0.35, radius: Int = 1) async throws -> ProcessingCommandResult {
        try await run([
            "sharpen",
            "--input", input.path,
            "--output", output.path,
            "--amount", String(amount),
            "--radius", String(radius),
        ])
    }

    public func deconvolve(input: URL, output: URL, iterations: Int = 8, radius: Int = 2, sigma: Double = 1.2) async throws -> ProcessingCommandResult {
        try await run([
            "deconvolve",
            "--input", input.path,
            "--output", output.path,
            "--iterations", String(iterations),
            "--radius", String(radius),
            "--sigma", String(sigma),
        ])
    }

    public func colorNeutralize(input: URL, output: URL, strength: Double = 1.0) async throws -> ProcessingCommandResult {
        try await run([
            "color",
            "neutralize",
            "--input", input.path,
            "--output", output.path,
            "--strength", String(strength),
        ])
    }

    public func colorSaturate(input: URL, output: URL, amount: Double = 0.2) async throws -> ProcessingCommandResult {
        try await run([
            "color",
            "saturate",
            "--input", input.path,
            "--output", output.path,
            "--amount", String(amount),
        ])
    }

    public func autoStretch(input: URL, output: URL, targetBackground: Double = 0.25) async throws -> ProcessingCommandResult {
        try await run([
            "stretch",
            "--input", input.path,
            "--output", output.path,
            "--auto",
            "--target-background", String(targetBackground),
        ])
    }

    public func detectStars(
        input: URL,
        sigmaThreshold: Double = 3.0,
        minPeak: Double = 0.05,
        maxStars: Int = 50_000
    ) async throws -> ProcessingCommandResult {
        try await run([
            "stars",
            "detect",
            "--input", input.path,
            "--sigma-threshold", String(sigmaThreshold),
            "--min-peak", String(minPeak),
            "--max-stars", String(maxStars),
            "--summary-only",
        ])
    }

    public func createStarMask(
        input: URL,
        output: URL,
        radius: Int = 2,
        largeRadius: Int = 6,
        layered: Bool = true,
        sigmaThreshold: Double = 3.0,
        minPeak: Double = 0.05,
        maxStars: Int = 50_000
    ) async throws -> ProcessingCommandResult {
        var arguments = [
            "stars",
            "mask",
            "--input", input.path,
            "--output", output.path,
            "--radius", String(radius),
            "--large-radius", String(largeRadius),
            "--sigma-threshold", String(sigmaThreshold),
            "--min-peak", String(minPeak),
            "--max-stars", String(maxStars),
        ]
        if layered {
            arguments.append("--layered")
        }
        return try await run(arguments)
    }

    public func reduceStars(
        input: URL,
        output: URL,
        amount: Double = 0.35,
        profileAware: Bool = true,
        edgeAware: Bool = true
    ) async throws -> ProcessingCommandResult {
        var arguments = [
            "stars",
            "reduce",
            "--input", input.path,
            "--output", output.path,
            "--amount", String(amount),
            "--edge-aware", edgeAware ? "on" : "off",
        ]

        if profileAware {
            arguments.append("--profile-aware")
        }

        return try await run(arguments)
    }

    public func removeGreenCast(input: URL, output: URL, amount: Double = 0.65, backgroundLimit: Double = 0.32) async throws -> ProcessingCommandResult {
        try await run([
            "color",
            "remove-green",
            "--input", input.path,
            "--output", output.path,
            "--amount", String(amount),
            "--background-limit", String(backgroundLimit),
        ])
    }

    public func reduceComa(
        input: URL,
        output: URL,
        amount: Double = 0.80,
        radius: Int = 10,
        eccentricity: Double = 0.22,
        edgeAware: Bool = true
    ) async throws -> ProcessingCommandResult {
        try await run([
            "stars",
            "coma",
            "--input", input.path,
            "--output", output.path,
            "--amount", String(amount),
            "--radius", String(radius),
            "--eccentricity", String(eccentricity),
            "--edge-aware", edgeAware ? "on" : "off",
        ])
    }

    public func detectArtifacts(input: URL) async throws -> ProcessingCommandResult {
        try await run([
            "artifacts",
            "detect",
            "--input", input.path,
            "--preserve-meteors", "on",
        ])
    }

    public func removeArtifacts(
        input: URL,
        output: URL,
        selectedIndices: [Int]? = nil,
        removeAirplanes: Bool = true,
        removeDrones: Bool = true,
        removeSatellites: Bool = true,
        removeMeteors: Bool = false
    ) async throws -> ProcessingCommandResult {
        try await removeArtifacts(
            input: input,
            output: output,
            selectedIndices: selectedIndices,
            removeAirplanes: removeAirplanes,
            removeDrones: removeDrones,
            removeSatellites: removeSatellites,
            removeMeteors: removeMeteors,
            detectedTrailsV1: nil
        )
    }

    public func removeArtifacts(
        input: URL,
        output: URL,
        selectedIndices: [Int]? = nil,
        removeAirplanes: Bool = true,
        removeDrones: Bool = true,
        removeSatellites: Bool = true,
        removeMeteors: Bool = false,
        detectedTrailsV1: String?
    ) async throws -> ProcessingCommandResult {
        var kinds: [String] = []
        if removeAirplanes {
            kinds.append("airplane")
        }
        if removeDrones {
            kinds.append("drone")
        }
        if removeSatellites {
            kinds.append("satellite")
        }
        if removeMeteors {
            kinds.append("meteor")
        }
        var arguments = [
            "artifacts",
            "remove",
            "--input", input.path,
            "--output", output.path,
            "--remove-kinds", kinds.joined(separator: ","),
            "--preserve-meteors", removeMeteors ? "off" : "on",
        ]
        if let selectedIndices, selectedIndices.isEmpty == false {
            arguments.append(contentsOf: [
                "--selected-indices",
                selectedIndices.map(String.init).joined(separator: ","),
            ])
        }
        if let detectedTrailsV1 {
            arguments.append(contentsOf: ["--detected-trails-v1", detectedTrailsV1])
        }
        return try await run(arguments)
    }

    public func cleanArtifactSequence(
        inputs: [URL],
        outputDirectory: URL,
        outputFormat: String = "png",
        minWeight: Double = 0.30,
        recurrenceThreshold: Int = 2
    ) async throws -> ProcessingCommandResult {
        try await run([
            "artifacts",
            "clean-sequence",
            "--output-dir", outputDirectory.path,
            "--output-format", outputFormat,
            "--min-weight", String(minWeight),
            "--recurrence-threshold", String(recurrenceThreshold),
            "--remove-kinds", "airplane,drone,satellite",
            "--preserve-meteors", "on",
        ] + inputs.map(\.path))
    }

    public func extractMeteors(input: URL, output: URL) async throws -> ProcessingCommandResult {
        try await run([
            "meteors",
            "extract",
            "--input", input.path,
            "--output", output.path,
        ])
    }

    public func restoreMeteors(base: URL, source: URL, output: URL) async throws -> ProcessingCommandResult {
        try Self.validateCompatibleMeteorRestoreColorEncodings([base, source])
        return try await run([
            "meteors",
            "restore",
            "--base", base.path,
            "--source", source.path,
            "--output", output.path,
        ])
    }

    public func drizzle(
        inputs: [URL],
        output: URL,
        scale: Int = 2,
        pixfrac: Double = 1.0,
        alignment: AlignmentMethod = .distortion
    ) async throws -> ProcessingCommandResult {
        try Self.validateCompatibleDecodedColorEncodings(inputs, command: "drizzle")
        let arguments = [
            "drizzle",
            "--output", output.path,
            "--scale", String(scale),
            "--pixfrac", String(pixfrac),
            "--align", alignment.rawValue,
        ] + inputs.map(\.path)
        return try await run(arguments)
    }

    public func runWorkflow(_ workflow: URL) async throws -> ProcessingCommandResult {
        try await run(["run", workflow.path])
    }

    public func runCLI(arguments: [String]) async throws -> ProcessingCommandResult {
        try await run(arguments)
    }

    private enum DecodedColorEncoding {
        case linear
        case srgb
    }

    private static func decodedColorEncoding(for input: URL) -> DecodedColorEncoding? {
        switch AssetKind.detect(from: input) {
        case .raw, .fits:
            return .linear
        case .tiff, .jpeg, .heif, .png:
            return .srgb
        case .unknown:
            return nil
        }
    }

    private static func validateCompatibleDecodedColorEncodings(
        _ inputs: [URL],
        command: String
    ) throws {
        var expected: DecodedColorEncoding?
        for input in inputs {
            guard let encoding = decodedColorEncoding(for: input) else {
                continue
            }
            if let expected, expected != encoding {
                throw ProcessingServiceError.inputColorEncodingMismatch(
                    command: command,
                    inputs: inputs.map(\.path)
                )
            }
            expected = encoding
        }
    }

    private static func validateCompatibleMeteorRestoreColorEncodings(_ inputs: [URL]) throws {
        var expected: DecodedColorEncoding?
        for input in inputs {
            let encoding: DecodedColorEncoding?
            switch AssetKind.detect(from: input) {
            case .fits:
                encoding = .linear
            case .raw, .tiff, .jpeg, .heif, .png:
                encoding = .srgb
            case .unknown:
                encoding = nil
            }
            guard let encoding else {
                continue
            }
            if let expected, expected != encoding {
                throw ProcessingServiceError.inputColorEncodingMismatch(
                    command: "meteors restore",
                    inputs: inputs.map(\.path)
                )
            }
            expected = encoding
        }
    }

    private static func rawArguments(for options: RawProcessingOptions) -> [String] {
        [
            "--raw-white-balance", options.whiteBalanceMode.cliValue,
            "--raw-temperature", String(options.manualWhiteBalanceTemperature),
            "--raw-tint", String(options.manualWhiteBalanceTint),
            "--raw-exposure-bias", String(options.exposureBias),
            "--raw-black-level", options.blackLevelMode.cliValue,
            "--raw-black-value", String(options.manualBlackLevel),
            "--raw-demosaic", options.demosaicQuality.cliValue,
            "--raw-linear", options.linearOutput ? "on" : "off",
        ]
    }

    private func run(_ arguments: [String], externalOutputIndex: Int? = nil) async throws -> ProcessingCommandResult {
        try await ProcessingScheduler.shared.run(.init(arguments)) {
            try await self.execute(arguments, externalOutputIndex: externalOutputIndex)
        }
    }

    private func execute(_ arguments: [String], externalOutputIndex: Int?) async throws -> ProcessingCommandResult {
        let control = arguments.first == "deep-sky" && arguments.contains("--recipe")
            && arguments.contains("--output-dir") ? WorkerPauseControl.current : nil
        let workerInput = try control?.connect()
        defer {
            try? workerInput?.close()
            control?.disconnect()
        }
        let processBox = ProcessBox()
        let startedAt = Date()
        let progressJobID = ProcessingProgressContext.jobID
        let progressScope = ProcessingProgressContext.progressScope
        let workingDirectory = workingDirectoryURL ?? executableURL.deletingLastPathComponent()
        let outputTransaction = AtomicOutputTransaction(
            arguments: arguments,
            workingDirectory: workingDirectory,
            externalOutputIndex: externalOutputIndex
        )
        let processArguments = outputTransaction?.processArguments ?? arguments

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()

            return try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                let outputPipe = Pipe()
                let errorPipe = Pipe()

                process.executableURL = executableURL
                process.arguments = processArguments
                process.currentDirectoryURL = workingDirectory
                let inheritedEnvironment = ProcessInfo.processInfo.environment
                var environment: [String: String] = [
                    "PATH": inheritedEnvironment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin",
                    "HOME": inheritedEnvironment["HOME"] ?? NSHomeDirectory(),
                    "TMPDIR": inheritedEnvironment["TMPDIR"] ?? NSTemporaryDirectory(),
                    "PWD": workingDirectory.path,
                    "LC_ALL": "C",
                    "LANG": "C",
                    "PHOTONSTACK_PROGRESS": "1",
                ]
                if let rawCache = inheritedEnvironment["LIBRAW_DATA_PATH"] {
                    environment["LIBRAW_DATA_PATH"] = rawCache
                }
                if let workerInput {
                    process.standardInput = workerInput
                    environment["PHOTONSTACK_WORKER_CONTROL"] = "stdin-v1"
                }
                process.environment = environment
                process.standardOutput = outputPipe
                process.standardError = errorPipe
                processBox.set(process)

                let accumulator = ProcessOutputAccumulator(jobID: progressJobID, progressScope: progressScope)
                let outputGroup = DispatchGroup()
                outputGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    while true {
                        let data = outputPipe.fileHandleForReading.availableData
                        if data.isEmpty {
                            accumulator.finishStdout()
                            outputGroup.leave()
                            return
                        }
                        if !accumulator.appendStdout(data) {
                            processBox.terminate(markCancelled: false)
                        }
                    }
                }
                outputGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    while true {
                        let data = errorPipe.fileHandleForReading.availableData
                        if data.isEmpty {
                            outputGroup.leave()
                            return
                        }
                        accumulator.appendStderr(data)
                    }
                }

                process.terminationHandler = { process in
                    processBox.clear()

                    outputGroup.notify(queue: .global(qos: .utility)) {
                        let output = accumulator.snapshot()
                        let stdout = outputTransaction?.restoreDestinationPath(in: output.stdout) ?? output.stdout
                        let stderr = outputTransaction?.restoreDestinationPath(in: output.stderr) ?? output.stderr
                        let command = [self.executableURL.path] + arguments

                        if processBox.isCancelled() {
                            outputTransaction?.cleanUp()
                            continuation.resume(throwing: CancellationError())
                        } else if output.stdoutExceededLimit {
                            outputTransaction?.cleanUp()
                            continuation.resume(throwing: ProcessingServiceError.commandOutputLimitExceeded(
                                maximumBytes: ProcessOutputAccumulator.standardOutputLimit
                            ))
                        } else if process.terminationStatus == 0 {
                            if let expectedOutput = externalOutputIndex.map({ (path: processArguments[$0], isDirectory: false) }) ?? Self.expectedOutput(in: processArguments) {
                                let outputPath = outputTransaction?.destinationURL.path ?? expectedOutput.path
                                switch Self.validateOutput(expectedOutput, relativeTo: workingDirectory, command: arguments.first, external: externalOutputIndex != nil) {
                                case .valid:
                                    break
                                case .missing:
                                    outputTransaction?.cleanUp()
                                    continuation.resume(
                                        throwing: ProcessingServiceError.outputMissing(path: outputPath)
                                    )
                                    return
                                case .invalid:
                                    outputTransaction?.cleanUp()
                                    continuation.resume(
                                        throwing: ProcessingServiceError.outputInvalid(path: outputPath)
                                    )
                                    return
                                }
                            }
                            do {
                                if processBox.isCancelled() { throw CancellationError() }
                                try outputTransaction?.commit()
                            } catch {
                                outputTransaction?.cleanUp()
                                continuation.resume(throwing: error)
                                return
                            }
                            let duration = Date().timeIntervalSince(startedAt) * 1000.0
                            continuation.resume(
                                returning: ProcessingCommandResult(
                                    command: command,
                                    exitCode: process.terminationStatus,
                                    standardOutput: stdout,
                                    standardError: stderr,
                                    durationMilliseconds: duration
                                )
                            )
                        } else {
                            outputTransaction?.cleanUp()
                            continuation.resume(
                                throwing: ProcessingServiceError.commandFailed(
                                    exitCode: process.terminationStatus,
                                    stderr: stderr.isEmpty ? stdout : stderr
                                )
                            )
                        }
                    }
                }

                do {
                    try process.run()
                    if processBox.shouldTerminate() {
                        processBox.terminate(markCancelled: false)
                    }
                } catch {
                    processBox.clear()
                    // No child owns these writers after a failed launch. Closing
                    // them releases the pipe-draining workers instead of leaving
                    // each worker waiting for EOF while it retains its own pipe.
                    try? outputPipe.fileHandleForWriting.close()
                    try? errorPipe.fileHandleForWriting.close()
                    outputTransaction?.cleanUp()
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            processBox.terminate()
        }
    }

    private static func expectedOutput(in arguments: [String]) -> (path: String, isDirectory: Bool)? {
        // Assessment-only runs intentionally contain no image. The typed shared
        // workflow service validates the report and any required image outputs.
        if arguments.first == "deep-sky" || arguments.first == "calibration-run" { return nil }
        if let index = arguments.firstIndex(of: "--output"), arguments.indices.contains(index + 1) {
            return (arguments[index + 1], false)
        }
        if let index = arguments.firstIndex(of: "--output-dir"), arguments.indices.contains(index + 1) {
            return (arguments[index + 1], true)
        }
        return nil
    }

    private static func validateOutput(
        _ expectedOutput: (path: String, isDirectory: Bool),
        relativeTo workingDirectory: URL,
        command: String?, external: Bool
    ) -> ExpectedOutputValidation {
        let url = URL(fileURLWithPath: expectedOutput.path, relativeTo: workingDirectory).standardizedFileURL
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue == expectedOutput.isDirectory
        else {
            return .missing
        }
        guard expectedOutput.isDirectory == false else {
            if command == "time-series" {
                for name in ["recipe.txt","report.json","report.sha256","lightcurve.csv","measurements.csv"] {
                    let file=url.appendingPathComponent(name)
                    guard let values=try? file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
                          values.isRegularFile==true,values.isSymbolicLink != true,let size=values.fileSize,size>0,size<=64*1024*1024 else{return .invalid}
                }
                return .valid
            }
            if command == "plugin-run" {
                for name in ["input.fits","result.fits","definition.psplugin","plugin.json","plugin.log"] {
                    let file=url.appendingPathComponent(name)
                    guard let values=try? file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
                          values.isRegularFile==true,values.isSymbolicLink != true,let size=values.fileSize,
                          (name=="plugin.log" ? size>=0 : size>0) else{return .invalid}
                    if name.hasSuffix(".fits") && !isReadableFITS(file) {return .invalid}
                }
                return .valid
            }
            if command == "xisf-export" {
                // XISF is an interchange product, not an ImageIO preview. The
                // typed exchange service additionally verifies all SHA records.
                let image=url.appendingPathComponent("image.xisf")
                guard let info=try? image.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
                      info.isRegularFile==true,info.isSymbolicLink != true,let size=info.fileSize,size>=16,
                      let handle=try? FileHandle(forReadingFrom:image) else{return .invalid}
                defer{try? handle.close()}
                guard let bytes=try? handle.read(upToCount:16),bytes.count==16,
                      bytes.prefix(8)==Data("XISF0100".utf8),bytes.suffix(4)==Data(repeating:0,count:4) else{return .invalid}
                let length=(0..<4).reduce(0){$0 | (Int(bytes[8+$1]) << (8*$1))}
                guard length>0,length<=4*1024*1024,size>16+length else{return .invalid}
                for name in ["exchange.json","metadata.xml"] {
                    guard let value=try? url.appendingPathComponent(name).resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
                          value.isRegularFile==true,value.isSymbolicLink != true,let count=value.fileSize,count>0,count<=4*1024*1024 else{return .invalid}
                }
                return .valid
            }
            if command == "spcc-narrowband-profile" {
                // This command creates response data, not an image. The UI
                // subsequently inspects the full scientific profile with the CLI.
                for (name, header) in [("profile.txt", "PhotonStack-SpectralProfile-2"),
                                       ("base-profile.txt", "PhotonStack-SpectralProfile-1")] {
                    let file = url.appendingPathComponent(name)
                    guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                          values.isRegularFile == true, values.isSymbolicLink != true,
                          let size = values.fileSize, size > 0, size <= 16 * 1024 * 1024,
                          let bytes = try? Data(contentsOf: file), bytes.count <= 16 * 1024 * 1024,
                          let text = String(data: bytes, encoding: .utf8),
                          text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first == Substring(header) else { return .invalid }
                }
                return .valid
            }
            guard let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else {
                return .missing
            }
            var foundRegularFile = false
            var foundReadableImage = false
            var batch: [URL] = []
            func validateBatch(_ urls: [URL]) -> Bool {
                guard !urls.isEmpty else { return true }
                let valid = OSAllocatedUnfairLock(initialState: true)
                let workers = min(4, urls.count)
                DispatchQueue.concurrentPerform(iterations: workers) { worker in
                    for i in stride(from: worker, to: urls.count, by: workers) {
                        guard valid.withLock({ $0 }) else { return }
                        if !Self.isReadableImage(urls[i], external: external) {
                            valid.withLock { $0 = false }
                            return
                        }
                    }
                }
                return valid.withLock { $0 }
            }
            for case let childURL as URL in enumerator {
                guard let values = try? childURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else {
                    return .invalid
                }
                guard values.isRegularFile == true else {
                    continue
                }
                foundRegularFile = true
                guard (values.fileSize ?? 0) > 0 else {
                    return .invalid
                }
                if Self.isRecognizedImage(childURL) {
                    batch.append(childURL)
                    if batch.count == 32 {
                        guard validateBatch(batch) else { return .invalid }
                        batch.removeAll(keepingCapacity: true)
                    }
                    foundReadableImage = true
                }
            }
            guard foundRegularFile else {
                return .missing
            }
            return foundReadableImage && validateBatch(batch) ? .valid : .invalid
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              size.int64Value > 0
        else {
            return .missing
        }

        guard Self.isRecognizedImage(url) else {
            return .valid
        }
        return Self.isReadableImage(url, external: external) ? .valid : .invalid
    }

    private static func isRecognizedImage(_ url: URL) -> Bool {
        let imageExtensions: Set<String> = [
            "png", "jpg", "jpeg", "tif", "tiff", "heic", "heif", "hif",
            "fit", "fits", "fts",
        ]
        return imageExtensions.contains(url.pathExtension.lowercased())
    }

    private static func isReadableImage(_ url: URL, external: Bool) -> Bool {
        if ["fit", "fits", "fts"].contains(url.pathExtension.lowercased()) {
            return isReadableFITS(url)
        }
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

    private static func isReadableFITS(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        let header: Data
        let fileSize: UInt64
        do {
            guard let data = try handle.read(upToCount: 80) else {
                return false
            }
            header = data
            fileSize = try handle.seekToEnd()
        } catch {
            return false
        }
        guard header.count == 80, fileSize >= 2_880 else {
            return false
        }
        let keyword = String(decoding: header.prefix(10), as: UTF8.self)
        return keyword.hasPrefix("SIMPLE  =") || keyword.hasPrefix("XTENSION=")
    }
}
#endif
