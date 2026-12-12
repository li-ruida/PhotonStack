#if os(macOS)
import AppKit
import Combine
import ImageIO
import SwiftUI
import Testing
@testable import PhotonStackUI

@Test @MainActor func canvasHUDPublishesOnlyWhenItsVisibilityChanges() async throws {
    let activity = CanvasHUDActivity(idleDelay: .milliseconds(80))
    var changes = 0
    let observation = activity.objectWillChange.sink { changes += 1 }
    defer { observation.cancel(); activity.stop() }

    for _ in 0..<1_000 { activity.wake() }
    #expect(changes == 0)
    let timeout = ContinuousClock.now + .seconds(2)
    while !activity.idle && ContinuousClock.now < timeout { try await Task.sleep(for: .milliseconds(10)) }
    #expect(activity.idle)
    #expect(changes == 1)
    for _ in 0..<1_000 { activity.wake() }
    #expect(!activity.idle)
    #expect(changes == 2)
    activity.stop()
    try await Task.sleep(for: .milliseconds(100))
    #expect(changes == 2)
}

@Test @MainActor func canvasPixelSamplesOnlyNotifyTheReadout() {
    let interaction = CanvasInteractionController()
    var canvasChanges = 0
    var readoutChanges = 0
    let canvas = interaction.objectWillChange.sink { canvasChanges += 1 }
    let readout = interaction.pixels.objectWillChange.sink { readoutChanges += 1 }
    withExtendedLifetime((canvas, readout)) {
        for x in 0..<30 {
            interaction.pixel = CanvasPixelReading(x: x, y: 2, red: 3, green: 4, blue: 5)
        }
        #expect(canvasChanges == 0)
        #expect(readoutChanges == 30)
        interaction.pixel = CanvasPixelReading(x: 29, y: 2, red: 3, green: 4, blue: 5)
        #expect(readoutChanges == 30)
        interaction.pixel = nil
        #expect(readoutChanges == 31)
        #expect(interaction.pixels.reading == nil)
        interaction.loading = true
        #expect(canvasChanges == 1) // Loading still updates the surrounding canvas.
    }
}

@Test @MainActor func canvasUpdatesAdjustmentPixelsWithoutFadingOrRepublishingMetadata() async throws {
    let view = NativePreviewImageView()
    view.wantsLayer = true
    let coordinator = NativeImagePreview.Coordinator()
    let interaction = CanvasInteractionController()
    coordinator.imageView = view
    coordinator.canvasInteraction = interaction
    coordinator.animateReplacement = true
    interaction.nativeOwner = ObjectIdentifier(coordinator)
    let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let first = try #require(context.makeImage())
    let url = URL(fileURLWithPath: "/fixtures/a.png")
    coordinator.updateImage(url, decodedImage: first)
    let timeout = ContinuousClock.now + .seconds(2)
    while interaction.imageSize == .zero && ContinuousClock.now < timeout { await Task.yield() }
    #expect(interaction.imageSize == CGSize(width: 8, height: 8))

    var changes = 0
    let observation = interaction.objectWillChange.sink { changes += 1 }
    defer { observation.cancel() }
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let adjusted = try #require(context.makeImage())
    coordinator.updateImage(url, decodedImage: adjusted)
    await Task { @MainActor in }.value
    #expect(view.displayedPixels === adjusted)
    #expect(view.layer?.animation(forKey: kCATransition) == nil)
    #expect(changes == 0)
    coordinator.updateImage(URL(fileURLWithPath: "/fixtures/b.png"), decodedImage: first)
    #expect(view.layer?.animation(forKey: kCATransition) != nil)
    coordinator.updateImage(URL(fileURLWithPath: "/fixtures/b.png"), decodedImage: adjusted)
    #expect(view.layer?.animation(forKey: kCATransition) == nil)
}

/// Recreate the real native view as the workspace does on source selection.
/// The returned CGImage must be shared across A → B → A, not decoded again.
@Test @MainActor func nativePreviewRecreatedViewsReuseWorkspacePixels() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("PreviewLifetime-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let a = root.appendingPathComponent("a.png"), b = root.appendingPathComponent("b.png")
    try writeLifetimePreview(a, width: 64)
    try writeLifetimePreview(b, width: 96)
    let interaction = CanvasInteractionController()
    func preview(_ url: URL, zoom: Double = 1) -> some View {
        NativeImagePreview(url: url, magnification: .constant(zoom), fitToWindow: .constant(false))
            .id(url)
            .environment(\.canvasInteraction, interaction)
            .frame(width: 300, height: 200)
    }
    _ = NSApplication.shared
    let host = NSHostingView(rootView: preview(a))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; window.close() }

    func imageView(in view: NSView) -> NativePreviewImageView? {
        if let image = view as? NativePreviewImageView { return image }
        return view.subviews.lazy.compactMap { imageView(in: $0) }.first
    }
    func waitForPixels(width: Int) async throws -> NativePreviewImageView {
        // This is a functional readiness wait, not a latency benchmark. The
        // full suite runs hundreds of tasks concurrently and can keep the
        // main actor busy before the first background decode is published.
        let deadline = ContinuousClock.now + .seconds(10)
        repeat {
            host.layoutSubtreeIfNeeded()
            if let view = imageView(in: host), view.displayedPixels?.width == width { return view }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        let view = try #require(imageView(in: host))
        try #require(view.displayedPixels?.width == width)
        return view
    }
    let firstView = try await waitForPixels(width: 64)
    let first = try #require(firstView.displayedPixels)
    host.rootView = preview(b)
    let secondView = try await waitForPixels(width: 96)
    #expect(firstView !== secondView)
    host.rootView = preview(a)
    let returningView = try await waitForPixels(width: 64)
    #expect(firstView !== returningView)
    #expect(returningView.displayedPixels === first)

    // Extending the cache lifetime must retain the file-change invalidation.
    host.rootView = preview(b)
    _ = try await waitForPixels(width: 96)
    try writeLifetimePreview(a, width: 128)
    host.rootView = preview(a)
    let changed = try await waitForPixels(width: 128)
    #expect(changed.displayedPixels !== first)

    // Manual zoom changes the backing bitmap while keeping source coordinates.
    let native = try #require(changed.displayedPixels)
    host.rootView = preview(a, zoom: 0.25)
    let quarter = try await waitForPixels(width: 32)
    #expect(quarter.frame.size == CGSize(width: 128, height: 32))
    host.rootView = preview(a)
    let restored = try await waitForPixels(width: 128)
    #expect(restored.displayedPixels === native)
}

private func writeLifetimePreview(_ url: URL, width: Int) throws {
    let context = try #require(CGContext(data: nil, width: width, height: 32, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: 32))
    let image = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
}
#endif
