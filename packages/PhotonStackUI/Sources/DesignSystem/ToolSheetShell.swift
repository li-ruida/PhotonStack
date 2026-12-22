import SwiftUI
#if os(macOS)
import AppKit
#endif

enum ToolSheetSize {
    case compact, standard, review

    var initial: CGSize {
        switch self {
        case .compact: CGSize(width: 560, height: 420)
        case .standard: CGSize(width: 880, height: 620)
        case .review: CGSize(width: 1180, height: 780)
        }
    }

    var minimum: CGSize {
        switch self {
        case .compact: CGSize(width: 560, height: 420)
        case .standard: CGSize(width: 800, height: 540)
        case .review: CGSize(width: 980, height: 640)
        }
    }
}

/// The shell owns presentation only. Each tool retains its task, cancellation,
/// result validity and save transaction rules.
struct ToolSheetShell<Header: View, Content: View, Footer: View>: View {
    let id: String
    let title: String
    let size: ToolSheetSize
    let chinese: Bool
    let busy: Bool
    let closeIdentifier: String?
    let onClose: () -> Void
    private let header: Header
    private let content: Content
    private let footer: Footer
    @SceneStorage private var storedWidth: Double
    @SceneStorage private var storedHeight: Double

    init(id: String, title: String, size: ToolSheetSize = .standard,
         chinese: Bool, busy: Bool = false, closeIdentifier: String? = nil, onClose: @escaping () -> Void,
         @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content,
         @ViewBuilder footer: () -> Footer) {
        self.id = id
        self.title = title
        self.size = size
        self.chinese = chinese
        self.busy = busy
        self.closeIdentifier = closeIdentifier
        self.onClose = onClose
        self.header = header()
        self.content = content()
        self.footer = footer()
        _storedWidth = SceneStorage(wrappedValue: size.initial.width, "toolSheet.\(id).width")
        _storedHeight = SceneStorage(wrappedValue: size.initial.height, "toolSheet.\(id).height")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title)
                    .font(PhotonStackTheme.Typography.sheetTitle)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                ToolSheetCloseButton(chinese: chinese, busy: busy, action: onClose)
                    .accessibilityIdentifier(closeIdentifier ?? "tool-sheet.\(id).close")
            }
            header
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            footer.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(PhotonStackTheme.Spacing.sheet)
        // Keep the SwiftUI preferred size stable while a sheet is visible.
        // Feeding live resize observations back into idealWidth/idealHeight
        // makes SwiftUI apply the user's resize delta a second time. AppKit
        // restores the saved content size once when this sheet is attached.
        .frame(minWidth: size.minimum.width, idealWidth: size.initial.width,
               minHeight: size.minimum.height, idealHeight: size.initial.height)
        .background(PhotonStackTheme.chrome)
        .monospacedDigit()
        .buttonStyle(.bordered)
        .background {
            #if os(macOS)
            ToolSheetWindowSizing(initialSize: CGSize(width: storedWidth, height: storedHeight), minimumSize: size.minimum) { newSize in
                storedWidth = newSize.width
                storedHeight = newSize.height
            }
            .id(id)
            .frame(width: 0, height: 0)
            #endif
        }
    }
}

/// Shared scientific-tool split. Keep the preview flexible and the controls
/// scrollable, so neither the status nor primary action scrolls out of view.
struct ToolSheetColumns<Preview: View, Parameters: View>: View {
    private let preview: Preview
    private let parameters: Parameters
    init(@ViewBuilder preview: () -> Preview, @ViewBuilder parameters: () -> Parameters) {
        self.preview = preview()
        self.parameters = parameters()
    }
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            preview.frame(maxWidth: .infinity, maxHeight: .infinity)
            ScrollView {
                parameters.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 320)
        }
    }
}

#if os(macOS)
/// SwiftUI sheets expose no per-tool size restoration API on macOS 14. This
/// zero-size bridge configures only its own sheet window and observes resizing;
/// the per-scene values remain owned by SwiftUI above.
struct ToolSheetWindowSizing: NSViewRepresentable {
    let initialSize: CGSize
    let minimumSize: CGSize
    let onResize: (CGSize) -> Void
    func makeNSView(context: Context) -> SheetSizingView {
        let view = SheetSizingView()
        // Attachment can precede updateNSView on some SwiftUI render paths.
        // Never let that first attachment configure a zero-sized minimum.
        view.initialSize = initialSize
        view.minimumSize = minimumSize
        view.onResize = onResize
        return view
    }
    func updateNSView(_ view: SheetSizingView, context: Context) {
        view.initialSize = initialSize
        view.minimumSize = minimumSize
        view.onResize = onResize
        view.configureWhenAttached()
    }
    static func dismantleNSView(_ view: SheetSizingView, coordinator: ()) {
        view.invalidate()
    }

    final class SheetSizingView: NSView {
        var initialSize = CGSize.zero
        var minimumSize = CGSize.zero
        var onResize: ((CGSize) -> Void)?
        private weak var observedWindow: NSWindow?
        private weak var configuredWindow: NSWindow?
        private var configurationScheduled = false
        private var attachmentGeneration = 0

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            stopObserving()
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // Register only on attachment. SwiftUI may still issue updateNSView
            // during NSWindow.dealloc, when a new weak reference would abort.
            observedWindow = window
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(sheetWillBegin(_:)),
                               name: NSWindow.willBeginSheetNotification, object: nil)
            center.addObserver(self, selector: #selector(didResize(_:)),
                               name: NSWindow.didResizeNotification, object: window)
            center.addObserver(self, selector: #selector(sheetDidBecomeKey(_:)),
                               name: NSWindow.didBecomeKeyNotification, object: window)
            configureWhenAttached()
        }

        override func layout() {
            super.layout()
            configureWhenAttached()
        }

        func configureWhenAttached() {
            guard let window = observedWindow, window === self.window else { return }
            // SwiftUI can replace its window constraints after attachment.
            // Reassert only a missing constraint; restoring the preferred size
            // again would fight a user's resize and reproduce the delta loop.
            guard configuredWindow !== window || window.contentMinSize != minimumSize ||
                    !window.styleMask.contains(.resizable) else { return }
            guard !configurationScheduled else { return }
            configurationScheduled = true
            let generation = attachmentGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.attachmentGeneration else { return }
                self.configurationScheduled = false
                // In #Preview this can be a normal host window: leave it alone.
                guard let window = self.observedWindow, window === self.window, window.sheetParent != nil,
                      self.minimumSize.width > 0, self.minimumSize.height > 0 else { return }
                let firstAttachment = self.configuredWindow !== window
                self.configuredWindow = window
                window.styleMask.insert(.resizable)
                window.contentMinSize = self.minimumSize
                guard firstAttachment else {
                    if let current = window.contentView?.bounds.size,
                       current.width < self.minimumSize.width || current.height < self.minimumSize.height {
                        window.setContentSize(CGSize(width: max(current.width, self.minimumSize.width),
                                                     height: max(current.height, self.minimumSize.height)))
                    }
                    return
                }
                let screen = window.screen?.visibleFrame.size ?? self.initialSize
                let width = self.initialSize.width.isFinite ? self.initialSize.width : self.minimumSize.width
                let height = self.initialSize.height.isFinite ? self.initialSize.height : self.minimumSize.height
                let proposed = CGSize(width: max(self.minimumSize.width, min(width, screen.width)),
                                      height: max(self.minimumSize.height, min(height, screen.height - 48)))
                window.setContentSize(proposed)
            }
        }

        @objc private func sheetWillBegin(_ notification: Notification) {
            configureWhenAttached()
        }

        @objc private func sheetDidBecomeKey(_ notification: Notification) {
            configureWhenAttached()
        }

        @objc private func didResize(_ notification: Notification) {
            configureWhenAttached()
            guard let window = configuredWindow, window === self.window,
                  window.sheetParent != nil, let contentView = window.contentView else { return }
            let size = contentView.bounds.size
            guard size.width.isFinite, size.height.isFinite,
                  size.width >= minimumSize.width, size.height >= minimumSize.height else { return }
            let generation = attachmentGeneration
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, generation == self.attachmentGeneration,
                      let window, window === self.window, window.sheetParent != nil else { return }
                self.onResize?(size)
            }
        }

        func invalidate() {
            stopObserving()
            onResize = nil
        }

        private func stopObserving() {
            attachmentGeneration &+= 1
            configurationScheduled = false
            NotificationCenter.default.removeObserver(self)
            observedWindow = nil
            configuredWindow = nil
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}
#endif

private struct ToolSheetShellPreview: View {
    let chinese: Bool
    let light: Bool
    @State private var amount = 0.5
    var body: some View {
        ToolSheetShell(id: "preview", title: chinese ? "科学工具" : "Scientific tool", chinese: chinese, onClose: {}) {
            Text("M31_master.fit").font(.caption).textSelection(.enabled)
        } content: {
            ToolSheetColumns {
                Text(chinese ? "图像预览" : "Image preview")
                    .foregroundStyle(PhotonStackTheme.canvasText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).photonStackCanvas()
            } parameters: {
                ParameterRow(title: chinese ? "强度" : "Amount", value: $amount, range: 0...1, resetValue: 0.5)
            }
        } footer: {
            HStack {
                Text(chinese ? "就绪" : "Ready").font(.caption).foregroundStyle(PhotonStackTheme.textSecondary)
                Spacer()
                Button(chinese ? "更新预览" : "Update preview") {}.toolPrimaryAction()
            }
        }
        .photonStackTheme(appearance: light ? .light : .darkroom, canvasBackground: .nearBlack)
    }
}

#Preview("Tool sheet · English · Dark") { ToolSheetShellPreview(chinese: false, light: false) }
#Preview("Tool sheet · English · Light") { ToolSheetShellPreview(chinese: false, light: true) }
#Preview("工具弹窗 · 中文 · 暗房") { ToolSheetShellPreview(chinese: true, light: false) }
#Preview("工具弹窗 · 中文 · 浅色") { ToolSheetShellPreview(chinese: true, light: true) }
