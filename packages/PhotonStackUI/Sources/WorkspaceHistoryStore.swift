import Foundation
import Observation
import PhotonStackAppCore

struct PreviewHistoryState {
    var previewURL: URL?
    var previewOperationID: EditOperation.ID?
    var editGraphNeedsReplay: Bool
    var canvasMode: WorkspaceCanvasMode
    var activeLayerID: ProcessingLayer.ID?
    var layers: [ProcessingLayer]
    var editGraph: EditGraph
}

struct EditGraphHistoryState: Equatable {
    var editGraph: EditGraph
    var previewOperationID: EditOperation.ID?
    var layers: [ProcessingLayer]
    var activeLayerID: ProcessingLayer.ID?
}

@MainActor @Observable
final class WorkspaceHistoryStore {
    private let capacity: Int
    var previews: [PreviewHistoryState] = []
    private(set) var undoStack: [EditGraphHistoryState] = []
    private(set) var redoStack: [EditGraphHistoryState] = []

    init(capacity: Int = 50) {
        self.capacity = max(1, capacity)
    }

    var canStepBack: Bool { !previews.isEmpty }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func appendPreview(_ state: PreviewHistoryState) {
        previews.append(state)
        if previews.count > capacity { previews.removeFirst(previews.count - capacity) }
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
