import Foundation
import PhotonStackAppCore

/// Calibration jobs retain their immutable UTC groups. This plan only groups
/// the calibrated science planes that will become project inputs.
struct CalibrationStackGrouping: Codable, Equatable, Sendable {
    enum Night: String, Codable, CaseIterable { case merge, utc, observing }
    var night: Night = .merge
    var utcOffsetMinutes = TimeZone.current.secondsFromGMT() / 60
    var splitMasters = false
    var splitJobs = false
    var splitLarge = false
    var holdShort = false
    // Persist the split threshold so resuming never repartitions an approved batch.
    // Older journals omitted it and always used 2,000.
    var lightLimit: Int?
    var splitLimit: Int { min(4096, max(3, lightLimit ?? 2000)) }
    var isValid: Bool {
        (-720...840).contains(utcOffsetMinutes) && (3...DeepSkyLightLimit.maximum).contains(lightLimit ?? 2000)
    }
}

struct CalibrationStackSource: Codable, Equatable, Sendable {
    let directory, jobSHA: String
    var isValid: Bool { directory.hasPrefix("/") && !directory.contains("\0") && SpectralCalibrationReport.digest(jobSHA) }
}

struct CalibrationStackField: Sendable {
    typealias Evidence = CalibrationAcquisition.Inspected
    struct Criteria: Hashable, Sendable {
        let width, height: Int
        let labels: [String]
        let sensor: [Double]
        init?(_ a: CalibrationAcquisition) {
            guard a.channels == 1 else { return nil }
            let keys = ["object", "filter", "camera", "cameraSerial", "readoutMode", "sampling", "opticalTrain", "units", "domain"]
            let numbers = ["exposure", "gain", "offset", "binX", "binY", "originX", "originY"]
            labels = keys.compactMap { a.text[$0] }.filter { !$0.isEmpty }
            sensor = numbers.compactMap { a.numeric[$0] }
            guard labels.count == keys.count, sensor.count == numbers.count else { return nil }
            width = a.width; height = a.height
        }
    }
    let index, job, group: Int
    let evidence: Evidence
    let masters: [String]
    let ready: Bool

    // Keep explicit panel boundaries. For solved frames compare the true image
    // centers on the sphere, not CRVAL, and anchor to the first frame so a
    // chain of adjacent tiles cannot bridge disjoint fields.
    static func overlap(_ lhs: Evidence?, _ rhs: Evidence?) -> Bool {
        guard let a = lhs, let b = rhs else { return lhs == nil && rhs == nil }
        guard a.panelConflict != true, b.panelConflict != true, a.panel == b.panel else { return false }
        guard let x = a.pointing, let y = b.pointing else { return a.pointing == nil && b.pointing == nil }
        guard x.count == 3, y.count == 3, x[2] > 0, y[2] > 0 else { return false }
        let r = Double.pi / 180
        let dx = sin((x[0] - y[0]) * r / 2), dy = sin((x[1] - y[1]) * r / 2)
        let half = dy * dy + cos(x[1] * r) * cos(y[1] * r) * dx * dx
        let angle = 2 * asin(sqrt(max(0, min(1, half)))) / r
        return angle <= 0.15 * min(x[2], y[2])
    }

    func date(offset: Int?) -> String? {
        let a = evidence.acquisition
        guard a.text["timeSystem", default: "UTC"] == "UTC",
              let raw = a.text["observedAt"], raw.count >= 10 else { return nil }
        if raw.count > 19 {
            let tail = raw.dropFirst(19)
            guard tail.first == ".", tail.count > 1, tail.dropFirst().allSatisfy(\.isNumber) else { return nil }
        }
        let input = String(raw.prefix(10)) + (raw.count == 10 ? "T00:00:00" : raw.dropFirst(10).prefix(9)) + "Z"
        let style = Date.ISO8601FormatStyle()
        guard let date = try? style.parse(input), date.formatted(style) == input else { return nil }
        if let offset {
            guard raw.count >= 19 else { return nil }
            return String(date.addingTimeInterval(Double(offset - 720) * 60).formatted(style).prefix(10))
        }
        return String(raw.prefix(10))
    }
}

struct CalibrationStackPreview: Identifiable, Sendable {
    let id: Int
    let rows: [CalibrationStackField]
    let nights: [String]
    let part: String
    let lightLimit: Int
    var a: CalibrationAcquisition { rows[0].evidence.acquisition }
    var panel: String? { rows[0].evidence.panel }
    var filter: String { a.text["filter"] ?? "?" }
    var target: String { a.text["object"] ?? "?" }
    var seconds: Double { a.numeric["exposure", default: 0] }
    var title: String {
        [target, filter, panel, "\(seconds.formatted(.number.precision(.significantDigits(1...8))))s", part.isEmpty ? nil : part]
            .compactMap { $0 }.joined(separator: " · ")
    }
    var validMetadata: Bool {
        CalibrationStackField.Criteria(a) != nil && rows.allSatisfy { $0.ready && $0.evidence.panelConflict != true }
        && CalibrationLibrary.validLabel(title)
    }
    var valid: Bool { validMetadata && (3...lightLimit).contains(rows.count) }
    var item: CalibrationBatch.Item {
        .init(id: id, groups: Set(rows.map(\.group)).sorted(), title: title, count: rows.count, filter: filter,
              target: target, frameIndices: rows.map(\.index), panel: panel)
    }
}

struct CalibrationStackPlanner: Sendable {
    let rows: [CalibrationStackField]
    init(rows: [CalibrationStackField]) { self.rows = rows }
    init(plans: [CalibrationStackPlan]) throws {
        var result: [CalibrationStackField] = [], seen = Set<String>()
        for (job, plan) in plans.enumerated() {
            let offset = result.count
            for frame in plan.report.frames {
                guard let evidence = plan.fields[frame.index], seen.insert(frame.sourceSHA).inserted else {
                    throw CalibrationAcquisition.failure("Duplicate exposure across jobs or missing frame evidence.")
                }
                var masters = CalibrationPlanReport.roles.map { role -> String in
                    guard let id = frame.masters[role] ?? nil, let master = plan.report.masters[id] else { return "-" }
                    return master.sha + "/" + master.biasState
                }
                masters.append(plan.report.badPixels?.sha ?? "-")
                result.append(.init(index: result.count, job: job, group: offset + frame.group,
                                    evidence: evidence, masters: masters, ready: true))
            }
        }
        guard (1...4096).contains(result.count) else { throw CalibrationAcquisition.failure("Use 1–4096 distinct frames across the jobs in one stack plan.") }
        self.rows = result
    }

    private struct Bucket: Hashable {
        let criteria: CalibrationStackField.Criteria?
        let panel, night: String?
        let job: Int?
        let masters: [String]?
        let isolate: Int?
    }
    func preview(_ settings: CalibrationStackGrouping) -> [CalibrationStackPreview] {
        var bins: [[CalibrationStackField]] = []
        var ids: [Bucket: [Int]] = [:]
        var dates: [Int: String] = [:]
        for row in rows {
            let e = row.evidence, key = CalibrationStackField.Criteria(e.acquisition)
            let date = row.date(offset: settings.night == .observing ? settings.utcOffsetMinutes : nil)
            dates[row.index] = date ?? "?"
            let missingDate = settings.night != .merge && date == nil
            let bucket = Bucket(criteria: key, panel: e.panel, night: settings.night == .merge ? nil : date,
                                job: settings.splitJobs ? row.job : nil, masters: settings.splitMasters ? row.masters : nil,
                                isolate: missingDate || key == nil || e.panelConflict == true ? row.index : nil)
            if let i = ids[bucket]?.first(where: { CalibrationStackField.overlap(bins[$0][0].evidence, e) }) {
                bins[i].append(row)
            } else {
                ids[bucket, default: []].append(bins.count)
                bins.append([row])
            }
        }
        var results: [CalibrationStackPreview] = []
        for bin in bins {
            // Equal-sized independent stacks, never a stack-of-stacks or a 1–2 frame tail.
            let n = settings.splitLarge ? (bin.count + settings.splitLimit - 1) / settings.splitLimit : 1
            for i in 0..<n {
                let chunk = Array(bin[(i * bin.count / n)..<((i + 1) * bin.count / n)])
                let nights = Set(chunk.compactMap { dates[$0.index] }).sorted()
                results.append(.init(id: results.count, rows: chunk, nights: nights, part: n == 1 ? "" : "\(i + 1)/\(n)", lightLimit: settings.splitLimit))
            }
        }
        return results
    }

    static func items(_ preview: [CalibrationStackPreview], settings: CalibrationStackGrouping) throws -> [CalibrationBatch.Item] {
        let active = preview.filter { !settings.holdShort || $0.rows.count >= 3 }
        guard settings.isValid, !active.isEmpty, active.allSatisfy(\.valid) else {
            throw CalibrationAcquisition.failure("Review missing metadata, panel conflicts and groups outside the 3–\(settings.splitLimit) frame range before stacking.")
        }
        return active.enumerated().map { index, row in var item = row.item; item.id = index; return item }
    }
}

extension CalibrationLibrary {
    func draftPlanner(_ draft: CalibrationJobDraft) async throws -> CalibrationStackPlanner {
        var rows: [CalibrationStackField] = []
        let lights = draft.review.lights
        var groups: [Int: Int] = [:]
        for (id, group) in draft.review.groups.enumerated() { for member in group.members { groups[member] = id } }
        for i in stride(from: 0, to: lights.count, by: 256) {
            let urls = lights[i..<min(i + 256, lights.count)].map { URL(fileURLWithPath: $0.path) }
            for entry in try await CalibrationAcquisition.inspectFields(urls, service: service) {
                let index = rows.count
                guard entry.acquisition == lights[index] else { throw fail("A source changed. Refresh the calibration plan.") }
                let assigned = draft.choices[index].map { $0 >= 0 ? draft.review.masters[$0].acquisition.sha : "-" }
                rows.append(.init(index: index, job: 0, group: groups[index] ?? index, evidence: entry,
                                  masters: assigned, ready: draft.issue(frame: index) == nil))
            }
        }
        return .init(rows: rows)
    }

    func stackPlans(_ sources: [CalibrationStackSource], resume: Bool = false) async throws -> [CalibrationStackPlan] {
        guard (1...64).contains(sources.count), Set(sources.map(\.jobSHA)).count == sources.count else {
            throw fail("Choose 1–64 distinct calibration jobs.")
        }
        var plans: [CalibrationStackPlan] = []
        var count = 0
        for source in sources {
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: source.directory)
            var job = try await inspectCalibration(url)
            count += job.total
            guard count <= 4096, job.jobSHA == source.jobSHA else { throw fail("Calibration job changed or total exceeds 4096 frames.") }
            if resume && job.status != "complete" { job = try await resumeCalibration(url, expected: job) }
            plans.append(try await stackPlan(directory: url, expected: job, includePending: !resume))
        }
        return plans
    }
}
