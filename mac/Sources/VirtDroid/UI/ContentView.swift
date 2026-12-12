import SwiftUI

struct ContentView: View {
    @StateObject private var manager = VMManager()

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                DisplayPane(bridge: manager.display, input: manager.input)
                    .frame(minWidth: 480, minHeight: 640)
                logPane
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

    private var logPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Log")
                .font(.headline)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            Divider()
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
        .background(Color(nsColor: .textBackgroundColor))
    }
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

    var body: some View {
        ZStack {
            Color.black
            VMDisplayView(bridge: bridge, input: input)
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
