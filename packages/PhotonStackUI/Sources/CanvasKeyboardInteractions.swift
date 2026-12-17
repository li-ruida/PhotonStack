#if os(macOS)
import AppKit
import SwiftUI

/// Menu actions belong to the active workspace scene. Each closure validates
/// the native responder again, so a field editor or sheet keeps its own keys.
struct CanvasCommandActions {
    var canPerform: () -> Bool
    var fit: () -> Void
    var actualSize: () -> Void
    var zoomIn: () -> Void
    var zoomOut: () -> Void
    var toggleZoom: () -> Void
    var toggleComparison: () -> Void
    var moveHistory: ((Bool) -> Bool)? = nil
    var isEnabled: Bool { canPerform() }
}

private struct CanvasActionsKey: FocusedValueKey { typealias Value = CanvasCommandActions }
extension FocusedValues {
    var canvasActions: CanvasCommandActions? {
        get { self[CanvasActionsKey.self] }
        set { self[CanvasActionsKey.self] = newValue }
    }
}

struct CanvasPixelReading: Equatable {
    let x: Int
    let y: Int
    let red: Int
    let green: Int
    let blue: Int
}

/// Pointer samples have their own observation boundary: moving over an image
/// must not invalidate the canvas, its source menu, or file availability checks.
@MainActor
final class CanvasPixelState: ObservableObject {
    @Published private(set) var reading: CanvasPixelReading?

    func update(_ reading: CanvasPixelReading?) {
        guard self.reading != reading else { return }
        self.reading = reading
    }
}

@MainActor
final class CanvasInteractionController: ObservableObject {
    @Published var imageSize: CGSize = .zero
    @Published var displayedInfo: CanvasHUDInfo?
    let pixels = CanvasPixelState()
    var pixel: CanvasPixelReading? {
        get { pixels.reading }
        set { pixels.update(newValue) }
    }
    // The controller survives source changes, unlike the native view's
    // coordinator. One loader bounds decoding and retains the same small cache
    // while switching A → B → A, and is released with the workspace preview.
    let imageLoader = NativePreviewImageLoader()
    @Published var loading = false
    @Published var loadFailure: String?
    weak var hostView: NSView?
    var hasImage = false
    var isShowingComparison = false
    var actions: CanvasCommandActions?
    var setComparison: ((Bool) -> Void)?
    var nativeOwner: ObjectIdentifier?
    var beginNativePeek: (() -> Void)?
    var endNativePeek: (() -> Void)?
    private var peeking = false
    private var comparing = false

    var acceptsCommands: Bool {
        guard hasImage, let window = hostView?.window,
              window === NSApp.keyWindow, window.attachedSheet == nil,
              !(window.firstResponder is NSTextView),
              !(window.firstResponder is NSTextField) else { return false }
        return true
    }

    func beginPeek() {
        guard !peeking, acceptsCommands, beginNativePeek != nil else { return }
        peeking = true
        beginNativePeek?()
    }

    func endPeek() {
        guard peeking else { return }
        peeking = false
        endNativePeek?()
    }

    func beginComparison() {
        guard !comparing, acceptsCommands else { return }
        comparing = true
        setComparison?(true)
    }

    func endComparison() {
        guard comparing else { return }
        comparing = false
        setComparison?(false)
    }

    func releaseTemporaryActions() { endPeek(); endComparison() }

    func detachNative(owner: ObjectIdentifier) {
        guard nativeOwner == owner else { return }
        endPeek()
        nativeOwner = nil
        beginNativePeek = nil
        endNativePeek = nil
    }
}

private struct CanvasInteractionKey: EnvironmentKey {
    static let defaultValue: CanvasInteractionController? = nil
}
private struct CanvasProvenanceKey: EnvironmentKey { static let defaultValue: CanvasHUDInfo? = nil }
extension EnvironmentValues {
    var canvasInteraction: CanvasInteractionController? {
        get { self[CanvasInteractionKey.self] }
        set { self[CanvasInteractionKey.self] = newValue }
    }
    var canvasProvenance: CanvasHUDInfo? {
        get { self[CanvasProvenanceKey.self] }
        set { self[CanvasProvenanceKey.self] = newValue }
    }
}

/// SwiftUI key equivalents do not represent key-up, and cannot scope a held
/// gesture to a native field editor. This non-hit-testing bridge handles only
/// those canvas gestures; Command shortcuts stay in AppCommands.
struct CanvasKeyboardBridge: NSViewRepresentable {
    let controller: CanvasInteractionController
    let actions: CanvasCommandActions
    let hasImage: Bool
    let isShowingComparison: Bool
    let setComparison: (Bool) -> Void

    func makeNSView(context: Context) -> CanvasKeyboardView { CanvasKeyboardView() }
    func updateNSView(_ view: CanvasKeyboardView, context: Context) {
        view.controller = controller
        controller.hostView = view
        controller.actions = actions
        controller.hasImage = hasImage
        controller.isShowingComparison = isShowingComparison
        controller.setComparison = setComparison
    }
    static func dismantleNSView(_ view: CanvasKeyboardView, coordinator: ()) {
        view.stop()
        guard let controller = view.controller, controller.hostView === view else { return }
        controller.actions = nil
        controller.setComparison = nil
        controller.hostView = nil
        controller.hasImage = false
        view.controller = nil
    }
}

final class CanvasKeyboardView: NSView {
    weak var controller: CanvasInteractionController?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var heldKeys = Set<UInt16>()

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard let window else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseKeys() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseKeys() }
        })
    }

    func stop() {
        releaseKeys()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
    }

    private func releaseKeys() {
        heldKeys.removeAll()
        controller?.releaseTemporaryActions()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        // Key-up still restores a held view after focus changes. Resign-key and
        // sheet notifications cover releases delivered to another window/app.
        if event.type == .keyUp, heldKeys.remove(event.keyCode) != nil {
            if event.keyCode == 49 { controller?.endPeek() }
            if event.keyCode == 42 { controller?.endComparison() }
            return nil
        }
        guard event.type == .keyDown, event.window === window,
              let controller, controller.acceptsCommands else { return event }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if (modifiers == [.command] || modifiers == [.command, .shift]),
           event.charactersIgnoringModifiers?.lowercased() == "z",
           controller.actions?.moveHistory?(modifiers.contains(.shift)) == true { return nil }
        guard modifiers.isEmpty else { return event }
        switch event.keyCode {
        case 49: // A focused button owns its Space press/release.
            if window?.firstResponder is NSButton { return event }
            // Otherwise temporarily inspect native pixels at the pointer.
            if !event.isARepeat { heldKeys.insert(49); controller.beginPeek() }
            return nil
        case 42: // Backslash — display comparison only, never change input.
            if !event.isARepeat { heldKeys.insert(42); controller.beginComparison() }
            return nil
        default:
            if event.charactersIgnoringModifiers?.lowercased() == "z" {
                if !event.isARepeat { controller.actions?.toggleZoom() }
                return nil
            }
            return event
        }
    }
}
#endif
