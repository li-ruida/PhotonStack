import AppKit
import CryptoKit
import PhotonStackUI
import PhotonStackAppCore

extension QAAutomation {
    /// Observation only: the external helper drives native controls/events.
    /// Full report/overrides make assertions about paths rather than row numbers.
    func runReviewInteractions(window: NSWindow, output: URL, name: String) async throws {
        let ready = output.appendingPathComponent(name + ".interaction-ready")
        let request = output.appendingPathComponent(name + ".interaction-request.json")
        let done = output.appendingPathComponent(name + ".interaction-done")
        try "ready\n".write(to: ready, atomically: true, encoding: .utf8)
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        for _ in 0..<3600 {
            if FileManager.default.fileExists(atPath: done.path) { return }
            if let data = try? Data(contentsOf: request),
               let object = try JSONSerialization.jsonObject(with: data) as? [String: String],
               let checkpoint = object["name"], !checkpoint.isEmpty,
               checkpoint.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) {
                try FileManager.default.removeItem(at: request)
                try await Task.sleep(for: .milliseconds(200))
                let reviewWindow = window.attachedSheet
                var active = reviewWindow ?? window
                while let child = active.attachedSheet { active = child }
                // Popovers can own a separate key NSWindow without becoming
                // an attached sheet; capture the actual QA key surface too.
                active = NSApp.keyWindow ?? active
                let popover = reviewPopoverWindow(excluding: [window, reviewWindow].compactMap { $0 })
                if let popover { active = popover.window }
                active.contentView?.layoutSubtreeIfNeeded()
                var report = geometry(window: window, active: active, name: checkpoint)
                report["popover"] = popover != nil
                report["popoverIdentifier"] = popover?.identifier ?? NSNull()
                if popover != nil { report["screenshotSurface"] = "popover" }
                report["currentInputURL"] = model.currentInputURL?.path ?? NSNull()
                report["previewURL"] = model.previewURL?.path ?? NSNull()
                report["fieldEditing"] = active.firstResponder is NSTextView || active.firstResponder is NSTextField
                report["firstResponderClass"] = active.firstResponder.map { String(describing: type(of: $0)) } ?? NSNull()
                report["firstResponderIdentifier"] = active.firstResponder.flatMap { identifier($0) } ?? NSNull()
                if let editor = active.firstResponder as? NSTextView {
                    report["firstResponderText"] = editor.string
                    let marked = editor.markedRange()
                    report["firstResponderHasMarkedText"] = editor.hasMarkedText()
                    report["firstResponderMarkedRange"] = marked.location == NSNotFound ? NSNull() :
                        ["location": marked.location, "length": marked.length]
                    let text = editor.string as NSString
                    report["firstResponderMarkedText"] = marked.location != NSNotFound && NSMaxRange(marked) <= text.length ?
                        text.substring(with: marked) : ""
                } else if let field = active.firstResponder as? NSTextField {
                    report["firstResponderText"] = field.stringValue
                    report["firstResponderHasMarkedText"] = false
                    report["firstResponderMarkedRange"] = NSNull()
                    report["firstResponderMarkedText"] = ""
                } else {
                    report["firstResponderText"] = NSNull()
                    report["firstResponderHasMarkedText"] = false
                    report["firstResponderMarkedRange"] = NSNull()
                    report["firstResponderMarkedText"] = ""
                }
                report["attachedSheet"] = reviewWindow != nil
                report["nestedSheet"] = reviewWindow?.attachedSheet != nil
                report["reviewElements"] = elements().compactMap { node -> [String: Any]? in
                    guard let id = identifier(node), id.hasPrefix("review.metric.") || id.hasPrefix("review.detail.") else { return nil }
                    return ["identifier": id,
                            "label": String(describing: attribute(node, "accessibilityLabel", legacy: "AXDescription") ?? ""),
                            "value": String(describing: attribute(node, "accessibilityValue", legacy: "AXValue") ?? ""),
                            "help": String(describing: attribute(node, "accessibilityHelp", legacy: "AXHelp") ?? "")]
                }
                report["reviewOverrides"] = model.deepSkySettings.overrides
                report["reviewSelectionApply"] = model.deepSkySettings.values["selection.apply"] ?? NSNull()
                report["editGraph"] = try JSONSerialization.jsonObject(with: encoder.encode(model.project.editGraph))
                if let analysis = model.deepSkySettings.lastReport {
                    report["analysis"] = try JSONSerialization.jsonObject(with: encoder.encode(analysis))
                    report["canonicalReviewPaths"] = Dictionary(uniqueKeysWithValues: analysis.frames.map {
                        ($0.input, PhotonStackProject.assetIdentityPath(for: URL(fileURLWithPath: $0.input)))
                    })
                }
                if let reviewWindow, let content = reviewWindow.contentView {
                    report["reviewContentPt"] = rectangle(content.bounds)
                    report["reviewMinimumContentPt"] = ["width": reviewWindow.contentMinSize.width, "height": reviewWindow.contentMinSize.height]
                    let nativeViews = views(content)
                    report["reviewTables"] = nativeViews.compactMap { view -> [String: Any]? in
                        guard let table = view as? NSTableView, identifier(table) == "review.frames" else { return nil }
                        let cells = (0..<table.numberOfRows).compactMap { row -> [String: Any]? in
                            // Only inspect realized cells; never ask the observer
                            // to create rows, select one, scroll, or update data.
                            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { return nil }
                            return ["row": row, "identifier": identifier(cell) ?? "", "help": cell.toolTip ?? "",
                                    "label": attribute(cell, "accessibilityLabel", legacy: "AXDescription") ?? ""]
                        }
                        return ["rowCount": table.numberOfRows, "selectedRows": Array(table.selectedRowIndexes),
                                "focused": reviewWindow.firstResponder === table,
                                "hidden": table.isHiddenOrHasHiddenAncestor,
                                "rectPt": rectangle(table.convert(table.bounds, to: nil)),
                                "clipRectPt": table.enclosingScrollView.map { rectangle($0.contentView.convert($0.contentView.bounds, to: nil)) } ?? [:],
                                "horizontalScroller": table.enclosingScrollView?.hasHorizontalScroller ?? false,
                                "columns": table.tableColumns.map { ["id": $0.identifier.rawValue, "title": $0.title, "width": $0.width] as [String: Any] },
                                "sortDescriptors": table.sortDescriptors.map { ["key": $0.key ?? "", "ascending": $0.ascending] as [String: Any] },
                                "realizedCells": cells]
                    }
                    report["reviewImages"] = try nativeViews.compactMap { view -> [String: Any]? in
                        guard let imageView = view as? NSImageView,
                              String(describing: type(of: imageView)).contains("NativePreview"),
                              let image = imageView.image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
                        return ["pixelSHA256": try reviewNativePixelHash(image), "width": image.width, "height": image.height,
                                "hidden": imageView.isHiddenOrHasHiddenAncestor,
                                "rectPt": rectangle(imageView.convert(imageView.bounds, to: nil)),
                                "magnification": imageView.enclosingScrollView?.magnification ?? 0,
                                "pixelZoom": (imageView.enclosingScrollView?.magnification ?? 0) * reviewWindow.backingScaleFactor]
                    }
                    report["reviewReferenceControls"] = nativeViews.compactMap { view -> [String: Any]? in
                        guard let button = view as? NSButton, identifier(button) == "review.compare-reference" else { return nil }
                        return ["enabled": button.isEnabled, "value": button.accessibilityValue() ?? "",
                                "focused": reviewWindow.firstResponder === button, "help": button.toolTip ?? ""]
                    }
                }
                let prefix = output.appendingPathComponent(name + "-" + checkpoint)
                try capture(active, to: prefix.appendingPathExtension("png"))
                try accessibilityReport().write(to: prefix.appendingPathExtension("ax.txt"), atomically: true, encoding: .utf8)
                try writeJSON(report, to: prefix.appendingPathExtension("json"))
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw failure("Review interaction driver did not finish")
    }

    /// Find the window that actually owns known popover content. A popover
    /// need not become key, and its private window class is not a contract.
    private func reviewPopoverWindow(excluding excluded: [NSWindow]) -> (window: NSWindow, identifier: String)? {
        let contentIdentifiers: Set<String> = ["stack-mode.quick-picker", "deep-sky.preflight-refresh"]
        for candidate in NSApp.windows where candidate.isVisible && !excluded.contains(where: { $0 === candidate }) {
            var visited = Set<ObjectIdentifier>()
            func matchingIdentifier(_ object: NSObject, depth: Int = 0) -> String? {
                guard depth < 40, visited.insert(ObjectIdentifier(object)).inserted else { return nil }
                if let id = identifier(object), contentIdentifiers.contains(id) { return id }
                for child in attribute(object, "accessibilityChildren", legacy: "AXChildren") as? [NSObject] ?? [] {
                    if let id = matchingIdentifier(child, depth: depth + 1) { return id }
                }
                return nil
            }
            if let id = matchingIdentifier(candidate) { return (candidate, id) }
            if let content = candidate.contentView {
                for view in views(content) {
                    if let id = matchingIdentifier(view) { return (candidate, id) }
                }
            }
        }
        return nil
    }

    private func reviewNativePixelHash(_ image: CGImage) throws -> String {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                                          bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard rendered else { throw failure("Could not normalize native review pixels") }
        var hash = SHA256()
        hash.update(data: Data("\(image.width)x\(image.height):".utf8))
        hash.update(data: Data(pixels))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
