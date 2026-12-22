import PhotonStackAppCore
import SwiftUI
#if os(macOS)
import AppKit
import Combine
#endif

struct WorkspaceExportToast: Identifiable {
    let id: UUID
    let files: [URL]

    func message(chinese: Bool) -> String {
        if files.count == 1, let output = files.first {
            return chinese ? "已导出 \(output.lastPathComponent)" : "Exported \(output.lastPathComponent)"
        }
        let formats = files.map { $0.pathExtension.uppercased() }.joined(separator: " · ")
        return chinese ? "已导出 \(files.count) 个文件  \(formats)" : "Exported \(files.count) files  \(formats)"
    }
}

#if os(macOS)
struct WorkspaceLayoutActions {
    var isEnabled: Bool
    var focusMode: Bool
    var sidebarVisible: Bool
    var inspectorVisible: Bool
    var searchAssets: () -> Void
    var toggleSidebar: () -> Void
    var toggleInspector: () -> Void
    var toggleFocus: () -> Void
    var exitFocus: () -> Void
    var showConsole: () -> Void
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
    @FocusedValue(\.deepSkyReviewActions) private var review: DeepSkyReviewCommandActions?

    public init(language: AppLanguage) { self.language = language }
    private func text(_ chinese: String, _ english: String) -> String {
        language == .simplifiedChinese ? chinese : english
    }

    public var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button(text("搜索素材", "Search Assets")) { layout?.searchAssets() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(layout?.isEnabled != true)
        }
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
            Button(text("显示日志控制台", "Show Log Console")) { layout?.showConsole() }
                .keyboardShortcut("l", modifiers: [.option, .command])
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
            Divider()
            Menu(text("筛片", "Frame Review")) {
                Button(text("保留（P / ⌘K）", "Keep (P / ⌘K)")) { review?.perform(.keep) }
                    .disabled(review?.isEnabled(.keep) != true)
                Button(text("排除（X / ⌘R）", "Exclude (X / ⌘R)")) { review?.perform(.exclude) }
                    .disabled(review?.isEnabled(.exclude) != true)
                Button(text("恢复自动（U）", "Reset to Auto (U)")) { review?.perform(.automatic) }
                    .disabled(review?.isEnabled(.automatic) != true)
                Button(text("撤销筛片决定", "Undo Review Decision")) { review?.perform(.undo) }
                    .disabled(review?.isEnabled(.undo) != true)
                Divider()
                Button(text("上一帧（← / ↑）", "Previous Frame (← / ↑)")) { review?.perform(.previous) }
                    .disabled(review?.isEnabled(.previous) != true)
                Button(text("下一帧（→ / ↓）", "Next Frame (→ / ↓)")) { review?.perform(.next) }
                    .disabled(review?.isEnabled(.next) != true)
            }
        }
    }
}

@MainActor
final class WorkspaceLayoutKeyboardController: ObservableObject {
    weak var view: NSView?
    @Published private(set) var windowAcceptsCommands = false

    var acceptsCommands: Bool {
        guard let window = view?.window, window === NSApp.keyWindow,
              window.attachedSheet == nil else { return false }
        return true
    }

    func refreshWindowState() {
        let enabled = acceptsCommands
        if enabled != windowAcceptsCommands { windowAcceptsCommands = enabled }
    }
}

struct WorkspaceLayoutKeyboardBridge: NSViewRepresentable {
    let controller: WorkspaceLayoutKeyboardController
    let actions: WorkspaceLayoutActions
    func makeNSView(context: Context) -> WorkspaceLayoutKeyboardView {
        let view = WorkspaceLayoutKeyboardView()
        view.controller = controller
        controller.view = view
        return view
    }
    func updateNSView(_ view: WorkspaceLayoutKeyboardView, context: Context) {
        view.actions = actions
    }
    static func dismantleNSView(_ view: WorkspaceLayoutKeyboardView, coordinator: ()) { view.stop() }
}

final class WorkspaceLayoutKeyboardView: NSView {
    weak var controller: WorkspaceLayoutKeyboardController?
    var actions: WorkspaceLayoutActions?
    private var monitor: Any?
    private var windowChanges: AnyCancellable?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        Task { @MainActor [weak controller] in controller?.refreshWindowState() }
        guard let window else { return }
        // A sheet can close without any document change. Revalidate the
        // menu once AppKit has finished changing the key window and sheet.
        let names = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification]
        windowChanges = Publishers.MergeMany(names.map { NotificationCenter.default.publisher(for: $0, object: window) })
            .receive(on: DispatchQueue.main)
            .sink { [weak controller] _ in controller?.refreshWindowState() }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  let actions = self.actions, actions.isEnabled, self.controller?.acceptsCommands == true,
                  !(self.window?.firstResponder is NSTextView),
                  !(self.window?.firstResponder is NSTextField),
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
        windowChanges = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

#if DEBUG || PHOTONSTACK_QA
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
