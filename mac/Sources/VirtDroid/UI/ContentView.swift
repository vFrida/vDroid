import AppKit
import SwiftUI

struct ContentView: View {
    @StateObject private var manager = VMManager()
    @ObservedObject private var viewOptions = DisplayViewOptions.shared
    @State private var sidePanel: SidePanel = .serial

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                DisplayPane(bridge: manager.display, input: manager.input, options: viewOptions)
                    .frame(minWidth: 480, minHeight: 640)
                sidePane
                    .frame(minWidth: 280, idealWidth: 360)
            }
        }
        .onAppear {
            manager.selectDefaultImage()
            if CommandLine.arguments.contains("--autostart") {
                manager.start()
            }
        }
        .frame(minWidth: 900, minHeight: 680)
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            Button("Start") { manager.start() }
                .disabled(manager.isRunning)
            Button("Stop") { manager.stop() }
                .disabled(!manager.isRunning)
            Button("Reset") { manager.reset() }
                .disabled(!manager.isRunning)

            Divider().frame(height: 20)

            Button("Choose .utm…") { manager.chooseImage() }
                .disabled(manager.isRunning)
            Button("Screenshot…") { manager.saveScreenshot() }
                .disabled(!manager.isRunning)
            Menu("View") {
                Button("Fit to Window") { viewOptions.fitToWindow() }
                Button("Actual Size") { viewOptions.actualSize() }
                Divider()
                Button("Zoom In") { viewOptions.zoomIn() }
                Button("Zoom Out") { viewOptions.zoomOut() }
                Divider()
                Button("Toggle Full Screen") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
            }

            Divider().frame(height: 20)

            Text(manager.status)
                .font(.system(.body, design: .monospaced))
            Text(manager.imagePath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            DisplayStatus(bridge: manager.display)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var sidePane: some View {
        VStack(spacing: 0) {
            Picker("", selection: $sidePanel) {
                ForEach(SidePanel.allCases) { panel in
                    Text(panel.rawValue).tag(panel)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(6)

            Divider()

            switch sidePanel {
            case .serial:
                SerialConsoleView(console: manager.serial)
            case .log:
                logPane
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var logPane: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(manager.log)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .id("log-end")
            }
            .onChange(of: manager.log) {
                proxy.scrollTo("log-end", anchor: .bottom)
            }
        }
    }
}

private enum SidePanel: String, CaseIterable, Identifiable {
    case serial = "Serial Console"
    case log = "App Log"

    var id: String { rawValue }
}

private struct DisplayStatus: View {
    @ObservedObject var bridge: DisplayBridge

    var body: some View {
        if bridge.width > 0 {
            Text("\(bridge.width)x\(bridge.height)")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }
}

private struct DisplayPane: View {
    @ObservedObject var bridge: DisplayBridge
    let input: InputController?
    @ObservedObject var options: DisplayViewOptions

    var body: some View {
        ZStack {
            Color.black
            VMDisplayView(bridge: bridge, input: input, options: options)
            if bridge.width == 0 {
                VStack(spacing: 8) {
                    Text("VirtDroid")
                        .font(.largeTitle.weight(.semibold))
                    Text(bridge.connected ? "Waiting for first frame..." : "Display not connected")
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.white)
                .allowsHitTesting(false)
            }
        }
    }
}
