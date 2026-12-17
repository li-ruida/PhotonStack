import PhotonStackAppCore
import PhotonStackProcessing
import Foundation
#if os(macOS)
import AppKit
#endif
import os
import SwiftUI
import UniformTypeIdentifiers

struct AssetAvailability: ViewModifier {
    let url: URL
    @Binding var missing: Bool
    @Environment(\.scenePhase) private var phase

    private struct Request: Equatable {
        let url: URL
        let phase: ScenePhase
    }

    func body(content: Content) -> some View {
        content.task(id: Request(url: url, phase: phase)) {
            let path = url.path
            let result = await Task.detached(priority: .utility) {
                var directory: ObjCBool = false
                return !FileManager.default.fileExists(atPath: path, isDirectory: &directory) || directory.boolValue
            }.value
            if !Task.isCancelled { missing = result }
        }
    }
}

struct AssetSidebar: View {
    @ObservedObject var model: PhotonStackWorkspaceModel
    let onImportFiles: () -> Void
    let onImportFolder: () -> Void
    var searchRequested: Binding<Bool> = .constant(false)
    @FocusState private var listFocused: Bool
    @State private var expandedPanels: Set<PhotonStackAsset.ID> = []
    @State private var collapsedRoles: Set<CalibrationFrameRole> = []
    @State private var searchText = ""
    @State private var selectedFrame: SidebarSelection?

    var body: some View {
        let search = SidebarAssetSearch(searchText)
        let groups = model.sidebarAssetGroups.matching(search)
        let selection = visibleSelection(in: groups, search: search)
        let draftInputs = Set(model.adjustments.parked.keys.map(\.input))
        VStack(spacing: 0) {
            if model.currentResultURL != nil {
                Button { model.showCurrentResult() } label: {
                    HStack(spacing: 8) {
                        Label(model.language == .simplifiedChinese ? "当前成片" : "Current result", systemImage: "photo.badge.checkmark")
                        if model.currentResultURL.map(draftInputs.contains) == true { parkedDraftLabel }
                        Spacer()
                        if model.isShowingCurrentResult { Image(systemName: "checkmark").accessibilityHidden(true) }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(model.isShowingCurrentResult ? PhotonStackTheme.accentSubtle : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.canModifyProcessingConfiguration)
                .accessibilityAddTraits(model.isShowingCurrentResult ? .isSelected : [])
                .accessibilityIdentifier("sidebar.current-result")
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                Divider()
            }
            if model.latestMosaicOperation != nil {
                Button { model.showLatestMosaicResult() } label: {
                    HStack {
                        Label(model.language == .simplifiedChinese ? "拼接成片" : "Mosaic result", systemImage: "rectangle.3.group")
                        if let id = model.latestMosaicOperation?.id,
                           model.adjustments.parked.keys.contains(where: { $0.operation == id }) { parkedDraftLabel }
                        Spacer()
                        if model.isShowingMosaicResult { Image(systemName: "checkmark") }
                    }
                    .padding(8)
                    .background(model.isShowingMosaicResult ? PhotonStackTheme.accentSubtle : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8)
                .disabled(!model.canModifyProcessingConfiguration)
                .accessibilityAddTraits(model.isShowingMosaicResult ? .isSelected : [])
                .accessibilityIdentifier("sidebar.mosaic-result")
                Divider()
            }
            if model.latestDeepSkyResultURL != nil {
                Button {
                    model.showLatestDeepSkyResult()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "photo.stack")
                        Text(model.language == .simplifiedChinese ? "堆栈成片" : "Stack result")
                        if model.latestDeepSkyResultURL.map(draftInputs.contains) == true { parkedDraftLabel }
                        Spacer()
                        if model.isShowingLatestDeepSkyResult {
                            Image(systemName: "checkmark").accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(model.isShowingLatestDeepSkyResult ? PhotonStackTheme.accentSubtle : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.canModifyProcessingConfiguration)
                .accessibilityAddTraits(model.isShowingLatestDeepSkyResult ? .isSelected : [])
                .accessibilityIdentifier("sidebar.stack-result")
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                Divider()
            }
            if model.project.assets.isEmpty {
                Spacer(minLength: 20)

                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)

                    Text(model.localized(.emptyAssetsTitle))
                        .font(.headline)

                    Menu {
                        Button(action: onImportFiles) {
                            Label(model.localized(.importFilesAction), systemImage: "photo.on.rectangle.angled")
                        }
                        Button(action: onImportFolder) {
                            Label(model.localized(.importFolderAction), systemImage: "folder.badge.plus")
                        }
                    } label: {
                        Label(model.localized(.importAction), systemImage: "plus")
                            .frame(maxWidth: 180)
                    }
                    .buttonStyle(.bordered)
                    .help(model.localized(.emptyAssetsMessage))
                    .disabled(model.isProcessing)
                }
                .padding(20)

                Spacer(minLength: 20)
            } else {
                searchField
                List(selection: Binding<SidebarSelection?>(get: { selection }, set: { row in select(row) })) {
                    ForEach(groups) { group in
                        Section {
                            if search.isActive || !collapsedRoles.contains(group.role) {
                                ForEach(group.assets) { asset in
                                    let folder = group.role == .mosaic ? asset.mosaicFolder : nil
                                    let expanded = search.isActive || expandedPanels.contains(asset.id)
                                    let row = SidebarSelection.asset(asset.id)
                                    HStack(spacing: 4) {
                                        if folder != nil && !search.isActive {
                                            Button { togglePanel(asset.id) } label: {
                                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                                    .font(.caption.bold())
                                                    .frame(width: 18, height: 24)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel(disclosureLabel(expanded: expanded) + " " + asset.displayName)
                                        }
                                        SidebarAssetRow(asset: asset, language: model.language,
                                                        isSelected: selection == row, isProcessing: model.isProcessing,
                                                        hasDraft: draftInputs.contains(asset.originalURL)) {
                                            model.requestAssetRemoval(asset)
                                        }
                                    }
                                    .tag(row)
                                    .listRowBackground(selection == row ? PhotonStackTheme.accentSubtle : .clear)
                                    .background {
                                        #if os(macOS)
                                        SidebarSelectionAppearance()
                                        #endif
                                    }
                                    .contentShape(Rectangle())

                                    if expanded, folder != nil {
                                        ForEach(group.frames(for: asset), id: \.self) { frame in
                                            Label(frame.lastPathComponent, systemImage: "photo")
                                                .font(.callout)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                                .padding(.leading, 22)
                                                .help(frame.path)
                                                .tag(SidebarSelection.frame(asset.id, frame))
                                                .listRowBackground(selection == .frame(asset.id, frame) ? PhotonStackTheme.accentSubtle : .clear)
                                        }
                                    }
                                }
                            }
                        } header: {
                            groupHeader(group, searching: search.isActive)
                        }
                    }
                }
                .listStyle(.sidebar)
                .focused($listFocused)
                .scrollContentBackground(.hidden)
                .overlay {
                    if groups.isEmpty {
                        Text(model.language == .simplifiedChinese ? "没有匹配的素材" : "No matching assets")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("sidebar.search.empty")
                    }
                }
                .contextMenu(forSelectionType: SidebarSelection.self) { rows in
                    if case let .asset(id) = rows.first, let asset = model.asset(withID: id) {
                        Button { presentRelinkPanel(for: asset, model: model) } label: {
                            Label(model.localized(.relinkAssetAction), systemImage: "link")
                        }
                        .disabled(model.isProcessing)
                        Divider()
                        Button(role: .destructive) { model.requestAssetRemoval(asset) } label: {
                            Label(model.localized(.removeAssetAction), systemImage: "trash")
                        }
                        .disabled(model.isProcessing)
                    }
                } primaryAction: { rows in
                    if case let .asset(id) = rows.first, model.usesMosaicWorkflow,
                       model.mosaicAssets.contains(where: { $0.id == id && $0.mosaicFolder != nil }) {
                        togglePanel(id)
                    }
                }
                .onDeleteCommand {
                    if case let .asset(id) = selection, let asset = model.asset(withID: id),
                       !model.isProcessing {
                        model.requestAssetRemoval(asset)
                    }
                }
            }

        }
        .background(PhotonStackTheme.chrome)
        .onChange(of: model.project.id) {
            expandedPanels.removeAll()
            collapsedRoles.removeAll()
            searchText = ""
            selectedFrame = nil
        }
        .navigationTitle(model.project.name)
        .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 360)
    }

    private var parkedDraftLabel: some View {
        Text(model.language == .simplifiedChinese ? "试调" : "Draft")
            .font(.caption).foregroundStyle(.secondary)
            .help(model.language == .simplifiedChinese ? "返回继续未应用的调整" : "Return to resume unapplied edits")
    }

    private func visibleSelection(in groups: [SidebarAssetGroup], search: SidebarAssetSearch) -> SidebarSelection? {
        guard let row = sidebarSelection else { return nil }
        for group in groups where search.isActive || !collapsedRoles.contains(group.role) {
            switch row {
            case let .asset(id):
                if group.assets.contains(where: { $0.id == id }) { return row }
            case let .frame(id, url):
                if let asset = group.assets.first(where: { $0.id == id }),
                   group.frames(for: asset).contains(url) { return row }
            }
        }
        return nil
    }

    private var searchField: some View {
        SidebarSearchField(text: $searchText, requested: searchRequested,
                           chinese: model.language == .simplifiedChinese) { submit in
            if submit {
                let search = SidebarAssetSearch(searchText)
                guard model.canModifyProcessingConfiguration, search.isActive,
                      let group = model.sidebarAssetGroups.matching(search).first,
                      let match = group.firstMatch(for: search) else { return false }
                select(match)
            }
            listFocused = true
            return true
        }
        .frame(height: 26)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    @ViewBuilder private func groupHeader(_ group: SidebarAssetGroup, searching: Bool) -> some View {
        if searching {
            groupTitle(group, collapsed: nil)
        } else {
            Button {
                if !collapsedRoles.insert(group.role).inserted { collapsedRoles.remove(group.role) }
            } label: {
                groupTitle(group, collapsed: collapsedRoles.contains(group.role))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.roleName(group.role))
            .accessibilityValue(collapsedRoles.contains(group.role)
                ? (model.language == .simplifiedChinese ? "已收起" : "Collapsed")
                : (model.language == .simplifiedChinese ? "已展开" : "Expanded"))
            .accessibilityIdentifier("sidebar.group.\(group.role.rawValue)")
        }
    }

    private func groupTitle(_ group: SidebarAssetGroup, collapsed: Bool?) -> some View {
        HStack(spacing: 6) {
            if let collapsed {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.caption2.bold())
                    .frame(width: 10)
            }
            Text(model.roleName(group.role))
            Spacer()
            Text("\(group.assets.count)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }

    var sidebarSelection: SidebarSelection? {
        // An asset remains the provenance owner of an edited image or layer.
        // Selecting that owner in List would turn a native selection writeback
        // during restoration into a request to replace the saved preview.
        guard model.canvasMode == .sourcePreview, let id = model.selectedAssetID else { return nil }
        guard !model.isShowingLatestDeepSkyResult, !model.isShowingMosaicResult,
              !model.isShowingMosaicPreview else { return nil }
        if model.usesMosaicWorkflow, model.canvasMode == .sourcePreview,
           let url = model.previewURL, let asset = model.selectedAsset,
           url != asset.originalURL || selectedFrame == .frame(id, url),
           asset.mosaicFolder?.frames.contains(url) == true {
            return expandedPanels.contains(id) || SidebarAssetSearch(searchText).isActive ? .frame(id, url) : nil
        }
        return model.isShowingSelectedOriginal ? .asset(id) : nil
    }

    func select(_ row: SidebarSelection?) {
        guard model.canModifyProcessingConfiguration, let row,
              row != sidebarSelection else { return }
        switch row {
        case let .asset(id):
            guard let asset = model.asset(withID: id) else { return }
            selectedFrame = nil
            model.select(asset)
        case let .frame(id, url):
            if model.previewMosaicFrame(url, in: id) { selectedFrame = row }
        }
    }

    private func togglePanel(_ id: PhotonStackAsset.ID) {
        if !expandedPanels.insert(id).inserted { expandedPanels.remove(id) }
    }

    private func disclosureLabel(expanded: Bool) -> String {
        if model.language == .simplifiedChinese { return expanded ? "收起原片" : "展开原片" }
        return expanded ? "Collapse frames" : "Expand frames"
    }
}

#if os(macOS)
/// A hidden split-view column may reattach after the command has fired.
/// Focus the native editor only once it belongs to the active window.
private struct SidebarSearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var requested: Bool
    let chinese: Bool
    let finish: (Bool) -> Bool

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.delegate = field
        field.setAccessibilityIdentifier("sidebar.search")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.owner = self
        let placeholder = chinese ? "搜索素材" : "Search assets"
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
            field.setAccessibilityLabel(placeholder)
        }
        field.toolTip = chinese ? "搜索素材 (⌘F)，回车打开首个匹配项" : "Search assets (⌘F), Return opens the first match"
        if field.stringValue != text { field.stringValue = text }
        if requested { field.requestFocus() }
    }

    static func dismantleNSView(_ field: Field, coordinator: ()) {
        field.delegate = nil
        field.owner = nil
    }

    final class Field: NSSearchField, NSSearchFieldDelegate {
        var owner: SidebarSearchField?

        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); requestFocus() }
        override func viewDidUnhide() { super.viewDidUnhide(); requestFocus() }

        func requestFocus() {
            Task { @MainActor [weak self] in
                guard let self, let owner, owner.requested, let window, window.isKeyWindow,
                      window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
                      window.makeFirstResponder(self) else { return }
                selectText(nil)
                owner.requested = false
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            owner?.text = stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let owner, !textView.hasMarkedText() else { return false }
            let submit = selector == #selector(NSResponder.insertNewline(_:))
            guard submit || selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            if !submit {
                stringValue = ""
                owner.text = ""
            }
            if owner.finish(submit) { window?.makeFirstResponder(nil) }
            return true
        }
    }
}

/// Keep the native List's selection, keyboard and accessibility behavior. Only
/// its opaque system highlight is suppressed; the row supplies accentSubtle.
private struct SidebarSelectionAppearance: NSViewRepresentable {
    func makeNSView(context: Context) -> Attachment { Attachment() }
    func updateNSView(_ nsView: Attachment, context: Context) { nsView.apply() }

    final class Attachment: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }
        override func layout() { super.layout(); apply() }
        func apply() {
            var ancestor = superview
            while let view = ancestor {
                if let table = view as? NSTableView {
                    table.selectionHighlightStyle = .none
                    return
                }
                ancestor = view.superview
            }
        }
    }
}

#endif

enum SidebarSelection: Hashable {
    case asset(PhotonStackAsset.ID)
    case frame(PhotonStackAsset.ID, URL)
}

/// File-name search stays independent of filesystem availability. Mosaic panels
/// remain visible when a contained frame matches, so those frames are reachable.
struct SidebarAssetSearch {
    let query: String
    var isActive: Bool { !query.isEmpty }

    init(_ query: String) { self.query = query.trimmingCharacters(in: .whitespacesAndNewlines) }

    func matches(_ url: URL) -> Bool {
        url.lastPathComponent.localizedStandardContains(query)
    }
}

struct SidebarAssetGroup: Identifiable {
    var role: CalibrationFrameRole
    var assets: [PhotonStackAsset]
    fileprivate var matchedFrames: [UUID: [URL]] = [:]

    func frames(for asset: PhotonStackAsset) -> [URL] {
        matchedFrames[asset.id] ?? asset.mosaicFolder?.frames ?? []
    }

    func firstMatch(for search: SidebarAssetSearch) -> SidebarSelection? {
        guard search.isActive, let asset = assets.first else { return nil }
        // A panel may only be visible because a child filename matched.
        if role == .mosaic, let frame = matchedFrames[asset.id]?.first {
            return .frame(asset.id, frame)
        }
        return .asset(asset.id)
    }

    func filtered(by search: SidebarAssetSearch) -> SidebarAssetGroup? {
        var result = SidebarAssetGroup(role: role, assets: [])
        for asset in assets {
            if let folder = asset.mosaicFolder {
                if !search.matches(folder.directory) {
                    let frames = folder.frames.filter(search.matches)
                    guard !frames.isEmpty || search.matches(asset.originalURL) else { continue }
                    result.matchedFrames[asset.id] = frames
                }
            } else if !search.matches(asset.originalURL) {
                continue
            }
            result.assets.append(asset)
        }
        return result.assets.isEmpty ? nil : result
    }

    var id: CalibrationFrameRole {
        role
    }
}

extension PhotonStackWorkspaceModel {
    var sidebarAssetGroups: SidebarAssetGroups {
        if let cachedSidebarAssetGroups { return cachedSidebarAssetGroups }
        let groups = SidebarAssetGroups(assets: project.assets, mosaicPanelOrder: project.mosaicPanelOrder,
                                       usesMosaicWorkflow: usesMosaicWorkflow)
        cachedSidebarAssetGroups = groups
        return groups
    }
}

@MainActor
final class SidebarAssetGroups {
    private let groups: [SidebarAssetGroup]
    private let framesToCheckForAliases: [URL]
    private var lastSearch: (query: String, locale: Locale, groups: [SidebarAssetGroup])?

    init(assets: [PhotonStackAsset], mosaicPanelOrder: [UUID], usesMosaicWorkflow: Bool) {
        let adoptedPanels = usesMosaicWorkflow ? Set(mosaicPanelOrder) : []
        var byRole = Dictionary(grouping: assets) { asset in
            asset.role == .light && adoptedPanels.contains(asset.id) ? .mosaic : asset.role
        }
        // A panel-only project cannot have duplicate top-level lights. For
        // older mixed projects, eliminate exact child URLs without disk I/O.
        if usesMosaicWorkflow, let lights = byRole[.light], let panels = byRole[.mosaic] {
            let frames = panels.flatMap { $0.mosaicFolder?.frames ?? [] }
            let exactURLs = Set(frames)
            let remaining = lights.filter { !exactURLs.contains($0.originalURL) }
            byRole[.light] = remaining
            framesToCheckForAliases = remaining.isEmpty ? [] : frames
        } else {
            framesToCheckForAliases = []
        }
        groups = CalibrationFrameRole.allCases.compactMap { role in
            guard let assets = byRole[role], !assets.isEmpty else { return nil }
            return SidebarAssetGroup(role: role, assets: assets)
        }
    }

    func matching(_ search: SidebarAssetSearch,
                  identityPath: (URL) -> String = PhotonStackProject.assetIdentityPath(for:)) -> [SidebarAssetGroup] {
        let filtered = groups(matching: search)
        guard !framesToCheckForAliases.isEmpty else { return filtered }
        // Only filenames belong to the cached query. Alias targets can change
        // independently of searches and project edits.
        return filtered.compactMap { group in
            guard group.role == .light else { return group }
            let framePaths = Set(framesToCheckForAliases.map(identityPath))
            var visible = group
            visible.assets.removeAll { framePaths.contains(identityPath($0.originalURL)) }
            return visible.assets.isEmpty ? nil : visible
        }
    }

    private func groups(matching search: SidebarAssetSearch) -> [SidebarAssetGroup] {
        guard search.isActive else {
            lastSearch = nil
            return groups
        }
        let locale = Locale.current
        if let lastSearch, lastSearch.query == search.query, lastSearch.locale == locale {
            return lastSearch.groups
        }
        let filtered = groups.compactMap { $0.filtered(by: search) }
        lastSearch = (search.query, locale, filtered)
        return filtered
    }
}

private struct SidebarAssetRow: View {
    let asset: PhotonStackAsset
    let language: AppLanguage
    let isSelected: Bool
    let isProcessing: Bool
    let hasDraft: Bool
    let remove: () -> Void
    @State private var isHovered = false
    @State private var missing = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .foregroundStyle(
                    missing
                        ? PhotonStackTheme.warning
                        : PhotonStackTheme.textSecondary
                )
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 4) {
                Text(asset.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(PhotonStackTheme.textPrimary)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .monospacedDigit()
            }

            Spacer(minLength: 6)

            Button(action: remove) {
                Label(language.text(.removeAssetAction), systemImage: "trash")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help(language.text(.removeAssetHelp))
            .disabled(isProcessing)
            .opacity(isHovered || isSelected ? 1 : 0)
            .allowsHitTesting(isHovered || isSelected)
            .accessibilityHidden(!isHovered && !isSelected)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .modifier(AssetAvailability(url: asset.originalURL, missing: $missing))
    }

    private var subtitle: String {
        if missing {
            return language.text(.missingAssetStatus)
        }
        if let group = asset.mosaicFolder {
            return language == .simplifiedChinese ? "\(group.frames.count) 帧 · \(asset.kind.rawValue.uppercased())"
                : "\(group.frames.count) frames · \(asset.kind.rawValue.uppercased())"
        }
        var parts = hasDraft ? [language == .simplifiedChinese ? "试调" : "Draft"] : []
        parts.append(asset.kind.rawValue.uppercased())
        if let width = asset.metadata?.width, let height = asset.metadata?.height {
            parts.append("\(width) x \(height)")
        } else {
            let folder = asset.originalURL.deletingLastPathComponent().lastPathComponent
            if folder.isEmpty == false {
                parts.append(folder)
            }
        }
        return parts.joined(separator: " · ")
    }

    private var iconName: String {
        if missing {
            return "exclamationmark.triangle.fill"
        }
        switch asset.kind {
        case .raw:
            return "camera"
        case .fits:
            return "sparkles"
        case .tiff, .jpeg, .heif, .png:
            return "photo"
        case .unknown:
            return "doc"
        }
    }
}
