import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The inspector keeps the existing split layout while exposing a remembered,
/// constrained width. Dragging left grows the trailing inspector.
struct WorkspaceInspectorDivider: View {
    @Binding var width: Double
    var chinese: Bool

    var body: some View {
        #if os(macOS)
        InspectorResizeHandle(width: $width, chinese: chinese)
            .frame(width: 6)
            .frame(maxHeight: .infinity)
            .background {
                Rectangle().fill(PhotonStackTheme.chrome)
                    .overlay { Rectangle().fill(PhotonStackTheme.hairline).frame(width: 1) }
                    .allowsHitTesting(false)
            }
        #endif
    }
}

#if os(macOS)
/// Native dragging uses window coordinates. The handle itself moves as the
/// inspector resizes, so its local coordinates are not a stable drag origin.
private struct InspectorResizeHandle: NSViewRepresentable {
    @Binding var width: Double
    let chinese: Bool
    @Environment(\.isEnabled) private var isEnabled

    final class Coordinator {
        var width: Binding<Double>
        init(width: Binding<Double>) { self.width = width }
    }
    func makeCoordinator() -> Coordinator { Coordinator(width: $width) }
    func makeNSView(context: Context) -> InspectorResizeHandleView { InspectorResizeHandleView() }
    func updateNSView(_ view: InspectorResizeHandleView, context: Context) {
        context.coordinator.width = $width
        view.interactionEnabled = isEnabled
        view.updateWidth(width)
        view.onWidthChanged = { [coordinator = context.coordinator] in coordinator.width.wrappedValue = $0 }
        view.setAccessibilityLabel(chinese ? "检查器宽度" : "Inspector width")
        let help = chinese ? "拖动调整检查器宽度（300–420 pt）" : "Drag to resize the inspector (300–420 pt)"
        view.toolTip = help
        view.setAccessibilityHelp(help)
    }
    static func dismantleNSView(_ view: InspectorResizeHandleView, coordinator: Coordinator) {
        view.cancelDrag()
        view.onWidthChanged = nil
    }
}

private final class InspectorResizeHandleView: NSView {
    var onWidthChanged: ((Double) -> Void)?
    var interactionEnabled = true {
        didSet { if !interactionEnabled { cancelDrag() } }
    }
    private var width = 340.0
    private var dragOrigin: (windowX: CGFloat, width: Double)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityIdentifier("workspace.inspector.resize")
    }
    required init?(coder: NSCoder) { return nil }
    override var intrinsicContentSize: NSSize { NSSize(width: 6, height: NSView.noIntrinsicMetric) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        cancelDrag()
    }
    override func mouseDown(with event: NSEvent) {
        guard interactionEnabled, let window, event.window === window else { return }
        dragOrigin = (event.locationInWindow.x, width)
    }
    override func mouseDragged(with event: NSEvent) {
        guard interactionEnabled, let window, event.window === window, let dragOrigin else { return }
        setWidth(dragOrigin.width - Double(event.locationInWindow.x - dragOrigin.windowX))
    }
    override func mouseUp(with event: NSEvent) { cancelDrag() }

    func cancelDrag() { dragOrigin = nil }
    func updateWidth(_ value: Double) { width = Self.clamp(value) }
    private static func clamp(_ value: Double) -> Double { value.isFinite ? min(420, max(300, value)) : 340 }
    private func setWidth(_ value: Double) {
        let next = Self.clamp(value)
        guard next != width else { return }
        width = next
        onWidthChanged?(next)
        NSAccessibility.post(element: self, notification: .valueChanged)
    }
    override func accessibilityValue() -> Any? { NSNumber(value: width) }
    override func accessibilityValueDescription() -> String? { "\(Int(width)) pt" }
    override func accessibilityMinValue() -> Any? { NSNumber(value: 300) }
    override func accessibilityMaxValue() -> Any? { NSNumber(value: 420) }
    override func accessibilityOrientation() -> NSAccessibilityOrientation { .vertical }
    override func isAccessibilityEnabled() -> Bool { interactionEnabled }
    override func accessibilityPerformIncrement() -> Bool {
        guard interactionEnabled else { return false }
        setWidth(width + 20)
        return true
    }
    override func accessibilityPerformDecrement() -> Bool {
        guard interactionEnabled else { return false }
        setWidth(width - 20)
        return true
    }
}
#endif
