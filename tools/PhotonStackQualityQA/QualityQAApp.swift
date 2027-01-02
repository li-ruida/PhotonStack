import AppKit
import PhotonStackAppCore
import PhotonStackProcessing
import PhotonStackUI
import SwiftUI

/// Manual integration harness, not a replacement production application.
/// The staging script supplies a unique bundle and writable storage directory.
@main
struct QualityQAApp: App {
    @StateObject private var model: PhotonStackWorkspaceModel
    @StateObject private var commands = PhotonStackApplicationCommandState()
    @State private var minimumContentHeight: CGFloat = 668
    private let workflows: WorkflowRepository
    private let configuration: QAConfiguration
    private let automation: QAAutomation
    private let root: URL

    init() {
        guard Bundle.main.bundleIdentifier == "dev.photonstack.qualityqa",
              let path = Bundle.main.object(forInfoDictionaryKey: "PhotonStackQADataRoot") as? String,
              path.hasPrefix("/"), path != "/" else {
            fatalError("Launch the staged QA app with its explicit isolated data directory.")
        }
        let configuration = QAConfiguration(arguments: CommandLine.arguments)
        QAAccessibility.install(configuration.accessibility)
        self.configuration = configuration
        let root = URL(fileURLWithPath: path, isDirectory: true)
            .appendingPathComponent(configuration.caseName ?? "manual", isDirectory: true)
        self.root = root
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        setenv("PHOTONSTACK_CALIBRATION_LIBRARY", root.appendingPathComponent("calibration-library").path, 1)
        setenv("PHOTONSTACK_SPECTRAL_LIBRARY", root.appendingPathComponent("spectral-library").path, 1)
        let service = CLIProcessingService(executableURL:
            Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/photonstack"))
        let project = try! QAFixture.project(configuration: configuration, directory: root)
        let settings = QASettingsStore(language: configuration.language, appearance: configuration.appearance)
        let model = PhotonStackWorkspaceModel(
            project: project,
            language: configuration.language, autosaveEnabled: false,
            processingService: service,
            settingsRepository: settings,
            previewDirectory: root.appendingPathComponent("previews", isDirectory: true))
        _model = StateObject(wrappedValue: model)
        automation = QAAutomation(configuration: configuration, model: model, root: root)
        workflows = WorkflowRepository(url: root.appendingPathComponent("workflows.json"))
    }

    var body: some Scene {
        qaWindow
    }


    @ViewBuilder private var qaContent: some View {
        #if DEBUG || PHOTONSTACK_QA
        if let tool = configuration.sheet {
            PhotonStackSheetQAHarness(model: model, repository: workflows, root: root, tool: tool)
                .photonStackTheme(appearance: model.appearance, canvasBackground: model.canvasBackground)
        } else {
            PhotonStackRootView(workspaceModel: model, workflowRepository: workflows, applicationCommandState: commands)
        }
        #else
        PhotonStackRootView(workspaceModel: model, workflowRepository: workflows, applicationCommandState: commands)
        #endif
    }

    private var qaWindow: some Scene {
        Window("PhotonStack Quality QA — isolated", id: "qa") {
            qaContent
                .frame(minWidth: 1120, minHeight: configuration.compactToolbar ? minimumContentHeight : 720)
                .modifier(QABaselineAppearance(configuration: configuration))
                .background(QAWindowLayoutProbe(compact: configuration.compactToolbar, minimumContentHeight: $minimumContentHeight))
                .background(QAAccessibilityEnvironmentProbe(automation: automation))
                .onAppear {
                    if !automation.backgroundCapture {
                        NSApp.setActivationPolicy(.regular)
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
                .task { await automation.run() }
        }
        .commands {
            PhotonStackProcessCommands(state: commands)
            PhotonStackWorkspaceCommands(language: commands.snapshot.language)
        }
    }
}

private struct QABaselineAppearance: ViewModifier {
    let configuration: QAConfiguration
    func body(content: Content) -> some View {
        if configuration.compactToolbar { content }
        else { content.preferredColorScheme(configuration.appearance) }
    }
}

/// Records actual AppKit geometry for small-window layout regression checks.
/// Baseline geometry is untouched. Compact mode mirrors the new app's minimum.
private struct QAWindowLayoutProbe: NSViewRepresentable {
    let compact: Bool
    @Binding var minimumContentHeight: CGFloat
    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView(); updateNSView(view, context: context); return view
    }
    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onChromeChange = compact ? { value in
            if abs(minimumContentHeight - value) > 0.5 { minimumContentHeight = value }
        } : nil
    }

    final class ProbeView: NSView {
        private var pending: Task<Void, Never>?
        var onChromeChange: ((CGFloat) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            recordLayout()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            recordLayout()
        }

        private func recordLayout() {
            guard window != nil else {
                pending?.cancel()
                pending = nil
                return
            }
            guard pending == nil else { return }
            pending = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.pending = nil
                guard let window = self.window, let content = window.contentView,
                      let path = Bundle.main.object(forInfoDictionaryKey: "PhotonStackQADataRoot") as? String else { return }
                self.onChromeChange?(max(600, 720 - (window.frame.height - window.contentLayoutRect.height)))
                @MainActor func tree(_ view: NSView, depth: Int) -> [String] {
                    let inset = view.safeAreaInsets
                    let row = "\(String(repeating: "  ", count: depth))\(type(of: view)) frame=\(view.frame) bounds=\(view.bounds) safe=\(inset) intrinsic=\(view.intrinsicContentSize)"
                    return [row] + (depth < 12 ? view.subviews.flatMap { tree($0, depth: depth + 1) } : [])
                }
                let report = ["window=\(window.frame) contentLayout=\(window.contentLayoutRect) minSize=\(window.minSize) contentMinSize=\(window.contentMinSize)"] + tree(content, depth: 0)
                try? report.joined(separator: "\n").write(to: URL(fileURLWithPath: path).appendingPathComponent("window-layout.txt"), atomically: true, encoding: .utf8)
            }
        }
    }
}
