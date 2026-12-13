import Foundation
import PhotonGraph

/// Panel and stitch identity are independent of display width. Indexes locate
/// nodes within this plan, while content keys survive a reordering of panels.
package struct MosaicGraph: Sendable {
    enum Stage: Hashable, Sendable {
        case panel(Int), stitch, preview
    }

    private let graph: ProcessingGraph<Stage>

    package init(panels: [String], engine: String, backend: DeepSkyComputeBackend,
                 stitch: [String: String], previewWidth: Int) {
        var nodes = panels.enumerated().map { index, generation in
            ProcessingGraph<Stage>.Node(.panel(index), operation: "mosaic.prepare",
                                        fields: [engine, backend.rawValue, generation])
        }
        let settings = stitch.keys.sorted().flatMap { [$0, stitch[$0]!] }
        nodes.append(.init(.stitch, operation: "mosaic.stitch", inputs: panels.indices.map(Stage.panel),
                           fields: settings))
        nodes.append(.init(.preview, operation: "mosaic.preview", inputs: [.stitch], fields: [String(previewWidth)]))
        // Construction creates exactly one unique node per panel and two fixed consumers.
        graph = try! ProcessingGraph(nodes)
    }

    package func panelKey(_ index: Int) -> String? { graph.keys[.panel(index)]?.hex }
    package var stitchKey: String { graph.keys[.stitch]!.hex }
    package var previewKey: String { graph.keys[.preview]!.hex }
}
