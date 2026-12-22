import AppKit
import SwiftUI

/// SwiftUI's minimum frame measures content, while the product's minimum size
/// includes title bar chrome. Measure that inset and let SwiftUI own the limit.
struct PhotonStackWindowSize: NSViewRepresentable {
    @Binding var minimumContentHeight: CGFloat
    @Environment(\.openWindow) private var openWindow
    let onAttach: (NSWindow, OpenWindowAction) -> Void

    func makeNSView(context: Context) -> Attachment {
        let view = Attachment()
        view.onAttach = { [openWindow, onAttach] window in onAttach(window, openWindow) }
        return view
    }
    func updateNSView(_ nsView: Attachment, context: Context) {
        nsView.onMinimumHeight = { height in
            if abs(minimumContentHeight - height) > 0.5 { minimumContentHeight = height }
        }
        nsView.measureChrome()
    }

    final class Attachment: NSView {
        var onAttach: ((NSWindow) -> Void)?
        var onMinimumHeight: ((CGFloat) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onAttach?(window) }
            measureChrome()
        }
        override func layout() {
            super.layout()
            measureChrome()
        }
        func measureChrome() {
            guard let window else { return }
            let chromeHeight = max(0, window.frame.height - window.contentLayoutRect.height)
            let minimum = max(0, 720 - chromeHeight)
            DispatchQueue.main.async { [weak self] in
                self?.onMinimumHeight?(minimum)
            }
        }
    }
}
