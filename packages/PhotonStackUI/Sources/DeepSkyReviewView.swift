import PhotonStackAppCore
import SwiftUI

/// Track the exposure path, since frame ordinals can be reused by a later
/// report. A shrinking filtered list must not mark another exposure for edit.
struct DeepSkyReviewFocus {
    var selected = Set<String>()
    var focused: String?

    mutating func open(_ path: String?) {
        selected = Set([path].compactMap { $0 })
        focused = path
    }

    mutating func select(_ paths: Set<String>, in order: [String]) {
        let added = paths.subtracting(selected)
        selected = paths
        if added.count == 1 {
            focused = added.first
        } else if focused.map(paths.contains) != true {
            focused = order.first(where: paths.contains)
        }
    }

    mutating func reconcile(with visible: [String]) {
        select(selected.intersection(visible), in: visible)
    }
}

struct DeepSkyReviewView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @ObservedObject var model: PhotonStackWorkspaceModel
    let report: DeepSkyReport
    let settings: DeepSkySettings
    let reportIsCurrent: Bool
    @Binding var filter: DeepSkyReviewFilter
    @Binding var query: String
    @State private var sort: DeepSkyReviewSort = .attention
    @State private var sortReversed = false
    @State private var listFocused = false
    @State private var focus = DeepSkyReviewFocus()
    @State private var undo: [[String: String]] = []
    private struct Notice: Identifiable {
        let id = UUID()
        let message: String
        let undoable: Bool
    }
    @State private var notice: Notice?
    @State private var exclusionCode: String?
    @State private var prepared: (report: DeepSkyReport, evidence: DeepSkyReviewEvidence,
                                 identities: DeepSkyReviewIdentityPaths)?
    private struct Request: Equatable {
        let report: DeepSkyReport
        let selection: DeepSkyReviewSelection.Configuration
        let current: Bool
        let filter: DeepSkyReviewFilter
        let query: String
        let sort: DeepSkyReviewSort
        let sortReversed: Bool
        let reason: String?
        let chinese: Bool
    }
    private struct Presentation {
        let selection: DeepSkyReviewSelection
        let listing: DeepSkyReview.Listing
        let visible: [DeepSkyReport.Frame]
        let paths: [String]
        let exclusions: DeepSkyExclusionSummary
    }
    @State private var presentation: Presentation?
    private var chinese: Bool { model.language == .simplifiedChinese }

    var body: some View {
        let request = Request(report: report, selection: .init(settings: settings), current: reportIsCurrent, filter: filter,
                              query: query, sort: sort, sortReversed: sortReversed, reason: exclusionCode, chinese: chinese)
        Group {
            if let prepared, prepared.report == report, let presentation {
                workbench(context: prepared.evidence, presentation: presentation)
            } else {
                ProgressView().accessibilityLabel(chinese ? "读取筛片结果" : "Loading frame review")
            }
        }
        .focusedSceneValue(\.deepSkyReviewActions, listFocused && isEnabled ? commandActions : nil)
        .onChange(of: request, initial: true) { old, new in
            let changed = prepared?.report != report
            if changed {
                prepared = (report, DeepSkyReviewEvidence(report: report), DeepSkyReviewIdentityPaths())
                undo = []
                notice = nil
                exclusionCode = nil
                focus = DeepSkyReviewFocus()
            }
            guard let evidence = prepared?.evidence else { return }
            let selection = DeepSkyReviewSelection(report: report, settings: settings, isCurrent: reportIsCurrent,
                                                  identities: prepared?.identities)
            let listing = DeepSkyReview.listing(report.frames, selection: selection, filter: filter, query: query,
                                                sort: sort, reversed: sortReversed, index: evidence.searchTerms)
            let visible: [DeepSkyReport.Frame]
            if filter == .excluded, let exclusionCode {
                visible = listing.frames.filter { DeepSkyReviewEvidence.exclusionCodes($0, selection: selection).contains(exclusionCode) }
            } else { visible = listing.frames }
            presentation = Presentation(selection: selection, listing: listing, visible: visible, paths: visible.map(\.input),
                                        exclusions: DeepSkyExclusionSummary(report: report, selection: selection, chinese: chinese))
            if changed || old.filter != new.filter || old.query != new.query || old.reason != new.reason {
                focus.open(representative(in: visible, selection: selection))
            } else { focus.reconcile(with: visible.map(\.input)) }
        }
    }

    private func workbench(context: DeepSkyReviewEvidence, presentation: Presentation) -> some View {
        let selection = presentation.selection, listing = presentation.listing
        let visible = presentation.visible, paths = presentation.paths
        let focused = visible.first { $0.input == focus.focused }
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    scopeControls(listing.counts, selection: selection)
                    Spacer(minLength: 0)
                    searchAndSort
                }
                VStack(alignment: .leading, spacing: 6) {
                    scopeControls(listing.counts, selection: selection)
                    searchAndSort
                }
            }
            if filter == .excluded {
                exclusionReasons(presentation.exclusions)
            }
            GeometryReader { geometry in
                let previewHeight = max(240, min(440, geometry.size.height * 0.52))
                if geometry.size.width >= 830 {
                    HSplitView {
                        frameList(visible, paths: paths, context: context, selection: selection)
                            .frame(minWidth: 400, idealWidth: 420, maxWidth: 460)
                        detail(focused, in: visible, context: context, selection: selection, previewHeight: previewHeight)
                            .padding(.leading, 10).frame(minWidth: 410)
                    }
                } else {
                    VStack(spacing: 5) {
                        frameList(visible, paths: paths, context: context, selection: selection)
                            .frame(height: min(240, max(170, geometry.size.height * 0.4)))
                        Divider()
                        detail(focused, in: visible, context: context, selection: selection, previewHeight: 240)
                    }
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let notice {
                let undoable = notice.undoable && !undo.isEmpty && reportIsCurrent && !model.isProcessing
                Toast(message: notice.message, chinese: chinese, kind: notice.undoable ? .success : .information,
                      actionTitle: undoable ? (chinese ? "撤销" : "Undo") : nil,
                      action: undoable ? { undoLast() } : nil,
                      onDismiss: { if self.notice?.id == notice.id { self.notice = nil } })
                    .id(notice.id).frame(maxWidth: 420).padding(8)
                    .accessibilityIdentifier("review.decision-toast")
            }
        }
    }

    private func representative(in frames: [DeepSkyReport.Frame], selection: DeepSkyReviewSelection) -> String? {
        let rejected = frames.first { $0.usable && !$0.recommendedKeep && !selection.kept($0) }
            ?? frames.first { !selection.kept($0) }
        return (rejected ?? frames.first)?.input
    }

    private func show(_ scope: DeepSkyReviewFilter, selection: DeepSkyReviewSelection) {
        // Clicking a count always opens the entire set, even after a filename search.
        if filter == scope && query.isEmpty && exclusionCode == nil {
            let frames = DeepSkyReview.listing(report.frames, selection: selection, filter: scope, query: "", sort: sort, reversed: sortReversed).frames
            focus.open(representative(in: frames, selection: selection))
        }
        exclusionCode = nil
        filter = scope
        query = ""
    }

    private func scopeControls(_ counts: [DeepSkyReviewFilter: Int], selection: DeepSkyReviewSelection) -> some View {
        HStack(spacing: 6) {
            Text(reportIsCurrent ? (chinese ? "本次堆栈" : "Next stack") : (chinese ? "上次报告" : "Last report"))
                .font(.callout.weight(.semibold)).accessibilityIdentifier("review.planned-count")
            ForEach([DeepSkyReviewFilter.kept, .excluded], id: \.self) { scope in
                Button { show(scope, selection: selection) } label: {
                    Label("\(scope.title(chinese: chinese)) \(counts[scope, default: 0])",
                          systemImage: scope == .kept ? "checkmark.circle" : "minus.circle")
                        .monospacedDigit().fixedSize()
                }
                .buttonStyle(.bordered)
                .tint(filter == scope ? PhotonStackTheme.accent : .secondary)
                .accessibilityIdentifier("review.filter.\(scope.rawValue)")
                .accessibilityAddTraits(filter == scope ? .isSelected : [])
            }
            Menu {
                ForEach([DeepSkyReviewFilter.all, .attention, .manual], id: \.self) { scope in
                    Button { show(scope, selection: selection) } label: {
                        if filter == scope { Label("\(scope.title(chinese: chinese)) \(counts[scope, default: 0])", systemImage: "checkmark") }
                        else { Text("\(scope.title(chinese: chinese)) \(counts[scope, default: 0])") }
                    }
                }
            } label: {
                if [.all, .attention, .manual].contains(filter) {
                    Text("\(filter.title(chinese: chinese)) \(counts[filter, default: 0])")
                        .foregroundStyle(popupLabelColor)
                } else {
                    Text(chinese ? "其他名单" : "Other lists")
                        .foregroundStyle(popupLabelColor)
                }
            }
            .fixedSize().accessibilityIdentifier("review.filter.more")
        }
    }

    private var popupLabelColor: Color {
        colorScheme == .dark ? PhotonStackTheme.canvasTextPrimary : Color(.sRGB, red: 0, green: 0, blue: 0, opacity: 0.85)
    }

    private var searchAndSort: some View {
        HStack(spacing: 8) {
            TextField(chinese ? "搜索文件、序号或原因" : "Search file, number or reason", text: $query)
                .textFieldStyle(.roundedBorder).frame(minWidth: 135, maxWidth: 270)
                .accessibilityIdentifier("review.search")
            Picker(chinese ? "排序" : "Sort", selection: Binding(get: { sort }, set: { sort = $0; sortReversed = false })) {
                ForEach(DeepSkyReviewSort.allCases, id: \.self) { Text($0.title(chinese: chinese, reversed: $0 == sort && sortReversed)).tag($0) }
            }.fixedSize().labelsHidden().accessibilityLabel(chinese ? "排序" : "Sort")
        }
    }

    @ViewBuilder private func exclusionReasons(_ summary: DeepSkyExclusionSummary) -> some View {
        if let first = summary.items.first {
            HStack(spacing: 8) {
                Text(chinese ? "排除原因" : "Exclusion reasons").fontWeight(.medium)
                if summary.items.count == 1 && exclusionCode == nil {
                    Text("\(first.title) · \(first.count) " + (chinese ? "张" : "frames"))
                } else {
                    let active = summary.items.first { $0.code == exclusionCode }
                    Menu {
                        Button(chinese ? "全部原因" : "All reasons") { exclusionCode = nil }
                        Divider()
                        ForEach(summary.items) { item in
                            Button("\(item.title) · \(item.count)") { exclusionCode = item.code; query = "" }
                        }
                    } label: {
                        Text(active.map { "\($0.title) · \($0.count)" } ??
                             (exclusionCode == nil ? (chinese ? "全部 \(summary.items.count) 种" : "All \(summary.items.count) reasons")
                                : (chinese ? "该原因已无排除帧" : "No exclusions for this reason")))
                            .foregroundStyle(popupLabelColor)
                    }
                    .fixedSize().accessibilityIdentifier("review.exclusion-reasons")
                    if exclusionCode != nil {
                        Button(chinese ? "全部原因" : "All reasons") { exclusionCode = nil }.controlSize(.small)
                    } else {
                        Text("\(first.title) · \(first.count)").lineLimit(1)
                    }
                    if summary.hasMultipleReasonsPerFrame {
                        Text(chinese ? "一帧可有多个原因" : "A frame can have multiple reasons").foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
            }.font(.caption).accessibilityIdentifier("review.exclusion-summary")
        } else if exclusionCode != nil {
            Button(chinese ? "清除原因筛选" : "Clear reason filter") { exclusionCode = nil }.controlSize(.small)
        }
    }

    private func frameList(_ visible: [DeepSkyReport.Frame], paths: [String], context: DeepSkyReviewEvidence,
                           selection: DeepSkyReviewSelection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(chinese ? "显示 \(paths.count) 张" : "\(paths.count) listed").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(chinese ? "全选列表" : "Select listed") { focus.select(Set(paths), in: paths) }
                    .controlSize(.small).disabled(paths.isEmpty)
                    .help(paths.isEmpty ? (chinese ? "当前列表为空" : "The list is empty") : (chinese ? "选择筛选后的全部原片" : "Select every frame in the filtered list"))
            }
            if visible.isEmpty {
                VStack(spacing: 7) {
                    Text(chinese ? "没有符合条件的帧" : "No matching frames").foregroundStyle(.secondary)
                    Button(chinese ? "显示全部" : "Show all") { show(.all, selection: selection) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                DeepSkyReviewTable(paths: paths,
                    content: .init(report: report, overrides: settings.overrides, apply: settings.values["selection.apply"],
                                   current: reportIsCurrent, chinese: chinese),
                    selected: focus.selected, focused: focus.focused,
                    row: { index in
                        let frame = visible[index]
                        let evidence = context.frame(frame, selection: selection, chinese: chinese)
                        let description = evidence.summary == evidence.decisionTitle ? evidence.decisionTitle :
                            evidence.decisionTitle + " · " + evidence.summary
                        return .init(index: frame.index, filename: URL(fileURLWithPath: frame.input).lastPathComponent,
                                     decision: description, symbol: !frame.usable ? "exclamationmark.octagon" :
                                        evidence.kept ? "checkmark.circle" : "minus.circle", kept: evidence.kept,
                                     fwhm: metric(frame.reviewFWHM,
                                                  places: 2, codes: ["broad-stars"], evidence: evidence),
                                     eccentricity: metric(frame.reviewEccentricity,
                                                         places: 3, codes: ["elongated-stars", "elongated-stars-absolute"], evidence: evidence),
                                     noise: metric(frame.reviewNoiseRatio,
                                                   places: 2, codes: ["high-noise"], evidence: evidence))
                    }, select: { focus.select($0, in: paths) }, sort: sort, sortReversed: sortReversed,
                    onSort: { sort = $0; sortReversed = $1 },
                    onCommand: { performCommand($0) },
                    onFocus: { listFocused = $0 })
            }
            Divider()
            actions(visible.filter { focus.selected.contains($0.input) })
        }
    }

    private func metric(_ value: Double?, places: Int, codes: Set<String>,
                        evidence: DeepSkyReviewEvidence.FrameEvidence) -> DeepSkyReviewTable.Metric {
        guard let value, value.isFinite else { return .unavailable }
        let format = abs(value) >= 1_000 ? "%.1e" : "%.*f"
        let number = format == "%.1e" ? String(format: format, locale: Locale(identifier: "en_US_POSIX"), value) :
            String(format: format, locale: Locale(identifier: "en_US_POSIX"), places, value)
        // These flags come from the immutable analysis, including its recorded
        // thresholds; today's settings never reinterpret a historical result.
        let warnings = (evidence.reasons + evidence.warnings).filter { codes.contains($0.code) }
        return .init(value: number, warning: warnings.isEmpty ? nil : warnings.map { $0.title + ": " + $0.detail }.joined(separator: "\n"))
    }

    @ViewBuilder private func detail(_ frame: DeepSkyReport.Frame?, in visible: [DeepSkyReport.Frame],
                                     context: DeepSkyReviewEvidence, selection: DeepSkyReviewSelection,
                                     previewHeight: CGFloat) -> some View {
        if let frame {
            DeepSkyReviewFrameDetail(model: model, frame: frame, reference: report.frames.first(where: \.reference),
                evidence: context.frame(frame, selection: selection, chinese: chinese), previewHeight: previewHeight,
                hasPrevious: frame.input != visible.first?.input, hasNext: frame.input != visible.last?.input,
                navigate: { direction in
                    guard let i = visible.firstIndex(where: { $0.input == frame.input }), visible.indices.contains(i + direction) else { return }
                    focus.open(visible[i + direction].input)
                })
        } else {
            Text(chinese ? "选择一帧查看依据与原片" : "Select a frame to inspect its decision and original")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var editDisabledReason: String? {
        if model.isProcessing { return chinese ? "任务进行中" : "A task is running" }
        if !reportIsCurrent { return chinese ? "历史报告只读；请重新分析当前素材" : "Historical report is read-only; analyze the current inputs first" }
        return nil
    }

    private func actions(_ chosen: [DeepSkyReport.Frame]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(chinese ? "已选 \(chosen.count) 张" : "\(chosen.count) selected")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            HStack(spacing: 6) {
                let hasUsable = chosen.contains(where: \.usable)
                Button(chinese ? "保留" : "Keep") { performCommand(.keep) }
                    .keyboardShortcut("k", modifiers: .command).disabled(!hasUsable)
                    .help(editDisabledReason ?? (!hasUsable ? (chinese ? "请选择可用原片" : "Select a usable frame") :
                          (chinese ? "保留所选原片（P，仅列表聚焦；⌘K）" : "Keep selected frames (P when the list has focus; ⌘K)")))
                    .accessibilityIdentifier("review.keep")
                Button(chinese ? "排除" : "Exclude") { performCommand(.exclude) }
                    .keyboardShortcut("r", modifiers: .command).disabled(!hasUsable)
                    .help(editDisabledReason ?? (!hasUsable ? (chinese ? "请选择可用原片" : "Select a usable frame") :
                          (chinese ? "仅从此次堆栈排除，保留原片（X，仅列表聚焦；⌘R）" : "Exclude from this stack, retaining originals (X when the list has focus; ⌘R)")))
                    .accessibilityIdentifier("review.exclude")
                Button(chinese ? "恢复自动" : "Auto") { performCommand(.automatic) }
                    .disabled(chosen.isEmpty)
                    .help(editDisabledReason ?? (chosen.isEmpty ? (chinese ? "请先选择原片" : "Select a frame first") :
                          (chinese ? "恢复自动筛片决定（U，仅列表聚焦）" : "Reset to automatic decisions (U when the list has focus)")))
                    .accessibilityIdentifier("review.auto")
                Spacer(minLength: 0)
                Button { undoLast() } label: {
                    Label(chinese ? "撤销标记" : "Undo decision", systemImage: "arrow.uturn.backward")
                }.labelStyle(.iconOnly).frame(minWidth: 22, minHeight: 22).disabled(undo.isEmpty)
                    .help(editDisabledReason ?? (undo.isEmpty ? (chinese ? "没有可撤销的标记" : "No decision to undo") :
                          (chinese ? "撤销上次筛片标记" : "Undo the last review decision")))
                    .accessibilityIdentifier("review.undo")
            }.controlSize(.regular).disabled(editDisabledReason != nil)
        }.padding(.vertical, 4)
    }

    private var commandActions: DeepSkyReviewCommandActions {
        guard let presentation else { return .init(enabled: []) }
        let chosen = presentation.visible.filter { focus.selected.contains($0.input) }
        var enabled = Set<DeepSkyReviewCommand>()
        if editDisabledReason == nil {
            if chosen.contains(where: \.usable) { enabled.formUnion([.keep, .exclude]) }
            if !chosen.isEmpty { enabled.insert(.automatic) }
            if !undo.isEmpty { enabled.insert(.undo) }
        }
        if let focused = focus.focused, let index = presentation.paths.firstIndex(of: focused) {
            if index > 0 { enabled.insert(.previous) }
            if index + 1 < presentation.paths.count { enabled.insert(.next) }
        }
        return .init(enabled: enabled)
    }

    private func performCommand(_ command: DeepSkyReviewCommand) {
        guard isEnabled, let presentation else { return }
        // SwiftUI can retain a keyboard-shortcut action across body updates.
        // Resolve its targets from current State instead of a rendered row set.
        let visible = presentation.visible, selection = presentation.selection
        let chosen = visible.filter { focus.selected.contains($0.input) }
        switch command {
        case .keep: mark("keep", chosen: chosen, selection: selection)
        case .exclude: mark("reject", chosen: chosen, selection: selection)
        case .automatic: mark("auto", chosen: chosen, selection: selection)
        case .undo: undoLast()
        case .previous, .next:
            guard let index = visible.firstIndex(where: { $0.input == focus.focused }) else { return }
            let target = index + (command == .previous ? -1 : 1)
            if visible.indices.contains(target) { focus.open(visible[target].input) }
        }
    }

    private func mark(_ value: String, chosen: [DeepSkyReport.Frame], selection: DeepSkyReviewSelection) {
        guard reportIsCurrent, !model.isProcessing else { return }
        let frames = chosen.filter { (value == "auto" || $0.usable) && selection.decision($0) != value }
        guard !frames.isEmpty else { return }
        undo.append(Dictionary(uniqueKeysWithValues: frames.map { ($0.input, selection.decision($0)) }))
        if undo.count > 20 { undo.removeFirst() }
        model.updateDeepSkyOverrides(Dictionary(uniqueKeysWithValues: frames.map { ($0.input, value) }))
        notice = Notice(message: chinese ? "已更新 \(frames.count) 张" : "Updated \(frames.count) frames", undoable: true)
    }

    private func undoLast() {
        guard reportIsCurrent, !model.isProcessing, let previous = undo.popLast() else { return }
        model.updateDeepSkyOverrides(previous)
        notice = Notice(message: chinese ? "已撤销上次标记" : "Last decision undone", undoable: false)
    }
}
