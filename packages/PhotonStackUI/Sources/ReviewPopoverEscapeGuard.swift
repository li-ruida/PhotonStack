import AppKit
import SwiftUI

/// A SwiftUI popover can leave its presenting sheet as the key window.
/// Consume that window's Escape before its sheet-level cancel action runs.
struct ReviewPopoverEscapeGuard: NSViewRepresentable {
    @Binding var isPresented: Bool

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        view.update(presented: isPresented) { isPresented = false }
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.invalidate() }

    final class Anchor: NSView {
        private var presented = false
        private var close: (() -> Void)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update(presented: Bool, close: @escaping () -> Void) {
            self.presented = presented
            self.close = close
            if presented { start() } else { stop() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            if presented { start() }
        }

        private func start() {
            guard monitor == nil, window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.presented, let window = self.window,
                      window.isKeyWindow, event.window === window,
                      !self.isHiddenOrHasHiddenAncestor, event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return event }
                self.presented = false
                self.stop()
                self.close?()
                return nil
            }
        }

        private func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        func invalidate() {
            presented = false
            close = nil
            stop()
        }
    }
}
