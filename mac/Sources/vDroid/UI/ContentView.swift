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
                snapshots: manager.snapshots,
                viewOptions: viewOptions
            )
            if let error = manager.importError {
                Divider()
                importErrorBanner(error)
            }
            Divider()
            HSplitView {
                DisplayPane(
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
        guard !manager.isRunning, !manager.isImporting, !manager.isPreparing else { return false }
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
    @ObservedObject var snapshots: SnapshotManager
    @ObservedObject var viewOptions: DisplayViewOptions

    private var isBusy: Bool {
        manager.isImporting || manager.isPreparing || snapshots.isBusy
    }

    var body: some View {
        HStack(spacing: 10) {
            Button("Start") { manager.start() }
                .disabled(manager.isRunning || manager.selectedVM == nil || isBusy)
            Button(manager.isPaused ? "Resume" : "Pause") { manager.togglePause() }
                .disabled(!manager.isRunning || isBusy)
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
            .frame(maxWidth: 220)
            .disabled(manager.isRunning || isBusy)

            Button("Import .zip…") { manager.importZip() }
                .disabled(manager.isRunning || isBusy)

            Button {
                manager.isEditingSettings = true
            } label: {
                Label("Settings", systemImage: "slider.horizontal.3")
            }
            .disabled(manager.isRunning || manager.selectedVM == nil || isBusy)
            .help("Configure CPU, memory, display resolution, shared folder, and ADB port")

            Button("Screenshot…") { manager.saveScreenshot() }
                .disabled(!manager.isRunning)

            Button {
                manager.pasteClipboard()
            } label: {
                Image(systemName: "doc.on.clipboard")
                    .frame(width: 16)
            }
            .disabled(!manager.isRunning || manager.isPaused)
            .help("Paste macOS clipboard into focused Android field (⌘⇧V)")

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

            if isBusy {
                ProgressView()
                    .controlSize(.small)
            }
            Text(manager.importStatus ?? snapshots.busyMessage ?? manager.status)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            if let ip = manager.vmIPAddress, let port = manager.selectedVM?.settings.adbPort {
                Text("ADB :\(port) (\(ip))")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else if !manager.displayResolutionLabel.isEmpty {
                Text(manager.displayResolutionLabel)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct DisplayPane: View {
    @ObservedObject var manager: VMManager
    @ObservedObject var options: DisplayViewOptions
    let isDropTargeted: Bool

    var body: some View {
        GeometryReader { geo in
            let targetSize = displayTargetSize(in: geo.size)
            ZStack {
                Color.black

                if manager.virtualMachine != nil {
                    VZDisplayView(
                        virtualMachine: manager.virtualMachine,
                        hostController: manager.displayHost,
                        options: options
                    )
                    .frame(width: targetSize.width, height: targetSize.height)
                }

                if !manager.isRunning {
                    overlayContent
                } else if manager.isPaused {
                    VStack(spacing: 10) {
                        Text("Paused")
                            .font(.title2.weight(.semibold))
                        Button("Resume") {
                            manager.togglePause()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(20)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.white)
                }

                if isDropTargeted && !manager.isRunning && !manager.isImporting && !manager.isPreparing {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                        .padding(16)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
    }

    private func displayTargetSize(in container: CGSize) -> CGSize {
        let zoom = options.zoom
        switch options.scaleMode {
        case .fit:
            return CGSize(
                width: max(1, container.width * zoom),
                height: max(1, container.height * zoom)
            )
        case .actual:
            let scale = NSScreen.main?.backingScaleFactor ?? 2.0
            let guest = manager.guestPixelSize
            return CGSize(
                width: max(1, (guest.width / scale) * zoom),
                height: max(1, (guest.height / scale) * zoom)
            )
        }
    }

    @ViewBuilder
    private var overlayContent: some View {
        if manager.isImporting || manager.isPreparing {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text(manager.importStatus ?? "Preparing Android VM…")
                    .font(.headline)
                Text("Apple Virtualization.framework · APFS sparse storage")
                    .font(.caption)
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
                Text("Powered by Apple Virtualization.framework · Drop a UTM-VM-*.zip or .utm here")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(24)
            .foregroundStyle(.white)
        } else {
            VStack(spacing: 14) {
                Text("vDroid")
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
                Text("Powered by Apple Virtualization.framework · Zero external dependencies")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(24)
            .foregroundStyle(.white)
        }
    }
}
