import SwiftUI
#if os(macOS)
import AppKit
#endif

enum StatusKind: String, CaseIterable {
    case information, success, warning, error

    var symbol: String {
        switch self {
        case .information: "info.circle"
        case .success: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        }
    }

    var color: Color {
        switch self {
        case .information: PhotonStackTheme.textSecondary
        case .success: PhotonStackTheme.success
        case .warning: PhotonStackTheme.warning
        case .error: PhotonStackTheme.error
        }
    }

    func label(chinese: Bool) -> String {
        switch self {
        case .information: chinese ? "提示" : "Information"
        case .success: chinese ? "成功" : "Success"
        case .warning: chinese ? "警告" : "Warning"
        case .error: chinese ? "错误" : "Error"
        }
    }
}

/// Place outside a tool's scrolling content so a failure remains discoverable.
struct StatusBanner: View {
    let kind: StatusKind
    let message: String
    let chinese: Bool
    var details: String? = nil
    var onDismiss: (() -> Void)? = nil
    var detailsIdentifier: String? = nil
    var revealURL: URL? = nil
    @State private var showsDetails = false
    @State private var copied = false
    @State private var dismissedMessage: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fullMessage: String {
        guard let details, !details.isEmpty else { return message }
        return "\(message)\n\n\(details)"
    }

    private var needsSummary: Bool { message.count > 240 || message.contains("\n") }
    private var summary: String {
        guard needsSummary else { return message }
        let firstLine = message.split(whereSeparator: \.isNewline).first.map(String.init) ?? message
        return firstLine.count > 240 ? String(firstLine.prefix(240)) + "…" : firstLine
    }
    private var expandedDetails: String? { needsSummary ? fullMessage : details }

    var body: some View {
        Group {
            if dismissedMessage != fullMessage { banner }
        }
        .onChange(of: fullMessage) { _, _ in
            copied = false
            showsDetails = false
            dismissedMessage = nil
        }
    }

    private var banner: some View {
        VStack(alignment: .leading, spacing: PhotonStackTheme.Spacing.small) {
            HStack(alignment: .top, spacing: PhotonStackTheme.Spacing.small) {
                Image(systemName: kind.symbol)
                    .foregroundStyle(kind.color)
                    .frame(width: 22, height: 22)
                    .accessibilityHidden(true)
                Text(summary)
                    .font(PhotonStackTheme.Typography.body)
                    .foregroundStyle(PhotonStackTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                    .accessibilityLabel("\(kind.label(chinese: chinese)): \(summary)")
                #if os(macOS)
                if let revealURL {
                    Button(chinese ? "在访达中显示" : "Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([revealURL])
                    }
                    .accessibilityIdentifier("export.warning.reveal")
                }
                #endif
                if kind == .error || revealURL != nil {
                    Button(action: copyMessage) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help(copied ? (chinese ? "已复制" : "Copied") : (chinese ? "复制完整错误文本" : "Copy complete error text"))
                    .accessibilityLabel(chinese ? "复制完整错误文本" : "Copy complete error text")
                }
                Button {
                    dismissedMessage = fullMessage
                    onDismiss?()
                } label: {
                    Image(systemName: "xmark").frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(chinese ? "关闭提示" : "Dismiss message")
                .accessibilityLabel(chinese ? "关闭提示" : "Dismiss message")
            }
            if let expandedDetails, !expandedDetails.isEmpty {
                if let detailsIdentifier {
                    detailDisclosure(expandedDetails).accessibilityIdentifier(detailsIdentifier)
                } else {
                    detailDisclosure(expandedDetails)
                }
            }
        }
        .foregroundStyle(PhotonStackTheme.textSecondary)
        .padding(PhotonStackTheme.Spacing.medium)
        .background(PhotonStackTheme.card, in: RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.card))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1).fill(kind.color)
                .frame(width: 2).padding(.vertical, PhotonStackTheme.Spacing.small)
                .allowsHitTesting(false)
        }
    }

    private func detailDisclosure(_ text: String) -> some View {
        DisclosureGroup(chinese ? "详情" : "Details", isExpanded: $showsDetails) {
            ScrollView {
                Text(text)
                    .font(PhotonStackTheme.Typography.secondary.monospaced())
                    .foregroundStyle(PhotonStackTheme.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 120)
            .padding(.top, PhotonStackTheme.Spacing.xs)
        }
        .font(PhotonStackTheme.Typography.secondary)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsDetails)
    }

    private func copyMessage() {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(fullMessage, forType: .string)
        if copied { StatusAnnouncement.post(chinese ? "已复制完整错误文本" : "Complete error text copied") }
        #endif
    }
}

/// A transient confirmation. The host can clear its presentation when onDismiss
/// runs; the view also removes itself after four seconds when no callback is used.
struct Toast: View {
    let message: String
    let chinese: Bool
    var kind: StatusKind = .success
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    @State private var visible = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if visible {
                HStack(spacing: PhotonStackTheme.Spacing.small) {
                    Image(systemName: kind.symbol)
                        .foregroundStyle(kind.color)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(PhotonStackTheme.Typography.body)
                        .fixedSize(horizontal: false, vertical: true)
                    if let actionTitle, let action {
                        Button(actionTitle) {
                            dismiss()
                            action()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(minHeight: 22)
                    }
                    Button(action: dismiss) {
                        Image(systemName: "xmark").frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(PhotonStackTheme.textSecondary)
                    .help(chinese ? "关闭提示" : "Dismiss message")
                    .accessibilityLabel(chinese ? "关闭提示" : "Dismiss message")
                }
                .foregroundStyle(PhotonStackTheme.textPrimary)
                .padding(.horizontal, PhotonStackTheme.Spacing.medium)
                .padding(.vertical, PhotonStackTheme.Spacing.small)
                .photonStackHUDSurface()
                .transition(.opacity)
            }
        }
        .task(id: message) {
            guard !Task.isCancelled else { return }
            visible = true
            StatusAnnouncement.post([message, actionTitle].compactMap { $0 }.joined(separator: ". "))
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard !Task.isCancelled else { return }
            dismiss()
        }
    }

    private func dismiss() {
        guard visible else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { visible = false }
        onDismiss?()
    }
}

/// AppKit is used only for the native VoiceOver announcement; SwiftUI owns state.
@MainActor
private enum StatusAnnouncement {
    static func post(_ message: String) {
        #if os(macOS)
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        #endif
    }
}

private struct StatusBannerPreview: View {
    let chinese: Bool
    var body: some View {
        VStack(spacing: 8) {
            StatusBanner(kind: .information, message: chinese ? "保留原始线性数据" : "Original linear data is preserved", chinese: chinese)
            StatusBanner(kind: .success, message: chinese ? "配准完成" : "Registration complete", chinese: chinese)
            StatusBanner(kind: .warning, message: chinese ? "3 张素材需要复查" : "3 frames need review", chinese: chinese)
            StatusBanner(kind: .error, message: chinese ? "无法读取素材" : "Unable to read source", chinese: chinese,
                         details: chinese ? "M31_0042.fit\n素材所在卷不可用。" : "M31_0042.fit\nThe source volume is unavailable.", onDismiss: {})
        }
        .padding(12).frame(width: 420).background(PhotonStackTheme.chrome)
    }
}

private struct ToastPreview: View {
    let chinese: Bool
    var body: some View {
        Toast(message: chinese ? "已导出 M31.tiff" : "Exported M31.tiff", chinese: chinese,
              actionTitle: chinese ? "在 Finder 中显示" : "Show in Finder", action: {})
            .padding(24).frame(width: 460).background(PhotonStackTheme.canvas)
    }
}

#Preview("Status · English · Dark") { StatusBannerPreview(chinese: false).preferredColorScheme(.dark) }
#Preview("Status · English · Light") { StatusBannerPreview(chinese: false).preferredColorScheme(.light) }
#Preview("状态提示 · 中文 · 暗房") { StatusBannerPreview(chinese: true).preferredColorScheme(.dark) }
#Preview("状态提示 · 中文 · 浅色") { StatusBannerPreview(chinese: true).preferredColorScheme(.light) }
#Preview("Toast · English · Dark") { ToastPreview(chinese: false).preferredColorScheme(.dark) }
#Preview("Toast · English · Light") { ToastPreview(chinese: false).preferredColorScheme(.light) }
#Preview("瞬时提示 · 中文 · 暗房") { ToastPreview(chinese: true).preferredColorScheme(.dark) }
#Preview("瞬时提示 · 中文 · 浅色") { ToastPreview(chinese: true).preferredColorScheme(.light) }
