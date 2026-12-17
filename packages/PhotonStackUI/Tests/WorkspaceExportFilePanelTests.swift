#if os(macOS)
import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import PhotonStackUI

/// Test the format-to-destination contract at the native panel boundary. The
/// encoder and image writes have separate integration tests.
@Test(arguments: WorkspaceExportFormat.allCases) @MainActor
func selectedExportFormatConstrainsTheNativeDestination(format: WorkspaceExportFormat) throws {
    let panel = NativeFilePanels.makeExportImagePanel(message: "Choose a QA destination", format: format,
        baseName: "面纱星云 01.v2")
    #expect(panel.nameFieldStringValue == "面纱星云 01.v2." + format.filenameExtension)
    let suggestedExtension = URL(fileURLWithPath: panel.nameFieldStringValue).pathExtension
    let suggestedType = try #require(UTType(filenameExtension: suggestedExtension))
    let selectedType = try #require(panel.allowedContentTypes.onlyElement)

    #expect(suggestedExtension == format.filenameExtension)
    #expect(suggestedType.conforms(to: selectedType))
    // A generic .data fallback would silently admit every other output format.
    #expect(selectedType != .data)
    #expect(!panel.allowsOtherFileTypes)
    #expect(panel.canCreateDirectories)
    #expect(panel.message == "Choose a QA destination")
    for other in WorkspaceExportFormat.allCases where other != format {
        let otherType = try #require(UTType(filenameExtension: other.filenameExtension))
        #expect(!otherType.conforms(to: selectedType))
    }
}

@Test @MainActor func selectedExportPanelDoesNotLeakIntoLegacyOrLaterPanels() {
    let fits = NativeFilePanels.makeExportImagePanel(message: "FITS", format: .fits)
    // A caller may customize the live panel. Every subsequent request must own
    // an independent NSSavePanel, including callers using the legacy nil API.
    fits.nameFieldStringValue = "custom-science.fits"
    fits.directoryURL = FileManager.default.temporaryDirectory
    let legacy = NativeFilePanels.makeExportImagePanel(message: "Legacy")
    let explicitNil = NativeFilePanels.makeExportImagePanel(message: "Explicit nil", format: nil)
    let jpeg = NativeFilePanels.makeExportImagePanel(message: "JPEG", format: .jpeg)

    #expect(legacy !== fits && jpeg !== legacy && explicitNil !== legacy)
    #expect(legacy.nameFieldStringValue == "photonstack-export.tiff")
    #expect(Set(legacy.allowedContentTypes) == Set([.tiff, .png, .jpeg]))
    #expect(explicitNil.allowedContentTypes == legacy.allowedContentTypes)
    #expect(explicitNil.nameFieldStringValue == legacy.nameFieldStringValue)
    #expect(jpeg.nameFieldStringValue == "photonstack-export.jpeg")
    #expect(jpeg.allowedContentTypes == [.jpeg])
}

private extension Array {
    var onlyElement: Element? { count == 1 ? first : nil }
}
#endif
