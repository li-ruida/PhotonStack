import AppKit
import ObjectiveC.runtime
import SwiftUI

/// Process-local framework simulation. Never writes accessibility preferences.
/// The observing view below proves which values SwiftUI actually received.
enum QAAccessibility {
    static func install(_ mode: String?) {
        let selector: String
        switch mode {
        case "increased-contrast": selector = "accessibilityDisplayShouldIncreaseContrast"
        case "reduced-transparency": selector = "accessibilityDisplayShouldReduceTransparency"
        case "reduced-motion": selector = "accessibilityDisplayShouldReduceMotion"
        default: return
        }
        guard let method = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString(selector)) else { return }
        let replacement: @convention(block) (AnyObject) -> Bool = { _ in true }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
}

struct QAAccessibilityEnvironmentProbe: View {
    @Environment(\.accessibilityReduceMotion) private var motion
    @Environment(\.accessibilityReduceTransparency) private var transparency
    @Environment(\.colorSchemeContrast) private var contrast
    let automation: QAAutomation
    private var values: [Bool] { [motion, transparency, contrast == .increased] }
    var body: some View {
        Color.clear.allowsHitTesting(false)
            .onChange(of: values, initial: true) { _, values in
                automation.accessibilityEnvironment = ["reduceMotion": values[0], "reduceTransparency": values[1], "increasedContrast": values[2]]
            }
    }
}
