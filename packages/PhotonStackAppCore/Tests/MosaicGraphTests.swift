import Testing
@testable import PhotonStackAppCore

@Test func mosaicPanelReuseSurvivesDisplayChangesAndReordering() {
    func plan(_ inputs: [String], _ width: Int = 1024, blend: String = "average",
              backend: DeepSkyComputeBackend = .cpu) -> MosaicGraph {
        MosaicGraph(panels: inputs, engine: "A", backend: backend, stitch: ["blend": blend], previewWidth: width)
    }
    let initial = plan(["a", "b"])
    let resized = plan(["a", "b"], 2048)
    #expect(initial.stitchKey == resized.stitchKey)
    #expect(initial.previewKey != resized.previewKey)
    let changed = plan(["a", "b"], blend: "feather")
    #expect(initial.stitchKey != changed.stitchKey)
    #expect(initial.panelKey(1) == changed.panelKey(1))
    let reordered = plan(["b", "a"])
    #expect(initial.stitchKey != reordered.stitchKey)
    #expect(initial.panelKey(0) == reordered.panelKey(1))
    #expect(initial.panelKey(0) != plan(["a", "b"], backend: .metal).panelKey(0))
    #expect(initial.panelKey(0) != plan(["c", "b"]).panelKey(0))
}
