import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var manager = VMManager()
    @ObservedObject private var viewOptions = DisplayViewOptions.shared

    @AppStorage("vDroid.showInspector") private var showInspector = true
    @State private var sidePanel: SidePanel = .serial
    @State private var isDropTargeted = false

    private var isBusy: Bool {
        manager.isImporting || manager.isPreparing || manager.snapshots.isBusy
    }

    var body: some View {
        VStack(spacing: 0) {
            if let error = manager.importError {
                importErrorBanner(error)
                Divider()
            }

            Group {
                if showInspector {
                    HSplitView {
                        mainStageColumn
                            .frame(minWidth: 500, minHeight: 560)
                        inspectorPane
                            .frame(minWidth: 300, idealWidth: 350, maxWidth: 520)
                    }
                } else {
                    mainStageColumn
                        .frame(minWidth: 500, minHeight: 560)
                }
            }
        }
        .navigationTitle(manager.selectedVM?.name ?? "vDroid")
        .navigationSubtitle(windowSubtitle)
        .toolbar {
            vmToolbarContent
        }
        .onAppear {
            manager.loadInitialState()
            if CommandLine.arguments.contains("--autostart"), manager.selectedVM != nil {
                manager.start()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vDroidToggleInspector)) { _ in
            withAnimation(.easeInOut(duration: 0.18)) {
                showInspector.toggle()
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
        .frame(minWidth: 780, minHeight: 620)
    }

    private var windowSubtitle: String {
        if let status = manager.importStatus ?? manager.snapshots.busyMessage {
            return status
        }
        guard let vm = manager.selectedVM else {
            return "Android Virtualization"
        }
        let specs = "\(vm.cpus) vCPU · \(UIFormatters.memoryString(vm.memoryMB)) · \(vm.settings.resolution)"
        return manager.isRunning ? "\(manager.status) · \(specs)" : specs
    }

    // MARK: - Main Stage Column (Display + Status Bar)

    private var mainStageColumn: some View {
        VStack(spacing: 0) {
            DisplayPane(
                manager: manager,
                options: viewOptions,
                isDropTargeted: isDropTargeted
            )
            .overlay(alignment: .top) {
                if let toast = manager.toast {
                    ToastBannerView(toast: toast)
                        .padding(.top, 14)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .zIndex(50)
                }
            }

            Divider()

            StatusFooterBar(
                manager: manager,
                snapshots: manager.snapshots,
                viewOptions: viewOptions
            )
        }
    }

    // MARK: - Unified macOS Toolbar

    @ToolbarContentBuilder
    private var vmToolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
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
                Button {
                    manager.importZip()
                } label: {
                    Label("Import UTM-VM-*.zip…", systemImage: "square.and.arrow.down")
                }
                Button {
                    manager.chooseImage()
                } label: {
                    Label("Open Existing .utm…", systemImage: "folder")
                }
                if manager.selectedVM != nil {
                    Divider()
                    Button {
                        manager.isEditingSettings = true
                    } label: {
                        Label("VM Settings…", systemImage: "slider.horizontal.3")
                    }
                }
                Divider()
                Button {
                    manager.revealVMsFolder()
                } label: {
                    Label("Reveal VMs Folder", systemImage: "folder.badge.gearshape")
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "iphone.gen3")
                        .foregroundStyle(manager.isRunning ? Color.green : Color.accentColor)
                    Text(manager.selectedVM?.name ?? "Select Android VM")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 180, alignment: .leading)
                }
            }
            .disabled(manager.isRunning || isBusy)
            .help("Switch Android VM or import a new archive")
        }

        ToolbarItemGroup(placement: .principal) {
            if !manager.isRunning {
                Button {
                    manager.start()
                } label: {
                    Label("Start", systemImage: "play.fill")
                }
                .disabled(manager.selectedVM == nil || isBusy)
                .help("Start Android VM (⌘R)")
            } else {
                Button {
                    manager.togglePause()
                } label: {
                    Label(
                        manager.isPaused ? "Resume" : "Pause",
                        systemImage: manager.isPaused ? "play.fill" : "pause.fill"
                    )
                }
                .disabled(isBusy)
                .help(manager.isPaused ? "Resume VM (⌘R)" : "Pause VM (⌘R)")

                Button {
                    manager.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .disabled(isBusy)
                .help("Stop VM (⌘.)")

                Button {
                    manager.reset()
                } label: {
                    Label("Reset", systemImage: "arrow.clockwise")
                }
                .disabled(isBusy)
                .help("Restart VM (⇧⌘R)")
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                manager.saveScreenshot()
            } label: {
                Label("Screenshot", systemImage: "camera")
            }
            .disabled(!manager.isRunning)
            .help("Save PNG screenshot (⇧⌘S)")

            Button {
                manager.pasteClipboard()
            } label: {
                Label("Paste Clipboard", systemImage: "doc.on.clipboard")
            }
            .disabled(!manager.isRunning || manager.isPaused)
            .help("Type macOS clipboard text into Android (⇧⌘V)")

            Menu {
                Button {
                    viewOptions.fitToWindow()
                } label: {
                    Label("Fit to Window", systemImage: viewOptions.scaleMode == .fit && abs(viewOptions.zoom - 1) < 0.01 ? "checkmark" : "arrow.up.left.and.arrow.down.right")
                }
                Button {
                    viewOptions.actualSize()
                } label: {
                    Label("Actual Size (1:1)", systemImage: viewOptions.scaleMode == .actual && abs(viewOptions.zoom - 1) < 0.01 ? "checkmark" : "1.square")
                }
                Divider()
                Button("Zoom In") { viewOptions.zoomIn() }
                Button("Zoom Out") { viewOptions.zoomOut() }
                Divider()
                Button("Toggle Full Screen") {
                    NSApp.keyWindow?.toggleFullScreen(nil)
                }
            } label: {
                Label("Display", systemImage: "aspectratio")
            }
            .help("Display scaling & zoom options")

            Button {
                manager.isEditingSettings = true
            } label: {
                Label("Settings", systemImage: "slider.horizontal.3")
            }
            .disabled(manager.isRunning || manager.selectedVM == nil || isBusy)
            .help("Configure CPU, memory, display, shared folder, and ADB port (⌘,)")

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showInspector.toggle()
                }
            } label: {
                Label("Toggle Inspector", systemImage: "sidebar.trailing")
            }
            .help(showInspector ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
        }
    }

    // MARK: - Error Banner

    private func importErrorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            Button {
                manager.clearImportError()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.11))
    }

    // MARK: - Drag & Drop Handling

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

    // MARK: - Collapsible Right Inspector

    private var inspectorPane: some View {
        VStack(spacing: 0) {
            inspectorTabBar
            Divider()

            switch sidePanel {
            case .serial:
                SerialConsoleView(
                    console: manager.serial,
                    onCopyFeedback: { msg in manager.showToast(msg, style: .success) }
                )
            case .snapshots:
                SnapshotsView(
                    snapshots: manager.snapshots,
                    isVMRunning: manager.isRunning,
                    hasImage: manager.selectedVM != nil
                )
            case .log:
                AppLogPane(
                    log: manager.log,
                    onClear: { manager.clearLog() },
                    onCopy: {
                        UIFormatters.copyToPasteboard(manager.log)
                        manager.showToast("Copied app log to clipboard", style: .success)
                    }
                )
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var inspectorTabBar: some View {
        HStack(spacing: 4) {
            ForEach(SidePanel.allCases) { panel in
                let isSelected = sidePanel == panel
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        sidePanel = panel
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: panel.icon)
                            .font(.system(size: 11, weight: .semibold))
                        Text(panel.shortTitle)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)

                        if panel == .serial && manager.serial.connected {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                        } else if panel == .snapshots && !manager.snapshots.snapshots.isEmpty {
                            Text("\(manager.snapshots.snapshots.count)")
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    (isSelected ? Color.accentColor : Color.secondary).opacity(0.18),
                                    in: Capsule()
                                )
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .padding(.horizontal, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }
}

// MARK: - Side Panel Enum

private enum SidePanel: String, CaseIterable, Identifiable {
    case serial = "Serial Console"
    case snapshots = "Snapshots"
    case log = "App Log"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .serial: return "Serial"
        case .snapshots: return "Snapshots"
        case .log: return "Log"
        }
    }

    var icon: String {
        switch self {
        case .serial: return "terminal"
        case .snapshots: return "clock.arrow.circlepath"
        case .log: return "doc.text"
        }
    }
}

// MARK: - App Log Inspector Pane

private struct AppLogPane: View {
    let log: String
    let onClear: () -> Void
    let onCopy: () -> Void

    @State private var autoScroll = true

    private var lineCount: Int {
        guard !log.isEmpty else { return 0 }
        return log.reduce(0) { $0 + ($1 == "\n" ? 1 : 0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "text.alignleft")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("\(lineCount) event\(lineCount == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()

                Spacer()

                Toggle(isOn: $autoScroll) {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 11))
                }
                .toggleStyle(.button)
                .buttonStyle(.borderless)
                .foregroundStyle(autoScroll ? Color.accentColor : Color.secondary)
                .help(autoScroll ? "Auto-scroll enabled" : "Auto-scroll paused")

                Button(action: onCopy) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .disabled(log.isEmpty)
                .help("Copy all log lines")

                Button(action: onClear) {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .disabled(log.isEmpty)
                .help("Clear app log")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))

            Divider()

            if log.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("No events logged yet")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("VM lifecycle events, ADB discovery, and screenshots appear here.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
            } else {
                FastMonospaceTextView(text: log, autoScroll: autoScroll, fontSize: 11)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - Bottom Status Footer Bar

private struct StatusFooterBar: View {
    @ObservedObject var manager: VMManager
    @ObservedObject var snapshots: SnapshotManager
    @ObservedObject var viewOptions: DisplayViewOptions

    private var statusKind: VMStatusBadge.StateKind {
        if manager.isImporting || manager.isPreparing || snapshots.isBusy {
            return .busy
        }
        if manager.status == "Error" {
            return .error
        }
        if manager.isPaused {
            return .paused
        }
        if manager.isRunning {
            return .running
        }
        return .stopped
    }

    private var statusText: String {
        manager.importStatus ?? snapshots.busyMessage ?? manager.status
    }

    private var zoomLabel: String {
        let pct = Int((viewOptions.zoom * 100).rounded())
        if viewOptions.scaleMode == .fit && pct == 100 {
            return "Fit"
        }
        return "\(pct)%"
    }

    var body: some View {
        HStack(spacing: 10) {
            VMStatusBadge(text: statusText, state: statusKind, compact: true)

            if manager.isRunning, let port = manager.selectedVM?.settings.adbPort {
                if let ip = manager.vmIPAddress {
                    Button {
                        manager.copyADBConnectCommand()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "cable.connector")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.green)
                            Text("ADB 127.0.0.1:\(port)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                            Text("(\(ip))")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(0.06))
                                .overlay(
                                    Capsule().strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.6)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Click to copy: adb connect 127.0.0.1:\(port)")
                } else {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                        Text("Waiting for VM IP (ADB :\(port))…")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let vm = manager.selectedVM {
                Text(vm.url.lastPathComponent)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if !manager.displayResolutionLabel.isEmpty {
                Text(manager.displayResolutionLabel)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 2) {
                Button {
                    viewOptions.zoomOut()
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 18)
                }
                .buttonStyle(.plain)
                .disabled(viewOptions.zoom <= viewOptions.minZoom + 0.001)
                .help("Zoom Out (⌘-)")

                Button {
                    if viewOptions.scaleMode == .fit && abs(viewOptions.zoom - 1) < 0.01 {
                        viewOptions.actualSize()
                    } else {
                        viewOptions.fitToWindow()
                    }
                } label: {
                    Text(zoomLabel)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .frame(minWidth: 36, minHeight: 18)
                }
                .buttonStyle(.plain)
                .help("Click to toggle Fit / Actual Size")

                Button {
                    viewOptions.zoomIn()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 20, height: 18)
                }
                .buttonStyle(.plain)
                .disabled(viewOptions.zoom >= viewOptions.maxZoom - 0.001)
                .help("Zoom In (⌘+)")
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.6)
                    )
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Studio Display Viewport

private struct DisplayPane: View {
    @ObservedObject var manager: VMManager
    @ObservedObject var options: DisplayViewOptions
    let isDropTargeted: Bool

    var body: some View {
        GeometryReader { geo in
            let targetSize = displayTargetSize(in: geo.size)
            ZStack {
                StudioCanvasBackground(accentGlow: !manager.isRunning)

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
                    pausedOverlay
                }

                if isDropTargeted && !manager.isRunning && !manager.isImporting && !manager.isPreparing {
                    dropZoneOverlay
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

    // MARK: Paused Overlay

    private var pausedOverlay: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()

            VStack(spacing: 14) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(.orange)

                VStack(spacing: 4) {
                    Text("Android VM Paused")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("CPU and memory state are frozen.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                }

                HStack(spacing: 10) {
                    Button {
                        manager.togglePause()
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button {
                        manager.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 24, y: 10)
        }
    }

    // MARK: Drop Overlay

    private var dropZoneOverlay: some View {
        ZStack {
            Color.accentColor.opacity(0.12)
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [9, 6]))
                .padding(18)

            VStack(spacing: 10) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(Color.accentColor)
                Text("Drop Archive or Bundle to Import")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("Supports UTM-VM-*.zip archives and .utm bundles")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .allowsHitTesting(false)
    }

    // MARK: Stopped / Preparing / Empty Overlays

    @ViewBuilder
    private var overlayContent: some View {
        if manager.isImporting || manager.isPreparing {
            preparingCard
        } else if let vm = manager.selectedVM {
            readyVMCard(vm)
        } else {
            emptyWelcomeCard
        }
    }

    private var preparingCard: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)

            VStack(spacing: 6) {
                Text(manager.importStatus ?? "Preparing Android VM…")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Text("Apple Virtualization.framework · APFS sparse storage")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 28)
        .frame(maxWidth: 420)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
        .allowsHitTesting(false)
    }

    private func readyVMCard(_ vm: VMEntry) -> some View {
        let dims = UIFormatters.parseResolution(vm.settings.resolution)
        return VStack(spacing: 20) {
            DeviceSilhouetteView(
                width: dims.width,
                height: dims.height,
                displayCount: vm.settings.displayCount,
                accent: .green
            )

            VStack(spacing: 6) {
                Text(vm.name)
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text(vm.isManaged ? "Managed Android Environment" : vm.url.path)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            // Hardware spec chips
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    SpecChip(icon: "cpu", label: "\(vm.cpus) vCPU", tint: .cyan)
                    SpecChip(icon: "memorychip", label: UIFormatters.memoryString(vm.memoryMB), tint: .purple)
                    SpecChip(
                        icon: "display",
                        label: "\(vm.settings.resolution) · \(vm.settings.lcdDensity) dpi",
                        tint: .blue
                    )
                }
                HStack(spacing: 8) {
                    SpecChip(icon: "cable.connector", label: "ADB :\(vm.settings.adbPort)", tint: .green)
                    if vm.settings.audioEnabled {
                        SpecChip(icon: "speaker.wave.2.fill", label: "CoreAudio", tint: .orange)
                    }
                    if !vm.settings.sharedFolderPath.isEmpty {
                        SpecChip(
                            icon: "folder.fill",
                            label: vm.settings.sharedFolderReadOnly ? "Shared (RO)" : "Shared Folder",
                            tint: .yellow
                        )
                    }
                }
            }

            // Primary & secondary actions
            HStack(spacing: 10) {
                Button {
                    manager.start()
                } label: {
                    Label("Start Android", systemImage: "play.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)

                Button {
                    manager.isEditingSettings = true
                } label: {
                    Label("Settings", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    manager.importZip()
                } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            HStack(spacing: 6) {
                Image(systemName: "arrow.down.doc")
                    .font(.caption2)
                Text("Drop a UTM-VM-*.zip or .utm bundle anywhere to import")
                    .font(.caption2)
            }
            .foregroundStyle(.white.opacity(0.4))
            .padding(.top, 2)
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 28)
        .frame(maxWidth: 500)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.16), Color.white.opacity(0.05)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                )
        )
        .shadow(color: .black.opacity(0.4), radius: 28, y: 12)
        .padding(24)
    }

    private var emptyWelcomeCard: some View {
        VStack(spacing: 20) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 76, height: 76)
                    .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
            } else {
                Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                    .font(.system(size: 46, weight: .light))
                    .foregroundStyle(.green)
            }

            VStack(spacing: 6) {
                Text("Welcome to vDroid")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("Run native ARM64 Android images on Apple Silicon with zero external dependencies.")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.68))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }

            HStack(spacing: 8) {
                SpecChip(icon: "cpu", label: "Virtualization.framework", tint: .green)
                SpecChip(icon: "externaldrive.fill", label: "APFS Sparse", tint: .blue)
                SpecChip(icon: "bolt.fill", label: "Native Speed", tint: .orange)
            }

            HStack(spacing: 10) {
                Button {
                    manager.importZip()
                } label: {
                    Label("Import UTM-VM-*.zip…", systemImage: "square.and.arrow.down")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.large)

                Button {
                    manager.chooseImage()
                } label: {
                    Label("Open Existing .utm…", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            VStack(spacing: 4) {
                Image(systemName: "arrow.down.to.line.compact")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.45))
                Text("Or drag and drop a UTM-VM-*.zip / .utm bundle onto this window")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            )
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 30)
        .frame(maxWidth: 500)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.045))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.4), radius: 28, y: 12)
        .padding(24)
    }
}
