import AppKit
import OSLog
import PhotonStackProcessing
import PhotonStackUI
import SwiftUI

private let workspaceSceneID = "main"
private let photonStackMacLogger = Logger(subsystem: "dev.photonstack.app", category: "mac")

@main
struct PhotonStackMacApp: App {
    @NSApplicationDelegateAdaptor(PhotonStackMacAppDelegate.self) private var appDelegate
    @StateObject private var commandState = PhotonStackApplicationCommandState()
    @State private var minimumWindowContentHeight: CGFloat = 668

    @StateObject private var updateChecker = PhotonStackUpdateChecker()

    var body: some Scene {
        Window("PhotonStack", id: workspaceSceneID) {
            PhotonStackRootView(
                processingService: CLIProcessingService.makeDefault(),
                applicationCommandState: commandState
            )
                .checkPhotonStackUpdatesOnLaunch(updateChecker, chinese: commandState.snapshot.language == .simplifiedChinese)
                .frame(minWidth: 1120, minHeight: minimumWindowContentHeight)
                .background(PhotonStackWindowSize(minimumContentHeight: $minimumWindowContentHeight) { window, openWindow in
                    appDelegate.attachWorkspace(window, openWindow: openWindow)
                })
                .onOpenURL { url in
                    guard url.isFileURL else { return }
                    appDelegate.importExternalFiles([url])
                }
                .onAppear {
                    NSApp.setActivationPolicy(.regular)
                    NSApp.activate(ignoringOtherApps: true)
                    PhotonStackMenuBarCoordinator.schedule(language: commandState.snapshot.language)
                }
                .onChange(of: commandState.snapshot.language) { _, language in
                    PhotonStackMenuBarCoordinator.schedule(language: language)
                }
        }
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            PhotonStackApplicationCommands(state: commandState)
            PhotonStackProcessCommands(state: commandState)
        }

        Settings {
            PhotonStackSettingsView(commandState: commandState, updateChecker: updateChecker)
                .onAppear {
                    PhotonStackMenuBarCoordinator.schedule(language: commandState.snapshot.language)
                }
        }
    }
}

@MainActor
final class PhotonStackMacAppDelegate: NSObject, NSApplicationDelegate {
    private weak var workspace: NSWindow?
    private var openWindow: OpenWindowAction?

    func attachWorkspace(_ window: NSWindow, openWindow: OpenWindowAction) {
        workspace = window
        self.openWindow = openWindow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Settings, detached tools and minimized windows all count as visible.
        // Let AppKit handle early launch until SwiftUI has supplied its action.
        guard openWindow != nil else { return true }
        showWorkspace()
        return false
    }

    private func showWorkspace() {
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate(ignoringOtherApps: true)
        if let modal = NSApp.modalWindow {
            modal.makeKeyAndOrderFront(nil)
            return
        }
        guard let workspace, workspace.isVisible || workspace.isMiniaturized else {
            // A closed NSWindow can outlive its SwiftUI content. Ask the unique
            // scene to recreate it instead of ordering that stale window front.
            openWindow?(id: workspaceSceneID)
            return
        }
        if workspace.isMiniaturized { workspace.deminiaturize(nil) }
        if !workspace.styleMask.contains(.fullScreen), !NSScreen.screens.isEmpty,
           !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(workspace.frame) }) {
            workspace.center()
        }
        workspace.makeKeyAndOrderFront(nil)
        workspace.attachedSheet?.makeKey()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        let launchURLs = launchArgumentURLs()
        photonStackMacLogger.notice(
            "Application finished launching with \(launchURLs.count, privacy: .public) launch argument URL(s)"
        )
        importExternalFiles(launchURLs)
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        photonStackMacLogger.notice("Received openFile event for \(filename, privacy: .public)")
        importExternalFiles([URL(fileURLWithPath: filename)])
        return true
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        photonStackMacLogger.notice(
            "Received openFiles event for \(filenames.count, privacy: .public) file(s)"
        )
        importExternalFiles(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: .success)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let hasUnsavedDocument = sender.windows.contains(where: {
            $0.isDocumentEdited && ($0.isVisible || $0.isMiniaturized) && !($0 is NSPanel)
        })
        let hasActiveProcessing = PhotonStackApplicationActivity.hasActiveProcessing
        if hasUnsavedDocument == false,
           hasActiveProcessing == false,
           PhotonStackApplicationActivity.hasPendingSettingsPersistence {
            Task { @MainActor in
                await PhotonStackApplicationActivity.waitForPendingSettingsPersistence()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        guard hasUnsavedDocument || hasActiveProcessing else {
            return .terminateNow
        }
        NotificationCenter.default.post(name: .photonStackRequestApplicationTermination, object: nil)
        return .terminateLater
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationShouldSaveApplicationState(_ app: NSApplication) -> Bool {
        false
    }

    func importExternalFiles(_ urls: [URL]) {
        guard urls.isEmpty == false else {
            photonStackMacLogger.notice("Skipping external import because no URLs were provided")
            return
        }

        photonStackMacLogger.notice("Queueing \(urls.count, privacy: .public) external import URL(s)")
        PhotonStackApplicationActivity.enqueueExternalFileImports(urls)
        showWorkspace()
        DispatchQueue.main.async {
            photonStackMacLogger.notice("Posting import notification for \(urls.count, privacy: .public) URL(s)")
            NotificationCenter.default.post(name: .photonStackImportAssetURLs, object: urls)
        }
    }

    private func launchArgumentURLs() -> [URL] {
        CommandLine.arguments.dropFirst().compactMap { argument in
            let url = URL(fileURLWithPath: argument)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }
            return url
        }
    }
}
