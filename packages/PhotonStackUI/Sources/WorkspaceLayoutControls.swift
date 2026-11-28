import PhotonStackAppCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct WorkspaceExportToast: Identifiable {
    let id: UUID
    let url: URL
}

/// This fixed footer replaces the old canvas action bar. Phase 3b adds the
/// finishing actions here, keeping the toolbar's phase action as the primary.
struct WorkspaceHistoryActions: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    private var chinese: Bool { model.language == .simplifiedChinese }

    var body: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button { model.stepBackPreview() } label: {
                Label(model.localized(.backAction), systemImage: "arrow.uturn.backward")
            }
            .disabled(!model.canStepBack || model.isProcessing)
            .help(model.isProcessing ? (chinese ? "任务进行中" : "Processing in progress")
                  : !model.canStepBack ? (chinese ? "没有可撤销的调整" : "No adjustment to undo") : model.localized(.backAction))
            .accessibilityIdentifier("workspace.undo")
            Button { model.resetPreviewToOriginal() } label: {
                Label(model.localized(.resetAction), systemImage: "arrow.counterclockwise")
            }
            .disabled(!model.canResetPreviewToOriginal || model.isProcessing)
            .help(model.isProcessing ? (chinese ? "任务进行中" : "Processing in progress")
                  : !model.canResetPreviewToOriginal ? (chinese ? "当前已是原始预览" : "Already showing the original preview") : model.localized(.resetAction))
            .accessibilityIdentifier("workspace.reset")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(12)
        .background(PhotonStackTheme.chrome)
    }
}

#if os(macOS)
struct WorkspaceLayoutActions {
    var canPerform: () -> Bool
    var focusMode: Bool
    var sidebarVisible: Bool
    var inspectorVisible: Bool
    var toggleSidebar: () -> Void
    var toggleInspector: () -> Void
    var toggleFocus: () -> Void
    var exitFocus: () -> Void
    var isEnabled: Bool { canPerform() }
}

private struct WorkspaceLayoutActionsKey: FocusedValueKey { typealias Value = WorkspaceLayoutActions }
extension FocusedValues {
    var workspaceLayoutActions: WorkspaceLayoutActions? {
        get { self[WorkspaceLayoutActionsKey.self] }
        set { self[WorkspaceLayoutActionsKey.self] = newValue }
    }
}

/// Shared with the isolated QA app so keyboard checks exercise production
/// commands. Single keys are only advertised here; the responder-scoped bridge
/// handles key-down/up without intercepting text editing or modal sheets.
public struct PhotonStackWorkspaceCommands: Commands {
    private let language: AppLanguage
    @FocusedValue(\.workspaceLayoutActions) private var layout
    @FocusedValue(\.canvasActions) private var canvas

    public init(language: AppLanguage) { self.language = language }
    private func text(_ chinese: String, _ english: String) -> String {
        language == .simplifiedChinese ? chinese : english
    }

    public var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(text("切换侧边栏", "Toggle Sidebar")) { layout?.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(layout?.isEnabled != true)
            Button(text("切换检查器", "Toggle Inspector")) { layout?.toggleInspector() }
                .keyboardShortcut("i", modifiers: [.option, .command])
                .disabled(layout?.isEnabled != true)
            Button(text(layout?.focusMode == true ? "退出专注模式（Esc）" : "专注模式（Tab）",
                        layout?.focusMode == true ? "Exit Focus Mode (Esc)" : "Focus Mode (Tab)")) { layout?.toggleFocus() }
                .disabled(layout?.isEnabled != true)
            Divider()
            Button(text("适应窗口", "Fit to Window")) { canvas?.fit() }
                .keyboardShortcut("0", modifiers: [.command])
                .disabled(canvas?.isEnabled != true)
            Button(text("实际大小 1:1", "Actual Size 1:1")) { canvas?.actualSize() }
                .keyboardShortcut("1", modifiers: [.command])
                .disabled(canvas?.isEnabled != true)
            Button(text("放大", "Zoom In")) { canvas?.zoomIn() }
                .keyboardShortcut("+", modifiers: [.command])
                .disabled(canvas?.isEnabled != true)
            Button(text("缩小", "Zoom Out")) { canvas?.zoomOut() }
                .keyboardShortcut("-", modifiers: [.command])
                .disabled(canvas?.isEnabled != true)
            Button(text("切换适应 / 1:1（Z；按住 Space 临时查看）", "Toggle Fit / 1:1 (Z; Hold Space to Peek)")) { canvas?.toggleZoom() }
                .disabled(canvas?.isEnabled != true)
            Button(text("前后对比（按住 \\ 临时查看）", "Before / After (Hold \\ to Compare)")) { canvas?.toggleComparison() }
                .disabled(canvas?.isEnabled != true)
        }
    }
}

@MainActor
final class WorkspaceLayoutKeyboardController: ObservableObject {
    weak var view: NSView?
    var acceptsCommands: Bool {
        guard let window = view?.window, window === NSApp.keyWindow,
              window.attachedSheet == nil,
              !(window.firstResponder is NSTextView),
              !(window.firstResponder is NSTextField) else { return false }
        return true
    }
}

struct WorkspaceLayoutKeyboardBridge: NSViewRepresentable {
    let controller: WorkspaceLayoutKeyboardController
    let actions: WorkspaceLayoutActions
    func makeNSView(context: Context) -> WorkspaceLayoutKeyboardView { WorkspaceLayoutKeyboardView() }
    func updateNSView(_ view: WorkspaceLayoutKeyboardView, context: Context) {
        controller.view = view
        view.actions = actions
    }
    static func dismantleNSView(_ view: WorkspaceLayoutKeyboardView, coordinator: ()) { view.stop() }
}

final class WorkspaceLayoutKeyboardView: NSView {
    var actions: WorkspaceLayoutActions?
    private var monitor: Any?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  let actions = self.actions, actions.isEnabled,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return event }
            if event.keyCode == 48 {
                if !event.isARepeat { actions.toggleFocus() }
                return nil
            }
            if event.keyCode == 53, actions.focusMode {
                actions.exitFocus()
                return nil
            }
            return event
        }
    }
    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

#if DEBUG
/// Read-only geometry/state for the separately bundled QA harness. This does
/// not invoke actions or alter the workspace's processing state.
public enum PhotonStackWorkspaceUIInspection {
    @MainActor public static func displayedImage(in window: NSWindow) -> CGImage? {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        return window.contentView.map(descendants)?.compactMap { $0 as? NativePreviewImageView }
            .first(where: { $0.canvasInteraction != nil && !$0.isHiddenOrHasHiddenAncestor })?.displayedPixels
    }

    @MainActor public static func snapshot(in window: NSWindow) -> [String: Any] {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        let views = window.contentView.map(descendants) ?? []
        let layout = views.compactMap { $0 as? WorkspaceLayoutKeyboardView }.first?.actions
        let canvas = views.compactMap { $0 as? CanvasKeyboardView }.first?.controller
        return ["focusMode": layout?.focusMode ?? false,
                "sidebarVisible": layout?.sidebarVisible ?? false,
                "inspectorVisible": layout?.inspectorVisible ?? false,
                "showingOriginal": canvas?.isShowingComparison ?? false,
                "displayProvenance": canvas?.displayedInfo?.source ?? "",
                "displayFileName": canvas?.displayedInfo?.fileName ?? "",
                "canvasLoading": canvas?.loading ?? false]
    }
}
#endif
#endif
