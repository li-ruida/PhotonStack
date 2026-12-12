import AppKit
import Foundation
import PhotonStackAppCore
import Testing
@testable import PhotonStackUI

@Test func deepSkySettingsSectionsPreserveSchemaOrderAndModifiedAdvancedFields() throws {
    let fields = try [
        settingsField("selection.apply", group: "selection", defaultValue: "on"),
        settingsField("develop.brightness", group: "develop"),
        settingsField("selection.overrides", group: "selection"),
        settingsField("selection.uncommon", group: "selection"),
        settingsField("denoise.uncommon", group: "denoise"),
        settingsField("develop.uncommon", group: "develop")
    ]
    func sections(_ values: [String: String] = [:], query: String = "", advanced: Bool = false, chinese: Bool = false) -> DeepSkySettingsFields {
        .init(fields: fields, values: values, query: query, advanced: advanced, chinese: chinese)
    }
    let concise = sections(["denoise.uncommon": "changed", "develop.uncommon": "0"])
    #expect(concise.groups.map(\.id) == ["selection", "develop", "denoise"])
    #expect(concise.groups.flatMap(\.fields).map(\.key) == ["selection.apply", "develop.brightness", "denoise.uncommon"])
    let all = sections(advanced: true)
    #expect(all.groups.first?.fields.map(\.key) == ["selection.apply", "selection.uncommon"])
    #expect(all.groups.flatMap(\.fields).count == fields.count - 1)
    // Search includes hidden advanced fields and localized group titles, while
    // the engine-only positional overrides field remains excluded.
    #expect(sections(query: "  selection.uncommon  ").groups.first?.fields.map(\.key) == ["selection.uncommon"])
    #expect(sections(query: "结构保护", chinese: true).groups.flatMap(\.fields).map(\.key) == ["denoise.uncommon"])
    #expect(sections(query: "does-not-exist").groups.isEmpty)
}

@Test func reviewSelectionKeyIgnoresFinishingButTracksManualAndAutomaticDecisions() {
    var settings = DeepSkySettings()
    let original = DeepSkyReviewSelection.Configuration(settings: settings)
    settings.values["develop.brightness"] = "1.2"
    settings.values["stack.method"] = "median"
    #expect(DeepSkyReviewSelection.Configuration(settings: settings) == original)
    settings.values["selection.apply"] = "off"
    #expect(DeepSkyReviewSelection.Configuration(settings: settings) != original)
    let automaticOff = DeepSkyReviewSelection.Configuration(settings: settings)
    settings.overrides["/one.fits"] = "reject"
    #expect(DeepSkyReviewSelection.Configuration(settings: settings) != automaticOff)
}

@Test func reviewIdentityCachePreservesAliasesAndInvalidatesWithTheReport() throws {
    let frames = try (0..<711).map { try performanceFrame($0) }
    var resolutions = 0
    func identities() -> DeepSkyReviewIdentityPaths {
        DeepSkyReviewIdentityPaths { path in
            resolutions += 1
            return path.replacingOccurrences(of: "/alias/", with: "/resolved/")
        }
    }
    let cache = identities()
    var settings = DeepSkySettings()
    settings.overrides["/resolved/frame-0.fits"] = "reject"
    let first = DeepSkyReviewSelection(settings: settings, identities: cache)
    for _ in 0..<4 {
        let listing = DeepSkyReview.listing(frames, selection: first, filter: .all, query: "", sort: .capture)
        #expect(listing.counts[.excluded] == 1)
        #expect(listing.counts[.kept] == 710)
    }
    #expect(resolutions == 711)
    // New decisions reuse path identity, never stale decision values. Exact
    // path keys keep precedence over canonical aliases, just as before.
    settings.overrides[frames[0].input] = "keep"
    settings.overrides["/resolved/frame-1.fits"] = "reject"
    let changed = DeepSkyReviewSelection(settings: settings, identities: cache)
    #expect(changed.kept(frames[0]))
    #expect(!changed.kept(frames[1]))
    #expect(resolutions == 711)
    let nextReport = DeepSkyReviewSelection(settings: settings, identities: identities())
    #expect(!nextReport.kept(frames[1]))
    #expect(resolutions == 712)
    let noOverrides = DeepSkyReviewSelection(settings: DeepSkySettings(), identities: identities())
    #expect(noOverrides.kept(frames[1]))
    #expect(resolutions == 712)
}

@Test @MainActor func reviewTableSharesEvidenceAcrossColumnsAndRefreshesAfterDecisionOrOrderChanges() {
    let coordinator = DeepSkyReviewTable.Coordinator()
    var computations = 0
    var generation = 0
    func update(_ paths: [String], selected: Set<String> = [], redraw: Bool = false) {
        coordinator.update(paths: paths, selected: selected, focused: nil, redraw: redraw, row: { index in
            computations += 1
            return .init(index: index, filename: paths[index], decision: "decision-\(generation)", symbol: "checkmark", kept: true)
        }, select: { _ in })
    }
    func readColumns() -> [NSView] {
        coordinator.table.tableColumns.compactMap {
            coordinator.tableView(coordinator.table, viewFor: $0, row: 0)
        }
    }
    update(["a.fits", "b.fits"], redraw: true)
    #expect(readColumns().count == 4)
    #expect(computations == 1)
    update(["a.fits", "b.fits"], selected: ["a.fits"])
    #expect(readColumns().count == 4)
    #expect(computations == 1)
    generation = 1
    update(["a.fits", "b.fits"], redraw: true)
    let refreshed = readColumns()
    #expect(computations == 2)
    #expect((refreshed.first?.accessibilityValue() as? String)?.contains("decision-1") == true)
    update(["b.fits", "a.fits"])
    let reordered = readColumns()
    #expect(computations == 3)
    #expect((reordered.first?.accessibilityValue() as? String)?.contains("b.fits") == true)
}

private func settingsField(_ key: String, group: String, defaultValue: String = "0") throws -> DeepSkySchema.Field {
    let data = try JSONSerialization.data(withJSONObject: ["key": key, "label": key, "chineseLabel": key,
        "group": group, "type": "text", "defaultValue": defaultValue, "minimum": 0, "maximum": 1, "choices": []])
    return try JSONDecoder().decode(DeepSkySchema.Field.self, from: data)
}

private func performanceFrame(_ index: Int) throws -> DeepSkyReport.Frame {
    let json = """
    {"index":\(index),"input":"/alias/frame-\(index).fits","bytes":100,"modifiedTicks":0,
    "reference":false,"usable":true,"selected":true,"recommendedKeep":true,"temporalAvailable":true,
    "sky":100,"noise":2,"noiseRatio":1,"coverage":1,"fwhm":2,"eccentricity":0.2,"starCount":100,
    "starsMeasured":true,"matches":50,"positiveFraction":0,"negativeFraction":0,"residualRms":1,
    "rejectedLowSamples":0,"rejectedHighSamples":0,"stackComparedSamples":1000,
    "errorCode":"","message":"","reasons":[],"warnings":[],"trails":[]}
    """
    return try JSONDecoder().decode(DeepSkyReport.Frame.self, from: Data(json.utf8))
}
