import AppKit
import SwiftUI

enum DeepSkyReviewCommand: Hashable {
    case keep, exclude, automatic, undo, previous, next

    /// Plain review keys belong to the native table, never a window-level
    /// shortcut. Shift, Option, Control and Command preserve their own meaning.
    static func key(characters: String?, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Self? {
        guard modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return nil }
        if keyCode == 123 { return .previous }
        if keyCode == 124 { return .next }
        switch characters?.lowercased() {
        case "p": return .keep
        case "x": return .exclude
        case "u": return .automatic
        default: return nil
        }
    }
}

@MainActor
struct DeepSkyReviewCommandActions {
    let enabled: Set<DeepSkyReviewCommand>
    func isEnabled(_ command: DeepSkyReviewCommand) -> Bool {
        enabled.contains(command) && DeepSkyReviewNativeTable.focusedTable != nil
    }
    func perform(_ command: DeepSkyReviewCommand) {
        guard isEnabled(command) else { return }
        DeepSkyReviewNativeTable.focusedTable?.perform(command)
    }
}

private struct DeepSkyReviewActionsKey: FocusedValueKey { typealias Value = DeepSkyReviewCommandActions }
extension FocusedValues {
    var deepSkyReviewActions: DeepSkyReviewCommandActions? {
        get { self[DeepSkyReviewActionsKey.self] }
        set { self[DeepSkyReviewActionsKey.self] = newValue }
    }
}

/// The only responder that accepts plain review keys. No event monitor is
/// installed, so field editors, other sheets and other windows keep their keys.
@MainActor
final class DeepSkyReviewNativeTable: NSTableView {
    var interactionEnabled = true {
        didSet {
            if !interactionEnabled, window?.firstResponder === self { window?.makeFirstResponder(nil) }
        }
    }
    var command: ((DeepSkyReviewCommand) -> Void)?
    var focusChanged: ((Bool) -> Void)?

    static var focusedTable: DeepSkyReviewNativeTable? {
        guard let app = NSApp, let window = app.keyWindow, window.attachedSheet == nil,
              let table = window.firstResponder as? DeepSkyReviewNativeTable,
              table.window === window, table.interactionEnabled,
              !table.isHiddenOrHasHiddenAncestor else { return nil }
        return table
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { notifyFocus() }
        return result
    }
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { notifyFocus() }
        return result
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        notifyFocus()
    }
    private func notifyFocus() {
        // Responder changes can occur during a representable update. Publish
        // only after AppKit has installed the final responder, not mid-update.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.focusChanged?(self.interactionEnabled && self.window?.firstResponder === self)
        }
    }
    override func keyDown(with event: NSEvent) {
        guard Self.focusedTable === self, event.window === window,
              let action = DeepSkyReviewCommand.key(characters: event.charactersIgnoringModifiers,
                                                    keyCode: event.keyCode, modifiers: event.modifierFlags) else {
            super.keyDown(with: event)
            return
        }
        if !event.isARepeat || action == .previous || action == .next { perform(action) }
    }
    func perform(_ action: DeepSkyReviewCommand) {
        guard Self.focusedTable === self else { return }
        command?(action)
    }
}
