import PhotonStackAppCore
import PhotonStackProcessing
import Foundation
#if os(macOS)
import AppKit
#endif
import os
import SwiftUI
import UniformTypeIdentifiers

struct EditGraphSection: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    @State private var expandedOperations: Set<EditOperation.ID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(model.localized(.editGraphSection))
                    .font(.headline)

                Spacer()

                Button {
                    model.changeWorkspaceHistory(redo: false)
                } label: {
                    Label(model.localized(.undoEditGraph), systemImage: "arrow.uturn.backward")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(model.localized(.undoEditGraph))
                .disabled(!model.canUndoWorkspaceChange)

                Button {
                    model.changeWorkspaceHistory(redo: true)
                } label: {
                    Label(model.localized(.redoEditGraph), systemImage: "arrow.uturn.forward")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(model.localized(.redoEditGraph))
                .disabled(!model.canRedoWorkspaceChange)

                Button {
                    model.startReplayEditGraph()
                } label: {
                    Label(model.localized(.replayEditGraph), systemImage: "play.fill")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(model.editGraphNeedsReplay ? PhotonStackTheme.warning : PhotonStackTheme.textPrimary)
                }
                .buttonStyle(.borderless)
                .help(model.localized(model.editGraphNeedsReplay ? .editGraphNeedsReplay : .replayEditGraph))
                .disabled(model.canReplayEditGraph == false)
            }

            if model.project.editGraph.operations.isEmpty {
                Text(model.localized(.noEditOperations))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.project.editGraph.operations) { operation in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Button {
                                model.toggleEditOperation(operation.id)
                                replayIfNeeded()
                            } label: {
                                Image(systemName: operation.isFITSReviewCopy ? "lock.fill" : operation.isEnabled ? "checkmark.circle" : "circle")
                                    .foregroundStyle(operation.isEnabled ? PhotonStackTheme.success : .secondary)
                                    .frame(width: 18)
                            }
                            .buttonStyle(.plain)
                            .disabled(model.isProcessing || operation.isFITSReviewCopy)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(operationTitle(operation)).lineLimit(1)
                                if let output = operation.parameters[operation.isFITSReviewCopy ? "input" : "output"] {
                                    Text(URL(fileURLWithPath: output).lastPathComponent)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }

                            Spacer()

                            HStack(spacing: 4) {
                                Button {
                                    model.moveEditOperation(operation.id, direction: .up)
                                    replayIfNeeded()
                                } label: {
                                    Label(model.localized(.moveOperationUp), systemImage: "chevron.up")
                                        .labelStyle(.iconOnly)
                                }
                                .disabled(model.isProcessing || model.canMoveEditOperation(operation.id, direction: .up) == false)

                                Button {
                                    model.moveEditOperation(operation.id, direction: .down)
                                    replayIfNeeded()
                                } label: {
                                    Label(model.localized(.moveOperationDown), systemImage: "chevron.down")
                                        .labelStyle(.iconOnly)
                                }
                                .disabled(model.isProcessing || model.canMoveEditOperation(operation.id, direction: .down) == false)

                                Button(role: .destructive) {
                                    model.deleteEditOperation(operation.id)
                                    replayIfNeeded()
                                } label: {
                                    Label(model.localized(.deleteOperation), systemImage: "trash")
                                        .labelStyle(.iconOnly)
                                }
                                .disabled(model.isProcessing || operation.isFITSReviewCopy)
                            }
                            .buttonStyle(.borderless)
                        }

                        let editableParameters = model.editableEditOperationParameters(for: operation)
                        if !editableParameters.isEmpty || model.curveParameters(for: operation) != nil {
                            DisclosureGroup(model.language == .simplifiedChinese ? "参数" : "Parameters",
                                            isExpanded: Binding(
                                                get: { expandedOperations.contains(operation.id) },
                                                set: { expanded in
                                                    if expanded { expandedOperations.insert(operation.id) }
                                                    else { expandedOperations.remove(operation.id) }
                                                })) {
                                if let curveParameters = model.curveParameters(for: operation) {
                                    CurveNodePreviewView(points: curveParameters.curveEditorPoints)
                                        .frame(height: 54)
                                    if let presetName = curvePresetName(for: operation) {
                                        LabeledContent(model.localized(.curvePreset), value: presetName)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], alignment: .leading, spacing: 8) {
                                    ForEach(editableParameters) { parameter in
                                        EditOperationParameterControl(model: model, operation: operation,
                                            parameter: parameter, onCommit: replayIfNeeded)
                                    }
                                }
                                .padding(.top, 6)
                            }
                            .font(.caption2)
                            .padding(.leading, 26)
                            .accessibilityIdentifier("history.parameters.\(operation.id)")
                        }
                    }
                    .font(.caption)
                    .padding(.vertical, 3)
                }
            }
        }
        .disabled(model.canModifyWorkspaceProducts == false)
    }

    private func operationTitle(_ operation: EditOperation) -> String {
        let zh = model.language == .simplifiedChinese
        if operation.isFITSReviewCopy {
            let applied = FITSReviewAppearance(report: operation.parameters, requested: .neutral)
            return (zh ? "16 位副本 · " : "16-bit copy · ") + applied.title(chinese: zh)
        }
        if operation.parameters["mode"] == "display-grid-v1" { return zh ? "细纹抑制" : "Grid reduction" }
        return model.language.processingOperationName(operation.kind)
    }

    private func replayIfNeeded() {
        if model.editGraphNeedsReplay {
            model.startReplayEditGraph()
        }
    }

    private func curvePresetName(for operation: EditOperation) -> String? {
        model.editOperationPresetName(operation)
    }
}

struct EditOperationParameterControl: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let operation: EditOperation
    let parameter: EditableEditOperationParameter
    let onCommit: () -> Void

    @State private var draft: String
    @FocusState private var isFocused: Bool

    init(
        model: PhotonStackWorkspaceModel,
        operation: EditOperation,
        parameter: EditableEditOperationParameter,
        onCommit: @escaping () -> Void
    ) {
        self.model = model
        self.operation = operation
        self.parameter = parameter
        self.onCommit = onCommit
        _draft = State(initialValue: parameter.value)
    }

    @ViewBuilder
    var body: some View {
        let title = model.language.parameterTitle(parameter.key, kind: operation.kind)
        switch parameter.editor {
        case .toggle:
            Toggle(title, isOn: toggleBinding)
                .toggleStyle(.checkbox)
                .font(.caption2)
        case let .options(values):
            Picker(title, selection: optionBinding) {
                ForEach(values, id: \.self) { value in
                    Text(model.language.parameterOption(value, key: parameter.key, kind: operation.kind)).tag(value)
                }
            }
            .pickerStyle(.menu)
            .font(.caption2)
        case .decimal, .integer, .text:
            let compactValue = isFocused ? nil : compactDisplayValue
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                // Keep the editor's value exact even while it is unfocused.
                // AppKit can publish its current string during focus changes;
                // rounding the Binding getter would turn that into an edit.
                TextField(title, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(compactValue == nil ? PhotonStackTheme.textPrimary : .clear)
                    .focused($isFocused)
                    .overlay(alignment: .leading) {
                        if let compactValue {
                            Text(compactValue)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(PhotonStackTheme.textPrimary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .onSubmit(commitDraft)
                    .onChange(of: isFocused) { wasFocused, isFocused in
                        if wasFocused && !isFocused { commitDraft() }
                    }
                    .onChange(of: parameter.value) { _, value in
                        if !isFocused { draft = value }
                    }
                    .accessibilityIdentifier("history.parameter.\(parameter.key)")
            }
        }
    }

    private var compactDisplayValue: String? {
        guard case .decimal = parameter.editor, let number = Double(draft), number.isFinite else { return nil }
        return String(format: "%.5g", number)
    }

    private var toggleBinding: Binding<Bool> {
        Binding(
            get: { model.parameterValue(operation.id, key: parameter.key) == "true" },
            set: { commit(String($0)) }
        )
    }

    private var optionBinding: Binding<String> {
        Binding(
            get: { model.parameterValue(operation.id, key: parameter.key) },
            set: { value in
                commit(value)
            }
        )
    }

    private func commitDraft() {
        commit(draft)
        draft = model.parameterValue(operation.id, key: parameter.key)
    }

    private func commit(_ value: String) {
        let previousValue = model.parameterValue(operation.id, key: parameter.key)
        if model.updateEditOperationParameter(operation.id, key: parameter.key, value: value),
           model.parameterValue(operation.id, key: parameter.key) != previousValue {
            onCommit()
        }
    }
}

private struct CurveNodePreviewView: View {
    let points: [CurveEditorPoint]

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size

            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(PhotonStackTheme.scopeWell)

                Path { path in
                    path.move(to: CGPoint(x: 0, y: size.height))
                    path.addLine(to: CGPoint(x: size.width, y: 0))
                }
                .stroke(.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))

                curvePath(in: size)
                    .stroke(PhotonStackTheme.canvasTextPrimary, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))

                ForEach(points) { point in
                    Circle()
                        .fill(PhotonStackTheme.canvasTextPrimary)
                        .frame(width: 8, height: 8)
                        .position(position(for: point, in: size))
                }
            }
        }
    }

    private func curvePath(in size: CGSize) -> Path {
        Path { path in
            let curve = WorkspaceSampledCurve(points: points)
            let samples = 48
            for sample in 0...samples {
                let input = Double(sample) / Double(samples)
                let output = curve.value(at: input)
                let point = CGPoint(x: CGFloat(input) * size.width, y: (1.0 - CGFloat(output)) * size.height)
                if sample == 0 {
                    path.move(to: point)
                } else {
                    path.addLine(to: point)
                }
            }
        }
    }

    private func position(for point: CurveEditorPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: CGFloat(point.input) * size.width, y: (1.0 - CGFloat(point.output)) * size.height)
    }
}
