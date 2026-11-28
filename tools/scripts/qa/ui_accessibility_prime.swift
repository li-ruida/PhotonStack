import ApplicationServices
import AppKit
import Foundation

// SwiftUI constructs its accessibility tree lazily when an external client
// requests it. Prime only the explicitly launched QA pid, never other apps.
guard CommandLine.arguments.count >= 4, let pid = Int32(CommandLine.arguments[1]), AXIsProcessTrusted() else {
    fputs("QA accessibility driver is unavailable\n", stderr)
    exit(1)
}
let application = AXUIElementCreateApplication(pid)
let scene = CommandLine.arguments[2]
_ = AXUIElementSetAttributeValue(application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
func visit(_ node: AXUIElement, depth: Int) -> Int {
    guard depth < 35 else { return 0 }
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &result) == .success,
          let children = result as? [AXUIElement] else { return 1 }
    return 1 + children.reduce(0) { $0 + visit($1, depth: depth + 1) }
}
func find(_ node: AXUIElement, identifier: String, depth: Int) -> AXUIElement? {
    guard depth < 35 else { return nil }
    var value: CFTypeRef?
    if AXUIElementCopyAttributeValue(node, kAXIdentifierAttribute as CFString, &value) == .success,
       value as? String == identifier { return node }
    var childrenValue: CFTypeRef?
    if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenValue) == .success,
       let children = childrenValue as? [AXUIElement] {
        for child in children { if let result = find(child, identifier: identifier, depth: depth + 1) { return result } }
    }
    return nil
}
func press(_ identifier: String) -> Bool {
    for _ in 0..<200 {
        if let node = find(application, identifier: identifier, depth: 0),
           AXUIElementPerformAction(node, kAXPressAction as CFString) == .success { return true }
        Thread.sleep(forTimeInterval: 0.1)
    }
    fputs("QA accessibility button unavailable: \(identifier)\n", stderr)
    return false
}
func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success ? value : nil
}
func children(_ node: AXUIElement) -> [AXUIElement] { attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func descendants(_ node: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 35 else { return [] }
    return [node] + children(node).flatMap { descendants($0, depth: depth + 1) }
}
func key(_ code: CGKeyCode) {
    CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)?.postToPid(pid)
    CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)?.postToPid(pid)
}
var ready = false
for _ in 0..<100 {
    if visit(application, depth: 0) > 30 { ready = true; break }
    Thread.sleep(forTimeInterval: 0.1)
}
guard ready else { fputs("QA accessibility tree did not become ready\n", stderr); exit(1) }
// Select the real Finish entry after scene restoration. Repeated QA launches
// may restore a hidden inspector before the scenario notification is delivered.
if ["basic", "advanced", "tool", "curves"].contains(scene),
   find(application, identifier: "journey.step.3", depth: 0) != nil {
    guard press("journey.step.3") else { exit(1) }
}
if scene == "advanced" || scene == "tool" {
    guard press("finish.tab.advanced") else { exit(1) }
    if scene == "tool" {
        guard press("ghs.open") else { exit(1) }
        var completed = false
        for _ in 0..<300 {
            if let node = find(application, identifier: "ghs.save", depth: 0) {
                var enabled: CFTypeRef?
                if AXUIElementCopyAttributeValue(node, kAXEnabledAttribute as CFString, &enabled) == .success,
                   enabled as? Bool == true { completed = true; break }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard completed else { fputs("GHS result did not become ready\n", stderr); exit(1) }
    }
}
if scene == "curves" { guard press("finish.tab.curves") else { exit(1) } }
if scene == "sidebar-selection" {
    let nodes = descendants(application)
    guard let outline = nodes.first(where: { attribute($0, kAXRoleAttribute) as? String == kAXOutlineRole }),
          let row = nodes.first(where: { candidate in
              attribute(candidate, kAXRoleAttribute) as? String == kAXRowRole &&
              descendants(candidate).contains(where: { (attribute($0, kAXValueAttribute) as? String)?.hasSuffix("0002.png") == true })
          }),
          AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success,
          AXUIElementSetAttributeValue(outline, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
        fputs("Could not select/focus the second native sidebar row\n", stderr); exit(1)
    }
    Thread.sleep(forTimeInterval: 0.2)
    key(125) // Down Arrow, addressed only to this QA pid.
    Thread.sleep(forTimeInterval: 0.3)
}
if let primary = find(application, identifier: "journey.next", depth: 0) {
    fputs("Primary action AX enabled=\(String(describing: attribute(primary, kAXEnabledAttribute)))\n", stderr)
}
// Repeated short-lived launches may not acquire key status from an in-app
// activation request alone. The external driver raises only its verified QA pid.
guard let running = NSRunningApplication(processIdentifier: pid),
      running.bundleIdentifier == "dev.photonstack.qualityqa" else { exit(1) }
_ = running.activate(options: [])
if let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement], let window = windows.first {
    _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
}
// Matrix cases use the specified ideal width, independent of a prior isolated
// resize test's scene restoration. Older baselines have no adjustable divider.
for _ in 0..<8 {
    guard let divider = find(application, identifier: "workspace.inspector.resize", depth: 0),
          let width = (attribute(divider, kAXValueAttribute) as? NSNumber)?.doubleValue,
          abs(width - 340) > 0.5 else { break }
    let action = width < 340 ? kAXIncrementAction : kAXDecrementAction
    guard AXUIElementPerformAction(divider, action as CFString) == .success else { break }
    Thread.sleep(forTimeInterval: 0.15)
}
try "ready\n".write(toFile: CommandLine.arguments[3], atomically: true, encoding: .utf8)
if CommandLine.arguments.contains("--verify-dismissal") {
    let ready = URL(fileURLWithPath: CommandLine.arguments[3])
    let captured = ready.deletingPathExtension().appendingPathExtension("captured")
    let dismissed = ready.deletingPathExtension().appendingPathExtension("dismissed")
    for _ in 0..<300 {
        if FileManager.default.fileExists(atPath: captured.path) { break }
        Thread.sleep(forTimeInterval: 0.1)
    }
    guard FileManager.default.fileExists(atPath: captured.path) else { fputs("QA did not capture the ready sheet\n", stderr); exit(1) }
    key(53) // Escape, not a button press or programmatic dismissal.
    let identifier = scene == "tool" ? "ghs.compare" : "review.search"
    for _ in 0..<100 {
        if find(application, identifier: identifier, depth: 0) == nil {
            try "dismissed\n".write(to: dismissed, atomically: true, encoding: .utf8)
            exit(0)
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    fputs("Escape did not dismiss the sheet\n", stderr); exit(1)
}
