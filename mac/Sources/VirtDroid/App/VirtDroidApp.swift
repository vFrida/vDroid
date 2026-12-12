import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct VirtDroidApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("VirtDroid") {
            ContentView()
        }
        .defaultSize(width: 1100, height: 800)
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("Display") {
                Button("Fit to Window") {
                    DisplayViewOptions.shared.fitToWindow()
                }
                .keyboardShortcut("9", modifiers: .command)

                Button("Actual Size") {
                    DisplayViewOptions.shared.actualSize()
                }
                .keyboardShortcut("0", modifiers: .command)

                Divider()

                Button("Zoom In") {
                    DisplayViewOptions.shared.zoomIn()
                }
                .keyboardShortcut("=", modifiers: .command)

                Button("Zoom Out") {
                    DisplayViewOptions.shared.zoomOut()
                }
                .keyboardShortcut("-", modifiers: .command)

                Divider()

                Button("Paste Clipboard to Android") {
                    NotificationCenter.default.post(name: .virtDroidPasteClipboard, object: nil)
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            }
        }
    }
}
