import AppKit
import PhotonStackUI

extension QAAutomation {
    /// The external driver sends real CGEvents/AX actions. This loop only
    /// observes the resulting native views and writes requested checkpoints.
    func runWorkspaceInteractions(window: NSWindow, output: URL, name: String) async throws {
        let ready = output.appendingPathComponent(name + ".interaction-ready")
        let request = output.appendingPathComponent(name + ".interaction-request.json")
        let done = output.appendingPathComponent(name + ".interaction-done")
        try "ready\n".write(to: ready, atomically: true, encoding: .utf8)
        for _ in 0..<1800 {
            if FileManager.default.fileExists(atPath: done.path) { return }
            if let data = try? Data(contentsOf: request),
               let object = try JSONSerialization.jsonObject(with: data) as? [String: String],
               let checkpoint = object["name"], !checkpoint.isEmpty,
               checkpoint.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) {
                try FileManager.default.removeItem(at: request)
                try await Task.sleep(for: .milliseconds(200))
                window.contentView?.layoutSubtreeIfNeeded()
                let active = window.attachedSheet ?? window
                var report = geometry(window: window, active: active, name: checkpoint)
                report["currentInputURL"] = model.currentInputURL?.path ?? NSNull()
                report["previewURL"] = model.previewURL?.path ?? NSNull()
                report["fieldEditing"] = active.firstResponder is NSTextView || active.firstResponder is NSTextField
                report["firstResponderClass"] = active.firstResponder.map { String(describing: type(of: $0)) } ?? NSNull()
                report["firstResponderIdentifier"] = active.firstResponder.flatMap { identifier($0) } ?? NSNull()
                report["attachedSheet"] = window.attachedSheet != nil
                #if DEBUG || PHOTONSTACK_QA
                report.merge(PhotonStackWorkspaceUIInspection.snapshot(in: window)) { _, new in new }
                #endif
                let prefix = output.appendingPathComponent(name + "-" + checkpoint)
                try capture(active, to: prefix.appendingPathExtension("png"))
                try accessibilityReport().write(to: prefix.appendingPathExtension("ax.txt"), atomically: true, encoding: .utf8)
                // JSON is the completion marker; image and AX evidence precede it.
                try writeJSON(report, to: prefix.appendingPathExtension("json"))
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw failure("Workspace interaction driver did not finish")
    }
}
