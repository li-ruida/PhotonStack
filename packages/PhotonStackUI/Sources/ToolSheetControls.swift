import SwiftUI

/// Keep task status on the left and the final action on the right.
struct ToolActionBar<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        VStack(spacing: 10) {
            Divider()
            HStack(spacing: 10) { content }
                .frame(minHeight: 28)
                .controlSize(.regular)
                .buttonStyle(.bordered)
        }
    }
}

struct ToolSheetCloseButton: View {
    let chinese: Bool
    let busy: Bool
    let action: () -> Void
    var body: some View {
        Button(chinese ? "关闭" : "Close", action: action)
            .keyboardShortcut(.cancelAction)
            .disabled(busy)
            .help(busy ? (chinese ? "任务进行中，请先取消任务或等待保存完成" : "A task is running; cancel it or wait for saving to finish")
                       : (chinese ? "关闭（Esc）" : "Close (Esc)"))
    }
}

struct ToolTaskStatus: View {
    let title: String
    let chinese: Bool
    var cancelIdentifier = "tool.cancel"
    var cancel: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(title).font(.caption).foregroundStyle(.secondary)
            if let cancel {
                Button(chinese ? "取消任务" : "Cancel task", action: cancel)
                    .keyboardShortcut(".", modifiers: .command)
                    .accessibilityIdentifier(cancelIdentifier)
            }
        }
    }
}

extension View {
    /// Only the current primary action claims Return. A focused text field
    /// still receives its native commit event before the default button.
    @ViewBuilder func toolPrimaryAction(when isPrimary: Bool = true) -> some View {
        if isPrimary {
            buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        } else {
            buttonStyle(.bordered)
        }
    }
}
