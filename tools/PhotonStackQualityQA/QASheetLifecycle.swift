import AppKit

/// The external driver performs AX presses, real corner drags and Escape events.
/// This side observes the real native sheet and rejects stale or clamped sizes.
@MainActor
extension QAAutomation {
    func runSheetLifecycle(window: NSWindow, tool: String, output: URL, name: String) async throws {
        func path(_ suffix: String) -> URL { output.appendingPathComponent(name + suffix) }
        func signal(_ suffix: String) throws { try Data("ready\n".utf8).write(to: path(suffix), options: .atomic) }
        func sheet() async throws -> NSWindow {
            for _ in 0..<300 {
                if let value = window.attachedSheet, value.isVisible { return value }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw failure("The real \(tool) sheet did not appear")
        }
        func ready(_ active: NSWindow) async throws {
            let closeID = ["calibration-job": "calibration.job-close", "calibration-stack": "calibration.stack-close"][tool] ?? "tool-sheet.\(tool).close"
            for _ in 0..<600 {
                if elements().contains(where: { identifier($0) == closeID }) {
                    try await activateForCapture(active)
                    try await settle(window: active, needsImage: false)
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw failure("\(tool) did not finish initial loading or expose its enabled Close control")
        }
        func capturePhase(_ active: NSWindow, _ phase: String) async throws -> [String: Any] {
            try await activateForCapture(active)
            active.contentView?.layoutSubtreeIfNeeded()
            var report = geometry(window: window, active: active, name: name + "-" + phase)
            report["sheet"] = tool
            report["phase"] = phase
            report["fixture"] = "Synthetic isolated UI fixture; calibration/profile records use real CLI operations. No scientific quality claim."
            report["sheetContentPt"] = rectangle(active.contentView?.bounds ?? .zero)
            report["sheetMinimumContentPt"] = ["width": active.contentMinSize.width, "height": active.contentMinSize.height]
            report["resizable"] = active.styleMask.contains(.resizable)
            try capture(active, to: path("-" + phase + ".png"))
            try writeJSON(report, to: path("-" + phase + ".json"))
            try accessibilityReport().write(to: path("-" + phase + ".ax.txt"), atomically: true, encoding: .utf8)
            try nativeControlReport(window: window, active: active).write(to: path("-" + phase + ".native.txt"), atomically: true, encoding: .utf8)
            return report
        }
        func requestResize(_ active: NSWindow, content: CGSize, suffix: String) throws {
            let current = active.contentView?.bounds.size ?? active.contentLayoutRect.size
            let frame = CGSize(width: content.width + active.frame.width - current.width,
                               height: content.height + active.frame.height - current.height)
            try writeJSON(["width": frame.width, "height": frame.height], to: path(suffix))
        }
        func assertSize(_ active: NSWindow, _ expected: CGSize, reason: String) throws {
            let actual = active.contentView?.bounds.size ?? .zero
            guard abs(actual.width - expected.width) <= 1.5, abs(actual.height - expected.height) <= 1.5 else {
                throw failure("\(tool) \(reason): expected content \(expected), found \(actual)")
            }
        }
        try await waitForDriver(path(".ready"))
        let active = try await sheet()
        try await ready(active)
        guard active.styleMask.contains(.resizable) else { throw failure("\(tool) sheet is not resizable") }
        let initial = try await capturePhase(active, "initial")
        let minimum = active.contentMinSize
        guard minimum.width > 0, minimum.height > 0 else { throw failure("\(tool) has no shell minimum size") }
        try requestResize(active, content: minimum, suffix: ".minimum-request.json")
        try await waitForDriver(path(".minimum-resized"))
        try await Task.sleep(for: .milliseconds(500))
        try assertSize(active, minimum, reason: "minimum resize failed")
        let small = try await capturePhase(active, "minimum")
        // Uneven offsets make a silently reset default size unambiguous.
        let requested = CGSize(width: minimum.width + 97, height: minimum.height + 73)
        try requestResize(active, content: requested, suffix: ".resize-request.json")
        try await waitForDriver(path(".resized"))
        try await Task.sleep(for: .milliseconds(500))
        let resized = active.contentView?.bounds.size ?? .zero
        // A native sheet can grow about its center during a corner drag. The
        // contract is a real size change and exact restoration of that size,
        // not equality between cursor movement and the frame-size increment.
        guard resized.width > minimum.width + 1, resized.height > minimum.height + 1 else {
            throw failure("\(tool) corner drag did not enlarge both dimensions: \(resized)")
        }
        let changed = try await capturePhase(active, "resized")
        try signal(".captured")
        try await waitForDriver(path(".dismissed"))
        guard window.attachedSheet == nil else { throw failure("Escape did not dismiss \(tool)") }
        try signal(".reopen-request")
        try await waitForDriver(path(".reopened"))
        let reopened = try await sheet()
        try await ready(reopened)
        try assertSize(reopened, resized, reason: "reopened size was not restored")
        let restored = try await capturePhase(reopened, "reopened")
        try signal(".reopened-captured")
        try await waitForDriver(path(".final-dismissed"))
        guard window.attachedSheet == nil else { throw failure("Escape did not dismiss the reopened \(tool)") }
        let dragEvidence = try JSONSerialization.jsonObject(with: Data(contentsOf: path(".resize-evidence.json")))
        try writeJSON(["case": name, "sheet": tool, "escapeDismissed": true, "reopenedEscapeDismissed": true,
                       "resizeVerified": true, "sizeRestored": true, "resizeMethod": "real-corner-drag",
                       "dragEvidence": dragEvidence, "phases": [initial, small, changed, restored]], to: path(".json"))
    }
}
