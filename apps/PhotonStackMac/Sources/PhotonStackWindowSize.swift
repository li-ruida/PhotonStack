import AppKit
import SwiftUI

/// SwiftUI's minimum frame measures content, while the product's minimum size
/// includes title bar chrome. Measure that inset and let SwiftUI own the limit.
struct PhotonStackWindowSize: NSViewRepresentable {
    @Binding var minimumContentHeight: CGFloat
    func makeNSView(context: Context) -> Attachment { Attachment() }
    func updateNSView(_ nsView: Attachment, context: Context) {
        nsView.onMinimumHeight = { height in
            if abs(minimumContentHeight - height) > 0.5 { minimumContentHeight = height }
        }
        nsView.measureChrome()
    }

    final class Attachment: NSView {
        var onMinimumHeight: ((CGFloat) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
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
