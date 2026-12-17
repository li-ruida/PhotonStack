import Foundation
import Observation
import PhotonStackAppCore

struct PreviewHistoryState: Equatable, Sendable {
    /// Navigation can temporarily show a different source without changing
    /// the edit graph. Store only the other side's display coordinates here.
    struct Viewpoint: Equatable, Sendable {
        let asset: UUID?
        let input: URL?
        let operation: UUID?
        let replay: Bool
        let mode: WorkspaceCanvasMode
        let layer: UUID?
    }
    var selectedAssetID: PhotonStackAsset.ID? = nil
    var previewURL: URL?
    var previewOperationID: EditOperation.ID?
    var editGraphNeedsReplay: Bool
    var canvasMode: WorkspaceCanvasMode
    var activeLayerID: ProcessingLayer.ID?
    var layers: [ProcessingLayer]
    var editGraph: EditGraph
    var opposite: Viewpoint?

    var viewpoint: Viewpoint {
        Viewpoint(asset: selectedAssetID, input: previewURL, operation: previewOperationID,
                  replay: editGraphNeedsReplay, mode: canvasMode, layer: activeLayerID)
    }

    func inverse(using current: Self) -> Self {
        let view = opposite ?? current.viewpoint
        return Self(selectedAssetID: view.asset, previewURL: view.input, previewOperationID: view.operation,
                    editGraphNeedsReplay: view.replay, canvasMode: view.mode, activeLayerID: view.layer,
                    layers: current.layers, editGraph: current.editGraph, opposite: viewpoint)
    }
}

struct EditGraphHistoryState: Equatable, Sendable {
    var editGraph: EditGraph
    var previewOperationID: EditOperation.ID?
    var layers: [ProcessingLayer]
    var activeLayerID: ProcessingLayer.ID?
}

@MainActor @Observable
final class WorkspaceHistoryStore {
    private let capacity: Int
    var previews: [PreviewHistoryState] = []
    var forward: [PreviewHistoryState] = []
    private(set) var undoStack: [EditGraphHistoryState] = []
    private(set) var redoStack: [EditGraphHistoryState] = []

    init(capacity: Int = 50) {
        self.capacity = max(1, capacity)
    }

    var canStepBack: Bool { !previews.isEmpty }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func appendPreview(_ state: PreviewHistoryState) {
        forward.removeAll()
        redoStack.removeAll()
        previews.append(state)
        if previews.count > capacity { previews.removeFirst(previews.count - capacity) }
    }

    func beginBrowsing(from state: PreviewHistoryState) {
        if !previews.isEmpty, previews.last?.opposite == nil {
            previews[previews.count - 1].opposite = state.viewpoint
        }
        if !forward.isEmpty, forward.last?.opposite == nil {
            forward[forward.count - 1].opposite = state.viewpoint
        }
    }

    /// Layer-only commits do not have an edit-graph operation. Keep both
    /// cursors aligned when a checkpoint also represents a graph change.
    func movePreview(redo: Bool, current: PreviewHistoryState) -> PreviewHistoryState? {
        let target: PreviewHistoryState
        if redo {
            guard let next = forward.popLast() else { return nil }
            target = next
            previews.append(target.inverse(using: current))
            if previews.count > capacity { previews.removeFirst(previews.count - capacity) }
        } else {
            guard let prior = previews.popLast() else { return nil }
            target = prior
            forward.append(target.inverse(using: current))
            if forward.count > capacity { forward.removeFirst(forward.count - capacity) }
        }
        if current.editGraph != target.editGraph {
            let snapshot = EditGraphHistoryState(editGraph: current.editGraph,
                previewOperationID: current.previewOperationID, layers: current.layers, activeLayerID: current.activeLayerID)
            if redo && redoStack.last?.editGraph == target.editGraph { _ = self.redo(current: snapshot) }
            if !redo && undoStack.last?.editGraph == target.editGraph { _ = undo(current: snapshot) }
        }
        return target
    }

    func clearEdits() {
        undoStack.removeAll()
        redoStack.removeAll()
    }

    func record(_ snapshot: EditGraphHistoryState) {
        if undoStack.last != snapshot { undoStack.append(snapshot) }
        if undoStack.count > capacity { undoStack.removeFirst(undoStack.count - capacity) }
        redoStack.removeAll()
    }

    func undo(current: EditGraphHistoryState) -> EditGraphHistoryState? {
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(current)
        return previous
    }

    func redo(current: EditGraphHistoryState) -> EditGraphHistoryState? {
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(current)
        return next
    }
}
