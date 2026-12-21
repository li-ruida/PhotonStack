import CryptoKit
import Foundation
import PhotonStackAppCore

struct CalibrationStackPlan: Sendable {
    static var limit: Int { min(4096, DeepSkyLightLimit.current) }
    struct Group: Identifiable, Sendable {
        var id: Int
        var frames: [Int]
        var acquisition: CalibrationAcquisition
        var complete: Bool
    }
    let directory: URL
    let report: CalibrationJobReport
    let groups: [Group]
    let acquisitions: [Int: CalibrationAcquisition]

    var fields: [Int: CalibrationAcquisition.Inspected] = [:]

    func frames(in selected: Set<Int>) throws -> [Int] {
        let included = groups.filter { selected.contains($0.id) }
        guard !selected.isEmpty, included.count == selected.count, included.allSatisfy(\.complete) else {
            throw CalibrationAcquisition.failure("Select complete calibration groups.")
        }
        let frames = included.flatMap(\.frames).sorted()
        guard (3...CalibrationStackPlan.limit).contains(frames.count), let first = acquisitions[frames[0]] else {
            throw CalibrationAcquisition.failure("A stack requires 3–\(CalibrationStackPlan.limit) completed frames.")
        }
        for index in frames {
            guard let other = acquisitions[index], Self.compatible(first, other),
                  CalibrationStackField.overlap(fields[frames[0]], fields[index]) else {
                throw CalibrationAcquisition.failure("Keep different targets, panels, pointings, filters, exposures, sensor layouts and acquisition settings in separate stacks.")
            }
        }
        return frames
    }
    static func compatible(_ a: CalibrationAcquisition, _ b: CalibrationAcquisition) -> Bool {
        guard let criteria = CalibrationStackField.Criteria(a) else { return false }
        return criteria == CalibrationStackField.Criteria(b)
    }
}

extension CalibrationLibrary {
    func stackPlan(directory: URL, expected: CalibrationJobReport, includePending: Bool = false) async throws -> CalibrationStackPlan {
        let report = try await inspectCalibration(directory)
        guard report.jobSHA == expected.jobSHA else { throw fail("Calibration task changed; reopen it before preparing a stack.") }
        let frames = includePending ? report.frames : report.frames.filter(\.complete)
        var fields: [Int: CalibrationAcquisition.Inspected] = [:]
        var acquisitions: [Int: CalibrationAcquisition] = [:]
        for start in stride(from: 0, to: frames.count, by: 256) {
            let batch = Array(frames[start..<min(start + 256, frames.count)])
            let urls = batch.map { $0.complete ? directory.appendingPathComponent($0.directory).appendingPathComponent("calibrated.fits") : URL(fileURLWithPath: $0.source) }
            for (frame, checked) in zip(batch, try await CalibrationAcquisition.inspectFields(urls, service: service)) {
                let acquisition = checked.acquisition
                fields[frame.index] = checked
                if !frame.complete {
                    guard acquisition.sha == frame.sourceSHA, acquisition.issues.isEmpty else { throw fail("A pending calibration source changed.") }
                    acquisitions[frame.index] = acquisition
                    continue
                }
                guard acquisition.issues.isEmpty, acquisition.channels == 1, acquisition.text["calibration"] == "sensor-v1",
                      acquisition.text["biasState"] == "removed", acquisition.text["domain"] == "linear",
                      acquisition.sha == frame.products["calibrated.fits"] else { throw fail("Invalid or changed calibrated sensor output.") }
                acquisitions[frame.index] = acquisition
            }
        }
        let groups = Dictionary(grouping: report.frames, by: \.group).keys.sorted().compactMap { group -> CalibrationStackPlan.Group? in
            let members = report.frames.filter { $0.group == group }
            guard let first = members.compactMap({ acquisitions[$0.index] }).first else { return nil }
            return .init(id: group, frames: members.map(\.index), acquisition: first, complete: members.allSatisfy(\.complete))
        }
        return CalibrationStackPlan(directory: directory, report: report, groups: groups, acquisitions: acquisitions, fields: fields)
    }
    static func fileDigest(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation(); hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    func createStackProject(_ plan: CalibrationStackPlan, groups: Set<Int>, name: String, destination: URL) async throws -> URL {
        guard Self.validLabel(name) else { throw fail("Choose a project name.") }
        let indices = try plan.frames(in: groups)
        return try await createStackProject(parts: [(plan, indices)], name: name, destination: destination)
    }

    /// Each source job keeps its own immutable configuration, report and local frame indices.
    func createStackProject(parts: [(CalibrationStackPlan, [Int])], name: String, destination: URL) async throws -> URL {
        guard Self.validLabel(name), (3...CalibrationStackPlan.limit).contains(parts.reduce(0) { $0 + $1.1.count }) else {
            throw fail("A stack requires a project name and 3–\(CalibrationStackPlan.limit) completed frames.")
        }
        let target = destination.standardizedFileURL.resolvingSymlinksInPath()
        guard !fm.fileExists(atPath: target.path) else { throw fail("Choose a new stack project folder.") }
        let stage = target.deletingLastPathComponent().appendingPathComponent(".calibration-stack-" + UUID().uuidString)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        for dir in ["sources", "calibration-record"] { try fm.createDirectory(at: stage.appendingPathComponent(dir), withIntermediateDirectories: false) }
        var project = PhotonStackProject(name: name, template: .deepSky)
        var settings = DeepSkySettings()
        settings.values["calibration.darks"] = ""; settings.values["calibration.biases"] = ""; settings.values["calibration.flats"] = ""
        settings.values["calibration.sensor-pattern"] = "off"
        settings.values["decode.debayer"] = "on"
        project.deepSkySettings = settings
        var allSources = Set<String>()
        var reference: CalibrationAcquisition.Inspected?
        for (ordinal, part) in parts.enumerated() {
            let (plan, indices) = part
            let filenamePrefix = parts.count == 1 ? "" : "job-\(ordinal + 1)-"
            let prefix = parts.count == 1 ? "" : "job-\(ordinal + 1)/"
            for i in indices {
                guard let evidence = plan.fields[i], allSources.insert(plan.report.frames[i].sourceSHA).inserted,
                      CalibrationStackPlan.compatible((reference ?? evidence).acquisition, evidence.acquisition),
                      CalibrationStackField.overlap(reference ?? evidence, evidence) else {
                    throw fail("Duplicate source, incompatible calibration or different sky field.")
                }
                if reference == nil { reference = evidence }
            }
            let current = try await inspectCalibration(plan.directory)
            guard current.jobSHA == plan.report.jobSHA else { throw fail("Calibration task changed before project creation.") }
            for i in indices {
                guard current.frames.indices.contains(i), current.frames[i].complete, current.frames[i].products == plan.report.frames[i].products else {
                    throw fail("Selected calibrated products changed; reopen the task.")
                }
            }
            if !prefix.isEmpty {
                try fm.createDirectory(at: stage.appendingPathComponent("calibration-record/" + prefix), withIntermediateDirectories: false)
            }
            var records: [ProcessingArtifactFrame] = []
            for i in indices {
                try Task.checkCancellation()
                let frame = current.frames[i], source = plan.directory.appendingPathComponent(frame.directory)
                let originalName = URL(fileURLWithPath: frame.source).deletingPathExtension().lastPathComponent
                let filename = filenamePrefix + String(format: "%06d-", i + 1) + String(decoding: originalName.utf8.prefix(180), as: UTF8.self) + ".fits"
                let relative = "sources/" + filename
                try fm.copyItem(at: source.appendingPathComponent("calibrated.fits"), to: stage.appendingPathComponent(relative))
                guard try Self.fileDigest(stage.appendingPathComponent(relative)) == frame.products["calibrated.fits"] else { throw fail("Calibrated science changed while copying.") }
                let recordDir = stage.appendingPathComponent("calibration-record/\(prefix)" + frame.directory)
                try fm.createDirectory(at: recordDir, withIntermediateDirectories: false)
                for name in ["valid.fits", "report.json"] {
                    try fm.copyItem(at: source.appendingPathComponent(name), to: recordDir.appendingPathComponent(name))
                    guard try Self.fileDigest(recordDir.appendingPathComponent(name)) == frame.products[name] else { throw fail("Calibration diagnostics changed while copying.") }
                }
                let output = target.appendingPathComponent(relative)
                project.addAssets(from: [output], role: .light)
                records.append(.init(sourceURL: URL(fileURLWithPath: frame.source), outputURL: output,
                    metrics: ["frame": String(i), "sourceSHA": frame.sourceSHA, "scienceSHA": frame.products["calibrated.fits"]!, "group": String(frame.group),
                              "mask": target.appendingPathComponent("calibration-record/\(prefix)\(frame.directory)/valid.fits").path,
                              "maskSHA": frame.products["valid.fits"]!, "reportSHA": frame.products["report.json"]!]))
            }
            for name in ["job.txt", "job.sha256"] { try fm.copyItem(at: plan.directory.appendingPathComponent(name), to: stage.appendingPathComponent("calibration-record/\(prefix)" + name)) }
            guard try Self.fileDigest(stage.appendingPathComponent("calibration-record/\(prefix)job.txt")) == current.jobSHA else { throw fail("Calibration configuration changed while copying.") }
            let provenance = stage.appendingPathComponent("calibration-record/\(prefix)source-task.json")
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(current).write(to: provenance, options: .atomic)
            project.appendArtifact(.init(kind: .calibratedSequence, name: "Calibrated sensor inputs", operationKind: .calibrate,
                outputDirectory: target.appendingPathComponent("sources"), outputURLs: records.compactMap(\.outputURL), frames: records,
                parameters: ["mode": "calibration-job-copy", "jobSHA": current.jobSHA, "originJobDirectory": plan.directory.path,
                             "sourceTaskReport": target.appendingPathComponent("calibration-record/\(prefix)source-task.json").path,
                             "sourceTaskReportSHA": try Self.fileDigest(provenance)], metrics: ["frames": String(indices.count)]))
        }
        // Store final paths, but publish the complete project only after every
        // copied science/mask/report has matched its verified receipt digest.
        try await ProjectRepository().save(project, to: stage)
        try Task.checkCancellation()
        try publish(stage, to: target)
        return target
    }

    func verifyStackProject(_ project: PhotonStackProject) throws {
        let active = Set(project.assets.filter { $0.role == .light }.map { PhotonStackProject.assetIdentityPath(for: $0.originalURL) })
        for artifact in project.artifacts where artifact.parameters["mode"] == "calibration-job-copy" {
            guard let path = artifact.parameters["sourceTaskReport"], let digest = artifact.parameters["sourceTaskReportSHA"] else {
                throw fail("Missing calibration source record.")
            }
            let file = URL(fileURLWithPath: path); try regular(file)
            guard (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 16 * 1024 * 1024,
                  try Self.fileDigest(file) == digest else { throw fail("Calibration source record changed.") }
            let report = try CalibrationJobReport.decode(String(contentsOf: file, encoding: .utf8))
            guard report.jobSHA == artifact.parameters["jobSHA"] else { throw fail("Calibration task identity changed.") }
            for frame in artifact.frames {
                guard let output = frame.outputURL, let index = frame.metrics["frame"].flatMap(Int.init), report.frames.indices.contains(index),
                      report.frames[index].complete, report.frames[index].sourceSHA == frame.metrics["sourceSHA"],
                      report.frames[index].products["calibrated.fits"] == frame.metrics["scienceSHA"] else { throw fail("Invalid calibration frame record.") }
                if active.contains(PhotonStackProject.assetIdentityPath(for: output)) {
                    try regular(output)
                    guard try Self.fileDigest(output) == frame.metrics["scienceSHA"] else { throw fail("A calibrated input changed; create a new stack project from the verified calibration task.") }
                    guard let maskPath = frame.metrics["mask"], frame.metrics["maskSHA"] == report.frames[index].products["valid.fits"],
                          frame.metrics["reportSHA"] == report.frames[index].products["report.json"] else { throw fail("Missing calibration diagnostics binding.") }
                    let mask = URL(fileURLWithPath: maskPath), frameReport = mask.deletingLastPathComponent().appendingPathComponent("report.json")
                    try regular(mask); try regular(frameReport)
                    guard try Self.fileDigest(mask) == frame.metrics["maskSHA"], try Self.fileDigest(frameReport) == frame.metrics["reportSHA"] else { throw fail("Calibration diagnostics changed.") }
                }
            }
        }
    }
}
