import AppKit
import ApplicationServices
import Foundation

// Usage: ui_inspector_interactions <isolated-QA-pid> <output/case-base> <en|zh>
// Run ui_accessibility_prime first. This helper sends native events; the QA
// application only observes them and captures each requested checkpoint.
guard CommandLine.arguments.count == 4, let pid = Int32(CommandLine.arguments[1]), AXIsProcessTrusted() else {
    fputs("Expected a trusted AX client, QA pid, and case base path\n", stderr); exit(1)
}
let base = CommandLine.arguments[2]
let chinese = CommandLine.arguments[3] == "zh"
let application = AXUIElementCreateApplication(pid)
let files = FileManager.default
let started = Date()
var checks: [[String: Any]] = []
var checkpoints: [String] = []
var canvasFocusEvidence: [[String: Any]] = []
var gestureEvidence: [[String: Any]] = []
var heldKeys: Set<CGKeyCode> = []
var originalExposure: String?
var exposureChanged = false

struct DriverFailure: Error, CustomStringConvertible { let description: String }
typealias Snapshot = [String: Any]

func wait(_ description: String, timeout: TimeInterval = 15, until predicate: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if predicate() { return }
        if files.fileExists(atPath: base + ".failure.json") { throw DriverFailure(description: "QA app failed while waiting for \(description)") }
        Thread.sleep(forTimeInterval: 0.1)
    }
    throw DriverFailure(description: "Timed out waiting for \(description)")
}
func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success ? value : nil
}
func descendants(_ node: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 35 else { return [] }
    let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return [node] + children.flatMap { descendants($0, depth: depth + 1) }
}
func find(_ identifier: String) -> AXUIElement? {
    descendants(application).first { attribute($0, kAXIdentifierAttribute) as? String == identifier }
}
func frame(_ node: AXUIElement) -> CGRect? {
    var point = CGPoint.zero
    var size = CGSize.zero
    guard let position = attribute(node, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
          let dimensions = attribute(node, kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
          AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &point),
          AXValueGetValue(unsafeBitCast(dimensions, to: AXValue.self), .cgSize, &size),
          size.width > 0, size.height > 0 else { return nil }
    return CGRect(origin: point, size: size)
}
func activate() throws {
    guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "dev.photonstack.qualityqa" else {
        throw DriverFailure(description: "Refusing input to an unverified QA process")
    }
    if app.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return }
    _ = app.activate(options: [])
    try wait("isolated QA to become active", timeout: 5) { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
}
func click(_ node: AXUIElement) throws {
    guard let rect = frame(node) else { throw DriverFailure(description: "AX target has no visible frame") }
    try activate()
    let point = CGPoint(x: rect.midX, y: rect.midY)
    // A real click is needed to transfer the native field editor / first responder.
    // Its location is obtained from this verified process's AX tree only.
    for kind in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.05)
    }
    Thread.sleep(forTimeInterval: 0.15)
}
func event(_ code: CGKeyCode, down: Bool, flags: CGEventFlags = []) throws {
    // Key-up must still reach the original process after intentional focus loss.
    if down { try activate() }
    let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
    event?.flags = flags
    event?.postToPid(pid)
    if down { heldKeys.insert(code) } else { heldKeys.remove(code) }
    // Let the posted native event reach AppKit before a file-based observation
    // request can overtake it on the main run loop. No event is retried.
    Thread.sleep(forTimeInterval: 0.15)
}
func key(_ code: CGKeyCode, flags: CGEventFlags = []) throws {
    try event(code, down: true, flags: flags)
    Thread.sleep(forTimeInterval: 0.035)
    try event(code, down: false, flags: flags)
    Thread.sleep(forTimeInterval: 0.18)
}
func type(_ string: String) throws {
    try activate()
    let utf16 = Array(string.utf16)
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
        event?.flags = []
        utf16.withUnsafeBufferPointer { buffer in
            if let address = buffer.baseAddress { event?.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: address) }
        }
        event?.postToPid(pid)
    }
    Thread.sleep(forTimeInterval: 0.12)
}
func press(_ identifier: String) throws {
    try activate()
    var target: AXUIElement?
    try wait("enabled actionable \(identifier)") {
        target = descendants(application).first {
            attribute($0, kAXIdentifierAttribute) as? String == identifier &&
            attribute($0, kAXEnabledAttribute) as? Bool == true && supportedActions($0).contains(kAXPressAction)
        }
        return target != nil
    }
    guard let target, AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else {
        throw DriverFailure(description: "AXPress failed: \(identifier)")
    }
    Thread.sleep(forTimeInterval: 0.2)
}
func numericField() -> AXUIElement? {
    let fields = descendants(application).filter { attribute($0, kAXRoleAttribute) as? String == kAXTextFieldRole }
    // A SwiftUI row passes its identifier to its label, text field, and slider.
    // Match the role before selecting an identifier; the first match is a label.
    return fields.first { attribute($0, kAXIdentifierAttribute) as? String == "finish.exposure" } ?? fields.first { node in
        let label = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute].compactMap { attribute(node, $0) as? String }.joined(separator: " ")
        return label.localizedCaseInsensitiveContains("exposure") || label.contains("曝光")
    }
}
func focusField() throws -> AXUIElement {
    var field: AXUIElement?
    try wait("visible Exposure numeric field") { field = numericField(); return field != nil }
    guard let field else { throw DriverFailure(description: "Exposure field disappeared") }
    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    try click(field)
    return field
}
func canvasTarget() throws -> (node: AXUIElement, rect: CGRect, method: String) {
    let identified = descendants(application).filter { attribute($0, kAXIdentifierAttribute) as? String == "workspace.canvas" }
    // The same inherited ID also appears on the small information and control
    // HUDs. Search every matching node rather than descending into the first HUD.
    let nodes = identified.flatMap { descendants($0) }
    func visibleCanvasFrame(_ node: AXUIElement) -> Bool {
        guard let rect = frame(node) else { return false }
        return rect.width > 300 && rect.height > 200
    }
    let scroll = nodes.filter {
        attribute($0, kAXRoleAttribute) as? String == kAXScrollAreaRole && visibleCanvasFrame($0)
    }.max(by: { (frame($0)?.width ?? 0) < (frame($1)?.width ?? 0) })
    let container = identified.filter {
        attribute($0, kAXRoleAttribute) as? String == kAXGroupRole && visibleCanvasFrame($0)
    }.max(by: { (frame($0)?.width ?? 0) < (frame($1)?.width ?? 0) })
    // SwiftUI may expose the identified canvas as a single AX container and
    // omit its AppKit scroll area. The container's measured center is equally
    // valid for a native click; never manufacture coordinates or use a panel.
    guard let canvas = scroll ?? container.flatMap({ visibleCanvasFrame($0) ? $0 : nil }),
          let rect = frame(canvas) else {
        throw DriverFailure(description: "Neither native canvas scroll area nor workspace.canvas has a visible AX frame")
    }
    let method = scroll == nil ? "workspace.canvas AX container" : "native AXScrollArea"
    return (canvas, rect, method)
}
func focusCanvas() throws {
    let (canvas, rect, method) = try canvasTarget()
    canvasFocusEvidence.append(["target": method, "frameScreenPt": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height],
                                "clickScreenPt": ["x": rect.midX, "y": rect.midY]])
    fputs("Focus canvas using \(method), center=(\(rect.midX), \(rect.midY))\n", stderr)
    try click(canvas)
}
func mouse(_ kind: CGEventType, at point: CGPoint, clickCount: Int64 = 1) throws {
    if kind != .leftMouseUp && kind != .rightMouseUp && kind != .otherMouseUp { try activate() }
    let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)
    event?.flags = []
    event?.setIntegerValueField(.mouseEventClickState, value: clickCount)
    event?.post(tap: .cghidEventTap)
}
func replaceExposure(_ value: String) throws {
    _ = try focusField()
    try key(0, flags: .maskCommand) // Select all in the numeric field, not the document.
    try type(value)
    try key(36) // Return commits the existing UI binding.
    try focusCanvas()
    Thread.sleep(forTimeInterval: 1)
}
func snapshot(_ name: String) throws -> Snapshot {
    let output = URL(fileURLWithPath: base + "-" + name + ".json")
    guard !files.fileExists(atPath: output.path) else {
        throw DriverFailure(description: "Stale checkpoint \(name); use a fresh output directory")
    }
    let request = URL(fileURLWithPath: base + ".interaction-request.json")
    try JSONSerialization.data(withJSONObject: ["name": name]).write(to: request, options: .atomic)
    try wait("checkpoint \(name)", timeout: 20) { files.fileExists(atPath: output.path) }
    guard let report = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? Snapshot,
          (report["pid"] as? NSNumber)?.int32Value == pid else {
        throw DriverFailure(description: "Invalid checkpoint / mismatched QA pid: \(name)")
    }
    checkpoints.append(name)
    return report
}
func number(_ report: Snapshot, _ field: String) -> Double { (report[field] as? NSNumber)?.doubleValue ?? .nan }
func flag(_ report: Snapshot, _ field: String) -> Bool { report[field] as? Bool ?? false }
func pixelZoom(_ report: Snapshot) -> Double {
    let canvas = (report["canvasViewports"] as? [Snapshot])?.first ?? [:]
    return number(canvas, "magnification") * number(report, "backingScale")
}
func near(_ first: Double, _ second: Double, tolerance: Double = 0.005) -> Bool {
    first.isFinite && second.isFinite && abs(first - second) <= tolerance
}
func inputUnchanged(_ first: Snapshot, _ second: Snapshot) -> Bool {
    (first["currentInputURL"] as? String) == (second["currentInputURL"] as? String) &&
    (first["previewURL"] as? String) == (second["previewURL"] as? String)
}
func layoutUnchanged(_ first: Snapshot, _ second: Snapshot) -> Bool {
    ["focusMode", "sidebarVisible", "inspectorVisible"].allSatisfy { flag(first, $0) == flag(second, $0) }
}
func unchanged(_ first: Snapshot, _ second: Snapshot) -> Bool {
    near(pixelZoom(first), pixelZoom(second)) && inputUnchanged(first, second) && layoutUnchanged(first, second) &&
    flag(first, "showingOriginal") == flag(second, "showingOriginal")
}
func check(_ name: String, _ passed: Bool, evidence: [String], _ expectation: String) {
    checks.append(["name": name, "status": passed ? "pass" : "fail", "evidence": evidence, "expectation": expectation])
    fputs("\(passed ? "PASS" : "FAIL") \(name): \(expectation)\n", stderr)
}

func localized(_ english: String, _ chineseText: String) -> String { chinese ? chineseText : english }
func supportedActions(_ node: AXUIElement) -> [String] {
    var value: CFArray?
    guard AXUIElementCopyActionNames(node, &value) == .success else { return [] }
    return value as? [String] ?? []
}
func value(_ node: AXUIElement) -> String {
    let raw = attribute(node, kAXValueAttribute)
    return (raw as? String) ?? (raw as? NSNumber)?.stringValue ?? ""
}
func labels(_ node: AXUIElement) -> [String] {
    [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute].compactMap { attribute(node, $0) as? String }
}
func matching(_ identifier: String) -> [AXUIElement] {
    descendants(application).filter { attribute($0, kAXIdentifierAttribute) as? String == identifier }
}
func field(_ identifier: String) -> AXUIElement? {
    matching(identifier).first { attribute($0, kAXRoleAttribute) as? String == kAXTextFieldRole }
}
func labeledField(_ label: String) -> AXUIElement? {
    descendants(application).first {
        attribute($0, kAXRoleAttribute) as? String == kAXTextFieldRole && labels($0).contains(label)
    }
}
func requireField(_ identifier: String) throws -> AXUIElement {
    var result: AXUIElement?
    try wait("text field \(identifier)") { result = field(identifier); return result != nil }
    guard let result else { throw DriverFailure(description: "Missing field \(identifier)") }
    return result
}
func edit(_ field: AXUIElement, text: String, commit: Bool = true) throws {
    _ = AXUIElementPerformAction(field, "AXScrollToVisible" as CFString)
    _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    try click(field)
    try key(0, flags: .maskCommand)
    // The input method can consume Cmd-A while committing marked text.
    // Confirm selection before replacing content in a text editor.
    if !commit, !value(field).isEmpty,
       let selected = attribute(field, kAXSelectedTextAttribute) as? String, selected != value(field) {
        try key(0, flags: .maskCommand)
        try wait("full text selection", timeout: 3) {
            (attribute(field, kAXSelectedTextAttribute) as? String) == value(field)
        }
    }
    if text.isEmpty { try key(51) } else { try type(text) }
    if commit { try key(36); try focusCanvas() }
}
func search(_ text: String) throws {
    let identifier = "finish.advanced.search"
    try edit(requireField(identifier), text: text, commit: false)
    try wait("advanced search to contain exactly '\(text)'", timeout: 3) {
        field(identifier).map(value) == text
    }
}
func width() -> Double {
    guard let node = find("workspace.inspector.resize") else { return .nan }
    // SwiftUI's adjustable AXUnknown exposes its actions but may omit AXValue.
    // Measure the trailing panel in the same screen-coordinate system as its
    // actual divider and owning window; do not substitute a stored constant.
    if let divider = frame(node) {
        var owner = attribute(node, kAXParentAttribute) as! AXUIElement?
        for _ in 0..<40 {
            guard let candidate = owner else { break }
            if attribute(candidate, kAXRoleAttribute) as? String == kAXWindowRole,
               let window = frame(candidate), window.maxX > divider.maxX {
                return window.maxX - divider.maxX
            }
            owner = attribute(candidate, kAXParentAttribute) as! AXUIElement?
        }
        // Some SwiftUI AX trees omit parent links. The main QA window must
        // geometrically contain the identified divider, excluding other windows.
        let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if let window = windows.compactMap(frame).first(where: { $0.contains(divider) && $0.maxX > divider.maxX }) {
            return window.maxX - divider.maxX
        }
    }
    for raw in [attribute(node, "AXValueDescription") as? String, value(node)] {
        if let raw, let value = Double(raw.split(separator: " ").first ?? ""), value.isFinite { return value }
    }
    return .nan
}
func dragDivider(_ delta: Double) throws {
    guard let node = find("workspace.inspector.resize"), let rect = frame(node) else {
        throw DriverFailure(description: "Inspector divider has no AX geometry")
    }
    try activate()
    let from = CGPoint(x: rect.midX, y: rect.midY)
    let to = CGPoint(x: from.x + delta, y: from.y)
    var hit: AXUIElement?
    let hitResult = AXUIElementCopyElementAtPosition(application, Float(from.x), Float(from.y), &hit)
    if let hit {
        fputs("Divider hit: role=\(attribute(hit, kAXRoleAttribute) as? String ?? "") id=\(attribute(hit, kAXIdentifierAttribute) as? String ?? "") result=\(hitResult.rawValue)\n", stderr)
    }
    try mouse(.mouseMoved, at: from)
    Thread.sleep(forTimeInterval: 0.05)
    try mouse(.leftMouseDown, at: from)
    Thread.sleep(forTimeInterval: 0.05)
    for step in 1...16 {
        try mouse(.leftMouseDragged, at: CGPoint(x: from.x + delta * Double(step) / 16, y: from.y))
        Thread.sleep(forTimeInterval: 0.02)
    }
    try mouse(.leftMouseUp, at: to)
    Thread.sleep(forTimeInterval: 0.35)
    gestureEvidence.append(["gesture": "inspector-resize", "fromScreenPt": ["x": from.x, "y": from.y],
                            "toScreenPt": ["x": to.x, "y": to.y], "observedWidthPt": width()])
}
func adjustDivider(_ action: String) throws {
    try activate()
    guard let node = find("workspace.inspector.resize"),
          supportedActions(node).contains(action),
          AXUIElementPerformAction(node, action as CFString) == .success else {
        throw DriverFailure(description: "Inspector divider does not support \(action)")
    }
    Thread.sleep(forTimeInterval: 0.2)
}
func segment(_ identifier: String, titled title: String) throws -> AXUIElement {
    var target: AXUIElement?
    try wait("\(identifier) segment \(title)") {
        // SwiftUI propagates the picker ID to several descendants. Discover
        // its actual radio/button by label and action, never a guessed index.
        let candidates = matching(identifier).flatMap { descendants($0) }
        target = candidates.first { labels($0).contains(title) && supportedActions($0).contains(kAXPressAction) }
        return target != nil
    }
    guard let target else { throw DriverFailure(description: "Missing segment \(title)") }
    return target
}
func choosePage(_ english: String, _ chineseText: String) throws {
    try activate()
    let target = try segment("workspace.inspector.pages", titled: localized(english, chineseText))
    guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else {
        throw DriverFailure(description: "Could not choose inspector page \(english)")
    }
    Thread.sleep(forTimeInterval: 0.3)
}
func scrollInspector(_ delta: Int32) throws {
    guard let divider = find("workspace.inspector.resize"), let rect = frame(divider) else {
        throw DriverFailure(description: "No visible inspector to scroll")
    }
    let point = CGPoint(x: rect.maxX + width() / 2, y: rect.midY)
    try activate()
    try mouse(.mouseMoved, at: point)
    let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0)
    event?.location = point
    event?.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.3)
}
func observed(_ name: String) throws -> Snapshot {
    var result = try snapshot(name)
    let ids = ["workspace.inspector.resize", "workspace.inspector.pages", "workspace.compare-hold", "finish.apply",
               "finish.tab.basic", "finish.tab.curves", "finish.tab.detail", "finish.tab.advanced", "finish.tab.composition",
               "finish.exposure", "finish.advanced.search", "finish.inline.develop", "workspace.console.input"]
    var controls: [[String: Any]] = []
    for identifier in ids {
        for node in matching(identifier) {
            var entry: [String: Any] = ["identifier": identifier, "role": attribute(node, kAXRoleAttribute) as? String ?? "",
                                       "labels": labels(node), "value": value(node), "actions": supportedActions(node),
                                       "enabled": attribute(node, kAXEnabledAttribute) as? Bool ?? false,
                                       "focused": attribute(node, kAXFocusedAttribute) as? Bool ?? false]
            if let rect = frame(node) { entry["frameScreenPt"] = ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height] }
            controls.append(entry)
        }
    }
    result["driverObservedControls"] = controls
    if width().isFinite { result["inspectorWidthPt"] = width() }
    try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(
        to: URL(fileURLWithPath: base + "-" + name + ".json"), options: .atomic)
    return result
}
func compareButton() throws -> AXUIElement {
    var target: AXUIElement?
    try wait("enabled native comparison hold button") {
        target = matching("workspace.compare-hold").first {
            attribute($0, kAXEnabledAttribute) as? Bool == true && supportedActions($0).contains(kAXPressAction)
        }
        return target != nil
    }
    guard let target else { throw DriverFailure(description: "Comparison button missing") }
    return target
}
func openComparisonSheet() throws {
    try activate()
    let title = localized("Before and after comparison", "前后对比")
    guard let menu = descendants(application).first(where: { labels($0).contains(title) && supportedActions($0).contains(kAXPressAction) }) else {
        throw DriverFailure(description: "Comparison menu missing")
    }
    guard AXUIElementPerformAction(menu, kAXPressAction as CFString) == .success else {
        throw DriverFailure(description: "Could not open comparison menu")
    }
    try press("result-comparison.open")
}

func perform() throws {
    try wait("LaunchServices QA registration") { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "dev.photonstack.qualityqa" }
    try activate()
    _ = AXUIElementSetAttributeValue(application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    try wait("interaction-ready", timeout: 30) { files.fileExists(atPath: base + ".interaction-ready") }
    try focusCanvas()
    let initial = try observed("initial")
    guard initial["firstResponderClass"] != nil, pixelZoom(initial).isFinite, width().isFinite,
          let inputPath = initial["currentInputURL"] as? String, !inputPath.isEmpty else {
        throw DriverFailure(description: "New QA observer, native canvas, and inspector divider are required")
    }

    // Normalize through the actual adjustable control. Previous isolated QA
    // runs can restore a 300 pt scene; that must not make a failed drag pass.
    for _ in 0..<8 {
        if near(width(), 300, tolerance: 0.5) { break }
        try adjustDivider(kAXDecrementAction)
    }
    try adjustDivider(kAXIncrementAction); try adjustDivider(kAXIncrementAction)
    let widthBaseline = try observed("width-baseline")
    guard near(number(widthBaseline, "inspectorWidthPt"), 340, tolerance: 1) else {
        throw DriverFailure(description: "Could not normalize the actual inspector to 340 pt")
    }
    try dragDivider(240)
    let minimum = try observed("width-minimum")
    check("width-minimum", near(number(widthBaseline, "inspectorWidthPt"), 340, tolerance: 1) &&
          near(number(minimum, "inspectorWidthPt"), 300, tolerance: 1), evidence: ["width-baseline", "width-minimum"], "Real drag changes the normalized 340 pt inspector to its 300 pt minimum")
    let footerY = find("workspace.compare-hold").flatMap(frame)?.midY ?? .nan
    for tab in ["basic", "curves", "detail", "advanced"] {
        try press("finish.tab." + tab)
        let checkpoint = "minimum-" + tab
        _ = try observed(checkpoint)
        let footerFrame = find("workspace.compare-hold").flatMap(frame)
        check("minimum-footer-" + tab, near(width(), 300, tolerance: 1) &&
              footerFrame.map { near($0.midY, footerY, tolerance: 1) } == true,
              evidence: ["width-minimum", checkpoint], "At 300 pt, \(tab) retains the footer's fixed vertical position")
    }
    try press("finish.tab.basic")
    try dragDivider(-240)
    let maximum = try observed("width-maximum")
    check("width-maximum", near(number(minimum, "inspectorWidthPt"), 300, tolerance: 1) &&
          near(number(maximum, "inspectorWidthPt"), 420, tolerance: 1), evidence: ["width-minimum", "width-maximum"], "Real drag grows the 300 pt inspector to its 420 pt maximum")
    for _ in 0..<4 { try adjustDivider(kAXDecrementAction) }
    let remembered = try observed("width-adjustable")
    check("width-accessibility-adjustment", near(number(remembered, "inspectorWidthPt"), 340, tolerance: 1), evidence: ["width-maximum", "width-adjustable"], "Four accessibility decrement actions change real layout from 420 to 340 pt")
    try focusCanvas()
    try key(34, flags: [.maskAlternate, .maskCommand])
    let hidden = try observed("inspector-hidden")
    try key(34, flags: [.maskAlternate, .maskCommand])
    let shown = try observed("inspector-restored")
    check("width-hide-show-persistence", !flag(hidden, "inspectorVisible") && flag(shown, "inspectorVisible") &&
          near(number(shown, "inspectorWidthPt"), 340, tolerance: 1), evidence: ["width-adjustable", "inspector-hidden", "inspector-restored"], "Same-scene hide/show retains the actual inspector width")
    try key(48)
    let focus = try observed("focus-mode")
    try key(53)
    let focusRestored = try observed("focus-restored")
    check("width-focus-persistence", flag(focus, "focusMode") && !flag(focusRestored, "focusMode") &&
          near(number(focusRestored, "inspectorWidthPt"), 340, tolerance: 1), evidence: ["focus-mode", "focus-restored"], "Focus mode restoration retains inspector width")

    for (english, cn, expected) in [("Info", "信息", "workspace.settings"), ("History", "历史", "workspace.console.toggle"), ("Process", "处理", "finish.tab.basic")] {
        try choosePage(english, cn)
        let checkpoint = "page-" + english.lowercased()
        let report = try observed(checkpoint)
        check(checkpoint, find(expected) != nil && find("workspace.compare-hold") != nil &&
              near(number(report, "inspectorWidthPt"), 340, tolerance: 1), evidence: [checkpoint], "\(english) selects its real content, preserves width, and retains the fixed footer")
    }
    let finishingIDs = ["basic", "curves", "detail", "advanced"]
    check("four-finishing-tabs", finishingIDs.allSatisfy { find("finish.tab." + $0) != nil }, evidence: ["page-process"], "All four finishing tabs remain individually accessible")
    for tab in ["curves", "detail", "advanced", "basic"] {
        try press("finish.tab." + tab)
        _ = try observed("tab-" + tab)
    }

    let exposure = try focusField()
    originalExposure = value(exposure)
    guard let originalExposure, Double(originalExposure) != nil else { throw DriverFailure(description: "No restorable Exposure value") }
    exposureChanged = true
    try replaceExposure("0.25")
    if find("finish.tab.composition").map(value) == localized("Expanded", "已展开") {
        try press("finish.tab.composition")
    }
    let cropBefore = try observed("crop-before")
    try press("finish.tab.composition")
    let cropExpanded = try observed("crop-expanded")
    let cropValue = find("finish.tab.composition").map(value) ?? ""
    let exposureAfterCrop = numericField().map(value) ?? ""
    check("crop-shares-basic-draft", cropValue == localized("Expanded", "已展开") &&
          Double(exposureAfterCrop) == 0.25 && inputUnchanged(cropBefore, cropExpanded),
          evidence: ["crop-before", "crop-expanded"], "Crop expands inside Basic while retaining its existing Exposure draft and source")
    try press("finish.tab.composition")

    // Verify the native choice without writing a file or applying an edit.
    try press("journey.next")
    let choice = try observed("draft-export-choice")
    let prompts = descendants(application).flatMap(labels)
    let offersApply = prompts.contains(localized("Apply and export…", "应用并导出…"))
    let offersCommitted = prompts.contains(localized("Export last applied version…", "导出已应用版本…"))
    let offersReturn = prompts.contains(localized("Return to edits", "返回调整"))
    try key(53)
    let returned = try observed("draft-return")
    check("draft-export-choice", offersApply && offersCommitted && offersReturn && inputUnchanged(choice, returned) &&
          Double(numericField().map(value) ?? "") == 0.25, evidence: ["draft-export-choice", "draft-return"],
          "Choose Apply, last applied, or Return. Escape retains the edit and input.")
    try press("journey.next")
    try press("export.committed")
    try wait("format sheet after choosing committed image") { find("export.choose-destination") != nil }
    let lastApplied = try observed("export-committed")
    try key(53)
    try wait("format sheet dismissed") { find("export.choose-destination") == nil }
    let stillEditing = try observed("export-committed-return")
    check("draft-export-committed", flag(lastApplied, "attachedSheet") && inputUnchanged(initial, stillEditing) &&
          Double(numericField().map(value) ?? "") == 0.25,
          evidence: ["export-committed", "export-committed-return"],
          "Opening and cancelling the last-applied format sheet leaves pending edits on the same source.")

    try press("finish.tab.advanced")
    let guarded = try observed("draft-cross-tool")
    try press("finish.resume")
    let resumed = try observed("draft-resume")
    check("draft-cross-tool", inputUnchanged(guarded, resumed) && Double(numericField().map(value) ?? "") == 0.25,
          evidence: ["draft-cross-tool", "draft-resume"], "A draft on another tab can be resumed without losing its value.")
    try press("finish.tab.advanced")
    try press("finish.discard")

    // Search must retain @State inside the inline Develop editor, not merely
    // retain the currently selected tool enum. No processing action is applied.
    try press("finish.tab.advanced")
    try search("GHS")
    try press("finish.advanced.tool.finishing")
    let brightnessLabel = localized("Brightness", "主体亮度")
    if labeledField(brightnessLabel) == nil { try press("finish.inline.develop") }
    var brightness: AXUIElement?
    try wait("inline Develop brightness") { brightness = labeledField(brightnessLabel); return brightness != nil }
    guard let brightness else { throw DriverFailure(description: "Develop inline editor has no Brightness field") }
    let originalBrightness = value(brightness)
    try edit(brightness, text: "1.37")
    let advancedEdited = try observed("advanced-edited")
    try search("qa-no-such-tool-7f31")
    let noMatch = try observed("advanced-no-match")
    check("search-hides-nonmatching-tools", matching("finish.advanced.tool.finishing").isEmpty && labeledField(brightnessLabel) == nil,
          evidence: ["advanced-no-match"], "No-match search hides the selected inline editor from accessibility")
    try search("GHS")
    let advancedRestored = try observed("advanced-restored")
    let restoredBrightness = labeledField(brightnessLabel).map(value) ?? ""
    check("search-preserves-inline-state", Double(restoredBrightness) == 1.37 && inputUnchanged(advancedEdited, noMatch) &&
          inputUnchanged(advancedEdited, advancedRestored), evidence: ["advanced-edited", "advanced-no-match", "advanced-restored"],
          "Filtering an expanded editor out and back preserves its changed numeric setting without processing or changing the source")
    if let brightness = labeledField(brightnessLabel) { try edit(brightness, text: originalBrightness) }
    try search("")
    try press("finish.tab.basic")
    if find("finish.discard") != nil { try press("finish.discard") }
    try scrollInspector(1200)
    try replaceExposure("0.25")

    // Native NSButton owns footer Space; the main canvas owns Space when the
    // actual NSImageView/scroll view is first responder. Use non-1:1 zoom so a
    // wrongly shared event is observable instead of accidentally passing.
    try focusCanvas(); try key(18, flags: .maskCommand); try key(27, flags: .maskCommand)
    let compare = try compareButton()
    try click(compare)
    let footerBefore = try observed("footer-space-before")
    try event(49, down: true)
    let footerHeld = try observed("footer-space-held")
    try event(49, down: false)
    let footerReleased = try observed("footer-space-released")
    check("footer-space-isolation", (footerBefore["firstResponderClass"] as? String)?.contains("InspectorComparisonButton") == true &&
          !flag(footerBefore, "showingOriginal") && flag(footerHeld, "showingOriginal") && !flag(footerReleased, "showingOriginal") &&
          near(pixelZoom(footerBefore), pixelZoom(footerHeld)) && near(pixelZoom(footerBefore), pixelZoom(footerReleased)) &&
          inputUnchanged(footerBefore, footerHeld) && inputUnchanged(footerBefore, footerReleased),
          evidence: ["footer-space-before", "footer-space-held", "footer-space-released"], "Focused footer Space holds Before and releases without invoking canvas pixel zoom")

    try focusCanvas()
    let canvasBefore = try observed("canvas-space-before")
    try event(49, down: true)
    let canvasHeld = try observed("canvas-space-held")
    try event(49, down: false)
    let canvasReleased = try observed("canvas-space-released")
    check("canvas-space-isolation", !near(pixelZoom(canvasBefore), 1) && near(pixelZoom(canvasHeld), 1) &&
          near(pixelZoom(canvasBefore), pixelZoom(canvasReleased)) && !flag(canvasHeld, "showingOriginal") &&
          inputUnchanged(canvasBefore, canvasHeld) && inputUnchanged(canvasBefore, canvasReleased),
          evidence: ["canvas-space-before", "canvas-space-held", "canvas-space-released"], "Canvas Space peeks at 1:1 and restores; it does not activate footer comparison")

    guard let compareRect = frame(try compareButton()) else { throw DriverFailure(description: "Comparison button has no frame") }
    let point = CGPoint(x: compareRect.midX, y: compareRect.midY)
    try mouse(.mouseMoved, at: point); try mouse(.leftMouseDown, at: point)
    let pointerHeld = try observed("footer-pointer-held")
    try mouse(.leftMouseUp, at: point)
    let pointerReleased = try observed("footer-pointer-released")
    check("footer-pointer-hold", flag(pointerHeld, "showingOriginal") && !flag(pointerReleased, "showingOriginal") &&
          inputUnchanged(pointerHeld, pointerReleased), evidence: ["footer-pointer-held", "footer-pointer-released"], "Real mouse-down/up holds and releases comparison")
    try press("workspace.compare-hold")
    let axHeld = try observed("footer-ax-held")
    try press("workspace.compare-hold")
    let axReleased = try observed("footer-ax-released")
    check("footer-accessibility-toggle", flag(axHeld, "showingOriginal") && !flag(axReleased, "showingOriginal"),
          evidence: ["footer-ax-held", "footer-ax-released"], "Accessibility press supplies a usable comparison toggle")

    try click(compareButton()); try event(49, down: true)
    let hideBefore = try observed("hold-hide-before")
    try key(34, flags: [.maskAlternate, .maskCommand])
    let hideHeld = try observed("hold-hidden")
    try event(49, down: false)
    // Deliberately keep the responder left by hiding the inspector. Clicking
    // the canvas here would conceal a disabled offscreen NSButton retaining
    // focus and consuming the main window's next Space gesture.
    let hiddenSpaceBefore = try observed("hidden-space-before")
    try event(49, down: true)
    let hiddenSpaceHeld = try observed("hidden-space-held")
    try event(49, down: false)
    let hiddenSpaceReleased = try observed("hidden-space-released")
    check("hidden-footer-does-not-steal-space", near(pixelZoom(hiddenSpaceHeld), 1) &&
          near(pixelZoom(hiddenSpaceBefore), pixelZoom(hiddenSpaceReleased)) && !flag(hiddenSpaceHeld, "showingOriginal") &&
          inputUnchanged(hiddenSpaceBefore, hiddenSpaceHeld) && inputUnchanged(hiddenSpaceBefore, hiddenSpaceReleased),
          evidence: ["hidden-space-before", "hidden-space-held", "hidden-space-released"],
          "After hiding a focused footer, Space reaches the main canvas without an intervening focusCanvas click")
    try key(34, flags: [.maskAlternate, .maskCommand])
    let hideRestored = try observed("hold-hide-restored")
    check("hide-releases-footer-hold", flag(hideBefore, "showingOriginal") && !flag(hideHeld, "inspectorVisible") &&
          !flag(hideHeld, "showingOriginal") && flag(hideRestored, "inspectorVisible") && !flag(hideRestored, "showingOriginal"),
          evidence: ["hold-hide-before", "hold-hidden", "hold-hide-restored"], "Hiding the stable inspector releases its native hold; showing it cannot resurrect Before")

    try click(compareButton()); try event(49, down: true)
    let focusHoldBefore = try observed("hold-focus-before")
    try focusCanvas()
    let focusLost = try observed("hold-focus-lost")
    try event(49, down: false)
    check("focus-loss-releases-footer-hold", flag(focusHoldBefore, "showingOriginal") && !flag(focusLost, "showingOriginal"), evidence: ["hold-focus-before", "hold-focus-lost"],
          "Changing native first responder releases a footer hold even before Space key-up")

    try press("workspace.compare-hold")
    let sheetHoldBefore = try observed("hold-sheet-before")
    try openComparisonSheet()
    let sheet = try observed("comparison-sheet")
    try event(49, down: true)
    let sheetSpace = try observed("comparison-sheet-space")
    try event(49, down: false); try key(53)
    let sheetClosed = try observed("comparison-sheet-closed")
    check("sheet-releases-and-isolates-hold", flag(sheetHoldBefore, "showingOriginal") && flag(sheet, "attachedSheet") && !flag(sheet, "showingOriginal") &&
          !flag(sheetSpace, "showingOriginal") && near(pixelZoom(sheet), pixelZoom(sheetSpace)) && !flag(sheetClosed, "attachedSheet"),
          evidence: ["hold-sheet-before", "comparison-sheet", "comparison-sheet-space", "comparison-sheet-closed"],
          "Opening a real comparison sheet releases Before; sheet Space cannot trigger parent canvas or footer")

    // The console remains mounted across primary tabs; test its actual command
    // draft and focus without executing any CLI command.
    try focusCanvas(); try key(37, flags: [.maskAlternate, .maskCommand])
    let logOpened = try observed("console-command")
    let console = try requireField("workspace.console.input")
    let originalCommand = value(console)
    try edit(console, text: "qa-draft-preserved", commit: false)
    _ = try observed("console-draft")
    try choosePage("Info", "信息")
    let logHidden = try observed("console-page-hidden")
    try choosePage("History", "历史")
    _ = try observed("console-page-restored")
    check("console-draft-and-focus", flag(logOpened, "fieldEditing") && !flag(logHidden, "fieldEditing") &&
          field("workspace.console.input").map(value) == "qa-draft-preserved", evidence: ["console-command", "console-draft", "console-page-hidden", "console-page-restored"],
          "Option Cmd L opens/focuses the console; switching pages releases text focus and preserves its unsubmitted command")
    try edit(requireField("workspace.console.input"), text: originalCommand, commit: false)
    try focusCanvas(); try key(34, flags: [.maskAlternate, .maskCommand])
    let consolePanelHidden = try observed("console-inspector-hidden")
    try key(34, flags: [.maskAlternate, .maskCommand])
    _ = try observed("console-inspector-restored")
    check("console-inspector-visibility", !flag(consolePanelHidden, "fieldEditing") && !flag(consolePanelHidden, "inspectorVisible"),
          evidence: ["console-inspector-hidden", "console-inspector-restored"], "After leaving the command field, hiding its inspector preserves nonediting focus and removes its visible panel")

    try choosePage("Process", "处理"); try press("finish.tab.basic"); try scrollInspector(1200)
    try replaceExposure(originalExposure)
    exposureChanged = false
    let final = try observed("final-restored")
    check("source-and-draft-restored", inputUnchanged(initial, final) && numericField().map(value) == originalExposure,
          evidence: ["initial", "final-restored"], "Interactions leave input/preview URLs unchanged and restore the original photo draft")

    // Exercise a separate, reversible edit against the isolated QA fixture.
    // Never choose a destination or save anything outside the QA working set.
    try press("finish.tab.curves")
    try edit(requireField("finish.curve.y"), text: "0.61")
    let curve = try observed("curve-numeric")
    try press("journey.next")
    try press("export.apply-draft")
    try wait("format sheet after applying curve") { find("export.choose-destination") != nil }
    let applied = try observed("export-applied")
    try key(53)
    try wait("format sheet dismissed") { find("export.choose-destination") == nil }
    try focusCanvas()
    try key(6, flags: .maskCommand)
    let undone = try observed("curve-undo")
    try key(6, flags: [.maskCommand, .maskShift])
    let redone = try observed("curve-redo")
    check("curve-apply-export-history", inputUnchanged(initial, curve) && !inputUnchanged(curve, applied) &&
          flag(applied, "attachedSheet") && inputUnchanged(initial, undone) && inputUnchanged(applied, redone),
          evidence: ["curve-numeric", "export-applied", "curve-undo", "curve-redo"],
          "Numeric curve editing commits before export settings. Canvas Cmd-Z and Shift-Cmd-Z restore both versions.")
    let compareApplied = try compareButton()
    guard let center = frame(compareApplied).map({ CGPoint(x: $0.midX, y: $0.midY) }) else {
        throw DriverFailure(description: "Applied comparison needs a visible hold button")
    }
    try mouse(.leftMouseDown, at: center)
    let reference = try observed("curve-committed-before")
    try mouse(.leftMouseUp, at: center)
    let released = try observed("curve-committed-after")
    check("curve-matched-before", flag(reference, "showingOriginal") && !flag(released, "showingOriginal") &&
          inputUnchanged(redone, reference) && inputUnchanged(redone, released) &&
          near(pixelZoom(reference), pixelZoom(released)), evidence: ["curve-committed-before", "curve-committed-after"],
          "Before and after use the same proxy geometry after applying and redoing a curve.")
    try press("workspace.undo")
}

do { try perform() }
catch {
    checks.append(["name": "driver", "status": "fail", "expectation": String(describing: error)])
    fputs("FAIL driver: \(error)\n", stderr)
}
for code in Array(heldKeys) { try? event(code, down: false) }
// Release an interrupted native tracking loop before best-effort restoration.
if let node = find("workspace.compare-hold"), let rect = frame(node) {
    try? mouse(.leftMouseUp, at: CGPoint(x: rect.midX, y: rect.midY))
}
if exposureChanged, let originalExposure,
   NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "dev.photonstack.qualityqa" {
    try? key(53)
    try? choosePage("Process", "处理")
    try? press("finish.tab.basic")
    try? scrollInspector(1200)
    try? replaceExposure(originalExposure)
}
let failures = checks.filter { $0["status"] as? String == "fail" }.count
let summary: [String: Any] = [
    "schemaVersion": 1, "pid": pid, "bundleIdentifier": "dev.photonstack.qualityqa",
    "method": "AX discovery/actions and native CGEvent mouse/key input; application observer is read-only",
    "caseBase": base, "durationSeconds": Date().timeIntervalSince(started),
    "status": failures == 0 ? "pass" : "fail", "passed": checks.count - failures, "failed": failures,
    "skipped": 0, "checks": checks, "checkpoints": checkpoints,
    "canvasFocusEvidence": canvasFocusEvidence, "gestureEvidence": gestureEvidence,
    "unautomatedCoverage": [
        ["case": "cross-launch or multiwindow SceneStorage restoration", "status": "not-automated",
         "reason": "This harness owns one Window scene. Hide/show and focus restoration prove same-scene retention only; restart/two-window restoration requires a restoration-capable harness."],
        ["case": "legacy persisted page raw values", "status": "unit-tested-separately",
         "reason": "WorkspaceInspectorNavigationTests decodes every legacy raw value and verifies canonical reachability; the UI driver does not inject scene state."],
        ["case": "native save acceptance / encoded file output", "status": "not-automated",
         "reason": "This inspector suite does not write exports. NativeFilePanels contract tests and existing export/sidecar transaction tests provide separate evidence."]
    ], "sourceFixture": "isolated synthetic QA display image; not scientific quality evidence"
]
do {
    try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]).write(
        to: URL(fileURLWithPath: base + ".interaction-summary.json"), options: .atomic)
    try Data("done\n".utf8).write(to: URL(fileURLWithPath: base + ".interaction-done"), options: .atomic)
} catch { fputs("Could not write interaction completion: \(error)\n", stderr); exit(1) }
exit(failures == 0 ? 0 : 1)
