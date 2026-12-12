import AppKit
import Foundation
import Testing
@testable import PhotonStackUI

@Test @MainActor func toolSheetSizingSurvivesDelayedAttachmentAndConstraintReplacement() async throws {
    _ = NSApplication.shared
    let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                          styleMask: [.titled], backing: .buffered, defer: false)
    let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 340),
                         styleMask: [.titled], backing: .buffered, defer: false)
    parent.isReleasedWhenClosed = false
    sheet.isReleasedWhenClosed = false
    let bridge = ToolSheetWindowSizing.SheetSizingView()
    bridge.initialSize = CGSize(width: 640, height: 480)
    bridge.minimumSize = CGSize(width: 440, height: 320)
    var recorded: [CGSize] = []
    bridge.onResize = { recorded.append($0) }
    sheet.contentView = bridge
    defer {
        bridge.invalidate()
        if sheet.sheetParent != nil { parent.endSheet(sheet) }
        sheet.contentView = nil
        sheet.orderOut(nil); parent.orderOut(nil)
        sheet.close(); parent.close()
    }
    func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(predicate())
    }
    // First configuration runs before AppKit establishes sheetParent.
    bridge.configureWhenAttached()
    try await Task.sleep(for: .milliseconds(20))
    #expect(sheet.contentMinSize == .zero)
    parent.beginSheet(sheet, completionHandler: { _ in })
    bridge.needsLayout = true
    bridge.layoutSubtreeIfNeeded()
    try await waitFor { sheet.contentMinSize == CGSize(width: 440, height: 320) }
    #expect(sheet.styleMask.contains(.resizable))
    #expect(sheet.contentView?.bounds.size == CGSize(width: 640, height: 480))

    sheet.setContentSize(CGSize(width: 710, height: 530))
    try await waitFor { recorded.last == CGSize(width: 710, height: 530) }
    // Model the native SwiftUI window's later constraint replacement. The
    // bridge repairs it without snapping back to its original preferred size.
    sheet.contentMinSize = .zero
    bridge.needsLayout = true
    bridge.layoutSubtreeIfNeeded()
    try await waitFor { sheet.contentMinSize == CGSize(width: 440, height: 320) }
    #expect(sheet.contentView?.bounds.size == CGSize(width: 710, height: 530))

    // A queued repair after a detach must not mutate the former sheet.
    sheet.contentMinSize = .zero
    bridge.configureWhenAttached()
    bridge.invalidate()
    try await Task.sleep(for: .milliseconds(20))
    #expect(sheet.contentMinSize == .zero)
}
