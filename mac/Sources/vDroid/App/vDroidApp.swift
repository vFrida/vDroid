import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@main
struct vDroidApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("vDroid", id: "main") {
            ContentView()
        }
        .defaultSize(width: 1120, height: 800)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: true))
        .windowResizability(.contentMinSize)
        .commands {
            CommandMenu("VM") {
                Button("Start / Pause") {
                    NotificationCenter.default.post(name: .vDroidStartOrTogglePause, object: nil)
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Stop") {
                    NotificationCenter.default.post(name: .vDroidStopVM, object: nil)
                }
                .keyboardShortcut(".", modifiers: .command)

                Button("Restart") {
                    NotificationCenter.default.post(name: .vDroidResetVM, object: nil)
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Divider()

                Button("Save Screenshot…") {
                    NotificationCenter.default.post(name: .vDroidTakeScreenshot, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button("Paste Clipboard to Android") {
                    NotificationCenter.default.post(name: .vDroidPasteClipboard, object: nil)
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])

                Divider()

                Button("Import UTM-VM-*.zip…") {
                    NotificationCenter.default.post(name: .vDroidImportZip, object: nil)
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])

                Button("VM Settings…") {
                    NotificationCenter.default.post(name: .vDroidOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }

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

                Button("Toggle Inspector") {
                    NotificationCenter.default.post(name: .vDroidToggleInspector, object: nil)
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
            }
        }
    }
}
