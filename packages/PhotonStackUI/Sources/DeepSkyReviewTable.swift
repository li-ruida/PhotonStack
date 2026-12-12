import AppKit
import PhotonStackAppCore
import SwiftUI

/// A flat native table. Changing filters atomically replaces the data source
/// and reapplies selection by path, even when the old rows no longer exist.
struct DeepSkyReviewTable: NSViewRepresentable {
    struct Metric {
        let value: String
        var warning: String? = nil
        static let unavailable = Metric(value: "—")
    }
    struct Row {
        let index: Int
        let filename, decision, symbol: String
        let kept: Bool
        var fwhm: Metric = .unavailable
        var eccentricity: Metric = .unavailable
        var noise: Metric = .unavailable
    }
    struct ContentKey: Equatable {
        let report: DeepSkyReport
        let overrides: [String: String]
        let apply: String?
        let current, chinese: Bool
    }
    @Environment(\.isEnabled) private var isEnabled
    let paths: [String]
    let content: ContentKey
    let selected: Set<String>
    let focused: String?
    let row: (Int) -> Row
    let select: (Set<String>) -> Void
    var sort: DeepSkyReviewSort = .attention
    var sortReversed = false
    var onSort: (DeepSkyReviewSort, Bool) -> Void = { _, _ in }
    var onCommand: (DeepSkyReviewCommand) -> Void = { _ in }
    var onFocus: (Bool) -> Void = { _ in }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.documentView = context.coordinator.table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let changed = coordinator.content != content
        coordinator.content = content
        coordinator.table.focusChanged = onFocus
        coordinator.table.command = onCommand
        coordinator.table.interactionEnabled = isEnabled
        coordinator.update(paths: paths, selected: selected, focused: focused, redraw: changed, row: row, select: select)
        coordinator.updateSort(sort, reversed: sortReversed, chinese: content.chinese, onSort: onSort)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.table.interactionEnabled = false
        coordinator.table.command = nil
        coordinator.table.focusChanged = nil
        coordinator.table.delegate = nil
        coordinator.table.dataSource = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let table = DeepSkyReviewNativeTable()
        var content: ContentKey?
        private var paths: [String] = []
        private var rowAt: ((Int) -> Row)?
        // AppKit requests one view per column. A row's localized evidence and
        // numeric formatting are shared by all four cells until data changes.
        private var rows: [Int: Row] = [:]
        private var select: ((Set<String>) -> Void)?
        private var sortChanged: ((DeepSkyReviewSort, Bool) -> Void)?
        private var applying = false
        private var previousFocus: String?
        private var previousSelection: Set<String>?

        override init() {
            super.init()
            let exposure = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("exposure"))
            exposure.minWidth = 150
            exposure.width = 184
            exposure.resizingMask = .autoresizingMask
            exposure.sortDescriptorPrototype = NSSortDescriptor(key: "capture", ascending: true)
            table.addTableColumn(exposure)
            for (name, width) in [("fwhm", 66.0), ("eccentricity", 70.0), ("noise", 66.0)] {
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(name))
                column.width = width
                column.minWidth = width
                column.maxWidth = width
                column.resizingMask = []
                column.headerCell.alignment = .right
                column.sortDescriptorPrototype = NSSortDescriptor(key: name, ascending: false)
                table.addTableColumn(column)
            }
            table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            table.allowsColumnReordering = false
            table.allowsMultipleSelection = true
            table.allowsEmptySelection = true
            table.style = .inset
            table.rowHeight = 44
            table.dataSource = self
            table.delegate = self
            table.identifier = NSUserInterfaceItemIdentifier("review.frames")
            table.setAccessibilityIdentifier("review.frames")
        }

        func update(paths newPaths: [String], selected: Set<String>, focused: String?, redraw: Bool,
                    row: @escaping (Int) -> Row, select: @escaping (Set<String>) -> Void) {
            applying = true
            defer { applying = false }
            let changed = paths != newPaths
            // A focus-only update can arrive during native mouse tracking,
            // before selectionDidChange publishes the newly selected rows.
            // Only a new model selection or refreshed data may replace them.
            let applySelection = changed || redraw || previousSelection != selected
            previousSelection = selected
            paths = newPaths
            rowAt = row
            self.select = select
            if changed || redraw {
                rows.removeAll(keepingCapacity: true)
                table.reloadData()
            }
            if applySelection {
                let indexes = IndexSet(paths.indices.filter { selected.contains(paths[$0]) })
                if table.selectedRowIndexes != indexes { table.selectRowIndexes(indexes, byExtendingSelection: false) }
            }
            if let previousFocus, focused != previousFocus, let focused, let index = paths.firstIndex(of: focused) {
                table.scrollRowToVisible(index)
            }
            previousFocus = focused
        }

        func updateSort(_ sort: DeepSkyReviewSort, reversed: Bool, chinese: Bool,
                        onSort: @escaping (DeepSkyReviewSort, Bool) -> Void) {
            applying = true
            defer { applying = false }
            sortChanged = onSort
            let titles = [chinese ? "原片" : "Exposure", "FWHM", chinese ? "偏心率" : "Ecc.", chinese ? "噪声" : "Noise"]
            let labels = [chinese ? "原片，点击按拍摄顺序排序" : "Exposure, click to sort by capture order",
                          chinese ? "FWHM，单位像素，点击排序" : "FWHM in pixels, click to sort",
                          chinese ? "偏心率，点击排序" : "Eccentricity, click to sort",
                          chinese ? "相对噪声，点击排序" : "Relative noise, click to sort"]
            for (index, column) in table.tableColumns.enumerated() {
                column.title = titles[index]
                column.headerCell.setAccessibilityLabel(labels[index])
                column.headerCell.setAccessibilityIdentifier("review.sort." + (index == 0 ? "capture" : column.identifier.rawValue))
                column.headerToolTip = labels[index]
            }
            let hasColumn = [.capture, .fwhm, .eccentricity, .noise].contains(sort)
            let ascending = (sort == .capture) != reversed
            let descriptors = hasColumn ? [NSSortDescriptor(key: sort.rawValue, ascending: ascending)] : []
            if table.sortDescriptors != descriptors { table.sortDescriptors = descriptors }
            table.toolTip = chinese ? "P 保留 · X 排除 · U 恢复自动 · ←/→ 上一张/下一张；仅列表聚焦时有效" :
                "P Keep · X Exclude · U Auto · ←/→ Previous/Next; only while this list has focus"
        }

        func numberOfRows(in tableView: NSTableView) -> Int { paths.count }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying else { return }
            select?(Set(table.selectedRowIndexes.compactMap { paths.indices.contains($0) ? paths[$0] : nil }))
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applying, let descriptor = tableView.sortDescriptors.first,
                  let key = descriptor.key, let sort = DeepSkyReviewSort(rawValue: key) else { return }
            sortChanged?(sort, (sort == .capture) != descriptor.ascending)
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
            guard paths.indices.contains(index), let column = tableColumn else { return nil }
            let data: Row
            if let cached = rows[index] { data = cached }
            else {
                guard let prepared = rowAt?(index) else { return nil }
                rows[index] = prepared
                data = prepared
            }
            if column.identifier.rawValue == "exposure" {
                let id = NSUserInterfaceItemIdentifier("review-frame")
                let cell = tableView.makeView(withIdentifier: id, owner: nil) as? FrameCell ?? FrameCell(frame: .zero)
                cell.identifier = id
                cell.update(data, path: paths[index])
                return cell
            }
            let name = column.identifier.rawValue
            let metric = name == "fwhm" ? data.fwhm : name == "eccentricity" ? data.eccentricity : data.noise
            let id = NSUserInterfaceItemIdentifier("review-metric-" + name)
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? MetricCell ?? MetricCell(frame: .zero)
            cell.identifier = id
            let label = name == "eccentricity" ? (content?.chinese == true ? "偏心率" : "Eccentricity") : column.title
            cell.update(metric, label: label, unit: name == "fwhm" ? "px" : name == "noise" ? "×" : "",
                        identifier: "review.frame.\(data.index).\(name)")
            return cell
        }
    }

    @MainActor
    private final class MetricCell: NSTableCellView {
        private let value = NSTextField(labelWithString: "")
        private let warning = NSImageView()
        override init(frame: NSRect) {
            super.init(frame: frame)
            value.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            value.alignment = .right
            value.maximumNumberOfLines = 1
            value.lineBreakMode = .byClipping
            warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            warning.contentTintColor = PhotonStackTheme.nsWarning
            for view in [warning, value] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            NSLayoutConstraint.activate([
                warning.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
                warning.centerYAnchor.constraint(equalTo: centerYAnchor),
                warning.widthAnchor.constraint(equalToConstant: 10), warning.heightAnchor.constraint(equalToConstant: 10),
                value.leadingAnchor.constraint(equalTo: warning.trailingAnchor, constant: 2),
                value.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
                value.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            textField = value
        }
        required init?(coder: NSCoder) { return nil }
        func update(_ metric: Metric, label: String, unit: String, identifier: String) {
            value.stringValue = metric.value
            value.textColor = metric.warning == nil ? .labelColor : PhotonStackTheme.nsWarning
            warning.isHidden = metric.warning == nil
            let description = [label, metric.value, unit, metric.warning].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
            toolTip = description
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityIdentifier(identifier)
            setAccessibilityLabel(description)
            value.setAccessibilityElement(false)
            warning.setAccessibilityElement(false)
        }
    }

    @MainActor
    private final class FrameCell: NSTableCellView {
        let name = NSTextField(labelWithString: "")
        let decision = NSTextField(labelWithString: "")
        let icon = NSImageView()

        override init(frame: NSRect) {
            super.init(frame: frame)
            name.lineBreakMode = .byTruncatingMiddle
            decision.lineBreakMode = .byTruncatingTail
            decision.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            decision.textColor = .secondaryLabelColor
            let labels = NSStackView(views: [name, decision])
            labels.orientation = .vertical
            labels.alignment = .leading
            labels.spacing = 1
            for label in [name, decision] {
                label.maximumNumberOfLines = 1
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            }
            for view in [icon, labels] as [NSView] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                icon.topAnchor.constraint(equalTo: labels.topAnchor, constant: 1),
                icon.widthAnchor.constraint(equalToConstant: 14), icon.heightAnchor.constraint(equalToConstant: 14),
                labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            textField = name
            imageView = icon
            name.setAccessibilityElement(false)
            decision.setAccessibilityElement(false)
            icon.setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { return nil }

        func update(_ row: Row, path: String) {
            name.stringValue = "#\(row.index + 1)  " + row.filename
            decision.stringValue = row.decision
            icon.image = NSImage(systemSymbolName: row.symbol, accessibilityDescription: nil)
            icon.contentTintColor = row.kept ? PhotonStackTheme.nsSuccess : PhotonStackTheme.nsWarning
            toolTip = path + "\n" + row.decision
            // NSTableView otherwise flattens this wrapper out of the external
            // AX tree, losing its stable row identifier and complete text.
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityIdentifier("review.frame.\(row.index)")
            setAccessibilityLabel(name.stringValue + ", " + row.decision)
            setAccessibilityValue(name.stringValue + ", " + row.decision)
            setAccessibilityHelp(toolTip)
        }
    }
}
