import AppKit
import Foundation
import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
import Testing
@testable import PhotonStackUI

@Test @MainActor func sidebarSearchFindsMosaicFramesWithoutLosingTheirPanel() throws {
    let folderURL = URL(fileURLWithPath: "/unmounted/M31 panel")
    let frames = ["Light_001.fit", "Light_002.fit"].map { folderURL.appendingPathComponent($0) }
    let data = try JSONSerialization.data(withJSONObject: ["directory": folderURL.absoluteString,
                                                         "frames": frames.map(\.absoluteString)])
    let folder = try JSONDecoder().decode(MosaicPanelFolder.self, from: data)
    var panel = PhotonStackAsset(originalURL: frames[0], kind: .fits, role: .mosaic)
    panel.mosaicFolder = folder
    let groups = SidebarAssetGroups(assets: [panel], mosaicPanelOrder: [], usesMosaicWorkflow: true)
    func visibleFrames(_ query: String) -> [URL]? {
        let visible = groups.matching(SidebarAssetSearch(query))
        guard let group = visible.first, group.assets.map(\.id) == [panel.id] else { return nil }
        return group.frames(for: panel)
    }
    #expect(visibleFrames("  light_002  \n") == [frames[1]])
    #expect(visibleFrames("light_002") == [frames[1]])
    #expect(visibleFrames("m31") == frames)
    #expect(visibleFrames("Light_003") == nil)
    #expect(visibleFrames(" \n") == frames)
    #expect(visibleFrames("Light_001") == [frames[0]])
    for query in ["Light_002", "M31", ""] {
        let search = SidebarAssetSearch(query)
        let group = try #require(groups.matching(search).first)
        let expected: SidebarSelection? = query.isEmpty ? nil :
            (query == "M31" ? .asset(panel.id) : .frame(panel.id, frames[1]))
        #expect(group.firstMatch(for: search) == expected)
    }
}

private actor SidebarSearchSettings: AppSettingsStoring {
    func load() -> AppSettings { AppSettings(autosaveEnabled: false, language: .english) }
    func save(_ settings: AppSettings) {}
}

@Test @MainActor func sidebarGroupsSkipFileLookupsFor711PanelFramesAndRecheckAmbiguousLinks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PanelGroup-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let frames = (0..<711).map { root.appendingPathComponent("light-\($0).fit") }
    let data = try JSONSerialization.data(withJSONObject: ["directory": root.absoluteString,
                                                           "frames": frames.map(\.absoluteString)])
    var panel = PhotonStackAsset(originalURL: frames[0], kind: .fits)
    panel.mosaicFolder = try JSONDecoder().decode(MosaicPanelFolder.self, from: data)
    let exactChild = PhotonStackAsset(originalURL: frames[1], kind: .fits)
    let groups = SidebarAssetGroups(assets: [panel, exactChild], mosaicPanelOrder: [panel.id], usesMosaicWorkflow: true)
    var lookups = 0
    for query in ["", "light-710", "no-match"] {
        let visible = groups.matching(SidebarAssetSearch(query)) { url in
            lookups += 1
            return url.path
        }
        #expect(visible.flatMap(\.assets).map(\.id) == (query == "no-match" ? [] : [panel.id]))
    }
    #expect(lookups == 0)

    let linkedURL = root.appendingPathComponent("linked.fit")
    let independentURL = root.appendingPathComponent("independent.fit")
    try Data().write(to: frames[1])
    try Data().write(to: independentURL)
    try FileManager.default.createSymbolicLink(at: linkedURL, withDestinationURL: frames[1])
    let linked = PhotonStackAsset(originalURL: linkedURL, kind: .fits)
    let mixed = SidebarAssetGroups(assets: [panel, exactChild, linked], mosaicPanelOrder: [panel.id],
                                   usesMosaicWorkflow: true)
    #expect(mixed.matching(SidebarAssetSearch("linked")).isEmpty)
    try FileManager.default.removeItem(at: linkedURL)
    try FileManager.default.createSymbolicLink(at: linkedURL, withDestinationURL: independentURL)
    #expect(mixed.matching(SidebarAssetSearch("linked")).flatMap(\.assets).map(\.id) == [linked.id])
}

@Test @MainActor func sidebarGroupsFollowWorkflowAndAssetRoleChanges() throws {
    var project = PhotonStackProject(name: "Role changes")
    let light = PhotonStackAsset(originalURL: URL(fileURLWithPath: "/unmounted/first.fit"), kind: .fits)
    project.assets = [light]
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        processingService: UnavailableProcessingService(), settingsRepository: SidebarSearchSettings())
    func roles() -> [CalibrationFrameRole] {
        model.sidebarAssetGroups.matching(SidebarAssetSearch("first")).map(\.role)
    }
    #expect(roles() == [.light])
    model.chooseMosaicWorkflow(true)
    #expect(roles() == [.mosaic])
    model.chooseMosaicWorkflow(false)
    #expect(roles() == [.light])
    model.setRole(.dark, for: light)
    #expect(roles() == [.dark])
}

/// Filtering the actual native List must never navigate away from the current
/// source, including when its selected row disappears and then comes back.
@Test @MainActor func sidebarSearchPreservesCanvasWhenSelectedSourceIsFilteredOut() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SidebarSearch-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let firstURL = root.appendingPathComponent("first-original.png")
    let secondURL = root.appendingPathComponent("second-original.png")
    for url in [firstURL, secondURL] { try Data([0]).write(to: url) }
    var project = PhotonStackProject(name: "Sidebar search")
    project.addAssets(from: [firstURL, secondURL])
    let first = try #require(project.assets.first)
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        processingService: UnavailableProcessingService(), settingsRepository: SidebarSearchSettings(),
        previewDirectory: root.appendingPathComponent("previews"))
    model.select(first)
    _ = NSApplication.shared
    let host = NSHostingView(rootView: AssetSidebar(model: model, onImportFiles: {}, onImportFolder: {})
        .frame(width: 280, height: 620))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 620),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }

    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    func table() -> NSTableView? { descendants(host).compactMap { $0 as? NSTableView }.first }
    func searchField() -> NSTextField? {
        descendants(host).compactMap { $0 as? NSTextField }.first {
            $0.isEditable && $0.placeholderString == "Search assets"
        }
    }
    func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(predicate())
    }
    func editSearch(_ value: String) throws {
        let field = try #require(searchField())
        field.stringValue = value
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }
    func assertPreserved() async throws {
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
            #expect(model.previewURL == firstURL)
            #expect(model.selectedAssetID == first.id)
            #expect(model.canvasMode == .sourcePreview)
        }
    }

    try await waitFor { searchField() != nil && (table()?.numberOfRows ?? 0) >= 3 }
    let allRows = try #require(table()).numberOfRows
    try editSearch("second")
    try await waitFor { table().map { $0.numberOfRows > 0 && $0.numberOfRows < allRows } == true }
    try await assertPreserved()
    #expect(table()?.selectedRowIndexes.isEmpty == true)
    try editSearch("no-such-source")
    try await waitFor { table()?.numberOfRows == 0 }
    try await assertPreserved()
    try editSearch("")
    try await waitFor { table()?.numberOfRows == allRows }
    try await assertPreserved()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PHOTONSTACK_ASSET_BENCHMARK"] == "1"))
@MainActor func workspaceAssetLookupBenchmark() {
    var project = PhotonStackProject(name: "Lookup benchmark")
    project.assets = (0..<711).map { index in
        PhotonStackAsset(originalURL: URL(fileURLWithPath: "/synthetic/light-\(index).fits"), kind: .fits)
    }
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        processingService: UnavailableProcessingService(), settingsRepository: SidebarSearchSettings())
    model.select(project.assets.last!)
    var durations: [Double] = []
    for _ in 0..<22 {
        var count = 0
        let start = ContinuousClock.now
        for _ in 0..<20 {
            count += model.lightAssets.count + model.darkAssets.count + model.mosaicAssets.count
            count += model.batchRegistrationAssets.count
            if model.selectedAsset?.id == project.assets.last?.id { count += 1 }
        }
        let duration = start.duration(to: .now).components
        durations.append(Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15)
        #expect(count == 20 * (711 * 2 + 1))
    }
    print("711 assets, 20 lookup sets, warm median ms", durations.dropFirst().sorted()[10])
}

@Test @MainActor func workspaceAssetIndexesTrackRolesPanelOrderAndRemoval() throws {
    let a = PhotonStackAsset(originalURL: URL(fileURLWithPath: "/synthetic/a.fits"), kind: .fits)
    let b = PhotonStackAsset(originalURL: URL(fileURLWithPath: "/synthetic/b.fits"), kind: .fits)
    var project = PhotonStackProject(name: "Asset changes")
    project.assets = [a, b]
    let model = PhotonStackWorkspaceModel(project: project, language: .english, autosaveEnabled: false,
        processingService: UnavailableProcessingService(), settingsRepository: SidebarSearchSettings())
    model.select(b)
    #expect(model.selectedAsset == b)
    #expect(model.lightAssets == [a, b])
    #expect(model.batchRegistrationAssets == [a, b])
    #expect(model.mosaicAssets.isEmpty)
    model.chooseMosaicWorkflow(true)
    #expect(model.mosaicAssets == [a, b])
    model.moveMosaicPanel(b.id, direction: .up)
    #expect(model.mosaicAssets == [b, a])
    model.chooseMosaicWorkflow(false)
    #expect(model.mosaicAssets.isEmpty)
    model.setRole(.dark, for: b)
    #expect(model.selectedAsset?.role == .dark)
    #expect(model.darkAssets.map(\.id) == [b.id])
    #expect(model.lightAssets == [a])
    #expect(model.batchRegistrationAssets == [a])
    model.removeAsset(a)
    #expect(model.asset(withID: a.id) == nil)
    #expect(model.selectedAsset?.id == b.id)
    #expect(model.batchRegistrationAssets.map(\.id) == [b.id])
}
