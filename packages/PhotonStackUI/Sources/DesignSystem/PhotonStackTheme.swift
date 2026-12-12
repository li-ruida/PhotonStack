import PhotonStackAppCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Shared display chrome only. These colors never enter an image or its recipe.
public enum PhotonStackTheme {
    public enum Spacing {
        public static let xxs: CGFloat = 2
        public static let xs: CGFloat = 4
        public static let small: CGFloat = 8
        public static let medium: CGFloat = 12
        public static let large: CGFloat = 16
        public static let xl: CGFloat = 24
        public static let card: CGFloat = 12
        public static let sheet: CGFloat = 20
        public static let inspector: CGFloat = 12
    }
    public enum Radius {
        public static let tile: CGFloat = 4
        public static let control: CGFloat = 6
        public static let card: CGFloat = 8
        public static let hud: CGFloat = 10
    }
    public enum Typography {
        public static let body: Font = .body
        public static let secondary: Font = .caption
        public static let sheetTitle: Font = .title3.weight(.semibold)
        public static let welcomeTitle: Font = .title2.weight(.semibold)
        public static func sectionTitle(chinese: Bool) -> Font {
            (chinese ? Font.callout : .caption).weight(.semibold)
        }
    }

    public static var canvas: Color { color(0x0E0E10, 0x1A1A1D) }
    public static var canvasMatte: Color { color(0x2A2A2E, 0x2A2A2E) }
    public static var chrome: Color { color(0x161618, 0xECECEE) }
    public static var card: Color { color(0x1F1F23, 0xFFFFFF) }
    public static var raised: Color { color(0x2A2A2F, 0xFFFFFF) }
    public static var scopeWell: Color { color(0x121215, 0x1A1A1D) }
    public static var hairline: Color { color(0xFFFFFF, 0x000000, darkAlpha: 0.08, lightAlpha: 0.10, contrastAlpha: 0.16) }
    public static var highContrastHairline: Color { color(0xFFFFFF, 0x000000, darkAlpha: 0.16, lightAlpha: 0.16) }
    public static var textPrimary: Color { label(dark: 0xECECEF, level: 0) }
    public static var textSecondary: Color { label(dark: 0x9A9AA1, level: 1, highContrast: 0xC0C0C6) }
    public static var textTertiary: Color { label(dark: 0x64646B, level: 2, highContrast: 0x9A9AA1) }
    /// Canvas text remains light even when the surrounding window is light.
    public static var canvasText: Color { color(0xECECEF, 0xECECEF) }
    public static var canvasTextPrimary: Color { canvasText }
    public static var canvasTextSecondary: Color { color(0x9A9AA1, 0x9A9AA1, highContrastDark: 0xC0C0C6) }
    public static var accent: Color { color(0x4E8FF2, 0x2F6FE0) }
    public static var accentSubtle: Color { color(0x4E8FF2, 0x2F6FE0, darkAlpha: 0.16, lightAlpha: 0.12) }
    public static var success: Color { color(0x3EBD7B, 0x187A47) }
    public static var warning: Color { color(0xE59A3C, 0x9A590D) }
    public static var error: Color { color(0xE6564E, 0xB82B26) }
    public static var overlayStar: Color { color(0x5CE1B8, 0x5CE1B8, darkAlpha: 0.75, lightAlpha: 0.75) }
    public static var clipShadow: Color { color(0x4A88F5, 0x4A88F5) }
    public static var clipHighlight: Color { color(0xFF4D4D, 0xFF4D4D) }
    public static var channelRed: Color { color(0xCB7979, 0xAD5454) }
    public static var channelGreen: Color { color(0x80B48C, 0x4F815B) }
    public static var channelBlue: Color { color(0x7D9EC8, 0x4E719F) }
    public static var histogramFill: Color { color(0xFFFFFF, 0xFFFFFF, darkAlpha: 0.22, lightAlpha: 0.22) }
    public static var histogramStroke: Color { color(0xFFFFFF, 0xFFFFFF, darkAlpha: 0.55, lightAlpha: 0.55) }
    public static var hover: Color { color(0xFFFFFF, 0x000000, darkAlpha: 0.04, lightAlpha: 0.04) }
    public static var pressed: Color { color(0xFFFFFF, 0x000000, darkAlpha: 0.08, lightAlpha: 0.08) }
    public static var disabled: Color { textTertiary }
    public static var focusRing: Color {
        #if os(macOS)
        Color(nsColor: .keyboardFocusIndicatorColor)
        #else
        accent
        #endif
    }

    public static func canvasColor(for background: PhotonStackCanvasBackground) -> Color {
        switch background {
        case .nearBlack: canvas
        case .darkGray: color(0x262628, 0x262628)
        case .middleGray: color(0x59595C, 0x59595C)
        }
    }
    public static func canvasSecondaryColor(for background: PhotonStackCanvasBackground) -> Color {
        background == .middleGray ? canvasTextPrimary : canvasTextSecondary
    }

    #if os(macOS)
    public static func canvasNSColor(for background: PhotonStackCanvasBackground) -> NSColor {
        switch background {
        case .nearBlack: dynamic(0x0E0E10, 0x1A1A1D)
        case .darkGray: srgb(0x262628)
        case .middleGray: srgb(0x59595C)
        }
    }
    public static var nsSuccess: NSColor { dynamic(0x3EBD7B, 0x187A47) }
    public static var nsWarning: NSColor { dynamic(0xE59A3C, 0x9A590D) }
    public static var nsCanvasMatte: NSColor { srgb(0x2A2A2E) }
    public static var nsOverlayStar: NSColor { srgb(0x5CE1B8, alpha: 0.75) }

    private static func srgb(_ hex: UInt32, alpha: Double = 1) -> NSColor {
        NSColor(srgbRed: Double((hex >> 16) & 255) / 255,
                green: Double((hex >> 8) & 255) / 255,
                blue: Double(hex & 255) / 255, alpha: alpha)
    }
    private static func dynamic(_ dark: UInt32, _ light: UInt32,
                                darkAlpha: Double = 1, lightAlpha: Double = 1,
                                contrastAlpha: Double? = nil, highContrastDark: UInt32? = nil) -> NSColor {
        NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua])
            let darkMode = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let highContrast = match == .accessibilityHighContrastDarkAqua || match == .accessibilityHighContrastAqua
            let hex = darkMode ? (highContrast ? highContrastDark ?? dark : dark) : light
            return srgb(hex, alpha: highContrast ? contrastAlpha ?? (darkMode ? darkAlpha : lightAlpha) : (darkMode ? darkAlpha : lightAlpha))
        }
    }
    #endif

    private static func color(_ dark: UInt32, _ light: UInt32,
                              darkAlpha: Double = 1, lightAlpha: Double = 1,
                              contrastAlpha: Double? = nil, highContrastDark: UInt32? = nil) -> Color {
        #if os(macOS)
        Color(nsColor: dynamic(dark, light, darkAlpha: darkAlpha, lightAlpha: lightAlpha,
                               contrastAlpha: contrastAlpha, highContrastDark: highContrastDark))
        #else
        Color(.sRGB, red: Double((dark >> 16) & 255) / 255, green: Double((dark >> 8) & 255) / 255,
              blue: Double(dark & 255) / 255, opacity: darkAlpha)
        #endif
    }
    private static func label(dark: UInt32, level: Int, highContrast: UInt32? = nil) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua])
            if match == .darkAqua || match == .accessibilityHighContrastDarkAqua {
                return srgb(match == .accessibilityHighContrastDarkAqua ? highContrast ?? dark : dark)
            }
            return level == 0 ? .labelColor : (level == 1 ? .secondaryLabelColor : .tertiaryLabelColor)
        })
        #else
        color(dark, dark)
        #endif
    }
}

private struct CanvasBackgroundKey: EnvironmentKey {
    static let defaultValue: PhotonStackCanvasBackground = .nearBlack
}
public extension EnvironmentValues {
    var canvasBackground: PhotonStackCanvasBackground {
        get { self[CanvasBackgroundKey.self] }
        set { self[CanvasBackgroundKey.self] = newValue }
    }
}

public extension PhotonStackAppearance {
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .darkroom: .dark
        case .system: nil
        case .light: .light
        }
    }
}

public struct PhotonStackGroupBoxStyle: GroupBoxStyle {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorSchemeContrast) private var contrast
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: PhotonStackTheme.Spacing.small) {
            configuration.label
                .font(.callout.weight(.semibold))
                .foregroundStyle(contrast == .increased ? PhotonStackTheme.textPrimary : PhotonStackTheme.textSecondary)
            configuration.content
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(PhotonStackTheme.Spacing.card)
        .background(PhotonStackTheme.card, in: RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.card))
        .overlay {
            RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.card)
                .strokeBorder(contrast == .increased ? PhotonStackTheme.highContrastHairline : PhotonStackTheme.hairline,
                              lineWidth: displayScale >= 2 ? 0.5 : 1)
        }
    }
}

private struct PhotonStackThemeModifier: ViewModifier {
    let appearance: PhotonStackAppearance
    let canvasBackground: PhotonStackCanvasBackground
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .preferredColorScheme(appearance.preferredColorScheme)
            .environment(\.canvasBackground, canvasBackground)
            .tint(PhotonStackTheme.accent)
            .monospacedDigit()
            .foregroundStyle(PhotonStackTheme.textPrimary)
            .background(PhotonStackTheme.chrome)
            .groupBoxStyle(PhotonStackGroupBoxStyle())
            .transaction { if reduceMotion { $0.animation = nil } }
    }
}
private struct PhotonStackCanvasModifier: ViewModifier {
    @Environment(\.canvasBackground) private var background
    func body(content: Content) -> some View {
        content.background(PhotonStackTheme.canvasColor(for: background))
            .overlay { Rectangle().strokeBorder(PhotonStackTheme.canvasMatte, lineWidth: 1).allowsHitTesting(false) }
    }
}
private struct PhotonStackHUDSurfaceModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: PhotonStackTheme.Radius.hud)
                .fill(PhotonStackTheme.raised.opacity(reduceTransparency ? 1 : 0.96))
        }
    }
}
public extension View {
    func photonStackTheme(appearance: PhotonStackAppearance, canvasBackground: PhotonStackCanvasBackground) -> some View {
        modifier(PhotonStackThemeModifier(appearance: appearance, canvasBackground: canvasBackground))
    }
    func photonStackCanvas() -> some View { modifier(PhotonStackCanvasModifier()) }
    func photonStackMatte() -> some View {
        overlay { Rectangle().strokeBorder(PhotonStackTheme.canvasMatte, lineWidth: 1).allowsHitTesting(false) }
    }
    func photonStackChrome() -> some View { background(PhotonStackTheme.chrome) }
    func photonStackHUDSurface() -> some View { modifier(PhotonStackHUDSurfaceModifier()) }
}

private struct PhotonStackThemePreview: View {
    let chinese: Bool
    let appearance: PhotonStackAppearance
    @State private var amount = 0.35
    var body: some View {
        VStack(alignment: .leading, spacing: PhotonStackTheme.Spacing.medium) {
            Text(chinese ? "暗房主题" : "Darkroom theme").font(PhotonStackTheme.Typography.sheetTitle)
            HStack(spacing: 4) {
                ForEach(0..<6) { index in
                    [PhotonStackTheme.canvas, PhotonStackTheme.chrome, PhotonStackTheme.card,
                     PhotonStackTheme.raised, PhotonStackTheme.accent, PhotonStackTheme.success][index]
                        .frame(height: 28)
                }
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(chinese ? "强度" : "Amount")
                        Spacer()
                        Text(amount, format: .percent.precision(.fractionLength(0)))
                    }
                    Slider(value: $amount, in: 0...1)
                    Text(chinese ? "图像与科学数据保持独立" : "Display settings are separate from science data")
                        .font(PhotonStackTheme.Typography.secondary)
                        .foregroundStyle(PhotonStackTheme.textSecondary)
                }
            } label: {
                Label(chinese ? "显示" : "Display", systemImage: "slider.horizontal.3")
            }
            Text(chinese ? "图像预览" : "Image preview")
                .foregroundStyle(PhotonStackTheme.canvasTextPrimary)
                .frame(maxWidth: .infinity, minHeight: 100)
                .photonStackCanvas()
        }
        .padding(PhotonStackTheme.Spacing.sheet)
        .frame(width: 360)
        .photonStackTheme(appearance: appearance, canvasBackground: .nearBlack)
    }
}

#Preview("Theme · English · Dark") { PhotonStackThemePreview(chinese: false, appearance: .darkroom) }
#Preview("Theme · English · Light") { PhotonStackThemePreview(chinese: false, appearance: .light) }
#Preview("主题 · 中文 · 暗房") { PhotonStackThemePreview(chinese: true, appearance: .darkroom) }
#Preview("主题 · 中文 · 浅色") { PhotonStackThemePreview(chinese: true, appearance: .light) }
