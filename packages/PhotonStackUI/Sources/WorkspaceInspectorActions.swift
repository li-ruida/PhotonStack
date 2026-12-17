import PhotonStackAppCore
import PhotonStackProcessing
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The inspector owns secondary finishing actions; the toolbar keeps the
/// workflow's primary action. Comparison only changes the canvas display.
struct WorkspaceInspectorActions: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let comparisonAvailable: Bool
    let onComparisonHoldChanged: (Bool) -> Void

    var body: some View {
        InspectorFinishingActions(model: model, draft: model.photoDraft, curves: model.interactiveCurve,
                                  comparisonAvailable: comparisonAvailable,
                                  onComparisonHoldChanged: onComparisonHoldChanged)
    }
}

private struct InspectorFinishingActions: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    // The model publishes when a draft becomes pending or clears. A slider's
    // intermediate values do not change button availability.
    let draft: PhotoAdjustmentDraft
    @ObservedObject var curves: InteractiveCurvePreview
    let comparisonAvailable: Bool
    let onComparisonHoldChanged: (Bool) -> Void
    @State private var releaseGeneration = 0

    private var chinese: Bool { model.language == .simplifiedChinese }
    private var canModify: Bool { model.canModifyWorkspaceProducts }
    private var pendingPhoto: Bool {
        !draft.settings.isNeutral && model.pendingPhotoInput != nil && model.pendingPhotoInput == model.currentInputURL
    }
    private var pendingCurve: Bool {
        curves.frame != nil && curves.frame?.input == model.currentInputURL
    }
    private var canApply: Bool {
        model.canApplyPendingAdjustment
    }
    private var applyTitle: String {
        guard let tool = model.pendingTool, tool != .photo else { return chinese ? "应用调整" : "Apply edits" }
        return (chinese ? "应用" : "Apply ") + tool.name(chinese: chinese)
    }
    private var contextIdentity: String {
        model.project.id.uuidString + ":" + (model.selectedAssetID?.uuidString ?? "none") + ":" + (model.currentInputURL?.path ?? "none")
    }

    var body: some View {
        HStack(spacing: 6) {
            #if os(macOS)
            InspectorComparisonHoldButton(
                title: chinese ? "按住对比" : "Hold to compare",
                help: comparisonHelp,
                enabled: comparisonAvailable && canModify,
                releaseGeneration: releaseGeneration,
                chinese: chinese
            ) { holding in
                if holding { draft.cancelPicker() }
                onComparisonHoldChanged(holding)
            }
            #else
            Button(chinese ? "对比" : "Compare") {}
                .disabled(true)
            #endif

            Button {
                releaseComparison()
                model.applyPendingAdjustment()
            } label: {
                ViewThatFits(in: .horizontal) {
                    Text(applyTitle).fixedSize()
                    Text(chinese ? "应用" : "Apply").fixedSize()
                }
            }
            .accessibilityLabel(applyTitle)
            .disabled(!canApply)
            .help(applyHelp)
            .accessibilityIdentifier("finish.apply")

            Spacer(minLength: 0)

            Button {
                releaseComparison()
                model.changeWorkspaceHistory(redo: false)
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .frame(minWidth: 22, minHeight: 22)
            }
            .disabled(!model.canUndoWorkspaceChange)
            .accessibilityLabel(chinese ? "撤销上次调整" : "Undo last adjustment")
            .accessibilityIdentifier("workspace.undo")
            .help(!canModify ? busyHelp : model.pendingTool != nil ? model.pendingAdjustmentMessage : !model.canUndoWorkspaceChange
                  ? (chinese ? "没有可撤销的调整" : "No adjustment to undo")
                  : (chinese ? "撤销上次调整（⌘Z）" : "Undo last edit (⌘Z)"))

            Button {
                releaseComparison()
                model.changeWorkspaceHistory(redo: true)
            } label: {
                Image(systemName: "arrow.uturn.forward")
                    .frame(minWidth: 22, minHeight: 22)
            }
            .disabled(!model.canRedoWorkspaceChange)
            .accessibilityLabel(chinese ? "重做调整" : "Redo edit")
            .accessibilityIdentifier("workspace.redo")
            .help(!canModify ? busyHelp : model.pendingTool != nil ? model.pendingAdjustmentMessage : !model.canRedoWorkspaceChange
                  ? (chinese ? "没有可重做的调整" : "No edit to redo")
                  : (chinese ? "重做调整（⇧⌘Z）" : "Redo edit (⇧⌘Z)"))

            Button(action: reset) {
                Image(systemName: "arrow.counterclockwise")
                    .frame(minWidth: 22, minHeight: 22)
            }
            // A curve request has no observable frame before its first render.
            // Keep Reset available for a readable generated/layer input too,
            // even when no selected original can be restored.
            .disabled(!canModify || (!pendingPhoto && !pendingCurve && !model.canResetPreviewToOriginal && !model.canProcessCurrentInput))
            .accessibilityLabel(model.pendingTool == nil ?
                (chinese ? "隐藏调整图层并返回原片" : "Hide adjusted layers and return to the original") :
                (chinese ? "放弃当前试调" : "Discard current draft"))
            .accessibilityIdentifier("workspace.reset")
            .help(resetHelp)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, PhotonStackTheme.Spacing.medium)
        .padding(.vertical, PhotonStackTheme.Spacing.small)
        .background(PhotonStackTheme.chrome)
        .overlay(alignment: .top) { Rectangle().fill(PhotonStackTheme.hairline).frame(height: 0.5) }
        .onChange(of: contextIdentity) { _, _ in releaseComparison() }
        .onChange(of: comparisonAvailable && canModify) { _, available in
            if !available { releaseComparison() }
        }
        .onDisappear { onComparisonHoldChanged(false) }
    }

    private var busyHelp: String { chinese ? "处理结束后可用" : "Available when processing finishes" }
    private var comparisonHelp: String {
        if !canModify { return busyHelp }
        if !comparisonAvailable { return chinese ? "没有可对比的调整前图像" : "No before image is available" }
        if !pendingPhoto, !pendingCurve, model.fitsReviewSource != nil {
            let name = model.fitsReviewMode(for: model.fitsReviewSource).comparison.title(chinese: chinese)
            return chinese ? "按住查看「\(name)」，松开恢复。导出沿用「来源」中的设置。"
                : "Hold for \(name), release to restore. Export keeps the setting in Source."
        }
        return chinese ? "按住鼠标或空格查看调整前，松开恢复。辅助功能操作可切换对比。"
            : "Hold the mouse or Space to view before; release to restore. Accessibility press toggles comparison."
    }
    private var applyHelp: String {
        if !canModify { return busyHelp }
        if model.editGraphNeedsReplay { return chinese ? "请先重新计算编辑步骤" : "Replay the editing steps first" }
        guard model.pendingTool != nil else { return chinese ? "没有待应用的调整" : "No pending edits" }
        if !model.canProcessCurrentInput { return chinese ? "请选择可读取的图像" : "Select an available image" }
        return applyTitle
    }
    private var resetHelp: String {
        if !canModify { return busyHelp }
        if model.pendingTool != nil {
            return chinese ? "放弃当前试调，保留已应用结果" : "Discard the current draft and keep applied edits"
        }
        if model.canResetPreviewToOriginal {
            return chinese ? "隐藏调整图层并恢复所选原片" : "Hide adjustment layers and restore the original"
        }
        return model.canProcessCurrentInput
            ? (chinese ? "清除未应用的调整或曲线预览" : "Clear unapplied edits or a pending curve preview")
            : (chinese ? "没有可重置的图像" : "No available image to reset")
    }

    private func releaseComparison() {
        releaseGeneration += 1
        onComparisonHoldChanged(false)
    }

    private func reset() {
        guard canModify else { return }
        releaseComparison()
        draft.cancelPicker()
        if model.pendingTool != nil { model.discardPendingAdjustment(); return }
        let hadPhoto = pendingPhoto
        // This also cancels a curve render before its first frame arrives.
        // resetCurveEditor may unwind applied curves, so do not call it when
        // the intent is only to discard an uncommitted preview.
        let hadTone = model.liveTone.active
        let hadCurve = model.cancelCurvePreview(restoreBasePreview: true)
        if hadPhoto { model.resetPhotoDraft() }
        if hadCurve && !hadTone {
            var parameters = model.parameters
            parameters.resetCurve()
            model.setProcessingParameters(parameters)
        }
        if !hadPhoto && !hadCurve && model.canResetPreviewToOriginal { model.resetPreviewToOriginal() }
    }
}

#if os(macOS)
/// SwiftUI Button actions expose activation rather than pointer-down/up. A
/// single native button supplies held input and the standard accessibility
/// press action, while SwiftUI owns the comparison value through a callback.
private struct InspectorComparisonHoldButton: NSViewRepresentable {
    @Environment(\.isEnabled) private var environmentEnabled
    let title: String
    let help: String
    let enabled: Bool
    let releaseGeneration: Int
    let chinese: Bool
    let onHoldChanged: (Bool) -> Void

    func makeNSView(context: Context) -> InspectorComparisonButton { InspectorComparisonButton() }
    func updateNSView(_ button: InspectorComparisonButton, context: Context) {
        button.title = title
        button.toolTip = help
        button.setAccessibilityLabel(title)
        button.setAccessibilityHelp(help)
        button.chinese = chinese
        button.onHoldChanged = onHoldChanged
        let effectiveEnabled = enabled && environmentEnabled
        if !effectiveEnabled, button.window?.firstResponder === button {
            button.release(deferred: true)
            button.window?.makeFirstResponder(nil)
        }
        button.isEnabled = effectiveEnabled
        if !effectiveEnabled || button.releaseGeneration != releaseGeneration {
            button.release(deferred: true)
        }
        button.releaseGeneration = releaseGeneration
        button.invalidateIntrinsicContentSize()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: InspectorComparisonButton, context: Context) -> CGSize? {
        let size = nsView.intrinsicContentSize
        return CGSize(width: max(22, size.width), height: max(22, size.height))
    }
    static func dismantleNSView(_ button: InspectorComparisonButton, coordinator: ()) {
        button.stop()
        button.onHoldChanged = nil
    }
}

final class InspectorComparisonButton: NSButton {
    var onHoldChanged: ((Bool) -> Void)?
    var releaseGeneration = 0
    var chinese = false
    private(set) var isHolding = false
    private var pointerTracking = false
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
        setAccessibilityIdentifier("workspace.compare-hold")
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
        pointerTracking = true
        window?.makeFirstResponder(self)
        setHolding(true)
        defer { pointerTracking = false; release() }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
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
        // Native mouse tracking sends the action at release. Its down/up path
        // already owns the transient state; keyboard activation may toggle.
        guard !pointerTracking, !holdingSpace, canHold else { return }
        setHolding(!isHolding)
    }
    override func accessibilityPerformPress() -> Bool {
        guard canHold else { return false }
        setHolding(!isHolding)
        return true
    }
    override func accessibilityValue() -> Any? {
        isHolding ? (chinese ? "调整前" : "Before") : (chinese ? "当前图像" : "Current image")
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
        guard value != isHolding else { return }
        isHolding = value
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
#endif

private struct WorkspaceInspectorActionsPreview: View {
    @StateObject private var model: PhotonStackWorkspaceModel
    let light: Bool

    init(chinese: Bool, light: Bool) {
        self.light = light
        _model = StateObject(wrappedValue: PhotonStackWorkspaceModel(
            language: chinese ? .simplifiedChinese : .english,
            autosaveEnabled: false, processingService: UnavailableProcessingService()))
    }
    var body: some View {
        WorkspaceInspectorActions(model: model, comparisonAvailable: false, onComparisonHoldChanged: { _ in })
            .frame(width: 320)
            .photonStackTheme(appearance: light ? .light : .darkroom, canvasBackground: .nearBlack)
    }
}

#Preview("Inspector actions · English · Dark") { WorkspaceInspectorActionsPreview(chinese: false, light: false) }
#Preview("Inspector actions · English · Light") { WorkspaceInspectorActionsPreview(chinese: false, light: true) }
#Preview("检查器操作 · 中文 · 暗房") { WorkspaceInspectorActionsPreview(chinese: true, light: false) }
#Preview("检查器操作 · 中文 · 浅色") { WorkspaceInspectorActionsPreview(chinese: true, light: true) }
