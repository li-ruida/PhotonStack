import PhotonStackAppCore
import SwiftUI

/// Callers supply already-localized provenance; this component never infers
/// whether rendered pixels represent linear samples or display-domain values.
struct CanvasHUDInfo: Equatable {
    var fileName: String
    var dimensions: String
    var source: String
    var domain: String
    var fitsReview: DeepSkyReviewPreviewStore.Key?
}

@MainActor
final class CanvasHUDActivity: ObservableObject {
    @Published private(set) var idle = false
    private let idleDelay: Duration
    private var deadline = ContinuousClock.now
    private var idleTask: Task<Void, Never>?

    init(idleDelay: Duration = .seconds(2)) {
        self.idleDelay = idleDelay
    }

    func wake() {
        deadline = .now + idleDelay
        if idle { idle = false }
        guard idleTask == nil else { return }
        // Pointer events only move the deadline. One sleeper checks it until
        // movement stops, then publishes a single change to the HUD.
        idleTask = Task { [weak self] in
            while let next = self?.deadline {
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if self.deadline <= .now {
                    self.idleTask = nil
                    self.idle = true
                    return
                }
            }
        }
    }

    func stop() {
        idleTask?.cancel()
        idleTask = nil
    }
}

/// Wrap the existing preview so pointer observation does not place an invisible
/// hit-testing view over its pan, pinch and double-click gestures.
struct CanvasHUD<Content: View, Overlays: View>: View {
    let info: CanvasHUDInfo
    let chinese: Bool
    let zoomPercent: Double
    let isFitting: Bool
    var isActualSize = false
    @Binding var isComparing: Bool
    @Binding var background: PhotonStackCanvasBackground
    let onFit: () -> Void
    let onActualSize: () -> Void
    let onZoomOut: () -> Void
    let onZoomIn: () -> Void
    var canCompare = true
    var compareUnavailableReason: String? = nil
    private let comparisonTitle: String?
    private let sourceMenu: AnyView?
    private let onCompareResults: (() -> Void)?
    private let provenanceIdentifier: String?
    private let pixelReadout: AnyView?
    private let loadingLabel: String?
    private let progress: Double?
    private let overlays: Overlays
    private let content: Content
    @StateObject private var activity = CanvasHUDActivity()
    private enum Control: Hashable { case fit, actualSize, zoomOut, zoomIn, compare, source, overlays, background }
    @FocusState private var focusedControl: Control?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    init(info: CanvasHUDInfo, chinese: Bool, zoomPercent: Double, isFitting: Bool, isActualSize: Bool = false,
         isComparing: Binding<Bool>, background: Binding<PhotonStackCanvasBackground>,
         onFit: @escaping () -> Void, onActualSize: @escaping () -> Void,
         onZoomOut: @escaping () -> Void, onZoomIn: @escaping () -> Void,
         canCompare: Bool = true, compareUnavailableReason: String? = nil,
         comparisonTitle: String? = nil, sourceMenu: AnyView? = nil, onCompareResults: (() -> Void)? = nil,
         provenanceIdentifier: String? = nil, pixelReadout: AnyView? = nil,
         loadingLabel: String? = nil, progress: Double? = nil,
         @ViewBuilder overlays: () -> Overlays, @ViewBuilder content: () -> Content) {
        self.info = info
        self.chinese = chinese
        self.zoomPercent = zoomPercent
        self.isFitting = isFitting
        self.isActualSize = isActualSize
        _isComparing = isComparing
        _background = background
        self.onFit = onFit
        self.onActualSize = onActualSize
        self.onZoomOut = onZoomOut
        self.onZoomIn = onZoomIn
        self.canCompare = canCompare
        self.compareUnavailableReason = compareUnavailableReason
        self.comparisonTitle = comparisonTitle
        self.sourceMenu = sourceMenu
        self.onCompareResults = onCompareResults
        self.provenanceIdentifier = provenanceIdentifier
        self.pixelReadout = pixelReadout
        self.loadingLabel = loadingLabel
        self.progress = progress
        self.overlays = overlays()
        self.content = content()
    }

    private var opacity: Double {
        // Accessibility preferences keep the surface legible at all times.
        activity.idle && focusedControl == nil && !reduceTransparency && contrast != .increased ? 0.4 : 1
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(PhotonStackTheme.canvasColor(for: background))
            .overlay(alignment: .topLeading) {
                HStack(alignment: .top, spacing: 12) {
                    information.opacity(opacity)
                    Spacer(minLength: 0)
                    if let loadingLabel {
                        HStack(spacing: 6) {
                            ProgressView(value: progress).progressViewStyle(.circular).controlSize(.small)
                            Text(loadingLabel).lineLimit(1).truncationMode(.tail)
                        }
                        .font(PhotonStackTheme.Typography.secondary)
                        .padding(8).photonStackHUDSurface()
                        .frame(maxWidth: 220)
                        .accessibilityIdentifier("workspace.canvas-progress")
                    }
                }
                .padding(PhotonStackTheme.Spacing.medium)
                .allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                VStack(spacing: 6) {
                    if let pixelReadout { pixelReadout }
                    controls
                }
                    .padding(PhotonStackTheme.Spacing.medium)
                    .opacity(opacity)
            }
            .onContinuousHover { phase in
                if case .active = phase { wake() }
            }
            .onAppear { wake() }
            .onDisappear { activity.stop() }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: activity.idle)
            .onChange(of: focusedControl) { _, focused in if focused != nil { wake() } }
            .onChange(of: isComparing) { _, _ in wake() }
            .onChange(of: background) { _, _ in wake() }
    }

    private var information: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(info.fileName)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
                .accessibilityIdentifier("workspace.current-image")
            HStack(spacing: 4) {
                Text([info.dimensions, info.source, info.domain].filter { !$0.isEmpty }.joined(separator: " · "))
                    .lineLimit(1).truncationMode(.middle).monospacedDigit()
                    .accessibilityIdentifier(provenanceIdentifier ?? "workspace.canvas-provenance")
            }
        }
        .font(PhotonStackTheme.Typography.secondary)
        .foregroundStyle(PhotonStackTheme.textPrimary)
        .padding(.horizontal, PhotonStackTheme.Spacing.medium)
        .padding(.vertical, PhotonStackTheme.Spacing.small)
        .background(PhotonStackTheme.raised.opacity(reduceTransparency ? 1 : 0.96), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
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
                .foregroundStyle(isFitting ? PhotonStackTheme.accent : PhotonStackTheme.textPrimary)
                .help(chinese ? "适应窗口（⌘0 / Z）" : "Fit to window (⌘0 / Z)")
                .accessibilityLabel(chinese ? "适应窗口" : "Fit to window")
                .accessibilityAddTraits(isFitting ? .isSelected : [])
            Button("1:1") { wake(); onActualSize() }
                .frame(minWidth: 22, minHeight: 22)
                .focused($focusedControl, equals: .actualSize)
                .foregroundStyle(isActualSize ? PhotonStackTheme.accent : PhotonStackTheme.textPrimary)
                .help(chinese ? "实际像素（⌘1 / Z）" : "Actual pixels (⌘1 / Z)")
                .accessibilityLabel(chinese ? "实际像素，一比一" : "Actual pixels, one to one")
                .accessibilityAddTraits(isActualSize ? .isSelected : [])
            separator
            Button { wake(); onZoomOut() } label: {
                Image(systemName: "minus").frame(width: 22, height: 22)
            }
            .focused($focusedControl, equals: .zoomOut)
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
            .help(chinese ? "放大（⌘+）" : "Zoom in (⌘+)")
            .accessibilityLabel(chinese ? "放大" : "Zoom in")
        }
    }

    private var secondaryControls: some View {
        Group {
            if let sourceMenu {
                Menu(chinese ? "来源" : "Source") { sourceMenu }
                    .tint(PhotonStackTheme.textPrimary)
                    .menuStyle(.borderlessButton).fixedSize().frame(minHeight: 22)
                    .focused($focusedControl, equals: .source)
                    .accessibilityLabel(chinese ? "显示来源" : "Preview source")
            }
            Menu(chinese ? "对比" : "Compare") {
                Toggle(comparisonTitle.map { (chinese ? "对照 · " : "Compare · ") + $0 }
                       ?? (chinese ? "查看调整前" : "Show before"), isOn: $isComparing)
                    .disabled(!canCompare)
                if let onCompareResults {
                    Divider()
                    Button(chinese ? "成片对比…" : "Compare results…", action: onCompareResults)
                        .accessibilityIdentifier("result-comparison.open")
                }
            }
                .tint(PhotonStackTheme.textPrimary)
                .menuStyle(.borderlessButton).fixedSize()
                .frame(minHeight: 22)
                .focused($focusedControl, equals: .compare)
                .help(comparisonHelp)
                .accessibilityLabel(chinese ? "前后对比" : "Before and after comparison")
            Menu(chinese ? "叠加" : "Overlays") { overlays }
                .tint(PhotonStackTheme.textPrimary)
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
            .tint(PhotonStackTheme.textPrimary)
            .menuStyle(.borderlessButton)
            .fixedSize()
            .frame(minHeight: 22)
            .focused($focusedControl, equals: .background)
            .help(chinese ? "画布背景" : "Canvas background")
            .accessibilityLabel(chinese ? "画布背景" : "Canvas background")
            .accessibilityIdentifier("workspace.canvas-background")
        }
    }

    private var comparisonHelp: String {
        if let comparisonTitle {
            return chinese ? "按住 \\ 临时查看「\(comparisonTitle)」。导出沿用「来源」中的设置。"
                : "Hold \\ to inspect \(comparisonTitle). Export keeps the setting in Source."
        }
        if canCompare { return chinese ? "前后对比（按住 \\）" : "Before and after (hold \\)" }
        return compareUnavailableReason ?? (chinese ? "请先生成可比较的预览" : "Generate a preview before comparing")
    }

    private var separator: some View {
        Rectangle().fill(PhotonStackTheme.hairline).frame(width: 1, height: 14).padding(.horizontal, 2)
            .accessibilityHidden(true)
    }

    private func wake() {
        activity.wake()
    }
}

private struct CanvasHUDPreview: View {
    let chinese: Bool
    @State private var zoom = 48.0
    @State private var fit = true
    @State private var comparing = false
    @State private var background: PhotonStackCanvasBackground = .nearBlack
    @State private var showStars = false
    var body: some View {
        CanvasHUD(info: CanvasHUDInfo(fileName: "M31_Light_0042.fit", dimensions: "6248 × 4176",
                                      source: chinese ? "预览" : "Preview", domain: chinese ? "显示域" : "Display domain"),
                  chinese: chinese, zoomPercent: zoom, isFitting: fit, isActualSize: !fit && zoom == 100,
                  isComparing: $comparing, background: $background,
                  onFit: { fit = true; zoom = 48 }, onActualSize: { fit = false; zoom = 100 },
                  onZoomOut: { fit = false; zoom = max(5, zoom / 1.25) },
                  onZoomIn: { fit = false; zoom = min(800, zoom * 1.25) }) {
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
