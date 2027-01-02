import AppKit
import Darwin
import PhotonStackUI

@MainActor
final class QAAutomation {
    let configuration: QAConfiguration
    let model: PhotonStackWorkspaceModel
    let root: URL
    let backgroundCapture = CommandLine.arguments.contains("--qa-background-capture")
    private var started = false
    var accessibilityEnvironment: [String: Bool] = [:]

    init(configuration: QAConfiguration, model: PhotonStackWorkspaceModel, root: URL) {
        self.configuration = configuration; self.model = model; self.root = root
    }

    func run() async {
        guard !started, let scene = configuration.scenario, let output = configuration.output,
              let name = configuration.caseName else { return }
        started = true
        do {
            if configuration.verifyFITSCurve && (scene != "curves" || configuration.workspaceInteractions) {
                throw failure("FITS curve verification requires the curves scene without workspace interaction mode")
            }
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            #if !DEBUG && !PHOTONSTACK_QA
            if configuration.sheet != nil || (configuration.workspaceInteractions && scene != "review") {
                throw failure("UI inspection unavailable. Stage an instrumented build with run-macos-quality-qa.sh")
            }
            #endif
            let window = try await waitForWindow()
            if configuration.compactToolbar {
                window.toolbarStyle = .unifiedCompact
            }
            if !configuration.compactToolbar {
                window.appearance = NSAppearance(named: configuration.appearance == .light ? .aqua : .darkAqua)
            }
            window.setFrame(NSRect(origin: window.frame.origin, size: configuration.size), display: true)
            try await Task.sleep(for: .milliseconds(400))
            if let tool = configuration.sheet {
                try await runSheetLifecycle(window: window, tool: tool, output: output, name: name)
                await PhotonStackApplicationActivity.waitForPendingSettingsPersistence()
                exit(0)
            }
            switch scene {
            case "welcome", "imported", "sidebar-selection": break
            case "master":
                guard let input = configuration.master, model.selectedAsset?.originalURL == input else {
                    throw failure("Pass a readable FITS or TIFF file with --qa-master")
                }
                NotificationCenter.default.post(name: .photonStackOpenFinishing, object: nil)
            case "review":
                await model.runDeepSkyWorkflow(analyzeOnly: true)
                guard model.deepSkySettings.lastReport?.success == true else { throw failure(model.errorMessage ?? "No frame analysis") }
                NotificationCenter.default.post(name: .photonStackOpenDeepSky, object: nil)
                try await waitForIdentifier("review.search")
            case "basic", "advanced", "tool", "curves":
                NotificationCenter.default.post(name: .photonStackOpenFinishing, object: nil)
                if backgroundCapture && scene != "basic" {
                    try await pressInspectorControl(scene == "curves" ? "finish.tab.curves" : "finish.tab.advanced")
                    if scene == "tool" {
                        try await pressInspectorControl("ghs.open")
                        try await waitForIdentifier("ghs.save", enabled: true)
                    }
                }
                if scene == "basic" { try await waitForIdentifier("finish.tab.basic") }
                if scene == "advanced" {
                    try await waitForIdentifier("ghs.open")
                }
                if scene == "tool" {
                    try await waitForIdentifier("ghs.compare")
                }
            case "error": await model.inspectSelectedAsset()
            default: throw failure("Unknown QA scene: \(scene)")
            }
            if scene != "master" { try await waitForDriver(output.appendingPathComponent(name + ".ready")) }
            // Allow native image decoders, sheet presentation and SwiftUI layout
            // to settle. Image readiness is checked before the final render.
            let active = window.attachedSheet ?? window
            try await activateForCapture(active)
            try await settle(window: active, needsImage: ["master", "imported", "review", "basic", "advanced", "curves", "sidebar-selection"].contains(scene))
            if scene == "sidebar-selection", model.selectedAsset?.displayName.hasSuffix("0003.png") != true {
                throw failure("Sidebar AX selection followed by Arrow Down did not select the third asset")
            }
            if let mode = configuration.accessibility {
                let key = ["increased-contrast": "increasedContrast", "reduced-transparency": "reduceTransparency", "reduced-motion": "reduceMotion"][mode]
                guard let key, accessibilityEnvironment[key] == true else { throw failure("SwiftUI did not receive the requested accessibility simulation: \(mode)") }
            }
            // Another application can gain focus while a decoder or the AX
            // driver is running. Capture only a settled, active QA surface so
            // inactive control colors are never mistaken for disabled states.
            try await activateForCapture(active)
            if configuration.workspaceInteractions {
                if scene == "review" {
                    try await runReviewInteractions(window: window, output: output, name: name)
                } else {
                    try await runWorkspaceInteractions(window: window, output: output, name: name)
                }
                await PhotonStackApplicationActivity.waitForPendingSettingsPersistence()
                exit(0)
            }
            var report = geometry(window: window, active: active, name: name)
            if scene == "master", let input = configuration.master {
                let destination = output.appendingPathComponent("display.tiff")
                let sidecar = destination.appendingPathExtension("photonstack.json")
                let files = [destination, sidecar]
                guard files.allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) }) else {
                    throw failure("Use a fresh output directory for master export")
                }
                // cacheDisplay cannot capture the drawable of a CAMetalLayer.
                // Allow a window driver to inspect the composited canvas first.
                if ProcessInfo.processInfo.arguments.contains("--qa-window-capture") {
                    try writeJSON(["pid": ProcessInfo.processInfo.processIdentifier, "window": active.windowNumber],
                                  to: output.appendingPathComponent(name + ".window.json"))
                    try await waitForDriver(output.appendingPathComponent(name + ".ready"))
                }
                await model.exportCurrentImage(to: destination)
                guard model.errorMessage == nil, FileManager.default.fileExists(atPath: destination.path) else {
                    throw failure(model.errorMessage ?? "Missing exported image")
                }
                guard !FileManager.default.fileExists(atPath: sidecar.path) else {
                    throw failure("Image export created an unexpected JSON file")
                }
                report["fixture"] = input.path
                report["export"] = destination.path
            }
            if configuration.verifyFITSCurve {
                report["fitsCurveVerification"] = try await verifyFITSCurve(window: window, output: output, name: name)
            }
            try writeJSON(report, to: output.appendingPathComponent(name + ".json"))
            try capture(active, to: output.appendingPathComponent(name + ".png"))
            try accessibilityReport().write(to: output.appendingPathComponent(name + ".ax.txt"), atomically: true, encoding: .utf8)
            if ProcessInfo.processInfo.arguments.contains("--qa-native-diagnostics") {
                try nativeControlReport(window: window, active: active).write(
                    to: output.appendingPathComponent(name + ".native.txt"), atomically: true, encoding: .utf8)
            }
            if configuration.verifyDismissal {
                guard window.attachedSheet != nil else { throw failure("No presented sheet to test Escape") }
                try "captured\n".write(to: output.appendingPathComponent(name + ".captured"), atomically: true, encoding: .utf8)
                try await waitForDriver(output.appendingPathComponent(name + ".dismissed"))
                guard window.attachedSheet == nil else { throw failure("Escape did not dismiss the native sheet") }
                report["escapeDismissed"] = true
                try writeJSON(report, to: output.appendingPathComponent(name + ".json"))
            }
            await PhotonStackApplicationActivity.waitForPendingSettingsPersistence()
            // Automated runs contain no user data; a modal sheet can defer
            // NSApplication.terminate indefinitely. End only this QA process
            // after its requested processing and atomic evidence writes finish.
            exit(0)
        } catch {
            try? writeJSON(["case": name, "error": error.localizedDescription], to: output.appendingPathComponent(name + ".failure.json"))
            try? accessibilityReport().write(to: output.appendingPathComponent(name + ".ax.txt"), atomically: true, encoding: .utf8)
            exit(1)
        }
    }

    func failure(_ message: String) -> NSError { NSError(domain: "PhotonStackQA", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    private func waitForWindow() async throws -> NSWindow {
        for _ in 0..<100 {
            if let window = NSApp.windows.first(where: { $0.isVisible && $0.title.contains("QA") }) { return window }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw failure("QA window did not appear")
    }

    func attribute(_ node: NSObject, _ name: String, legacy: String) -> Any? {
        let selector = NSSelectorFromString(name)
        if node.responds(to: selector) { return node.perform(selector)?.takeUnretainedValue() }
        let legacySelector = NSSelectorFromString("accessibilityAttributeValue:")
        if node.responds(to: legacySelector) { return node.perform(legacySelector, with: legacy)?.takeUnretainedValue() }
        return nil
    }

    func identifier(_ node: NSObject) -> String? {
        attribute(node, "accessibilityIdentifier", legacy: "AXIdentifier") as? String
    }

    func elements() -> [NSObject] {
        var result: [NSObject] = [], visited = Set<ObjectIdentifier>()
        func walk(_ object: Any, depth: Int) {
            guard depth < 40, let node = object as? NSObject,
                  visited.insert(ObjectIdentifier(node)).inserted else { return }
            result.append(node)
            for child in attribute(node, "accessibilityChildren", legacy: "AXChildren") as? [Any] ?? [] { walk(child, depth: depth + 1) }
        }
        for window in NSApp.windows where window.isVisible {
            walk(window, depth: 0)
            // NSHostingView also exposes legacy accessibility objects which do
            // not declare the newer full NSAccessibilityProtocol conformance.
            if let content = window.contentView { for view in views(content) { walk(view, depth: 0) } }
        }
        return result
    }

    private func pressInspectorControl(_ identifier: String) async throws {
        try await waitForIdentifier(identifier)
        guard let node = elements().first(where: { self.identifier($0) == identifier }) else {
            throw failure("Missing QA control: \(identifier)")
        }
        if (node as AnyObject).accessibilityPerformPress?() == true { return }
        let action = NSSelectorFromString("accessibilityPerformAction:")
        guard node.responds(to: action) else { throw failure("Cannot press QA control: \(identifier)") }
        _ = node.perform(action, with: "AXPress")
    }

    private func waitForIdentifier(_ identifier: String, enabled: Bool = false) async throws {
        for _ in 0..<150 {
            if let node = elements().first(where: { self.identifier($0) == identifier }),
               !enabled || (node as AnyObject).isAccessibilityEnabled?() == true { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw failure("Missing accessibility identifier: \(identifier)")
    }

    func waitForDriver(_ ready: URL) async throws {
        for _ in 0..<600 {
            if FileManager.default.fileExists(atPath: ready.path) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw failure("External QA accessibility driver did not finish")
    }

    func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
    func activateForCapture(_ window: NSWindow) async throws {
        if backgroundCapture {
            // This separate layout probe never asserts active control colors or keyboard focus.
            guard window.isVisible else { throw failure("QA surface is not visible") }
            try await Task.sleep(for: .milliseconds(100))
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<20 {
            // Let AppKit redraw key-window controls after activation, including
            // the attached sheet rather than its intentionally inactive parent.
            try await Task.sleep(for: .milliseconds(100))
            if NSApp.isActive && window.isVisible && window.isKeyWindow { return }
        }
        throw failure("QA capture surface did not become the active key window")
    }

    func settle(window: NSWindow, needsImage: Bool) async throws {
        for _ in 0..<150 {
            window.contentView?.layoutSubtreeIfNeeded()
            let images = window.contentView.map { views($0).compactMap { $0 as? NSImageView } } ?? []
            if !needsImage || images.contains(where: { $0.image != nil && String(describing: type(of: $0)).contains("NativePreview") }) {
                try await Task.sleep(for: .milliseconds(500))
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw failure("Native canvas image did not finish decoding")
    }

    func rectangle(_ rect: NSRect) -> [String: Double] {
        ["x": rect.origin.x, "y": rect.origin.y, "width": rect.width, "height": rect.height]
    }

    func geometry(window: NSWindow, active: NSWindow, name: String) -> [String: Any] {
        let canvases = window.contentView.map { views($0).compactMap { view -> [String: Any]? in
            guard let scroll = view as? NSScrollView, String(describing: type(of: view)).contains("NativePreviewScrollView") else { return nil }
            return ["kind": "native-image-viewport", "rectPt": rectangle(scroll.contentView.convert(scroll.contentView.bounds, to: nil)),
                    "scrollFramePt": rectangle(scroll.convert(scroll.bounds, to: nil)), "magnification": scroll.magnification,
                    "clipBoundsPt": rectangle(scroll.contentView.bounds),
                    "imageSizePt": rectangle(scroll.documentView?.bounds ?? .zero)]
        }} ?? []
        return ["case": name, "fixture": "deterministic synthetic display image; not scientific quality evidence",
                "effectiveAppearance": window.effectiveAppearance.name.rawValue,
                "accessibilitySimulation": configuration.accessibility ?? "none",
                "accessibilityEnvironment": accessibilityEnvironment,
                "selectedAsset": model.selectedAsset?.displayName ?? "none",
                "loadedAppearance": Mirror(reflecting: model.applicationCommandSnapshot).children.first(where: { $0.label == "appearance" }).map { String(describing: $0.value) } ?? "baseline",
                "requestedWindowPt": rectangle(NSRect(origin: .zero, size: configuration.size)),
                "actualWindowPt": rectangle(window.frame), "contentLayoutPt": rectangle(window.contentLayoutRect),
                "windowMinimumPt": ["width": window.minSize.width, "height": window.minSize.height],
                "activeWindowPt": rectangle(active.frame), "backingScale": window.backingScaleFactor,
                "backgroundCapture": backgroundCapture,
                "applicationActive": NSApp.isActive, "activeWindowIsKey": active.isKeyWindow,
                "canvasViewports": canvases, "screenshotSurface": active == window ? "main-window" : "attached-sheet",
                "pid": ProcessInfo.processInfo.processIdentifier]
    }

    func capture(_ window: NSWindow, to url: URL) throws {
        guard let view = window.contentView?.superview ?? window.contentView else { throw failure("No snapshot view") }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw failure("Cannot allocate window snapshot") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw failure("Cannot encode window snapshot") }
        try data.write(to: url)
    }

    func nativeControlReport(window: NSWindow, active: NSWindow) -> String {
        var lines: [String] = []
        for item in window.toolbar?.items ?? [] {
            lines.append("Toolbar \(item.itemIdentifier.rawValue) label=\(item.label) view=\(String(describing: item.view))")
        }
        for owner in active == window ? [window] : [window, active] {
            guard let root = owner.contentView?.superview ?? owner.contentView else { continue }
            for view in views(root) {
                guard view is NSButton || view is NSTextField else { continue }
                var line = "\(type(of: view)) frame=\(view.frame) intrinsic=\(view.intrinsicContentSize) fitting=\(view.fittingSize) appearance=\(view.effectiveAppearance.name.rawValue)"
                if let button = view as? NSButton {
                    line += " title=\(button.title) tint=\(String(describing: button.contentTintColor)) attributed=\(button.attributedTitle)"
                } else if let field = view as? NSTextField {
                    line += " text=\(field.stringValue) color=\(String(describing: field.textColor))"
                }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    func accessibilityReport() -> String {
        elements().map { node in
            "\(identifier(node) ?? "-") | \(type(of: node)) | \(attribute(node, "accessibilityRole", legacy: "AXRole") ?? "-") | \(attribute(node, "accessibilityLabel", legacy: "AXDescription") ?? "")"
        }.joined(separator: "\n")
    }

    func writeJSON(_ object: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: url)
    }
}
