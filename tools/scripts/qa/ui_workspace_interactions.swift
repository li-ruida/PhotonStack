import AppKit
import ApplicationServices
import Foundation

// Usage: ui_workspace_interactions <isolated-QA-pid> <output/case-base>
// Run ui_accessibility_prime first. This helper sends native events; the QA
// application only observes them and captures each requested checkpoint.
guard CommandLine.arguments.count == 3, let pid = Int32(CommandLine.arguments[1]), AXIsProcessTrusted() else {
    fputs("Expected a trusted AX client, QA pid, and case base path\n", stderr); exit(1)
}
let base = CommandLine.arguments[2]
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
        Thread.sleep(forTimeInterval: 0.04)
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
    try wait("enabled \(identifier)") {
        guard let node = find(identifier), attribute(node, kAXEnabledAttribute) as? Bool == true else { return false }
        return AXUIElementPerformAction(node, kAXPressAction as CFString) == .success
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
func doubleClickCanvas() throws {
    let (_, rect, method) = try canvasTarget()
    try activate()
    let point = CGPoint(x: rect.midX, y: rect.midY)
    try mouse(.mouseMoved, at: point)
    for count in Int64(1)...2 {
        try mouse(.leftMouseDown, at: point, clickCount: count)
        Thread.sleep(forTimeInterval: 0.035)
        try mouse(.leftMouseUp, at: point, clickCount: count)
        Thread.sleep(forTimeInterval: 0.06)
    }
    gestureEvidence.append(["gesture": "double-click", "target": method,
                            "method": "CGEvent left-down/up twice, mouseEventClickState 1 then 2",
                            "screenPt": ["x": point.x, "y": point.y]])
    Thread.sleep(forTimeInterval: 0.2)
}
func dragCanvas(from report: Snapshot) throws {
    let (_, rect, method) = try canvasTarget()
    let viewport = (report["canvasViewports"] as? [Snapshot])?.first ?? [:]
    guard let clip = viewport["clipBoundsPt"] as? Snapshot,
          let document = viewport["imageSizePt"] as? Snapshot,
          number(document, "width") > number(clip, "width") + 80,
          number(document, "height") > number(clip, "height") + 80 else {
        throw DriverFailure(description: "Pan fixture lacks overflowing document bounds on both axes")
    }
    // Choose the direction with more available document area to avoid edge
    // clamping. Screen Y is opposite to AppKit's window-space mouse delta.
    let left = number(clip, "x") - number(document, "x")
    let right = number(document, "x") + number(document, "width") - number(clip, "x") - number(clip, "width")
    let bottom = number(clip, "y") - number(document, "y")
    let top = number(document, "y") + number(document, "height") - number(clip, "y") - number(clip, "height")
    let start = CGPoint(x: rect.midX, y: rect.midY)
    let end = CGPoint(x: start.x + (right >= left ? -72 : 72), y: start.y + (top >= bottom ? 48 : -48))
    try activate()
    try mouse(.mouseMoved, at: start)
    Thread.sleep(forTimeInterval: 0.05)
    try mouse(.leftMouseDown, at: start)
    Thread.sleep(forTimeInterval: 0.05)
    for step in 1...12 {
        let progress = Double(step) / 12
        try mouse(.leftMouseDragged, at: CGPoint(x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress))
        Thread.sleep(forTimeInterval: 0.02)
    }
    try mouse(.leftMouseUp, at: end)
    gestureEvidence.append(["gesture": "pan", "target": method, "method": "CGEvent left-down, 12 left-dragged events, left-up",
                            "fromScreenPt": ["x": start.x, "y": start.y], "toScreenPt": ["x": end.x, "y": end.y]])
    Thread.sleep(forTimeInterval: 0.2)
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
func perform() throws {
    try wait("LaunchServices QA registration") { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "dev.photonstack.qualityqa" }
    try activate()
    _ = AXUIElementSetAttributeValue(application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    try wait("interaction-ready", timeout: 30) { files.fileExists(atPath: base + ".interaction-ready") }
    try focusCanvas()
    let initial = try snapshot("initial")
    let required = ["focusMode", "sidebarVisible", "inspectorVisible", "showingOriginal", "fieldEditing", "attachedSheet", "currentInputURL", "previewURL", "backingScale", "canvasViewports"]
    guard required.allSatisfy({ initial[$0] != nil }), pixelZoom(initial).isFinite,
          !flag(initial, "attachedSheet"), !flag(initial, "fieldEditing") else {
        throw DriverFailure(description: "Initial snapshot lacks required fields, native canvas, or main-window focus")
    }

    try key(29, flags: .maskCommand)
    let fit = try snapshot("command-fit")
    try key(18, flags: .maskCommand)
    let native = try snapshot("command-native")
    check("command-1", near(pixelZoom(native), 1), evidence: ["command-native"], "1:1 equals scroll magnification × backing scale = 1")
    try key(24, flags: [.maskCommand, .maskShift])
    let plus = try snapshot("command-plus")
    check("command-plus", pixelZoom(plus) > pixelZoom(native) + 0.01, evidence: ["command-native", "command-plus"], "Cmd+ increases pixel magnification")
    try key(27, flags: .maskCommand)
    let minus = try snapshot("command-minus")
    check("command-minus", pixelZoom(minus) < pixelZoom(plus) - 0.01, evidence: ["command-plus", "command-minus"], "Cmd− decreases pixel magnification")
    try key(29, flags: .maskCommand)
    let refit = try snapshot("command-refit")
    check("command-0", near(pixelZoom(fit), pixelZoom(refit)), evidence: ["command-fit", "command-refit"], "Cmd0 restores fitted magnification after explicit zoom")
    try key(6)
    let zNative = try snapshot("z-native")
    try key(6)
    let zFit = try snapshot("z-fit")
    check("z-toggle", near(pixelZoom(zNative), 1) && near(pixelZoom(zFit), pixelZoom(fit)), evidence: ["z-native", "z-fit"], "Z alternates fitted and actual-pixel size")

    try doubleClickCanvas()
    let doubleNative = try snapshot("double-click-native")
    try doubleClickCanvas()
    let doubleFit = try snapshot("double-click-fit")
    check("double-click-zoom", near(pixelZoom(doubleNative), 1) && near(pixelZoom(doubleFit), pixelZoom(zFit)) &&
          inputUnchanged(zFit, doubleNative) && inputUnchanged(zFit, doubleFit),
          evidence: ["z-fit", "double-click-native", "double-click-fit"], "Real double clicks alternate fit / 1:1 without changing the source")
    try key(18, flags: .maskCommand)
    for _ in 0..<6 { try key(24, flags: [.maskCommand, .maskShift]) }
    let panBefore = try snapshot("pan-before")
    try dragCanvas(from: panBefore)
    let panAfter = try snapshot("pan-after")
    let clipBefore = ((panBefore["canvasViewports"] as? [Snapshot])?.first?["clipBoundsPt"] as? Snapshot) ?? [:]
    let clipAfter = ((panAfter["canvasViewports"] as? [Snapshot])?.first?["clipBoundsPt"] as? Snapshot) ?? [:]
    check("native-canvas-pan", abs(number(clipBefore, "x") - number(clipAfter, "x")) > 0.5 &&
          abs(number(clipBefore, "y") - number(clipAfter, "y")) > 0.5 && unchanged(panBefore, panAfter),
          evidence: ["pan-before", "pan-after"], "Real canvas drag changes both clip-origin coordinates at high zoom while retaining zoom and source")
    try key(29, flags: .maskCommand)
    let panRefit = try snapshot("pan-refit")
    check("pan-command-0-restores-fit", near(pixelZoom(panRefit), pixelZoom(fit)) && inputUnchanged(fit, panRefit),
          evidence: ["command-fit", "pan-refit"], "Cmd0 restores fitted magnification after panning")

    // Explicit non-1:1 zoom makes restoration observable even if fit happens to be 1:1.
    try key(18, flags: .maskCommand); try key(27, flags: .maskCommand)
    let peekBefore = try snapshot("space-before")
    try event(49, down: true)
    let peekHeld = try snapshot("space-held")
    try event(49, down: false)
    let peekAfter = try snapshot("space-released")
    check("hold-space", near(pixelZoom(peekHeld), 1) && near(pixelZoom(peekAfter), pixelZoom(peekBefore)) &&
          inputUnchanged(peekBefore, peekHeld) && inputUnchanged(peekBefore, peekAfter),
          evidence: ["space-before", "space-held", "space-released"], "Space shows 1:1 while held, restores zoom on key-up, preserves source")

    // Basic is an untouched display fixture. Generate a real, reversible draft
    // through the same numeric control as the user, so before/after is available.
    let exposure = try focusField()
    let original = attribute(exposure, kAXValueAttribute)
    originalExposure = (original as? String) ?? (original as? NSNumber)?.stringValue
    guard let originalExposure, Double(originalExposure.replacingOccurrences(of: ",", with: ".")) != nil else {
        throw DriverFailure(description: "Exposure field has no restorable numeric value")
    }
    exposureChanged = true
    try replaceExposure("0.25")
    let compareBefore = try snapshot("compare-before")
    try event(42, down: true)
    let compareHeld = try snapshot("compare-held")
    try event(42, down: false)
    let compareAfter = try snapshot("compare-released")
    check("hold-backslash", !flag(compareBefore, "showingOriginal") && flag(compareHeld, "showingOriginal") && !flag(compareAfter, "showingOriginal") &&
          inputUnchanged(compareBefore, compareHeld) && inputUnchanged(compareBefore, compareAfter),
          evidence: ["compare-before", "compare-held", "compare-released"], "Backslash holds before display, restores after, never changes current input or preview URL")

    try key(48)
    let focused = try snapshot("focus-entered")
    check("tab-focus", flag(focused, "focusMode") && !flag(focused, "sidebarVisible") && !flag(focused, "inspectorVisible"),
          evidence: ["compare-released", "focus-entered"], "Tab hides both side panels and enters focus mode")
    try key(53)
    let restored = try snapshot("focus-restored")
    check("escape-focus", !flag(restored, "focusMode") && layoutUnchanged(compareAfter, restored),
          evidence: ["compare-released", "focus-restored"], "Escape restores the prior sidebar and inspector visibility")
    try key(1, flags: [.maskControl, .maskCommand])
    let sidebar = try snapshot("sidebar-toggled")
    try key(1, flags: [.maskControl, .maskCommand])
    let sidebarRestored = try snapshot("sidebar-restored")
    check("control-command-s", flag(sidebar, "sidebarVisible") != flag(restored, "sidebarVisible") && layoutUnchanged(restored, sidebarRestored),
          evidence: ["focus-restored", "sidebar-toggled", "sidebar-restored"], "Ctrl Cmd S toggles sidebar and toggles back")
    try key(34, flags: [.maskAlternate, .maskCommand])
    let inspector = try snapshot("inspector-toggled")
    try key(34, flags: [.maskAlternate, .maskCommand])
    let inspectorRestored = try snapshot("inspector-restored")
    check("option-command-i", flag(inspector, "inspectorVisible") != flag(sidebarRestored, "inspectorVisible") && layoutUnchanged(sidebarRestored, inspectorRestored),
          evidence: ["sidebar-restored", "inspector-toggled", "inspector-restored"], "Option Cmd I toggles inspector and toggles back")

    try key(48)
    let sidebarFocus = try snapshot("focus-sidebar-before")
    try key(1, flags: [.maskControl, .maskCommand])
    let sidebarFocusExit = try snapshot("focus-sidebar-exited")
    check("focus-control-command-s", flag(sidebarFocus, "focusMode") && !flag(sidebarFocus, "sidebarVisible") &&
          !flag(sidebarFocusExit, "focusMode") && flag(sidebarFocusExit, "sidebarVisible") && layoutUnchanged(inspectorRestored, sidebarFocusExit),
          evidence: ["inspector-restored", "focus-sidebar-before", "focus-sidebar-exited"], "Ctrl Cmd S inside focus mode exits focus and shows the sidebar")
    try key(48)
    let inspectorFocus = try snapshot("focus-inspector-before")
    try key(34, flags: [.maskAlternate, .maskCommand])
    let inspectorFocusExit = try snapshot("focus-inspector-exited")
    check("focus-option-command-i", flag(inspectorFocus, "focusMode") && !flag(inspectorFocus, "inspectorVisible") &&
          !flag(inspectorFocusExit, "focusMode") && flag(inspectorFocusExit, "inspectorVisible") && layoutUnchanged(inspectorRestored, inspectorFocusExit),
          evidence: ["inspector-restored", "focus-inspector-before", "focus-inspector-exited"], "Option Cmd I inside focus mode exits focus and shows the inspector")

    for (name, code) in [("z", CGKeyCode(6)), ("space", 49), ("backslash", 42), ("tab", 48)] {
        _ = try focusField()
        let before = try snapshot("field-\(name)-before")
        try event(code, down: true)
        let during = try snapshot("field-\(name)-during")
        try event(code, down: false)
        check("field-\(name)-isolation", flag(before, "fieldEditing") && unchanged(before, during),
              evidence: ["field-\(name)-before", "field-\(name)-during"], "\(name) while editing numeric text does not invoke canvas or layout shortcuts")
        // Discard invalid text and preserve the valid draft for the next case.
        try replaceExposure("0.25")
    }

    try focusCanvas()
    try key(18, flags: .maskCommand); try key(27, flags: .maskCommand)
    try press("finish.tab.advanced")
    try press("ghs.open")
    try wait("real GHS sheet to finish its initial task", timeout: 30) {
        find("tool-sheet.ghs.close").map { attribute($0, kAXEnabledAttribute) as? Bool == true } ?? false
    }
    let sheet = try snapshot("sheet-open")
    check("real-tool-sheet", flag(sheet, "attachedSheet"), evidence: ["sheet-open"], "Actual production GHS sheet is attached")
    let sheetKeys: [(String, CGKeyCode, CGEventFlags)] = [
        ("command-1", 18, .maskCommand), ("command-plus", 24, [.maskCommand, .maskShift]),
        ("z", 6, []), ("space", 49, []), ("backslash", 42, []), ("tab", 48, []),
        ("search", 3, .maskCommand), ("sidebar", 1, [.maskControl, .maskCommand]), ("inspector", 34, [.maskAlternate, .maskCommand])
    ]
    for (name, code, flags) in sheetKeys {
        try event(code, down: true, flags: flags)
        let during = try snapshot("sheet-\(name)")
        try event(code, down: false, flags: flags)
        check("sheet-\(name)-isolation", flag(during, "attachedSheet") && unchanged(sheet, during),
              evidence: ["sheet-open", "sheet-\(name)"], "\(name) with an attached tool sheet does not alter parent canvas, source, or panel visibility")
    }
    try key(53)
    try wait("GHS Escape dismissal") { !descendants(application).contains { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole } }
    let dismissed = try snapshot("sheet-dismissed")
    check("sheet-escape", !flag(dismissed, "attachedSheet") && unchanged(sheet, dismissed), evidence: ["sheet-open", "sheet-dismissed"], "Escape dismisses tool while retaining parent state")
    try press("finish.tab.basic")
    try replaceExposure(originalExposure)
    exposureChanged = false
    let final = try snapshot("final-restored")
    check("source-preserved", inputUnchanged(initial, final), evidence: ["initial", "final-restored"], "Canvas and panel interactions preserve model input and preview URLs")
    let finalValue = numericField().flatMap { attribute($0, kAXValueAttribute) }
    let finalText = (finalValue as? String) ?? (finalValue as? NSNumber)?.stringValue ?? ""
    check("exposure-restored", finalText == originalExposure, evidence: ["final-restored"], "Exposure numeric field is restored to its original value \(originalExposure)")

    try focusCanvas()
    try key(48)
    let hidden = try snapshot("search-hidden")
    try key(3, flags: .maskCommand)
    let search = try snapshot("search-focused")
    check("command-f", flag(hidden, "focusMode") && !flag(search, "focusMode") &&
          flag(search, "sidebarVisible") && flag(search, "fieldEditing") && find("sidebar.search") != nil,
          evidence: ["search-hidden", "search-focused"], "Cmd F reveals and focuses asset search")
    guard flag(search, "fieldEditing") else { throw DriverFailure(description: "Asset search did not receive focus") }
    try type("not-present")
    let empty = try snapshot("search-empty")
    check("search-preserves-preview", find("sidebar.search.empty") != nil && inputUnchanged(final, empty),
          evidence: ["search-empty"], "Filtering to an empty list preserves the preview")
    try key(53)
    let cleared = try snapshot("search-cleared")
    check("search-escape", !flag(cleared, "fieldEditing") && find("sidebar.search.empty") == nil && inputUnchanged(final, cleared),
          evidence: ["search-cleared"], "Escape clears the query and leaves the field")
    try key(3, flags: .maskCommand)
    try type("Light-0003")
    try key(36)
    let selected = try snapshot("search-submitted")
    check("search-return", !flag(selected, "fieldEditing") &&
          (selected["previewURL"] as? String)?.hasSuffix("Light-0003.png") == true,
          evidence: ["search-submitted"], "Return selects the first matching original")

}

do { try perform() }
catch {
    checks.append(["name": "driver", "status": "fail", "expectation": String(describing: error)])
    fputs("FAIL driver: \(error)\n", stderr)
}
for code in Array(heldKeys) { try? event(code, down: false) }
if exposureChanged, let originalExposure {
    // Best effort restoration is still restricted to the verified QA process.
    if NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "dev.photonstack.qualityqa" {
        try? key(53)
        try? press("finish.tab.basic")
        try? replaceExposure(originalExposure)
    }
}
let failures = checks.filter { $0["status"] as? String == "fail" }.count
let summary: [String: Any] = [
    "schemaVersion": 1, "pid": pid, "bundleIdentifier": "dev.photonstack.qualityqa",
    "method": "AX control discovery/focus/press and native CGEvent keyboard/mouse input; no application state setters",
    "caseBase": base, "durationSeconds": Date().timeIntervalSince(started),
    "status": failures == 0 ? "pass" : "fail", "passed": checks.count - failures, "failed": failures,
    "skipped": 0, "checks": checks, "checkpoints": checkpoints, "canvasFocusEvidence": canvasFocusEvidence, "gestureEvidence": gestureEvidence,
    "unautomatedCoverage": [["gesture": "trackpad pinch", "status": "not-automated",
        "reason": "No public CGEvent API is available to synthesize a native trackpad magnify event; keyboard zoom is not counted as pinch coverage.",
        "codeInspection": "NativePreviewScrollView.magnify(with:) still calls super.magnify(with:) and then reports userMagnificationChanged; this helper does not alter the implementation.",
        "source": "packages/PhotonStackUI/Sources/NativeImagePreview.swift"]],
    "sourceFixture": "isolated synthetic QA display image; not scientific quality evidence"
]
do {
    try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]).write(
        to: URL(fileURLWithPath: base + ".interaction-summary.json"), options: .atomic)
    try Data("done\n".utf8).write(to: URL(fileURLWithPath: base + ".interaction-done"), options: .atomic)
} catch { fputs("Could not write interaction completion: \(error)\n", stderr); exit(1) }
exit(failures == 0 ? 0 : 1)
