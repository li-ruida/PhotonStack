import AppKit
import SwiftUI

/// A reference peek belongs to this one review control, not to a global key
/// monitor. Ordinary mouse/Space input is held; AXPress toggles accessibly.
struct ReviewReferenceHoldButton: NSViewRepresentable {
    @Environment(\.isEnabled) private var parentEnabled
    let chinese: Bool
    let enabled: Bool
    let help: String
    let releaseGeneration: Int
    let onHoldChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ReviewReferenceButton { ReviewReferenceButton() }

    func updateNSView(_ button: ReviewReferenceButton, context: Context) {
        button.title = chinese ? "⇄ 参考帧" : "⇄ Reference"
        button.toolTip = help
        button.chinese = chinese
        button.setAccessibilityLabel(chinese ? "按住对照参考帧" : "Hold to compare reference frame")
        button.setAccessibilityHelp(help)
        button.onHoldChanged = onHoldChanged
        let effectiveEnabled = enabled && parentEnabled
        if !effectiveEnabled || button.releaseGeneration != releaseGeneration { button.release(deferred: true) }
        if !effectiveEnabled, button.window?.firstResponder === button { button.window?.makeFirstResponder(nil) }
        button.isEnabled = effectiveEnabled
        button.releaseGeneration = releaseGeneration
        button.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReviewReferenceButton, context: Context) -> CGSize? {
        let size = nsView.intrinsicContentSize
        return CGSize(width: max(22, size.width), height: max(22, size.height))
    }

    static func dismantleNSView(_ button: ReviewReferenceButton, coordinator: ()) {
        button.stop()
        button.onHoldChanged = nil
    }
}

final class ReviewReferenceButton: NSButton {
    var onHoldChanged: ((Bool) -> Void)?
    var releaseGeneration = 0
    var chinese = false
    private var holding = false
    private var trackingPointer = false
    private var holdingSpace = false
    private var changeGeneration = 0
    private var observers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        controlSize = .small
        font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        target = self
        action = #selector(activate)
        keyEquivalent = ""
        setAccessibilityIdentifier("review.compare-reference")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var acceptsFirstResponder: Bool { true }

    private var canHold: Bool {
        isEnabled && window != nil && window === NSApp.keyWindow && window?.attachedSheet == nil && NSApp.isActive
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard let window else { return }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                // Sheet/key-window notifications may arrive inside a SwiftUI
                // update. Release native state now, publish the binding later.
                MainActor.assumeIsolated { self?.release(deferred: true) }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.release(deferred: true) }
        })
    }

    override func mouseDown(with event: NSEvent) {
        guard canHold else { super.mouseDown(with: event); return }
        trackingPointer = true
        window?.makeFirstResponder(self)
        setHolding(true)
        defer { trackingPointer = false; release() }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, holding { release(); return }
        if event.keyCode == 49, canHold,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if !event.isARepeat { holdingSpace = true; setHolding(true) }
            return
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49, holdingSpace { release(); return }
        super.keyUp(with: event)
    }

    override func resignFirstResponder() -> Bool {
        release()
        return super.resignFirstResponder()
    }

    @objc private func activate() {
        guard !trackingPointer, !holdingSpace, canHold else { return }
        setHolding(!holding)
    }

    override func accessibilityPerformPress() -> Bool {
        guard canHold else { return false }
        setHolding(!holding)
        return true
    }

    override func accessibilityValue() -> Any? {
        holding ? (chinese ? "参考帧" : "Reference frame") : (chinese ? "当前帧" : "Current frame")
    }

    func release(deferred: Bool = false) {
        holdingSpace = false
        setHolding(false, deferred: deferred)
    }

    func stop() {
        release(deferred: true)
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func setHolding(_ value: Bool, deferred: Bool = false) {
        guard value != holding else { return }
        holding = value
        highlight(value)
        changeGeneration += 1
        NSAccessibility.post(element: self, notification: .valueChanged)
        guard let onHoldChanged else { return }
        if deferred {
            let generation = changeGeneration
            Task { @MainActor [weak self] in
                guard self == nil || self?.changeGeneration == generation else { return }
                onHoldChanged(value)
            }
        } else {
            onHoldChanged(value)
        }
    }
}

private struct ReviewReferenceHoldButtonPreview: View {
    let chinese: Bool
    let light: Bool
    @State private var holding = false
    var body: some View {
        HStack(spacing: 12) {
            ReviewReferenceHoldButton(chinese: chinese, enabled: true,
                                      help: chinese ? "按住查看参考帧，松开恢复" : "Hold to view the reference; release to restore",
                                      releaseGeneration: 0) { holding = $0 }
            Text(holding ? (chinese ? "参考帧" : "Reference frame") : (chinese ? "当前帧" : "Current frame"))
                .font(.caption)
        }
        .padding(16).frame(width: 320)
        .photonStackTheme(appearance: light ? .light : .darkroom, canvasBackground: .nearBlack)
    }
}

#Preview("Review reference · English · Dark") { ReviewReferenceHoldButtonPreview(chinese: false, light: false) }
#Preview("Review reference · English · Light") { ReviewReferenceHoldButtonPreview(chinese: false, light: true) }
#Preview("筛片参考帧 · 中文 · 暗房") { ReviewReferenceHoldButtonPreview(chinese: true, light: false) }
#Preview("筛片参考帧 · 中文 · 浅色") { ReviewReferenceHoldButtonPreview(chinese: true, light: true) }
