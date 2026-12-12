import AppKit
import Foundation
import PhotonStackAppCore
import Testing
@testable import PhotonStackUI

@Test func reviewPlainKeysLeaveTextModifiersAndNativeVerticalSelectionAlone() {
    for (key, expected) in [("p", DeepSkyReviewCommand.keep), ("x", .exclude), ("u", .automatic)] {
        #expect(DeepSkyReviewCommand.key(characters: key, keyCode: 0, modifiers: []) == expected)
        #expect(DeepSkyReviewCommand.key(characters: key.uppercased(), keyCode: 0, modifiers: .capsLock) == expected)
        for modifier: NSEvent.ModifierFlags in [.command, .option, .control, .shift] {
            #expect(DeepSkyReviewCommand.key(characters: key, keyCode: 0, modifiers: modifier) == nil)
        }
    }
    #expect(DeepSkyReviewCommand.key(characters: nil, keyCode: 123, modifiers: []) == .previous)
    #expect(DeepSkyReviewCommand.key(characters: nil, keyCode: 124, modifiers: []) == .next)
    #expect(DeepSkyReviewCommand.key(characters: nil, keyCode: 123, modifiers: .option) == nil)
    // Up/down still go through NSTableView, preserving Shift multi-selection.
    #expect(DeepSkyReviewCommand.key(characters: nil, keyCode: 125, modifiers: []) == nil)
    #expect(DeepSkyReviewCommand.key(characters: nil, keyCode: 126, modifiers: .shift) == nil)
    #expect(DeepSkyReviewCommand.key(characters: "z", keyCode: 6, modifiers: []) == nil)
}

@Test @MainActor func reviewHeaderSortingDoesNotPublishProgrammaticChangesOrReplaceSelection() {
    let coordinator = DeepSkyReviewTable.Coordinator()
    let paths = ["a.fit", "b.fit"]
    var selections: [Set<String>] = []
    var sorts: [(DeepSkyReviewSort, Bool)] = []
    coordinator.update(paths: paths, selected: [paths[1]], focused: paths[1], redraw: true,
                       row: { .init(index: $0, filename: paths[$0], decision: "keep", symbol: "checkmark", kept: true) },
                       select: { selections.append($0) })
    coordinator.updateSort(.eccentricity, reversed: false, chinese: false) { sorts.append(($0, $1)) }
    #expect(coordinator.table.numberOfColumns == 4)
    #expect(coordinator.table.headerView != nil)
    #expect(coordinator.table.sortDescriptors.first?.key == "eccentricity")
    #expect(coordinator.table.sortDescriptors.first?.ascending == false)
    #expect(sorts.isEmpty && selections.isEmpty)
    coordinator.table.sortDescriptors = [NSSortDescriptor(key: "eccentricity", ascending: true)]
    #expect(sorts.count == 1 && sorts.first?.0 == .eccentricity && sorts.first?.1 == true)
    #expect(coordinator.table.selectedRowIndexes == IndexSet(integer: 1) && selections.isEmpty)
    coordinator.updateSort(.attention, reversed: false, chinese: true) { sorts.append(($0, $1)) }
    #expect(coordinator.table.sortDescriptors.isEmpty && sorts.count == 1)
    // A detached table must not accept commands routed from a menu.
    var commands: [DeepSkyReviewCommand] = []
    coordinator.table.command = { commands.append($0) }
    coordinator.table.perform(.exclude)
    #expect(commands.isEmpty)
}

@Test @MainActor func reviewFocusRefreshPreservesPendingNativeSelectionUntilModelChanges() {
    let coordinator = DeepSkyReviewTable.Coordinator()
    let paths = ["a.fit", "b.fit", "c.fit"]
    var selections: [Set<String>] = []
    func update(_ selected: Set<String>, paths orderedPaths: [String] = paths, redraw: Bool = false) {
        coordinator.update(paths: orderedPaths, selected: selected, focused: selected.sorted().first,
                           redraw: redraw,
                           row: { .init(index: $0, filename: orderedPaths[$0], decision: "keep", symbol: "checkmark", kept: true) },
                           select: { selections.append($0) })
    }
    update([paths[0]], redraw: true)
    coordinator.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
    #expect(selections == [[paths[1]]])

    // AppKit has changed selection, while the focus-driven SwiftUI refresh
    // still carries the previous binding value from before mouse tracking.
    update([paths[0]])
    #expect(coordinator.table.selectedRowIndexes == IndexSet(integer: 1))
    #expect(selections == [[paths[1]]])

    // Explicit model navigation must still replace the native selection.
    update([paths[2]])
    #expect(coordinator.table.selectedRowIndexes == IndexSet(integer: 2))
    // A changed ordering reapplies that same model selection by path.
    update([paths[2]], paths: [paths[2], paths[0], paths[1]])
    #expect(coordinator.table.selectedRowIndexes == IndexSet(integer: 0))
    update([])
    #expect(coordinator.table.selectedRowIndexes.isEmpty)
    #expect(selections == [[paths[1]]])
}

@Test func reviewMetricSortDirectionPreservesCountsAndStableTies() throws {
    let frames = try [(0, 5.0, 0.7, 1.2), (1, 2.0, 0.3, 1.0), (2, 5.0, 0.7, 1.1)].map { index, fwhm, eccentricity, noise in
        try reviewTableFrame(index, fwhm: fwhm, eccentricity: eccentricity, noise: noise)
    }
    let selection = DeepSkyReviewSelection(settings: DeepSkySettings())
    func ordered(_ sort: DeepSkyReviewSort, reversed: Bool = false) -> DeepSkyReview.Listing {
        DeepSkyReview.listing(frames, selection: selection, filter: .all, query: "", sort: sort, reversed: reversed)
    }
    #expect(ordered(.fwhm).frames.map(\.index) == [0, 2, 1])
    #expect(ordered(.fwhm, reversed: true).frames.map(\.index) == [1, 0, 2])
    #expect(ordered(.eccentricity).frames.map(\.index) == [0, 2, 1])
    #expect(ordered(.eccentricity, reversed: true).frames.map(\.index) == [1, 0, 2])
    #expect(ordered(.noise).frames.map(\.index) == [0, 2, 1])
    #expect(ordered(.noise, reversed: true).frames.map(\.index) == [1, 2, 0])
    #expect(ordered(.capture, reversed: true).frames.map(\.index) == [2, 1, 0])
    #expect(ordered(.eccentricity).counts == ordered(.eccentricity, reversed: true).counts)
    #expect(frames.allSatisfy { selection.decision($0) == "auto" && selection.kept($0) })
}

@Test func reviewMetricSortingKeepsUnavailableMeasurementsLastInBothDirections() throws {
    var missing = try reviewTableFrame(0, fwhm: 10, eccentricity: 1, noise: 5)
    missing.starsMeasured = false
    missing.usable = false
    missing.coverage = 1
    var low = try reviewTableFrame(1, fwhm: 1, eccentricity: 0, noise: 0.2)
    low.coverage = 0
    var noFit = try reviewTableFrame(2, fwhm: 0, eccentricity: 0, noise: 0)
    noFit.usable = false
    noFit.coverage = 0
    var high = try reviewTableFrame(3, fwhm: 4, eccentricity: 0.7, noise: 2)
    high.coverage = 0.8
    let frames = [high, noFit, missing, low]
    let selection = DeepSkyReviewSelection(settings: DeepSkySettings())
    for sort: DeepSkyReviewSort in [.fwhm, .eccentricity, .noise, .coverage] {
        for reversed in [false, true] {
            let listing = DeepSkyReview.listing(frames, selection: selection, filter: .all,
                                                query: "", sort: sort, reversed: reversed)
            let ascending = (sort == .coverage) != reversed
            #expect(listing.frames.map(\.index) == (ascending ? [1, 3, 0, 2] : [3, 1, 0, 2]))
        }
    }
}

private func reviewTableFrame(_ index: Int, fwhm: Double, eccentricity: Double, noise: Double) throws -> DeepSkyReport.Frame {
    let object: [String: Any] = ["index": index, "input": "/tmp/review-table-\(index).fits", "bytes": 100, "modifiedTicks": 0,
        "reference": index == 0, "usable": true, "selected": true, "recommendedKeep": true,
        "temporalAvailable": true, "sky": 100, "noise": 2, "noiseRatio": noise, "coverage": 0.98, "fwhm": fwhm,
        "eccentricity": eccentricity, "starCount": 100, "starsMeasured": true, "matches": 50,
        "positiveFraction": 0, "negativeFraction": 0, "residualRms": 1,
        "rejectedLowSamples": 0, "rejectedHighSamples": 0, "stackComparedSamples": 1000,
        "errorCode": "", "message": "", "reasons": [], "warnings": [], "trails": []]
    return try JSONDecoder().decode(DeepSkyReport.Frame.self, from: JSONSerialization.data(withJSONObject: object))
}
