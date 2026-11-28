import SwiftUI
#if os(macOS)
import AppKit
#endif

/// A compact parameter control. The binding remains the source of truth; a
/// noncontinuous drag is committed only when the pointer is released.
struct ParameterRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var continuous = false
    var resetValue: Double? = nil
    var resetLabel = "Reset"
    var fractionLength: ClosedRange<Int> = 2...2

    @State private var drag: ParameterRowDrag?
    @State private var hovering = false
    @FocusState private var editingNumber: Bool
    @FocusState private var trackFocused: Bool
    @FocusState private var resetFocused: Bool
    @Environment(\.layoutDirection) private var direction
    @Environment(\.isEnabled) private var isEnabled

    private var displayedValue: Double { drag?.value ?? value }
    private var isModified: Bool { resetValue.map { displayedValue != $0 } ?? false }
    private var showsReset: Bool { isModified && (hovering || editingNumber || trackFocused || resetFocused) }
    private var chinese: Bool { resetLabel == "重置" }
    private var interactionHelp: String {
        chinese ? "双击标签或旋钮重置；⌥ 拖动精调；↑ / ↓ 调整，⇧↑ / ⇧↓ 大步调整。"
            : "Double-click the label or thumb to reset. ⌥-drag for fine adjustment; ↑ / ↓ to adjust, ⇧↑ / ⇧↓ for larger steps."
    }

    var body: some View {
        // The 22 pt track hit area extends above its 2 pt rail. The header stays
        // above that area so the number field and reset button keep their focus.
        VStack(spacing: -8) {
            HStack(alignment: .center, spacing: 4) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(isEnabled ? PhotonStackTheme.textPrimary : PhotonStackTheme.disabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    Circle().fill(PhotonStackTheme.accent)
                        .frame(width: 4, height: 4)
                        .opacity(isModified ? 1 : 0)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture(count: 2, perform: reset)
                .help(interactionHelp)

                if resetValue != nil {
                    Button(action: reset) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.caption)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(PhotonStackTheme.textSecondary)
                    .focused($resetFocused)
                    .disabled(!isModified)
                    .opacity(showsReset ? 1 : 0)
                    .accessibilityLabel("\(resetLabel) \(title)")
                    .accessibilityHidden(!isModified)
                    .help("\(resetLabel) \(title)")
                }

                TextField(title, value: Binding(
                    get: { displayedValue },
                    set: { candidate in
                        if let next = ParameterRowValue.validated(candidate, in: range) { value = next }
                    }
                ), format: .number.precision(.fractionLength(fractionLength)))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(.caption.monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .focused($editingNumber)
                    .padding(.horizontal, 4)
                    .frame(width: 64, height: 22)
                    .background(alignment: .bottom) {
                        Rectangle().fill(editingNumber ? PhotonStackTheme.focusRing : PhotonStackTheme.hairline)
                            .frame(height: 1)
                    }
                    .accessibilityLabel(title)
            }
            .zIndex(1)
            track
                .disabled(range.lowerBound == range.upperBound)
        }
        .onHover { hovering = $0 }
    }

    private var track: some View {
        GeometryReader { geometry in
            let radius: CGFloat = 6
            let length = max(1, geometry.size.width - 2 * radius)
            let midY = geometry.size.height / 2
            let span = range.upperBound - range.lowerBound
            let position: (Double) -> CGFloat = { setting in
                let fraction = span > 0 ? min(1, max(0, (setting - range.lowerBound) / span)) : 0
                return radius + (direction == .rightToLeft ? 1 - fraction : fraction) * length
            }
            let fraction: (CGFloat) -> Double = { x in
                let result = Double((x - radius) / length)
                return direction == .rightToLeft ? 1 - result : result
            }
            let thumb = position(displayedValue)
            let origin = position(resetValue ?? range.lowerBound)

            ZStack {
                Capsule().fill(PhotonStackTheme.textTertiary.opacity(0.5))
                    .frame(width: length, height: 2)
                Capsule().fill(PhotonStackTheme.accent)
                    .frame(width: abs(thumb - origin), height: 2)
                    .position(x: (origin + thumb) / 2, y: midY)
                if let resetValue, range.lowerBound < resetValue, resetValue < range.upperBound {
                    Rectangle().fill(PhotonStackTheme.textSecondary)
                        .frame(width: 1, height: 6)
                        .position(x: origin, y: midY)
                }
                Circle().fill(PhotonStackTheme.textPrimary)
                    .frame(width: 12, height: 12)
                    .position(x: thumb, y: midY)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { gesture in
                    guard isEnabled else { return }
                    trackFocused = true
                    let fine = fineAdjustmentRequested
                    var next = drag ?? ParameterRowDrag(value: value, startFraction: fraction(gesture.startLocation.x),
                                                        range: range, fine: fine)
                    next.update(fraction: fraction(gesture.location.x), fine: fine)
                    drag = next
                    if continuous && value != next.value { value = next.value }
                }
                .onEnded { gesture in
                    // A simultaneous double-click reset clears the draft. Never
                    // let a late drag-ended callback overwrite that reset.
                    guard isEnabled, var final = drag else { drag = nil; return }
                    final.update(fraction: fraction(gesture.location.x), fine: fineAdjustmentRequested)
                    if value != final.value { value = final.value }
                    drag = nil
                })
            .simultaneousGesture(SpatialTapGesture(count: 2).onEnded { gesture in
                if abs(gesture.location.x - thumb) <= 11 { reset() }
            })
        }
        .frame(height: 22)
        .focusable()
        .focused($trackFocused)
        .focusEffectDisabled()
        .overlay {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(PhotonStackTheme.focusRing, lineWidth: trackFocused ? 2 : 0)
                .allowsHitTesting(false)
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { event in
            guard isEnabled, event.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
            let increases = event.key == .upArrow || (event.key != .downArrow &&
                ((event.key == .rightArrow) == (direction == .leftToRight)))
            value = ParameterRowValue.stepped(value, in: range, increasing: increases,
                                             large: event.modifiers.contains(.shift))
            return .handled
        }
        .help(interactionHelp)
        .accessibilityRepresentation {
            Slider(value: $value, in: range.lowerBound == range.upperBound ? range.lowerBound...(range.lowerBound + 1) : range) {
                Text(title)
            }
            .accessibilityAction(named: Text("\(resetLabel) \(title)"), reset)
        }
    }

    private var fineAdjustmentRequested: Bool {
        #if os(macOS)
        NSEvent.modifierFlags.contains(.option)
        #else
        false
        #endif
    }

    private func reset() {
        guard isEnabled, let resetValue, let next = ParameterRowValue.validated(resetValue, in: range) else { return }
        drag = nil
        value = next
    }
}

/// Existing call sites keep their initializer and accessibility identifiers.
typealias ParameterSlider = ParameterRow

enum ParameterRowValue {
    static func validated(_ value: Double, in range: ClosedRange<Double>) -> Double? {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : nil
    }

    static func stepped(_ value: Double, in range: ClosedRange<Double>, increasing: Bool, large: Bool) -> Double {
        let step = (range.upperBound - range.lowerBound) / 100 * (large ? 10 : 1)
        return validated(value + (increasing ? step : -step), in: range) ?? value
    }
}

/// Switching Option during a drag reanchors at the displayed value, avoiding a
/// jump back to the absolute pointer position when fine adjustment ends.
struct ParameterRowDrag {
    private(set) var value: Double
    private var anchorValue: Double
    private var anchorFraction: Double
    private var fine: Bool
    private let range: ClosedRange<Double>

    init(value: Double, startFraction: Double, range: ClosedRange<Double>, fine: Bool) {
        self.range = range
        self.fine = fine
        anchorFraction = startFraction
        anchorValue = fine ? value : range.lowerBound + startFraction * (range.upperBound - range.lowerBound)
        self.value = ParameterRowValue.validated(anchorValue, in: range) ?? value
    }

    mutating func update(fraction: Double, fine: Bool) {
        guard fraction.isFinite else { return }
        if self.fine != fine {
            anchorValue = value
            anchorFraction = fraction
            self.fine = fine
        }
        let next = anchorValue + (fraction - anchorFraction) * (range.upperBound - range.lowerBound) * (fine ? 0.1 : 1)
        if let next = ParameterRowValue.validated(next, in: range) { value = next }
    }
}

private struct ParameterRowPreview: View {
    let chinese: Bool
    @State private var exposure = 0.75
    @State private var eccentricity = 0.22
    var body: some View {
        VStack(spacing: 4) {
            ParameterRow(title: chinese ? "曝光补偿" : "Exposure compensation", value: $exposure, range: -5...5,
                         continuous: true, resetValue: 0, resetLabel: chinese ? "重置" : "Reset")
            ParameterRow(title: chinese ? "星点偏心率复查阈值" : "Star eccentricity review threshold", value: $eccentricity,
                         range: 0.1...0.9, resetValue: 0.22, resetLabel: chinese ? "重置" : "Reset")
        }
        .padding(12)
        .frame(width: 320)
        .background(PhotonStackTheme.chrome)
    }
}

#Preview("Parameter row · English · Dark") { ParameterRowPreview(chinese: false).preferredColorScheme(.dark) }
#Preview("Parameter row · English · Light") { ParameterRowPreview(chinese: false).preferredColorScheme(.light) }
#Preview("参数行 · 中文 · 暗房") { ParameterRowPreview(chinese: true).preferredColorScheme(.dark) }
#Preview("参数行 · 中文 · 浅色") { ParameterRowPreview(chinese: true).preferredColorScheme(.light) }
