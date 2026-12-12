import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var manager = VMManager()
    @ObservedObject private var viewOptions = DisplayViewOptions.shared
    @State private var sidePanel: SidePanel = .serial
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            VMToolbar(
                manager: manager,
                audio: manager.audio,
                snapshots: manager.snapshots,
                viewOptions: viewOptions
            )
            if let error = manager.importError {
                Divider()
                importErrorBanner(error)
            }
            Divider()
            HSplitView {
                MultiDisplayPane(
                    manager: manager,
                    options: viewOptions,
                    isDropTargeted: isDropTargeted
                )
                .frame(minWidth: 480, minHeight: 640)
                sidePane
                    .frame(minWidth: 280, idealWidth: 360)
            }
        }
        .onAppear {
            manager.loadInitialState()
            if CommandLine.arguments.contains("--autostart"), manager.selectedVM != nil {
                manager.start()
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .sheet(item: $manager.pendingZipImport) { pending in
            VMConfigSheet(
                mode: .create(archiveURL: pending.zipURL),
                initialSettings: pending.initialSettings,
                onCancel: {
                    manager.pendingZipImport = nil
                },
                onConfirm: { settings in
                    manager.confirmImportZip(from: pending.zipURL, settings: settings)
                }
            )
        }
        .sheet(isPresented: $manager.isEditingSettings) {
            if let vm = manager.selectedVM {
                VMConfigSheet(
                    mode: .edit(bundleURL: vm.url),
                    initialSettings: vm.settings,
                    onCancel: {
                        manager.isEditingSettings = false
                    },
                    onConfirm: { settings in
                        manager.isEditingSettings = false
                        manager.updateSelectedVMSettings(settings)
                    }
                )
            }
        }
        .frame(minWidth: 960, minHeight: 680)
    }

    private func importErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            Button {
                manager.clearImportError()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !manager.isRunning, !manager.isImporting else { return false }
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let direct = item as? URL {
                url = direct
            } else {
                url = nil
            }
            guard let url else { return }
            DispatchQueue.main.async {
                manager.openSelectedURL(url.standardizedFileURL)
            }
        }
        return true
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
            case .snapshots:
                SnapshotsView(
                    snapshots: manager.snapshots,
                    isVMRunning: manager.isRunning,
                    hasImage: manager.selectedVM != nil
                )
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
    case snapshots = "Snapshots"
    case log = "App Log"

    var id: String { rawValue }
}

private struct VMToolbar: View {
    @ObservedObject var manager: VMManager
    @ObservedObject var audio: AudioBridge
    @ObservedObject var snapshots: SnapshotManager
    @ObservedObject var viewOptions: DisplayViewOptions
    @State private var showAudioPopover = false

    private var isBusy: Bool {
        manager.isImporting || snapshots.isBusy
    }

    private var speakerIcon: String {
        if audio.isMuted || audio.volume <= 0.001 {
            return "speaker.slash.fill"
        } else if audio.volume < 0.5 {
            return "speaker.wave.1.fill"
        } else {
            return "speaker.wave.2.fill"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Button("Start") { manager.start() }
                .disabled(manager.isRunning || manager.selectedVM == nil || isBusy)
            Button("Stop") { manager.stop() }
                .disabled(!manager.isRunning || isBusy)
            Button("Reset") { manager.reset() }
                .disabled(!manager.isRunning || isBusy)

            Divider().frame(height: 20)

            Menu {
                if !manager.availableVMs.isEmpty {
                    Section("Android Environments") {
                        ForEach(manager.availableVMs) { vm in
                            Button {
                                manager.selectVM(vm)
                            } label: {
                                if manager.selectedVM?.id == vm.id {
                                    Label(vm.name, systemImage: "checkmark")
                                } else {
                                    Text(vm.name)
                                }
                            }
                        }
                    }
                    Divider()
                }
                Button("Import UTM-VM-*.zip…") { manager.importZip() }
                Button("Open existing .utm…") { manager.chooseImage() }
                if manager.selectedVM != nil {
                    Button("VM Settings…") { manager.isEditingSettings = true }
                }
                Divider()
                Button("Reveal VMs Folder") { manager.revealVMsFolder() }
            } label: {
                Label(manager.selectedVM?.name ?? "Select Android VM", systemImage: "desktopcomputer")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: 240)
            .disabled(manager.isRunning || isBusy)

            Button("Import .zip…") { manager.importZip() }
                .disabled(manager.isRunning || isBusy)

            Button {
                manager.isEditingSettings = true
            } label: {
                Label("Settings", systemImage: "slider.horizontal.3")
            }
            .disabled(manager.isRunning || manager.selectedVM == nil || isBusy)
            .help("Configure CPU, memory, display resolution, and ports")

            Button("Screenshot…") { manager.saveScreenshot() }
                .disabled(!manager.isRunning)

            Button {
                manager.pasteClipboard()
            } label: {
                Image(systemName: "doc.on.clipboard")
                    .frame(width: 16)
            }
            .disabled(!manager.isRunning)
            .help("Paste macOS clipboard into focused Android field (⌘⇧V)")

            Button {
                showAudioPopover.toggle()
            } label: {
                Image(systemName: speakerIcon)
                    .frame(width: 16)
            }
            .disabled(!manager.isRunning || !(manager.selectedVM?.settings.audioEnabled ?? true))
            .help("Audio volume and mute")
            .popover(isPresented: $showAudioPopover, arrowEdge: .bottom) {
                HStack(spacing: 10) {
                    Button {
                        audio.toggleMute()
                    } label: {
                        Image(systemName: speakerIcon)
                            .frame(width: 18)
                    }
                    .buttonStyle(.borderless)
                    .help(audio.isMuted ? "Unmute" : "Mute")

                    Slider(value: $audio.volume, in: 0...1)
                        .frame(width: 130)
                        .disabled(audio.isMuted)

                    Text("\(Int((audio.isMuted ? 0 : audio.volume) * 100))%")
                        .font(.system(.caption, design: .monospaced))
                        .frame(width: 34, alignment: .trailing)
                }
                .padding(12)
            }

            if manager.displays.count > 1 {
                Menu {
                    Button {
                        manager.displayLayout = .sideBySide
                    } label: {
                        if manager.displayLayout == .sideBySide {
                            Label("Side by Side", systemImage: "checkmark")
                        } else {
                            Text("Side by Side")
                        }
                    }
                    Divider()
                    ForEach(0..<manager.displays.count, id: \.self) { idx in
                        Button {
                            manager.displayLayout = .single(idx)
                        } label: {
                            if manager.displayLayout == .single(idx) {
                                Label("Display \(idx + 1)", systemImage: "checkmark")
                            } else {
                                Text("Display \(idx + 1)")
                            }
                        }
                    }
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                }
                .help("Switch display layout")
            }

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

            if manager.isImporting || snapshots.isBusy {
                ProgressView()
                    .controlSize(.small)
            }
            Text(manager.importStatus ?? snapshots.busyMessage ?? manager.status)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            DisplayStatus(bridge: manager.display)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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

private struct MultiDisplayPane: View {
    @ObservedObject var manager: VMManager
    @ObservedObject var options: DisplayViewOptions
    let isDropTargeted: Bool

    var body: some View {
        if manager.isRunning, manager.displays.count > 1, manager.displayLayout == .sideBySide {
            HStack(spacing: 2) {
                ForEach(Array(manager.displays.enumerated()), id: \.offset) { idx, bridge in
                    ZStack(alignment: .topLeading) {
                        SingleDisplayCanvas(
                            bridge: bridge,
                            input: idx == 0 ? manager.input : nil,
                            options: options,
                            displayIndex: idx
                        )
                        Text("Display \(idx + 1)")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.65), in: Capsule())
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                }
            }
            .background(Color(nsColor: .separatorColor))
        } else {
            DisplayPane(
                manager: manager,
                bridge: manager.display,
                input: manager.input,
                options: options,
                isDropTargeted: isDropTargeted
            )
        }
    }
}

private struct SingleDisplayCanvas: View {
    @ObservedObject var bridge: DisplayBridge
    let input: InputController?
    @ObservedObject var options: DisplayViewOptions
    let displayIndex: Int

    var body: some View {
        ZStack {
            Color.black
            VMDisplayView(bridge: bridge, input: input, options: options)
                .id(bridge.id)
            if bridge.width == 0 {
                VStack(spacing: 6) {
                    Text("Display \(displayIndex + 1)")
                        .font(.headline)
                    Text(bridge.connected ? "Waiting for scanout…" : "Not connected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.white)
                .allowsHitTesting(false)
            }
        }
    }
}

private struct DisplayPane: View {
    @ObservedObject var manager: VMManager
    @ObservedObject var bridge: DisplayBridge
    let input: InputController?
    @ObservedObject var options: DisplayViewOptions
    let isDropTargeted: Bool

    var body: some View {
        ZStack {
            Color.black
            VMDisplayView(bridge: bridge, input: input, options: options)
                .id(bridge.id)

            if bridge.width == 0 {
                overlayContent
            }

            if isDropTargeted && !manager.isRunning && !manager.isImporting {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(16)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var overlayContent: some View {
        if manager.isImporting {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text(manager.importStatus ?? "Creating Android environment…")
                    .font(.headline)
                Text("Extracting image into Application Support/VirtDroid/VMs")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.white)
            .allowsHitTesting(false)
        } else if manager.isRunning {
            VStack(spacing: 8) {
                Text("VirtDroid")
                    .font(.largeTitle.weight(.semibold))
                Text(bridge.connected ? "Waiting for first frame…" : "Starting VM…")
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.white)
            .allowsHitTesting(false)
        } else if let vm = manager.selectedVM {
            VStack(spacing: 14) {
                Text(vm.name)
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                Text("\(vm.memoryMB) MB RAM · \(vm.cpus) vCPU · \(vm.settings.resolution)\(vm.settings.displayCount > 1 ? " ×\(vm.settings.displayCount)" : "") · ADB :\(vm.settings.adbPort)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("Start Android") {
                        manager.start()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button("Settings…") {
                        manager.isEditingSettings = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)

                    Button("Import .zip…") {
                        manager.importZip()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                Text("Drop a UTM-VM-*.zip or .utm bundle here to add another environment")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(24)
            .foregroundStyle(.white)
        } else {
            VStack(spacing: 14) {
                Text("VirtDroid")
                    .font(.largeTitle.weight(.semibold))
                Text("Select a UTM-VM-*.zip archive to create an Android environment.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Button("Import UTM-VM-*.zip…") {
                        manager.importZip()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button("Open existing .utm…") {
                        manager.chooseImage()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                Text("Or drag and drop a .zip / .utm file onto this window")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(24)
            .foregroundStyle(.white)
        }
    }
}
