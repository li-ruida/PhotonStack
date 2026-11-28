import PhotonStackAppCore
import SwiftUI

/// Callers supply already-localized provenance; this component never infers
/// whether rendered pixels represent linear samples or display-domain values.
struct CanvasHUDInfo {
    var fileName: String
    var dimensions: String
    var source: String
    var domain: String
}

/// Wrap the existing preview so pointer observation does not place an invisible
/// hit-testing view over its pan, pinch and double-click gestures.
struct CanvasHUD<Content: View, Overlays: View>: View {
    let info: CanvasHUDInfo
    let chinese: Bool
    let zoomPercent: Double
    var isActualSize = false
    @Binding var isComparing: Bool
    @Binding var background: PhotonStackCanvasBackground
    let onFit: () -> Void
    let onActualSize: () -> Void
    let onZoomOut: () -> Void
    let onZoomIn: () -> Void
    var canCompare = true
    var compareUnavailableReason: String? = nil
    private let overlays: Overlays
    private let content: Content
    @State private var idle = false
    @State private var activity = 0
    private enum Control: Hashable { case fit, actualSize, zoomOut, zoomIn, compare, overlays, background }
    @FocusState private var focusedControl: Control?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(info: CanvasHUDInfo, chinese: Bool, zoomPercent: Double, isActualSize: Bool = false,
         isComparing: Binding<Bool>, background: Binding<PhotonStackCanvasBackground>,
         onFit: @escaping () -> Void, onActualSize: @escaping () -> Void,
         onZoomOut: @escaping () -> Void, onZoomIn: @escaping () -> Void,
         canCompare: Bool = true, compareUnavailableReason: String? = nil,
         @ViewBuilder overlays: () -> Overlays, @ViewBuilder content: () -> Content) {
        self.info = info
        self.chinese = chinese
        self.zoomPercent = zoomPercent
        self.isActualSize = isActualSize
        _isComparing = isComparing
        _background = background
        self.onFit = onFit
        self.onActualSize = onActualSize
        self.onZoomOut = onZoomOut
        self.onZoomIn = onZoomIn
        self.canCompare = canCompare
        self.compareUnavailableReason = compareUnavailableReason
        self.overlays = overlays()
        self.content = content()
    }

    private var opacity: Double {
        // Accessibility preferences keep the surface legible at all times.
        idle && focusedControl == nil && !reduceTransparency ? 0.4 : 1
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(PhotonStackTheme.canvasColor(for: background))
            .overlay(alignment: .topLeading) {
                information.padding(PhotonStackTheme.Spacing.medium)
                    .opacity(opacity)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                controls
                    .padding(PhotonStackTheme.Spacing.medium)
                    .opacity(opacity)
            }
            .onContinuousHover { phase in
                if case .active = phase { wake() }
            }
            .task(id: activity) {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard !Task.isCancelled else { return }
                idle = true
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: idle)
            .onChange(of: focusedControl) { _, focused in if focused != nil { wake() } }
            .onChange(of: isComparing) { _, _ in wake() }
            .onChange(of: background) { _, _ in wake() }
    }

    private var information: some View {
        HStack(spacing: PhotonStackTheme.Spacing.xs) {
            Text(info.fileName)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            ForEach([info.dimensions, info.source, info.domain].filter { !$0.isEmpty }, id: \.self) { item in
                Text("·").accessibilityHidden(true)
                Text(item).fixedSize().monospacedDigit()
            }
        }
        .font(PhotonStackTheme.Typography.secondary)
        .foregroundStyle(PhotonStackTheme.textPrimary)
        .padding(.horizontal, PhotonStackTheme.Spacing.medium)
        .padding(.vertical, PhotonStackTheme.Spacing.small)
        .background(PhotonStackTheme.raised.opacity(reduceTransparency ? 1 : 0.96), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(chinese ? "画布信息" : "Canvas information")
        .accessibilityValue([info.fileName, info.dimensions, info.source, info.domain].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: PhotonStackTheme.Spacing.xs) {
                zoomControls
                separator
                secondaryControls
            }
            VStack(spacing: PhotonStackTheme.Spacing.xs) {
                HStack(spacing: PhotonStackTheme.Spacing.xs) { zoomControls }
                HStack(spacing: PhotonStackTheme.Spacing.xs) { secondaryControls }
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .font(PhotonStackTheme.Typography.secondary)
        .foregroundStyle(PhotonStackTheme.textPrimary)
        .padding(PhotonStackTheme.Spacing.xs)
        .photonStackHUDSurface()
        .overlay {
            RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.hud)
                .strokeBorder(PhotonStackTheme.hairline, lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .onHover { entered in if entered { wake() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(chinese ? "画布控制" : "Canvas controls")
    }

    private var zoomControls: some View {
        Group {
            Button(chinese ? "适应" : "Fit") { wake(); onFit() }
                .frame(minWidth: 22, minHeight: 22)
                .focused($focusedControl, equals: .fit)
                .keyboardShortcut("0", modifiers: .command)
                .help(chinese ? "适应窗口（⌘0 / Z）" : "Fit to window (⌘0 / Z)")
                .accessibilityLabel(chinese ? "适应窗口" : "Fit to window")
            Button("1:1") { wake(); onActualSize() }
                .frame(minWidth: 22, minHeight: 22)
                .focused($focusedControl, equals: .actualSize)
                .foregroundStyle(isActualSize ? PhotonStackTheme.accent : PhotonStackTheme.textPrimary)
                .keyboardShortcut("1", modifiers: .command)
                .help(chinese ? "实际像素（⌘1 / Z）" : "Actual pixels (⌘1 / Z)")
                .accessibilityLabel(chinese ? "实际像素，一比一" : "Actual pixels, one to one")
                .accessibilityAddTraits(isActualSize ? .isSelected : [])
            separator
            Button { wake(); onZoomOut() } label: {
                Image(systemName: "minus").frame(width: 22, height: 22)
            }
            .focused($focusedControl, equals: .zoomOut)
            .keyboardShortcut("-", modifiers: .command)
            .help(chinese ? "缩小（⌘−）" : "Zoom out (⌘−)")
            .accessibilityLabel(chinese ? "缩小" : "Zoom out")
            Text(zoomPercent.isFinite ? zoomPercent.formatted(.number.precision(.fractionLength(0))) + "%" : "—")
                .monospacedDigit()
                .frame(minWidth: 44, alignment: .trailing)
                .accessibilityLabel(chinese ? "缩放" : "Zoom")
                .accessibilityValue(zoomPercent.isFinite ? zoomPercent.formatted(.number.precision(.fractionLength(0))) + "%" : "—")
            Button { wake(); onZoomIn() } label: {
                Image(systemName: "plus").frame(width: 22, height: 22)
            }
            .focused($focusedControl, equals: .zoomIn)
            .keyboardShortcut("+", modifiers: .command)
            .help(chinese ? "放大（⌘+）" : "Zoom in (⌘+)")
            .accessibilityLabel(chinese ? "放大" : "Zoom in")
        }
    }

    private var secondaryControls: some View {
        Group {
            Toggle(chinese ? "对比" : "Compare", isOn: $isComparing)
                .toggleStyle(.button)
                .frame(minHeight: 22)
                .focused($focusedControl, equals: .compare)
                .disabled(!canCompare)
                .help(canCompare ? (chinese ? "前后对比（按住 \\）" : "Before and after (hold \\)")
                      : compareUnavailableReason ?? (chinese ? "请先生成可比较的预览" : "Generate a preview before comparing"))
                .accessibilityLabel(chinese ? "前后对比" : "Before and after comparison")
            Menu(chinese ? "叠加" : "Overlays") { overlays }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .frame(minHeight: 22)
                .focused($focusedControl, equals: .overlays)
                .help(chinese ? "显示叠加" : "Display overlays")
                .accessibilityLabel(chinese ? "显示叠加" : "Display overlays")
            Menu(chinese ? "背景" : "Background") {
                Picker(chinese ? "画布背景" : "Canvas background", selection: $background) {
                    Text(chinese ? "近黑" : "Near black").tag(PhotonStackCanvasBackground.nearBlack)
                    Text(chinese ? "深灰" : "Dark gray").tag(PhotonStackCanvasBackground.darkGray)
                    Text(chinese ? "中灰" : "Middle gray").tag(PhotonStackCanvasBackground.middleGray)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .frame(minHeight: 22)
            .focused($focusedControl, equals: .background)
            .help(chinese ? "画布背景" : "Canvas background")
            .accessibilityLabel(chinese ? "画布背景" : "Canvas background")
        }
    }

    private var separator: some View {
        Rectangle().fill(PhotonStackTheme.hairline).frame(width: 1, height: 14).padding(.horizontal, 2)
            .accessibilityHidden(true)
    }

    private func wake() {
        idle = false
        activity &+= 1
    }
}

private struct CanvasHUDPreview: View {
    let chinese: Bool
    @State private var zoom = 48.0
    @State private var comparing = false
    @State private var background: PhotonStackCanvasBackground = .nearBlack
    @State private var showStars = false
    var body: some View {
        CanvasHUD(info: CanvasHUDInfo(fileName: "M31_Light_0042.fit", dimensions: "6248 × 4176",
                                      source: chinese ? "预览" : "Preview", domain: chinese ? "显示域" : "Display domain"),
                  chinese: chinese, zoomPercent: zoom, isActualSize: zoom == 100,
                  isComparing: $comparing, background: $background,
                  onFit: { zoom = 48 }, onActualSize: { zoom = 100 },
                  onZoomOut: { zoom = max(5, zoom / 1.25) }, onZoomIn: { zoom = min(800, zoom * 1.25) }) {
            Toggle(chinese ? "星点" : "Stars", isOn: $showStars)
        } content: {
            Rectangle().fill(PhotonStackTheme.scopeWell)
                .overlay {
                    Image(systemName: "sparkles")
                        .font(.largeTitle)
                        .foregroundStyle(PhotonStackTheme.canvasTextSecondary)
                }
                .padding(64)
        }
        .frame(width: 680, height: 420)
    }
}

#Preview("Canvas HUD · English · Dark") { CanvasHUDPreview(chinese: false).preferredColorScheme(.dark) }
#Preview("Canvas HUD · English · Light") { CanvasHUDPreview(chinese: false).preferredColorScheme(.light) }
#Preview("画布 HUD · 中文 · 暗房") { CanvasHUDPreview(chinese: true).preferredColorScheme(.dark) }
#Preview("画布 HUD · 中文 · 浅色") { CanvasHUDPreview(chinese: true).preferredColorScheme(.light) }
