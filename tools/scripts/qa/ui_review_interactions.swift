import AppKit
import ApplicationServices
import Foundation
import CryptoKit

// Usage: ui_review_interactions <isolated-QA-pid> <output/case-base> <en|zh> <standard|minimum>
// Run ui_accessibility_prime first. This helper sends native events; the QA
// application only observes them and captures each requested checkpoint.
guard CommandLine.arguments.count == 5, let pid = Int32(CommandLine.arguments[1]), AXIsProcessTrusted() else {
    fputs("Expected a trusted AX client, QA pid, and case base path\n", stderr); exit(1)
}
let base = CommandLine.arguments[2]
let chinese = CommandLine.arguments[3] == "zh"
let minimumSheet = CommandLine.arguments[4] == "minimum"
let application = AXUIElementCreateApplication(pid)
let files = FileManager.default
let started = Date()
var checks: [[String: Any]] = []
var checkpoints: [String] = []
var canvasFocusEvidence: [[String: Any]] = []
var gestureEvidence: [[String: Any]] = []
var heldKeys: Set<CGKeyCode> = []
var heldMousePoint: CGPoint?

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
func ancestors(_ node: AXUIElement) -> [AXUIElement] {
    var result: [AXUIElement] = []
    var current = node
    for _ in 0..<40 {
        guard let raw = attribute(current, kAXParentAttribute), CFGetTypeID(raw) == AXUIElementGetTypeID() else { break }
        let parent = unsafeBitCast(raw, to: AXUIElement.self)
        guard !result.contains(where: { CFEqual($0, parent) }) else { break }
        result.append(parent)
        current = parent
    }
    return result
}
func rectEvidence(_ rect: CGRect) -> Snapshot {
    ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
}
func visibleGeometry(_ node: AXUIElement) -> Snapshot {
    let role = attribute(node, kAXRoleAttribute) as? String ?? ""
    var clippingAncestors: [AXUIElement] = []
    for ancestor in ancestors(node) {
        let ancestorRole = attribute(ancestor, kAXRoleAttribute) as? String ?? ""
        if ancestorRole == kAXScrollAreaRole { clippingAncestors.append(ancestor) }
        if [kAXWindowRole, kAXSheetRole, "AXPopover"].contains(ancestorRole) {
            clippingAncestors.append(ancestor)
            // A sheet/popover may extend outside its owning workspace window.
            // That owner's frame is not a clip for this separate surface.
            break
        }
    }
    let clips = clippingAncestors.compactMap(frame)
    let hasScrollViewport = clippingAncestors.contains { attribute($0, kAXRoleAttribute) as? String == kAXScrollAreaRole }
    let bounds = frame(node)
    let visible = bounds.map { rect in
        rect.height >= 9 && hasScrollViewport && !clips.isEmpty && clips.count == clippingAncestors.count &&
        clips.allSatisfy { $0.insetBy(dx: -1, dy: -1).contains(rect) } &&
        attribute(node, "AXHidden") as? Bool != true
    } ?? false
    return ["identifier": attribute(node, kAXIdentifierAttribute) as? String ?? "", "role": role,
            "labels": labels(node), "value": value(node), "frameScreenPt": bounds.map(rectEvidence) ?? [:],
            "ancestorClipsScreenPt": clips.map(rectEvidence), "hasScrollViewport": hasScrollViewport, "fullyVisible": visible]
}
func activate() throws {
    guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "dev.photonstack.qualityqa" else {
        throw DriverFailure(description: "Refusing input to an unverified QA process")
    }
    if app.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { return }
    _ = app.activate(options: [])
    try wait("isolated QA to become active", timeout: 5) { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
}
// A system overlay can cover part of an AX frame while the QA app is active.
func visiblePoint(in rect: CGRect) throws -> CGPoint {
    let system = AXUIElementCreateSystemWide()
    for y in [0.5, 0.85, 0.15] {
        for x in [0.5, 0.85, 0.15] {
            let point = CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
            var hit: AXUIElement?
            var owner: pid_t = 0
            if AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
               let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid {
                return point
            }
        }
    }
    throw DriverFailure(description: "No exposed QA click point in \(rect)")
}
func click(_ node: AXUIElement) throws {
    guard let rect = frame(node) else { throw DriverFailure(description: "AX target has no visible frame") }
    try activate()
    let point = try visiblePoint(in: rect)
    let evidence: [String: Any] = [
        "kind": "click", "identifier": attribute(node, kAXIdentifierAttribute) as? String ?? "",
        "role": attribute(node, kAXRoleAttribute) as? String ?? "", "labels": labels(node),
        "frameScreenPt": ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height],
        "clickScreenPt": ["x": point.x, "y": point.y], "mouseDownClickCount": 1, "mouseUpClickCount": 1,
    ]
    gestureEvidence.append(evidence)
    if let data = try? JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]),
       let line = String(data: data, encoding: .utf8) { fputs("CLICK \(line)\n", stderr) }
    // A real click is needed to transfer the native field editor / first responder.
    // Its location is obtained from this verified process's AX tree only.
    for kind in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)
        event?.flags = []
        if kind == .leftMouseDown || kind == .leftMouseUp { event?.setIntegerValueField(.mouseEventClickState, value: 1) }
        event?.post(tap: .cghidEventTap)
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
    // Allow this single posted event to reach AppKit before the independent
    // checkpoint file request. Never resend a key to manufacture a pass.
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

func supportedActions(_ node: AXUIElement) -> [String] {
    var result: CFArray?
    return AXUIElementCopyActionNames(node, &result) == .success ? result as? [String] ?? [] : []
}
func value(_ node: AXUIElement) -> String {
    let raw = attribute(node, kAXValueAttribute)
    return (raw as? String) ?? (raw as? NSNumber)?.stringValue ?? ""
}
func labels(_ node: AXUIElement) -> [String] {
    [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute].compactMap { attribute(node, $0) as? String }
}
func text(_ en: String, _ zh: String) -> String { chinese ? zh : en }
func requireNode(_ identifier: String, actionable: Bool = false) throws -> AXUIElement {
    var node: AXUIElement?
    try wait("review control \(identifier)") {
        node = descendants(application).first {
            attribute($0, kAXIdentifierAttribute) as? String == identifier &&
            (!actionable || supportedActions($0).contains(kAXPressAction))
        }
        return node != nil
    }
    guard let node else { throw DriverFailure(description: "Missing \(identifier)") }
    return node
}
func search(_ query: String) throws {
    let node = try requireNode("review.search")
    _ = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    try click(node); try key(0, flags: .maskCommand)
    if query.isEmpty { try key(51) } else { try type(query) }
    Thread.sleep(forTimeInterval: 0.3)
}
func mouse(_ kind: CGEventType, at point: CGPoint) throws {
    if kind != .leftMouseUp { try activate() }
    let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)
    event?.flags = []
    event?.post(tap: .cghidEventTap)
    if kind == .leftMouseDown || kind == .leftMouseDragged { heldMousePoint = point }
    if kind == .leftMouseUp { heldMousePoint = nil }
}
func snapshot(_ name: String) throws -> Snapshot {
    let output = URL(fileURLWithPath: base + "-" + name + ".json")
    guard !files.fileExists(atPath: output.path) else { throw DriverFailure(description: "Stale checkpoint \(name)") }
    try JSONSerialization.data(withJSONObject: ["name": name]).write(to: URL(fileURLWithPath: base + ".interaction-request.json"), options: .atomic)
    try wait("checkpoint \(name)", timeout: 30) { files.fileExists(atPath: output.path) }
    guard let report = try JSONSerialization.jsonObject(with: Data(contentsOf: output)) as? Snapshot,
          (report["pid"] as? NSNumber)?.int32Value == pid else { throw DriverFailure(description: "Invalid checkpoint pid") }
    checkpoints.append(name)
    return report
}
func number(_ object: Snapshot, _ key: String) -> Double { (object[key] as? NSNumber)?.doubleValue ?? .nan }
func flag(_ object: Snapshot, _ key: String) -> Bool { object[key] as? Bool ?? false }
func near(_ a: Double, _ b: Double, tolerance: Double = 0.005) -> Bool { a.isFinite && b.isFinite && abs(a - b) <= tolerance }
func table(_ report: Snapshot) -> Snapshot { (report["reviewTables"] as? [Snapshot])?.first ?? [:] }
func image(_ report: Snapshot) -> Snapshot { (report["reviewImages"] as? [Snapshot])?.first ?? [:] }
func hash(_ report: Snapshot) -> String { image(report)["pixelSHA256"] as? String ?? "" }
func zoom(_ report: Snapshot) -> Double { number(image(report), "pixelZoom") }
func overrides(_ report: Snapshot) -> [String: String] { report["reviewOverrides"] as? [String: String] ?? [:] }
func canonicalPath(_ report: Snapshot, _ path: String) -> String {
    (report["canonicalReviewPaths"] as? [String: String])?[path] ?? path
}
func decision(_ report: Snapshot, _ path: String) -> String { overrides(report)[canonicalPath(report, path)] ?? "auto" }
func frames(_ report: Snapshot) -> [Snapshot] { (report["analysis"] as? Snapshot)?["frames"] as? [Snapshot] ?? [] }
func cells(_ report: Snapshot) -> [Snapshot] { (table(report)["realizedCells"] as? [Snapshot] ?? []).sorted { number($0, "row") < number($1, "row") } }
func path(_ cell: Snapshot) -> String { (cell["help"] as? String ?? "").components(separatedBy: "\n").first ?? "" }
func paths(_ report: Snapshot) -> [String] { cells(report).map(path) }
func selectedPaths(_ report: Snapshot) -> Set<String> {
    let selected = Set((table(report)["selectedRows"] as? [Int]) ?? [])
    return Set(cells(report).filter { selected.contains(Int(number($0, "row"))) }.map(path))
}
func referenceShown(_ report: Snapshot) -> Bool {
    let control = (report["reviewReferenceControls"] as? [Snapshot])?.first ?? [:]
    return control["value"] as? String == text("Reference frame", "参考帧")
}
func dataEqual(_ a: Any?, _ b: Any?) -> Bool {
    guard let a, let b, JSONSerialization.isValidJSONObject(a), JSONSerialization.isValidJSONObject(b),
          let x = try? JSONSerialization.data(withJSONObject: a, options: .sortedKeys),
          let y = try? JSONSerialization.data(withJSONObject: b, options: .sortedKeys) else { return false }
    return x == y
}
func inputUnchanged(_ a: Snapshot, _ b: Snapshot) -> Bool {
    (a["currentInputURL"] as? String) == (b["currentInputURL"] as? String) &&
    (a["previewURL"] as? String) == (b["previewURL"] as? String) && dataEqual(a["editGraph"], b["editGraph"])
}
func displayOnly(_ a: Snapshot, _ b: Snapshot) -> Bool { inputUnchanged(a, b) && overrides(a) == overrides(b) }
func check(_ name: String, _ passed: Bool, _ evidence: [String], _ expectation: String) {
    checks.append(["name": name, "status": passed ? "pass" : "fail", "evidence": evidence, "expectation": expectation])
    fputs("\(passed ? "PASS" : "FAIL") \(name): \(expectation)\n", stderr)
}
func focusTable(frameIndex: Int? = nil) throws {
    let node = try requireNode("review.frames")
    if let frameIndex {
        let cell = try requireNode("review.frame.\(frameIndex)")
        _ = AXUIElementPerformAction(cell, "AXScrollToVisible" as CFString)
        try click(cell)
    } else {
        _ = AXUIElementSetAttributeValue(node, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }
    Thread.sleep(forTimeInterval: 0.15)
}
func chooseScope(_ scope: String) throws {
    if scope == "kept" || scope == "excluded" { try press("review.filter." + scope); return }
    try press("review.filter.more")
    let title = scope == "all" ? text("All", "全部") : scope == "manual" ? text("Manual", "手动标记") : text("Attention", "需关注")
    var entry: AXUIElement?
    try wait("scope menu \(title)") {
        entry = descendants(application).first { node in
            attribute(node, kAXRoleAttribute) as? String == kAXMenuItemRole &&
            labels(node).contains(where: { $0 == title || $0.hasPrefix(title + " ") })
        }
        return entry != nil
    }
    guard let entry, AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success else {
        throw DriverFailure(description: "Could not select scope \(scope)")
    }
    Thread.sleep(forTimeInterval: 0.3)
}
func page(_ settings: Bool) throws {
    try activate()
    let title = settings ? text("Settings", "参数") : text("Review", "审片")
    var node: AXUIElement?
    try wait("review page \(title)") {
        node = descendants(application).first { attribute($0, kAXRoleAttribute) as? String == kAXRadioButtonRole && labels($0).contains(title) }
        return node != nil
    }
    guard let node, AXUIElementPerformAction(node, kAXPressAction as CFString) == .success else { throw DriverFailure(description: "Page action failed") }
    Thread.sleep(forTimeInterval: 0.3)
}
func imageReady(_ checkpoint: String) throws -> Snapshot {
    try wait("current and reference decodes", timeout: 40) { find("review.preview.loading") == nil && find("review.preview.error") == nil }
    Thread.sleep(forTimeInterval: 0.35)
    let report = try snapshot(checkpoint)
    guard !hash(report).isEmpty, zoom(report).isFinite else { throw DriverFailure(description: "No actual native review pixels at \(checkpoint)") }
    return report
}
func sortCorrect(_ report: Snapshot, key: String) -> Bool {
    let descriptors = table(report)["sortDescriptors"] as? [Snapshot] ?? []
    guard let sort = descriptors.first, sort["key"] as? String == key,
          let ascending = sort["ascending"] as? Bool,
          cells(report).count == Int(number(table(report), "rowCount")) else { return false }
    let byPath = Dictionary(uniqueKeysWithValues: frames(report).compactMap { f -> (String, Snapshot)? in
        guard let path = f["input"] as? String else { return nil }; return (path, f)
    })
    let ordered = paths(report).compactMap { byPath[$0] }
    guard ordered.count == paths(report).count else { return false }
    let field = key == "capture" ? "index" : key == "noise" ? "noiseRatio" : key
    for (a, b) in zip(ordered, ordered.dropFirst()) {
        let x = number(a, field), y = number(b, field)
        guard x.isFinite && y.isFinite else { return false }
        if x == y {
            if key != "capture" && number(a, "index") >= number(b, "index") { return false }
        } else if ascending ? x > y : x < y { return false }
    }
    return true
}
func nativeReferenceControl() throws -> AXUIElement {
    let node = try requireNode("review.compare-reference", actionable: true)
    guard attribute(node, kAXEnabledAttribute) as? Bool == true else { throw DriverFailure(description: "Reference is not available for the chosen nonreference frame") }
    return node
}
var mutationUndoCount = 0
var sourceFingerprints: [String: String] = [:]
var preflightEvidence: [[String: Any]] = []
func sourceDigest(_ path: String) throws -> String {
    guard URL(fileURLWithPath: path).lastPathComponent.hasPrefix("Synthetic-Nebula-Session-") else {
        throw DriverFailure(description: "Unexpected non-QA input in review fixture")
    }
    return SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path))).map { String(format: "%02x", $0) }.joined()
}
func mark(_ code: CGKeyCode, named name: String, expected: String, baseline: Snapshot, selected: String) throws -> Snapshot {
    try focusTable()
    try key(code)
    mutationUndoCount += 1
    let after = try snapshot(name)
    var expectedOverrides = overrides(baseline)
    expectedOverrides[canonicalPath(baseline, selected)] = expected == "auto" ? nil : expected
    check(name, overrides(after) == expectedOverrides && selectedPaths(after) == [selected] && inputUnchanged(baseline, after), [name],
          "Table command changes only the intended path to \(expected), retaining its selection and processing input")
    return after
}
func awaitPreflight(_ phase: String, expectedHeaders: Int, total: Int) throws {
    var completed: String?
    try wait("preflight \(phase) completed \(expectedHeaders) / \(total) headers", timeout: 45) {
        guard let refresh = find("deep-sky.preflight-refresh"),
              attribute(refresh, kAXEnabledAttribute) as? Bool == true,
              let result = find("deep-sky.preflight.completed") else { return false }
        completed = (labels(result) + [value(result)]).first { $0.contains("\(expectedHeaders) / \(total)") }
        return completed != nil
    }
    preflightEvidence.append(["phase": phase, "completedHeaderText": completed ?? ""])
}

// Only move a generated source inside this QA bundle's private fixture root.
// A changed header count proves a fresh CLI check even when all seven headers
// were read before the first accessibility poll.
func withUnavailableReviewFixture(_ input: String, action: () throws -> Void) throws {
    let source = URL(fileURLWithPath: input).resolvingSymlinksInPath()
    guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "dev.photonstack.qualityqa",
          let bundleURL = app.bundleURL, let bundle = Bundle(url: bundleURL),
          let root = bundle.object(forInfoDictionaryKey: "PhotonStackQADataRoot") as? String,
          source.path.hasPrefix(URL(fileURLWithPath: root).resolvingSymlinksInPath().path + "/"),
          source.lastPathComponent.hasPrefix("Synthetic-Nebula-Session-"), source.pathExtension.lowercased() == "fits" else {
        throw DriverFailure(description: "Unexpected QA preflight fixture")
    }
    let offline = source.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    try files.moveItem(at: source, to: offline)
    do { try action() } catch {
        try files.moveItem(at: offline, to: source)
        throw error
    }
    try files.moveItem(at: offline, to: source)
}
func preflightGeometry(_ phase: String) throws -> Bool {
    let ids = ["source", "temporary", "output", "available"].map { "deep-sky.preflight.metric." + $0 }
        + ["deep-sky.preflight.completed"]
    var evidence: [Snapshot] = []
    for id in ids {
        let node = try requireNode(id)
        let geometry = visibleGeometry(node)
        evidence.append(geometry)
    }
    let passed = evidence.allSatisfy { entry in
        flag(entry, "fullyVisible") && entry["role"] as? String == kAXStaticTextRole &&
            !(entry["value"] as? String ?? "").isEmpty
    }
    // The native disclosure's AX hit frame hangs left of its visible arrow.
    // Preserve that frame as evidence; test its actual action separately rather
    // than treating its hit region as rendered text clipping.
    let methodGeometry = visibleGeometry(try requireNode("deep-sky.preflight.method", actionable: true))
    preflightEvidence.append(["phase": phase, "kind": "visible-geometry", "elements": evidence,
                              "methodNativeHitGeometry": methodGeometry, "passed": passed])
    if let data = try? JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]),
       let line = String(data: data, encoding: .utf8) { fputs("PREFLIGHT_GEOMETRY \(phase) \(line)\n", stderr) }
    return passed
}
func exercisePreflightMethod() throws -> Bool {
    let node = try requireNode("deep-sky.preflight.method", actionable: true)
    let initialState = value(node)
    let actions = supportedActions(node)
    let semanticMatch = attribute(node, kAXRoleAttribute) as? String == kAXDisclosureTriangleRole &&
        labels(node).contains(text("About this estimate", "关于此估算")) &&
        attribute(node, kAXEnabledAttribute) as? Bool == true && actions.contains(kAXPressAction)
    guard semanticMatch, initialState == "0" || initialState == "1" else {
        throw DriverFailure(description: "Preflight method lacks its expected native disclosure role, label, action or expanded state")
    }
    if initialState == "1" {
        try press("deep-sky.preflight.method")
        try wait("preflight method initially collapsed") { value(node) == "0" }
    }
    try press("deep-sky.preflight.method")
    try wait("preflight method expanded") { value(node) == "1" }
    let expandedValue = value(node)
    let expandedGeometry = visibleGeometry(node)
    let expanded = try snapshot("preflight-method-expanded")
    try press("deep-sky.preflight.method")
    try wait("preflight method collapsed") { value(node) == "0" }
    let collapsedValue = value(node)
    let collapsed = try snapshot("preflight-method-collapsed")
    preflightEvidence.append(["kind": "method-native-disclosure", "initialExpandedValue": initialState,
                              "expandedValue": expandedValue, "collapsedValue": collapsedValue,
                              "supportedActions": actions, "nativeHitGeometry": expandedGeometry])
    return semanticMatch && expandedValue == "1" && collapsedValue == "0" &&
        flag(expanded, "popover") && flag(collapsed, "popover") && displayOnly(expanded, collapsed)
}
func revealMeasurementRecords(for chosen: Snapshot) throws -> Bool {
    let disclosure = try requireNode("review.detail.measurements", actionable: true)
    let initialExpanded = value(disclosure)
    guard initialExpanded == "0" || initialExpanded == "1" else {
        throw DriverFailure(description: "Measurement disclosure has no native expanded state")
    }
    if initialExpanded == "0" { try press("review.detail.measurements") }
    try wait("measurement disclosure expanded") { value(disclosure) == "1" }
    guard let scroll = ancestors(disclosure).first(where: { attribute($0, kAXRoleAttribute) as? String == kAXScrollAreaRole }),
          let viewport = frame(scroll) else { throw DriverFailure(description: "Measurement detail has no native scroll viewport") }
    var expected: [String] = []
    if chosen["fwhmEstimator"] as? String == "native-gaussian-v1" {
        expected.append(text("Native Gaussian fits · \(Int(number(chosen, "starShapeCount"))) star-shape samples",
                             "原尺寸高斯拟合 · \(Int(number(chosen, "starShapeCount"))) 颗有效星形样本"))
    } else if flag(chosen, "starsMeasured") {
        expected.append(text("Historical width estimate. Analyze again for a native measurement.", "历史星宽估计；重新分析可获取原尺寸测量。"))
    }
    if flag(chosen, "temporalAvailable") {
        expected.append(String(format: text("Positive residual %.3f%% · negative %.3f%%", "正残差 %.3f%% · 负残差 %.3f%%"),
                               number(chosen, "positiveFraction") * 100, number(chosen, "negativeFraction") * 100))
    }
    guard !expected.isEmpty else { throw DriverFailure(description: "Fixture has no expected measurement records") }
    func recordEvidence() -> [Snapshot] {
        let textNodes = descendants(scroll).filter { attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole }
        return expected.map { expected in
            guard let node = textNodes.first(where: { value($0) == expected || labels($0).contains(expected) }) else {
                return ["expected": expected, "fullyVisible": false]
            }
            var result = visibleGeometry(node)
            result["expected"] = expected
            return result
        }
    }
    // Real wheel input is aimed at the outer detail viewport's bottom margin,
    // below the image, so its nested pan/zoom scroll view cannot consume it.
    let point = CGPoint(x: viewport.maxX - 12, y: viewport.maxY - 12)
    var evidence = recordEvidence()
    var scrollSteps = 0
    while scrollSteps < 12 && !evidence.allSatisfy({ flag($0, "fullyVisible") }) {
        try activate()
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -4, wheel2: 0, wheel3: 0)
        event?.flags = []
        event?.location = point
        event?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.2)
        scrollSteps += 1
        evidence = recordEvidence()
    }
    gestureEvidence.append(["kind": "measurement-record-scroll", "initialExpanded": initialExpanded,
                            "wheelSteps": scrollSteps, "pointScreenPt": ["x": point.x, "y": point.y],
                            "viewportScreenPt": rectEvidence(viewport), "records": evidence])
    return value(disclosure) == "1" && evidence.allSatisfy { flag($0, "fullyVisible") }
}
func resizeToMinimum(from report: Snapshot) throws {
    guard let minimum = report["reviewMinimumContentPt"] as? Snapshot,
          let sheet = descendants(application).first(where: { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }),
          let rect = frame(sheet), number(minimum, "width") > 0, number(minimum, "height") > 0 else {
        throw DriverFailure(description: "Native review sheet minimum/AX frame unavailable")
    }
    let from = CGPoint(x: rect.maxX - 2, y: rect.maxY - 2)
    // Drag slightly beyond the declared minimum to exercise AppKit clamping;
    // do not use AXSize (its sheet setter can double the requested delta).
    let to = CGPoint(x: from.x + number(minimum, "width") - rect.width - 30,
                     y: from.y + number(minimum, "height") - rect.height - 30)
    try mouse(.mouseMoved, at: from); Thread.sleep(forTimeInterval: 0.1)
    try mouse(.leftMouseDown, at: from); Thread.sleep(forTimeInterval: 0.1)
    for step in 1...12 {
        let fraction = Double(step) / 12
        try mouse(.leftMouseDragged, at: CGPoint(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction))
        Thread.sleep(forTimeInterval: 0.02)
    }
    try mouse(.leftMouseUp, at: to); Thread.sleep(forTimeInterval: 0.4)
    gestureEvidence.append(["gesture": "review-sheet-minimum", "method": "real bottom-right corner drag",
                            "fromScreenPt": ["x": from.x, "y": from.y], "toScreenPt": ["x": to.x, "y": to.y]])
}
func perform() throws {
    try activate()
    _ = AXUIElementSetAttributeValue(application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    try wait("review observer ready", timeout: 45) { files.fileExists(atPath: base + ".interaction-ready") }
    if minimumSheet {
        let beforeResize = try snapshot("sheet-before-minimum")
        try resizeToMinimum(from: beforeResize)
        let afterResize = try snapshot("sheet-minimum")
        let before = beforeResize["reviewContentPt"] as? Snapshot ?? [:]
        let actual = afterResize["reviewContentPt"] as? Snapshot ?? [:]
        let minimum = afterResize["reviewMinimumContentPt"] as? Snapshot ?? [:]
        check("native-sheet-minimum", number(before, "width") > number(minimum, "width") + 2 &&
              number(before, "height") > number(minimum, "height") + 2 &&
              near(number(actual, "width"), number(minimum, "width"), tolerance: 2) &&
              near(number(actual, "height"), number(minimum, "height"), tolerance: 2), ["sheet-before-minimum", "sheet-minimum"],
              "Real corner drag reaches the review sheet's declared native content minimum")
    }
    try chooseScope("all")
    let initial = try imageReady("initial")
    guard let analysis = initial["analysis"] as? Snapshot, flag(analysis, "success"), frames(initial).count >= 3,
          initial["reviewOverrides"] is [String: String], overrides(initial).isEmpty, (initial["currentInputURL"] as? String)?.isEmpty == false,
          flag(initial, "attachedSheet"), cells(initial).count == frames(initial).count else {
        throw DriverFailure(description: "QA requires a current successful report and all seven synthetic table rows realized")
    }
    for frame in frames(initial) {
        guard let path = frame["input"] as? String else { throw DriverFailure(description: "Report has no path") }
        sourceFingerprints[path] = try sourceDigest(path)
    }
    let columns = table(initial)["columns"] as? [Snapshot] ?? []
    let clip = table(initial)["clipRectPt"] as? Snapshot ?? [:]
    check("native-columns-fit", columns.compactMap { $0["id"] as? String } == ["exposure", "fwhm", "eccentricity", "noise"] &&
          columns.reduce(0) { $0 + number($1, "width") } <= number(clip, "width") + 1 && !flag(table(initial), "horizontalScroller"), ["initial"],
          "Four actual native columns fit the list clip width without a horizontal scroller")
    guard let chosen = frames(initial).first(where: { flag($0, "usable") && !flag($0, "reference") }),
          let chosenPath = chosen["input"] as? String else { throw DriverFailure(description: "No usable nonreference QA frame") }
    let chosenIndex = Int(number(chosen, "index"))
    try focusTable(frameIndex: chosenIndex)
    let selected = try imageReady("selected-nonreference")
    let selectionMatches = selectedPaths(selected) == [chosenPath] && flag(table(selected), "focused")
    check("native-selection", selectionMatches, ["selected-nonreference"], "Real cell click selects the intended input path and gives the native table first responder")
    guard selectionMatches else {
        throw DriverFailure(description: "Stopping after native-selection precondition failed: expected \(chosenPath), actual \(selectedPaths(selected).sorted()), tableFocused=\(flag(table(selected), "focused")); dependent checks were not run")
    }

    for sort in ["capture", "fwhm", "eccentricity", "noise"] {
        var firstDirection: Bool?
        for pass in 1...2 {
            let header = try requireNode("review.sort." + sort)
            try click(header)
            let name = "sort-\(sort)-\(pass)"
            let state = try snapshot(name)
            let direction = ((table(state)["sortDescriptors"] as? [Snapshot])?.first)?["ascending"] as? Bool
            check(name, sortCorrect(state, key: sort) && selectedPaths(state) == [chosenPath] &&
                  (pass == 1 || (direction != nil && direction != firstDirection)), [name],
                  "Header click sorts recorded numeric values, preserves capture-order ties and the selected path, and reverses on the second click")
            if pass == 1 { firstDirection = direction }
        }
    }
    try click(requireNode("review.sort.capture"))
    let ordered = try snapshot("navigation-before")
    let order = paths(ordered)
    guard let position = order.firstIndex(of: chosenPath), position + 1 < order.count else { throw DriverFailure(description: "Navigation fixture starts at final row") }
    try focusTable(); try key(124)
    let next = try snapshot("navigation-next")
    try key(123)
    let previous = try snapshot("navigation-previous")
    check("table-arrow-navigation", selectedPaths(next) == [order[position + 1]] && selectedPaths(previous) == [chosenPath] &&
          displayOnly(ordered, next) && displayOnly(ordered, previous), ["navigation-before", "navigation-next", "navigation-previous"],
          "Plain right/left move through the currently sorted path order without editing decisions")

    let keep = try mark(35, named: "key-p-keep", expected: "keep", baseline: selected, selected: chosenPath)
    let reject = try mark(7, named: "key-x-exclude", expected: "reject", baseline: selected, selected: chosenPath)
    let auto = try mark(32, named: "key-u-auto", expected: "auto", baseline: selected, selected: chosenPath)
    check("plain-key-cycle", decision(keep, chosenPath) == "keep" && decision(reject, chosenPath) == "reject" &&
          decision(auto, chosenPath) == "auto", ["key-p-keep", "key-x-exclude", "key-u-auto"], "P/X/U exercise three distinct real override states")
    for index in 1...3 { try press("review.undo"); mutationUndoCount -= 1; _ = try snapshot("undo-key-\(index)") }
    let undone = try snapshot("marks-restored")
    check("footer-undo-transaction", overrides(undone) == overrides(initial), ["initial", "marks-restored"], "Three footer Undo actions restore the exact original override dictionary")

    try focusTable(frameIndex: chosenIndex); try key(40, flags: .maskCommand); mutationUndoCount += 1
    let commandKeep = try snapshot("command-k")
    try key(15, flags: .maskCommand); mutationUndoCount += 1
    let commandReject = try snapshot("command-r")
    var expectedKeep = overrides(undone); expectedKeep[canonicalPath(undone, chosenPath)] = "keep"
    var expectedReject = overrides(undone); expectedReject[canonicalPath(undone, chosenPath)] = "reject"
    check("existing-command-shortcuts", overrides(commandKeep) == expectedKeep && overrides(commandReject) == expectedReject, ["command-k", "command-r"], "Existing Cmd K / Cmd R mark the same selected path")
    try press("review.undo"); mutationUndoCount -= 1
    try press("review.undo"); mutationUndoCount -= 1

    // A mark that removes the selected row must not transfer its selection to
    // a neighbour. Undo is invoked from the real transient Toast before expiry.
    try focusTable(frameIndex: chosenIndex); try key(35); mutationUndoCount += 1
    try chooseScope("kept"); try search("#\(chosenIndex + 1)"); try focusTable(frameIndex: chosenIndex)
    let filtered = try snapshot("filtered-single-before")
    try key(7); mutationUndoCount += 1
    // SwiftUI can forward the Toast identifier onto each child rather than
    // expose a wrapper. Find its actual enabled action across the AX tree;
    // the first same-identifier element may be the decorative image.
    var toastUndo: AXUIElement?
    try wait("enabled decision Toast Undo", timeout: 3) {
        toastUndo = descendants(application).first {
            attribute($0, kAXIdentifierAttribute) as? String == "review.decision-toast" &&
            labels($0).contains(text("Undo", "撤销")) &&
            attribute($0, kAXEnabledAttribute) as? Bool == true && supportedActions($0).contains(kAXPressAction)
        }
        return toastUndo != nil
    }
    guard let undo = toastUndo else { throw DriverFailure(description: "Decision Toast has no accessible Undo action") }
    // Capture first, then act; the checkpoint observer is bounded to one
    // native snapshot and this operation must finish within Toast's 4 seconds.
    let removed = try snapshot("filtered-row-removed")
    guard AXUIElementPerformAction(undo, kAXPressAction as CFString) == .success else { throw DriverFailure(description: "Toast Undo expired or failed") }
    mutationUndoCount -= 1
    let restored = try snapshot("toast-undo-restored")
    check("filter-removal-and-toast-undo", number(table(filtered), "rowCount") == 1 &&
          (removed["reviewTables"] as? [Snapshot] ?? []).isEmpty && selectedPaths(removed).isEmpty &&
          decision(removed, chosenPath) == "reject" && decision(restored, chosenPath) == "keep" &&
          number(table(restored), "rowCount") == 1, ["filtered-single-before", "filtered-row-removed", "toast-undo-restored"],
          "Excluding the sole visible kept row empties the list instead of selecting a neighbour; Toast Undo restores that exact path")
    try press("review.undo"); mutationUndoCount -= 1
    try chooseScope("all"); try search(""); try focusTable(frameIndex: chosenIndex)

    let isolationBefore = try snapshot("search-isolation-before")
    try search("")
    for code in [CGKeyCode(35), 7, 32] { try key(code) }
    let isolated = try snapshot("search-isolation")
    let typedSearch = value(try requireNode("review.search"))
    let editorText = isolated["firstResponderText"] as? String ?? ""
    let searchEvidence: [String: Any] = ["kind": "search-key-isolation", "AXtypedSearch": typedSearch,
        "editorText": editorText, "hasMarkedText": flag(isolated, "firstResponderHasMarkedText"),
        "markedText": isolated["firstResponderMarkedText"] ?? NSNull(),
        "markedRange": isolated["firstResponderMarkedRange"] ?? NSNull()]
    gestureEvidence.append(searchEvidence)
    if let data = try? JSONSerialization.data(withJSONObject: searchEvidence, options: [.sortedKeys]),
       let line = String(data: data, encoding: .utf8) { fputs("SEARCH \(line)\n", stderr) }
    // Pinyin inserts one observed syllable separator while these exact keys
    // remain marked. Accept that specific composition only when the native
    // editor, marked substring and full marked range agree; never accept
    // arbitrary nonempty text or modify the user's input source.
    let markedRange = isolated["firstResponderMarkedRange"] as? Snapshot ?? [:]
    let literalKeyText = typedSearch == "pxu" || editorText == "pxu"
    let pinyinKeyText = typedSearch == "p'xu" && editorText == "p'xu" &&
        flag(isolated, "firstResponderHasMarkedText") && isolated["firstResponderMarkedText"] as? String == "p'xu" &&
        number(markedRange, "location") == 0 && number(markedRange, "length") == Double(editorText.utf16.count)
    check("search-keeps-plain-keys", flag(isolated, "fieldEditing") && (literalKeyText || pinyinKeyText) &&
          overrides(isolated) == overrides(isolationBefore), ["search-isolation-before", "search-isolation"],
          "P/X/U stay in search as literal pxu or the verified marked Pinyin composition p'xu (syllable separator), without marking frames")
    try search(""); try focusTable(frameIndex: chosenIndex)
    let settingsBefore = try snapshot("settings-before")
    try page(true)
    for code in [CGKeyCode(35), 7, 32, 123, 124] { try key(code) }
    let settingsAfter = try snapshot("settings-hidden-table")
    check("hidden-review-key-isolation", !flag(table(settingsAfter), "focused") && overrides(settingsBefore) == overrides(settingsAfter) &&
          selectedPaths(settingsBefore) == selectedPaths(settingsAfter), ["settings-before", "settings-hidden-table"], "Hidden stable review table releases focus and does not consume P/X/U/arrows")
    try page(false); try focusTable(frameIndex: chosenIndex)

    _ = try imageReady("reference-ready")
    try press("review.preview.native")
    let native = try imageReady("reference-native")
    try press("review.preview.double")
    let double = try imageReady("reference-double")
    check("review-native-zoom", near(zoom(native), 1) && near(zoom(double), 2), ["reference-native", "reference-double"], "Review overlay controls select actual 1:1 and 2x native-pixel magnification")
    try click(nativeReferenceControl())
    let before = try imageReady("reference-space-before")
    try event(49, down: true)
    let held = try imageReady("reference-space-held")
    try event(49, down: false)
    let released = try imageReady("reference-space-released")
    check("reference-space-pixels", !referenceShown(before) && referenceShown(held) && !referenceShown(released) &&
          hash(before) != hash(held) && hash(before) == hash(released) && near(zoom(before), zoom(held)) &&
          near(zoom(before), zoom(released)) && displayOnly(before, held) && displayOnly(before, released),
          ["reference-space-before", "reference-space-held", "reference-space-released"],
          "Focused Space displays different actual reference pixels, restores current pixels on release, and preserves zoom/decisions/input")
    guard let rect = frame(try nativeReferenceControl()) else { throw DriverFailure(description: "Reference button has no frame") }
    let point = try visiblePoint(in: rect)
    try mouse(.mouseMoved, at: point); Thread.sleep(forTimeInterval: 0.05)
    try mouse(.leftMouseDown, at: point); Thread.sleep(forTimeInterval: 0.05)
    let pointerHeld = try imageReady("reference-pointer-held")
    try mouse(.leftMouseUp, at: point)
    let pointerReleased = try imageReady("reference-pointer-released")
    check("reference-pointer-pixels", referenceShown(pointerHeld) && hash(pointerHeld) == hash(held) &&
          !referenceShown(pointerReleased) && hash(pointerReleased) == hash(before), ["reference-pointer-held", "reference-pointer-released"], "Real mouse down/up switches and restores the actual reference/current pixels")
    try press("review.compare-reference")
    let axHeld = try imageReady("reference-ax-held")
    try press("review.compare-reference")
    let axReleased = try imageReady("reference-ax-released")
    check("reference-ax-toggle", referenceShown(axHeld) && hash(axHeld) == hash(held) && !referenceShown(axReleased) && hash(axReleased) == hash(before),
          ["reference-ax-held", "reference-ax-released"], "Accessibility activation toggles the actual displayed reference and restores it")
    try click(nativeReferenceControl()); try event(49, down: true)
    let escBefore = try imageReady("reference-escape-before")
    try key(53)
    let escaped = try imageReady("reference-escape")
    try event(49, down: false)
    check("reference-escape-releases", referenceShown(escBefore) && !referenceShown(escaped) && flag(escaped, "attachedSheet") && hash(escaped) == hash(before),
          ["reference-escape-before", "reference-escape"], "Escape releases held reference while retaining the review sheet")
    try click(nativeReferenceControl()); try event(49, down: true)
    let focusBefore = try imageReady("reference-focus-before")
    try focusTable(frameIndex: chosenIndex)
    let focusAfter = try imageReady("reference-focus-after")
    try event(49, down: false)
    check("reference-focus-release", referenceShown(focusBefore) && !referenceShown(focusAfter) && hash(focusAfter) == hash(before),
          ["reference-focus-before", "reference-focus-after"], "Moving native focus from reference button to the list releases held pixels before key-up")
    try click(nativeReferenceControl()); try event(49, down: true)
    let hiddenBefore = try imageReady("reference-hide-before")
    try page(true)
    let hidden = try snapshot("reference-hidden")
    try event(49, down: false)
    try page(false)
    let shown = try imageReady("reference-shown")
    let beforeHideControl = (hiddenBefore["reviewReferenceControls"] as? [Snapshot])?.first ?? [:]
    check("reference-hidden-release", flag(beforeHideControl, "focused") && referenceShown(hiddenBefore) && !referenceShown(hidden) && !referenceShown(shown) && hash(shown) == hash(before),
          ["reference-hide-before", "reference-hidden", "reference-shown"], "Hiding the stable review disables/releases its native reference button without resurrecting the hold")

    let metricExpectations: [(String, String, String)] = [
        ("fwhm", flag(chosen, "starsMeasured") && number(chosen, "fwhm") > 0 ? String(format: "%.2f", number(chosen, "fwhm")) : "—", "px"),
        ("eccentricity", flag(chosen, "starsMeasured") && number(chosen, "fwhm") > 0 ? String(format: "%.3f", number(chosen, "eccentricity")) : "—", ""),
        ("noise", String(format: "%.2f", number(chosen, "noiseRatio")), "×"),
        ("coverage", String(format: "%.1f", number(chosen, "coverage") * 100), "%"),
        ("stars", String(Int(number(chosen, "starCount"))), ""),
        ("matches", String(Int(number(chosen, "matches"))), "")
    ]
    for (id, expected, unit) in metricExpectations {
        let identifier = "review.metric." + id
        let internalValues = (shown["reviewElements"] as? [Snapshot] ?? []).filter { $0["identifier"] as? String == identifier }
        let externalValues = descendants(application).filter {
            attribute($0, kAXIdentifierAttribute) as? String == identifier
        }.map { node -> Snapshot in
            var rawValue: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(node, kAXValueAttribute as CFString, &rawValue)
            let string = (rawValue as? String) ?? (rawValue as? NSNumber)?.stringValue ?? ""
            return ["identifier": identifier, "role": attribute(node, kAXRoleAttribute) as? String ?? "",
                    "labels": labels(node), "AXValue": string, "AXValueStatus": Int(status.rawValue)]
        }
        let evidence: Snapshot = ["kind": "metric-AX-value", "identifier": identifier, "expected": expected,
                                  "unit": unit, "external": externalValues, "internal": internalValues]
        gestureEvidence.append(evidence)
        if let data = try? JSONSerialization.data(withJSONObject: evidence, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) { fputs("METRIC \(line)\n", stderr) }
        let matches = externalValues.contains { value in
            guard let status = value["AXValueStatus"] as? Int, status == Int(AXError.success.rawValue),
                  let string = value["AXValue"] as? String else { return false }
            let parts = string.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            return parts.first == expected && (unit.isEmpty || parts.contains(unit))
        }
        check("metric-" + id, matches, ["reference-shown"],
              "External system AXValue exposes the exact recorded \(id) measurement \(expected) and unit \(unit)")
    }
    let measurementVisible = try revealMeasurementRecords(for: chosen)
    _ = try snapshot("measurement-disclosure")
    check("measurement-records-visible", measurementVisible, ["measurement-disclosure"],
          "Expanded report-derived measurement records are fully inside the actual detail scroll viewport after native wheel input")
    try press("stack-mode.popover")
    let stackPopover = try snapshot("stack-mode-popover")
    let quickPicker = find("stack-mode.quick-picker") != nil
    try key(53)
    let stackClosed = try snapshot("stack-mode-popover-closed")
    check("stack-popover-escape", quickPicker && flag(stackPopover, "attachedSheet") && flag(stackClosed, "attachedSheet") && find("stack-mode.quick-picker") == nil,
          ["stack-mode-popover", "stack-mode-popover-closed"], "Stack mode opens a popover; Escape closes only that popover")
    try press("deep-sky.preflight")
    let totalHeaders = frames(initial).count
    try awaitPreflight("open", expectedHeaders: totalHeaders, total: totalHeaders)
    let preflightVisible = try preflightGeometry("open")
    _ = try snapshot("preflight-completed")
    check("preflight-statistics-visible", preflightVisible, ["preflight-completed"],
          "Four actual metric text frames and completed header count fit wholly inside their native scroll viewport")
    let methodWorks = try exercisePreflightMethod()
    check("preflight-method-disclosure", methodWorks, ["preflight-method-expanded", "preflight-method-collapsed"],
          "The correctly labelled native disclosure supports AXPress and actually expands then collapses without changing processing input or decisions")
    try key(53)
    try withUnavailableReviewFixture(chosenPath) {
        try press("deep-sky.preflight")
        try awaitPreflight("cached-reopen", expectedHeaders: totalHeaders, total: totalHeaders)
        try press("deep-sky.preflight-refresh")
        try awaitPreflight("refresh-missing", expectedHeaders: totalHeaders - 1, total: totalHeaders)
    }
    try press("deep-sky.preflight-refresh")
    try awaitPreflight("refresh", expectedHeaders: totalHeaders, total: totalHeaders)
    let refreshedVisible = try preflightGeometry("refresh")
    _ = try snapshot("preflight-refreshed")
    check("preflight-refreshed-statistics-visible", refreshedVisible, ["preflight-refreshed"],
          "The same five actual text elements remain fully visible after asynchronous Refresh replaces the loading content")
    try key(53)
    let preflightClosed = try snapshot("preflight-closed")
    check("preflight-refresh-and-escape", flag(preflightClosed, "attachedSheet") && find("deep-sky.preflight-refresh") == nil,
          ["preflight-completed", "preflight-refreshed", "preflight-closed"], "Preflight completes and refreshes; Escape closes its popover while review remains")

    try chooseScope("all"); try search("")
    let final = try snapshot("final-review-restored")
    check("review-transaction-restored", overrides(initial) == overrides(final) && inputUnchanged(initial, final), ["initial", "final-review-restored"], "All decision mutations are undone; processing input and edit history are unchanged")
    let unchangedSources = try sourceFingerprints.allSatisfy { path, digest in try sourceDigest(path) == digest }
    check("source-bytes-preserved", unchangedSources, ["initial", "final-review-restored"], "SHA256 of every synthetic FITS original is unchanged")
    try key(53)
    let dismissed = try snapshot("review-dismissed")
    check("review-escape-dismissal", !flag(dismissed, "attachedSheet") && inputUnchanged(initial, dismissed), ["review-dismissed"], "Final Escape closes review without changing the workspace input")
}

do { try perform() }
catch { checks.append(["name": "driver", "status": "fail", "expectation": String(describing: error)]); fputs("FAIL driver: \(error)\n", stderr) }
for code in Array(heldKeys) { try? event(code, down: false) }
if let heldMousePoint { try? mouse(.leftMouseUp, at: heldMousePoint) }
// Mutations touch only the isolated QA fixture. Restore by actual Undo actions;
// never inject a model state just to make the final comparison pass.
if mutationUndoCount > 0 {
    try? page(false)
    for _ in 0..<mutationUndoCount { try? press("review.undo") }
}
let failures = checks.filter { $0["status"] as? String == "fail" }.count
let summary: [String: Any] = ["schemaVersion": 1, "pid": pid, "bundleIdentifier": "dev.photonstack.qualityqa",
    "method": "Native AX discovery/press and real mouse/key events with read-only report/overrides/table/image checkpoints",
    "caseBase": base, "durationSeconds": Date().timeIntervalSince(started), "status": failures == 0 ? "pass" : "fail",
    "passed": checks.count - failures, "failed": failures, "skipped": 0, "checks": checks, "checkpoints": checkpoints,
    "preflightEvidence": preflightEvidence, "sourceFingerprints": sourceFingerprints, "gestureEvidence": gestureEvidence, "minimumSheet": minimumSheet,
    "unautomatedCoverage": ["Multiwindow and app-deactivation isolation; failure/delayed/missing-reference report fixtures; Numeric parameter-field editing; VoiceOver audio announcements; closed-preflight I/O counters; all historical evidence variants and nested protection sheet are not claimed by this single successful-analysis fixture."],
    "sourceFixture": "Seven isolated synthetic FITS frames; functional evidence only, not scientific image quality"]
do {
    try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: base + ".interaction-summary.json"), options: .atomic)
    try Data("done\n".utf8).write(to: URL(fileURLWithPath: base + ".interaction-done"), options: .atomic)
} catch { fputs("Could not write completion: \(error)\n", stderr); exit(1) }
exit(failures == 0 ? 0 : 1)
