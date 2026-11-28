import AppKit
import ApplicationServices
import Foundation

// Only the explicitly launched, isolated QA process can receive input.
guard CommandLine.arguments.count == 4, let pid = Int32(CommandLine.arguments[1]), AXIsProcessTrusted() else {
    fputs("Expected a trusted AX client and an isolated PhotonStack QA pid\n", stderr); exit(1)
}
// LaunchServices may register the directly spawned bundle after the helper starts.
var isolatedProcess = false
for _ in 0..<100 {
    if NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "dev.photonstack.qualityqa" {
        isolatedProcess = true; break
    }
    Thread.sleep(forTimeInterval: 0.1)
}
guard isolatedProcess else { fputs("Refusing input to an unverified QA process\n", stderr); exit(1) }
let tool = CommandLine.arguments[2]
let base = CommandLine.arguments[3]
let application = AXUIElementCreateApplication(pid)
_ = AXUIElementSetAttributeValue(application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
let closeID = ["calibration-job": "calibration.job-close", "calibration-stack": "calibration.stack-close"][tool] ?? "tool-sheet.\(tool).close"
func fail(_ message: String) -> Never { fputs(message + "\n", stderr); exit(1) }
func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success ? value : nil
}
func descendants(_ node: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 35 else { return [] }
    let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return [node] + children.flatMap { descendants($0, depth: depth + 1) }
}
func find(_ id: String) -> AXUIElement? {
    descendants(application).first { attribute($0, kAXIdentifierAttribute) as? String == id }
}
func awaitCondition(_ description: String, _ condition: () -> Bool) {
    for _ in 0..<900 {
        if condition() { return }
        if FileManager.default.fileExists(atPath: base + ".failure.json") { fail("QA process failed while waiting for \(description)") }
        Thread.sleep(forTimeInterval: 0.1)
    }
    fail("Timed out waiting for \(description)")
}
func awaitFile(_ suffix: String) { awaitCondition(suffix) { FileManager.default.fileExists(atPath: base + suffix) } }
func signal(_ suffix: String) { do { try Data("ready\n".utf8).write(to: URL(fileURLWithPath: base + suffix), options: .atomic) } catch { fail(error.localizedDescription) } }
func pressOpen() {
    awaitCondition("enabled harness Open") {
        if let failure = find("qa.sheet.fixture-error") {
            fail("Fixture preparation failed: \(attribute(failure, kAXValueAttribute) ?? attribute(failure, kAXDescriptionAttribute) ?? "unknown" as CFString)")
        }
        guard let node = find("qa.sheet.open"), attribute(node, kAXEnabledAttribute) as? Bool == true else { return false }
        return AXUIElementPerformAction(node, kAXPressAction as CFString) == .success
    }
    awaitCondition("enabled real sheet Close") { find(closeID).map { attribute($0, kAXEnabledAttribute) as? Bool == true } ?? false }
}
func resize(_ request: String, completion: String) {
    awaitFile(request)
    do {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: base + request))) as! [String: Double]
        let size = CGSize(width: object["width"]!, height: object["height"]!)
        guard let sheet = descendants(application).first(where: { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }) else {
            fail("No real AXSheet to resize")
        }
        func readSize() -> CGSize {
            var current = CGSize.zero
            if let raw = attribute(sheet, kAXSizeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
                _ = AXValueGetValue(unsafeBitCast(raw, to: AXValue.self), .cgSize, &current)
            }
            return current
        }
        let before = readSize()
        var position = CGPoint.zero
        guard let origin = attribute(sheet, kAXPositionAttribute), CFGetTypeID(origin) == AXValueGetTypeID(),
              AXValueGetValue(unsafeBitCast(origin, to: AXValue.self), .cgPoint, &position) else { fail("Sheet position unavailable") }
        let from = CGPoint(x: position.x + before.width - 2, y: position.y + before.height - 2)
        let to = CGPoint(x: from.x + size.width - before.width, y: from.y + size.height - before.height)
        fputs("Resize corner before=\(before) requested=\(size) from=\(from) to=\(to)\n", stderr)
        if abs(before.width - size.width) > 0.5 || abs(before.height - size.height) > 0.5 {
            _ = NSRunningApplication(processIdentifier: pid)?.activate(options: [])
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: from, mouseButton: .left)?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.1)
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: from, mouseButton: .left)?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.1)
            for step in 1...12 {
                let fraction = Double(step) / 12
                let point = CGPoint(x: from.x + (to.x - from.x) * fraction, y: from.y + (to.y - from.y) * fraction)
                CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
                Thread.sleep(forTimeInterval: 0.02)
            }
            CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: to, mouseButton: .left)?.post(tap: .cghidEventTap)
        }
        Thread.sleep(forTimeInterval: 0.3)
        let after = readSize()
        fputs("Resize corner after=\(after)\n", stderr)
        let evidence: [String: Any] = ["method": "CGEvent real bottom-right corner drag", "pid": pid,
            "beforeAX": ["width": before.width, "height": before.height],
            "requestedFrame": ["width": size.width, "height": size.height],
            "fromScreenPt": ["x": from.x, "y": from.y], "toScreenPt": ["x": to.x, "y": to.y],
            "deltaPt": ["x": to.x - from.x, "y": to.y - from.y],
            "afterAX": ["width": after.width, "height": after.height]]
        let evidenceSuffix = request == ".minimum-request.json" ? ".minimum-evidence.json" : ".resize-evidence.json"
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys]).write(
            to: URL(fileURLWithPath: base + evidenceSuffix), options: .atomic)
        signal(completion)
    } catch { fail(error.localizedDescription) }
}
func escape(_ completion: String) {
    CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)?.postToPid(pid)
    CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false)?.postToPid(pid)
    awaitCondition("native sheet to dismiss after Escape") {
        !descendants(application).contains { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }
    }
    signal(completion)
}
pressOpen(); signal(".ready")
resize(".minimum-request.json", completion: ".minimum-resized")
resize(".resize-request.json", completion: ".resized")
awaitFile(".captured"); escape(".dismissed")
awaitFile(".reopen-request"); pressOpen(); signal(".reopened")
awaitFile(".reopened-captured"); escape(".final-dismissed")
