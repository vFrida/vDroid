import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import Virtualization

extension Notification.Name {
    static let vDroidPasteClipboard = Notification.Name("vDroid.pasteClipboard")
    static let vDroidToggleInspector = Notification.Name("vDroid.toggleInspector")
    static let vDroidStartOrTogglePause = Notification.Name("vDroid.startOrTogglePause")
    static let vDroidStopVM = Notification.Name("vDroid.stopVM")
    static let vDroidResetVM = Notification.Name("vDroid.resetVM")
    static let vDroidTakeScreenshot = Notification.Name("vDroid.takeScreenshot")
    static let vDroidOpenSettings = Notification.Name("vDroid.openSettings")
    static let vDroidImportZip = Notification.Name("vDroid.importZip")
}

struct PendingZipImport: Identifiable {
    let id = UUID()
    let zipURL: URL
    let initialSettings: VMSettings
}

/// Manages Android virtual machines natively through Apple `Virtualization.framework`
/// (`VZVirtualMachine`), with zero QEMU, D-Bus, or Homebrew runtime dependencies.
@MainActor
final class VMManager: NSObject, ObservableObject, VZVirtualMachineDelegate {
    @Published private(set) var status = "Stopped"
    @Published private(set) var isRunning = false
    @Published private(set) var isPaused = false
    @Published private(set) var isImporting = false
    @Published private(set) var isPreparing = false
    @Published private(set) var importStatus: String?
    @Published private(set) var importError: String?
    @Published private(set) var log = ""
    @Published private(set) var imagePath = "No VM selected"
    @Published private(set) var availableVMs: [VMEntry] = []
    @Published private(set) var selectedVM: VMEntry?
    @Published private(set) var virtualMachine: VZVirtualMachine?
    @Published private(set) var vmIPAddress: String?
    @Published private(set) var displayResolutionLabel = ""
    @Published private(set) var guestPixelSize = CGSize(width: 720, height: 1280)
    @Published var pendingZipImport: PendingZipImport?
    @Published var isEditingSettings = false
    @Published private(set) var toast: ToastMessage?

    let displayHost = VZDisplayHostController()
    let serial = SerialConsole()
    let snapshots = SnapshotManager()

    private let adbForwarder = AdbPortForwarder()
    private var ipPollTimer: Timer?
    private var toastDismissTask: Task<Void, Never>?
    private var currentMAC: String?
    private var logHandle: FileHandle?

    private static let selectedImageKey = "vDroid.selectedImagePath"
    private static let legacySelectedImageKey = "VirtDroid.selectedImagePath"

    override init() {
        super.init()
        serial.onFirstData = { [weak self] in
            self?.appendLog("serial console output received")
        }
        snapshots.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        snapshots.onRestoreLiveSnapshot = { [weak self] snapshotDir in
            guard let self else { return }
            try await self.restoreLiveSnapshot(from: snapshotDir)
        }
        NotificationCenter.default.addObserver(
            forName: .vDroidPasteClipboard,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pasteClipboard()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .vDroidStartOrTogglePause,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isRunning {
                    self.togglePause()
                } else {
                    self.start()
                }
            }
        }
        NotificationCenter.default.addObserver(
            forName: .vDroidStopVM,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .vDroidResetVM,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reset()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .vDroidTakeScreenshot,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.saveScreenshot()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .vDroidOpenSettings,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isRunning, !self.isImporting, !self.isPreparing, self.selectedVM != nil else { return }
                self.isEditingSettings = true
            }
        }
        NotificationCenter.default.addObserver(
            forName: .vDroidImportZip,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.importZip()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopSynchronouslyForTermination()
            }
        }
    }

    func loadInitialState() {
        refreshLibrary()

        let saved = UserDefaults.standard.string(forKey: Self.selectedImageKey)
            ?? UserDefaults.standard.string(forKey: Self.legacySelectedImageKey)
        if let saved {
            var url = URL(fileURLWithPath: saved).standardizedFileURL
            if !VMImporter.isValidUTMBundle(url),
               saved.contains("/Application Support/VirtDroid/VMs/") {
                let migrated = saved.replacingOccurrences(
                    of: "/Application Support/VirtDroid/VMs/",
                    with: "/Application Support/vDroid/VMs/"
                )
                url = URL(fileURLWithPath: migrated).standardizedFileURL
            }
            if url.pathExtension.lowercased() == "utm", VMImporter.isValidUTMBundle(url) {
                selectVM(VMImporter.makeEntry(for: url))
                return
            }
        }

        if let first = availableVMs.first {
            selectVM(first)
        } else {
            selectedVM = nil
            imagePath = "No VM selected"
            snapshots.configure(imageURL: nil, vm: nil)
        }
    }

    func refreshLibrary() {
        var entries = VMImporter.listManagedVMs()
        if let selectedVM, !entries.contains(where: { $0.id == selectedVM.id }),
           VMImporter.isValidUTMBundle(selectedVM.url) {
            entries.insert(selectedVM, at: 0)
        }
        availableVMs = entries
    }

    func selectVM(_ entry: VMEntry) {
        guard !isRunning, !isImporting, !isPreparing else { return }
        let missing = VMImporter.missingFiles(inUTMBundle: entry.url)
        guard missing.isEmpty else {
            importError = VMImportError.missingRequiredFiles(missing).localizedDescription
            appendLog("invalid .utm bundle (\(entry.url.path)): missing \(missing.joined(separator: ", "))")
            return
        }

        importError = nil
        selectedVM = entry
        imagePath = entry.url.path
        logHandle = nil
        UserDefaults.standard.set(entry.url.path, forKey: Self.selectedImageKey)
        appendLog("selected VM: \(entry.name) (\(entry.settings.cpus) vCPU, \(entry.settings.memoryMB) MB, \(entry.settings.resolution))")

        refreshLibrary()
        snapshots.configure(imageURL: entry.url, vm: nil)
        snapshots.refresh()
    }

    func importZip() {
        guard !isRunning, !isImporting, !isPreparing else { return }
        let panel = NSOpenPanel()
        panel.title = "Select a UTM Android VM archive (UTM-VM-*.zip)"
        panel.prompt = "Configure VM…"
        panel.allowedContentTypes = [.zip]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        beginImportZip(from: url.standardizedFileURL)
    }

    func beginImportZip(from url: URL) {
        guard !isRunning, !isImporting, !isPreparing else { return }
        let defaults = VMSettings.defaults(name: VMImporter.defaultNameForArchive(url))
        pendingZipImport = PendingZipImport(zipURL: url, initialSettings: defaults)
    }

    func confirmImportZip(from url: URL, settings: VMSettings) {
        guard !isRunning, !isImporting, !isPreparing else { return }
        pendingZipImport = nil
        let fileName = url.lastPathComponent
        isImporting = true
        importError = nil
        importStatus = "Extracting \(fileName)…"
        status = "Importing"
        appendLog("importing archive: \(url.path) as '\(settings.displayName)' (\(settings.cpus) vCPU, \(settings.memoryMB) MB, \(settings.resolution))")

        Task {
            do {
                let entry = try await Task.detached(priority: .userInitiated) {
                    try VMImporter.importZip(at: url, settings: settings) { message in
                        Task { @MainActor in
                            self.importStatus = message
                        }
                    }
                }.value
                self.isImporting = false
                self.importStatus = nil
                self.status = "Stopped"
                self.selectVM(entry)
                self.appendLog("created Android VM '\(entry.name)' (APFS sparse raw)")
            } catch {
                self.isImporting = false
                self.importStatus = nil
                self.importError = error.localizedDescription
                self.status = "Error"
                self.appendLog("import failed: \(error.localizedDescription)")
            }
        }
    }

    func updateSelectedVMSettings(_ settings: VMSettings) {
        guard !isRunning, !isImporting, !isPreparing, let current = selectedVM else { return }
        do {
            try VMImporter.saveSettings(settings, in: current.url)
            let patched = VMImporter.applyDisplayConfigIfNeeded(
                in: current.url,
                resolution: settings.resolution,
                lcdDensity: settings.lcdDensity
            )
            let updated = VMImporter.makeEntry(for: current.url, isManaged: current.isManaged)
            selectVM(updated)
            appendLog("updated VM settings: \(settings.cpus) vCPU, \(settings.memoryMB) MB, \(settings.resolution), ADB:\(settings.adbPort)\(patched ? " (vendor_boot updated)" : "")")
            showToast("Saved settings for \(settings.displayName)", style: .success)
        } catch {
            importError = "Failed to save VM settings: \(error.localizedDescription)"
            appendLog("save settings failed: \(error.localizedDescription)")
        }
    }

    func chooseImage() {
        guard !isRunning, !isImporting, !isPreparing else { return }
        let panel = NSOpenPanel()
        panel.title = "Open an existing .utm bundle or UTM-VM-*.zip archive"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openSelectedURL(url.standardizedFileURL)
    }

    @discardableResult
    func openSelectedURL(_ url: URL) -> Bool {
        guard !isRunning, !isImporting, !isPreparing else { return false }
        switch url.pathExtension.lowercased() {
        case "zip":
            beginImportZip(from: url)
            return true
        case "utm":
            selectVM(VMImporter.makeEntry(for: url))
            return true
        default:
            importError = VMImportError.unsupportedFile(url.lastPathComponent).localizedDescription
            appendLog("unsupported file: \(url.path)")
            return false
        }
    }

    func revealVMsFolder() {
        if let dir = try? VMImporter.ensureLibraryDirectory() {
            NSWorkspace.shared.open(dir)
        }
    }

    func clearImportError() {
        importError = nil
    }

    func clearLog() {
        log = ""
    }

    func showToast(_ text: String, style: ToastMessage.Style = .info) {
        toastDismissTask?.cancel()
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
            toast = ToastMessage(text: text, style: style)
        }
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                self.toast = nil
            }
        }
    }

    func copyADBConnectCommand() {
        guard let port = selectedVM?.settings.adbPort else { return }
        let cmd = "adb connect 127.0.0.1:\(port)"
        UIFormatters.copyToPasteboard(cmd)
        showToast("Copied: \(cmd)", style: .success)
    }

    // MARK: Lifecycle (Apple Virtualization.framework)

    func start() {
        guard !isRunning, !isImporting, !isPreparing else { return }
        if selectedVM == nil {
            loadInitialState()
        }
        guard let entry = selectedVM else {
            importError = "请先导入 UTM-VM-*.zip 或选择 .utm 镜像"
            return
        }

        isPreparing = true
        importError = nil
        status = "Preparing"

        Task {
            do {
                if VMImporter.needsDiskConversion(in: entry.url) {
                    self.importStatus = "Converting qcow2 disks to APFS sparse raw (one-time)…"
                    self.appendLog("converting qcow2 disks to APFS sparse raw for Virtualization.framework")
                    try await Task.detached(priority: .userInitiated) {
                        try VMImporter.ensureRawDisks(in: entry.url, removeQcow2AfterConvert: false) { msg in
                            Task { @MainActor in
                                self.importStatus = msg
                            }
                        }
                    }.value
                }

                if VMImporter.applyDisplayConfigIfNeeded(
                    in: entry.url,
                    resolution: entry.settings.resolution,
                    lcdDensity: entry.settings.lcdDensity
                ) {
                    self.appendLog("updated vendor_boot display & console config (\(entry.settings.resolution), \(entry.settings.lcdDensity) dpi)")
                }

                self.importStatus = "Checking Android input configuration…"
                let inputPatched = await Task.detached(priority: .userInitiated) {
                    VMImporter.applyAppleInputPatchIfNeeded(in: entry.url)
                }.value
                if inputPatched {
                    self.appendLog("patched Android tablet2multitouch for Apple Virtual USB Digitizer")
                }

                self.importStatus = nil
                self.status = "Starting"
                let (vm, mac, resLabel, pixelSize) = try self.buildVirtualMachine(for: entry)
                self.virtualMachine = vm
                self.currentMAC = mac
                self.displayResolutionLabel = resLabel
                self.guestPixelSize = pixelSize

                try await vm.start()
                self.isPreparing = false
                self.isRunning = true
                self.isPaused = false
                self.status = "Running"
                self.displayHost.focusDisplay()
                self.appendLog("VM started via Apple Virtualization.framework (MAC \(mac))")
                self.snapshots.configure(imageURL: entry.url, vm: vm)
                self.snapshots.refresh()
                self.startIPDiscovery(mac: mac, adbPort: entry.settings.adbPort)
            } catch {
                self.isPreparing = false
                self.importStatus = nil
                self.teardownSession()
                self.status = "Error"
                self.importError = error.localizedDescription
                self.appendLog("start failed: \(error.localizedDescription)")
            }
        }
    }

    func stop() {
        guard isRunning || virtualMachine != nil else { return }
        status = "Stopping"
        let vm = virtualMachine
        Task {
            if let vm, vm.canStop {
                try? await vm.stop()
            }
            self.teardownSession()
            self.status = "Stopped"
            self.appendLog("stopped")
            self.snapshots.refresh()
        }
    }

    func togglePause() {
        guard let vm = virtualMachine, isRunning else { return }
        Task {
            do {
                if isPaused {
                    try await vm.resume()
                    isPaused = false
                    status = "Running"
                    displayHost.focusDisplay()
                    appendLog("resumed")
                } else {
                    try await vm.pause()
                    isPaused = true
                    status = "Paused"
                    appendLog("paused")
                }
            } catch {
                appendLog("pause/resume failed: \(error.localizedDescription)")
            }
        }
    }

    func reset() {
        guard isRunning, selectedVM != nil else { return }
        status = "Restarting"
        let vm = virtualMachine
        Task {
            if let vm, vm.canStop {
                try? await vm.stop()
            }
            self.teardownSession()
            self.appendLog("resetting VM")
            self.start()
        }
    }

    func pasteClipboard() {
        guard isRunning, !isPaused else { return }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            appendLog("clipboard paste skipped: macOS clipboard is empty")
            showToast("Clipboard is empty", style: .warning)
            return
        }
        let sent = displayHost.typeText(text)
        if sent == 0 {
            appendLog("clipboard paste: no printable ASCII characters to type")
            showToast("No printable ASCII text in clipboard", style: .warning)
        } else if sent < text.count {
            appendLog("pasted \(sent)/\(text.count) ASCII characters from clipboard")
            showToast("Pasted \(sent)/\(text.count) ASCII characters", style: .info)
        } else {
            appendLog("pasted \(sent) characters from clipboard")
            showToast("Pasted \(sent) character\(sent == 1 ? "" : "s") to Android", style: .success)
        }
    }

    func saveScreenshot() {
        guard isRunning else { return }
        let panel = NSSavePanel()
        panel.title = "Save screenshot"
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "vDroid-\(Self.screenshotFormatter.string(from: Date())).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try displayHost.saveScreenshot(to: url)
            appendLog("screenshot: \(url.path)")
            showToast("Saved \(url.lastPathComponent)", style: .success)
        } catch {
            appendLog("screenshot failed: \(error.localizedDescription)")
            showToast("Screenshot failed", style: .warning)
        }
    }

    // MARK: Live Snapshot Restore

    private func restoreLiveSnapshot(from snapshotDir: URL) async throws {
        guard let entry = selectedVM else {
            throw SnapshotError.noImage
        }
        let stateURL = snapshotDir.appendingPathComponent(SnapshotManager.stateFileName)
        guard FileManager.default.fileExists(atPath: stateURL.path) else {
            throw SnapshotError.snapshotCorrupt("Missing state.vzvmsave in snapshot.")
        }

        if let existingVM = virtualMachine, existingVM.canStop {
            try? await existingVM.stop()
        }
        teardownSession()

        try await Task.detached(priority: .userInitiated) {
            try SnapshotManager.cloneDisks(
                from: snapshotDir,
                to: entry.url.appendingPathComponent("Data")
            )
        }.value

        let (vm, mac, resLabel, pixelSize) = try buildVirtualMachine(for: entry)
        virtualMachine = vm
        currentMAC = mac
        displayResolutionLabel = resLabel
        guestPixelSize = pixelSize

        try await vm.restoreMachineStateFrom(url: stateURL)
        try await vm.resume()
        isRunning = true
        isPaused = false
        status = "Running"
        displayHost.focusDisplay()
        snapshots.configure(imageURL: entry.url, vm: vm)
        startIPDiscovery(mac: mac, adbPort: entry.settings.adbPort)
    }

    // MARK: VZVirtualMachine Configuration

    private func buildVirtualMachine(for entry: VMEntry) throws -> (VZVirtualMachine, String, String, CGSize) {
        let settings = entry.settings
        let dataDir = entry.url.appendingPathComponent("Data", isDirectory: true)
        let stateDir = try makeStateDirectory(name: entry.name)

        let efiVarsURL = dataDir.appendingPathComponent("efi_vars_vz.bin")
        let efiStore: VZEFIVariableStore
        if FileManager.default.fileExists(atPath: efiVarsURL.path) {
            efiStore = VZEFIVariableStore(url: efiVarsURL)
        } else {
            efiStore = try VZEFIVariableStore(creatingVariableStoreAt: efiVarsURL)
        }

        let bootLoader = VZEFIBootLoader()
        bootLoader.variableStore = efiStore

        let platform = VZGenericPlatformConfiguration()
        platform.machineIdentifier = try VMImporter.loadOrCreateMachineIdentifier(in: entry.url)

        let config = VZVirtualMachineConfiguration()
        config.platform = platform
        config.bootLoader = bootLoader
        config.cpuCount = max(
            VZVirtualMachineConfiguration.minimumAllowedCPUCount,
            min(VZVirtualMachineConfiguration.maximumAllowedCPUCount, settings.cpus)
        )
        let requestedBytes = UInt64(settings.memoryMB) * 1024 * 1024
        config.memorySize = max(
            VZVirtualMachineConfiguration.minimumAllowedMemorySize,
            min(VZVirtualMachineConfiguration.maximumAllowedMemorySize, requestedBytes)
        )

        // VirtIO block disks (APFS sparse raw)
        let vdaURL = dataDir.appendingPathComponent("vda.raw")
        let vdbURL = dataDir.appendingPathComponent("vdb.raw")
        let vdaAttach = try VZDiskImageStorageDeviceAttachment(url: vdaURL, readOnly: false)
        let vdbAttach = try VZDiskImageStorageDeviceAttachment(url: vdbURL, readOnly: false)
        config.storageDevices = [
            VZVirtioBlockDeviceConfiguration(attachment: vdaAttach),
            VZVirtioBlockDeviceConfiguration(attachment: vdbAttach),
        ]

        // VirtIO graphics (1..4 scanouts)
        let (width, height) = Self.parseResolution(settings.resolution)
        let displayCount = max(1, min(4, settings.displayCount))
        let graphics = VZVirtioGraphicsDeviceConfiguration()
        graphics.scanouts = (0..<displayCount).map { _ in
            VZVirtioGraphicsScanoutConfiguration(widthInPixels: width, heightInPixels: height)
        }
        config.graphicsDevices = [graphics]

        // Serial console (virtio-console hvc0)
        let serialLogURL = stateDir.appendingPathComponent("serial.log")
        let handles = serial.attach(logFileURL: serialLogURL)
        let serialPort = VZVirtioConsoleDeviceSerialPortConfiguration()
        serialPort.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: handles.guestRead,
            fileHandleForWriting: handles.guestWrite
        )
        config.serialPorts = [serialPort]

        // Network (Apple vmnet NAT + stable MAC for ADB discovery)
        let net = VZVirtioNetworkDeviceConfiguration()
        let mac = VMImporter.loadOrCreateMACAddress(in: entry.url)
        net.macAddress = mac
        net.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [net]

        // Audio (virtio-sound → CoreAudio)
        if settings.audioEnabled {
            let sound = VZVirtioSoundDeviceConfiguration()
            let outputStream = VZVirtioSoundDeviceOutputStreamConfiguration()
            outputStream.sink = VZHostAudioOutputStreamSink()
            sound.streams = [outputStream]
            config.audioDevices = [sound]
        }

        // Input (USB absolute digitizer + USB keyboard)
        config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]
        config.keyboards = [VZUSBKeyboardConfiguration()]

        // Entropy + Memory Ballooning
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        // Shared Folder (virtiofs)
        let sharedPath = settings.sharedFolderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sharedPath.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: sharedPath, isDirectory: &isDir), isDir.boolValue {
                let sharedDir = VZSharedDirectory(
                    url: URL(fileURLWithPath: sharedPath),
                    readOnly: settings.sharedFolderReadOnly
                )
                let fs = VZVirtioFileSystemDeviceConfiguration(tag: VMSettings.sharedFolderMountTag)
                fs.share = VZSingleDirectoryShare(directory: sharedDir)
                config.directorySharingDevices = [fs]
                appendLog("shared folder (virtiofs tag=\(VMSettings.sharedFolderMountTag)\(settings.sharedFolderReadOnly ? ", ro" : "")): \(sharedPath)")
            } else {
                appendLog("shared folder skipped (not found): \(sharedPath)")
            }
        }

        try config.validate()
        let vm = VZVirtualMachine(configuration: config)
        vm.delegate = self

        let label = displayCount > 1 ? "\(width)x\(height) ×\(displayCount)" : "\(width)x\(height)"
        return (vm, mac.string, label, CGSize(width: width, height: height))
    }

    // MARK: VZVirtualMachineDelegate

    nonisolated func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        Task { @MainActor in
            guard self.virtualMachine === virtualMachine else { return }
            self.teardownSession()
            self.status = "Stopped"
            self.appendLog("guest stopped")
            self.snapshots.refresh()
        }
    }

    nonisolated func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.virtualMachine === virtualMachine else { return }
            self.teardownSession()
            self.status = "Error"
            self.importError = error.localizedDescription
            self.appendLog("guest stopped with error: \(error.localizedDescription)")
        }
    }

    // MARK: Network / ADB Discovery

    private func startIPDiscovery(mac: String, adbPort: Int) {
        ipPollTimer?.invalidate()
        vmIPAddress = nil

        let check: () -> Void = { [weak self] in
            guard let self, self.isRunning else { return }
            guard let ip = AdbPortForwarder.lookupIPAddress(forMAC: mac) else { return }
            if self.vmIPAddress != ip {
                self.vmIPAddress = ip
                do {
                    try self.adbForwarder.start(localPort: adbPort, targetIP: ip, targetPort: 5555)
                    self.appendLog("VM IP: \(ip) — ADB ready at 127.0.0.1:\(adbPort) (or \(ip):5555)")
                } catch {
                    self.appendLog("VM IP: \(ip) (local forward :\(adbPort) failed: \(error.localizedDescription); connect via \(ip):5555)")
                }
                self.ipPollTimer?.invalidate()
                self.ipPollTimer = nil
            }
        }

        check()
        if vmIPAddress == nil {
            ipPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
                Task { @MainActor in
                    check()
                }
            }
        }
    }

    // MARK: Cleanup & Logs

    private func teardownSession() {
        ipPollTimer?.invalidate()
        ipPollTimer = nil
        adbForwarder.stop()
        serial.stop()
        virtualMachine = nil
        currentMAC = nil
        vmIPAddress = nil
        displayResolutionLabel = ""
        isRunning = false
        isPaused = false
        snapshots.configure(imageURL: selectedVM?.url, vm: nil)
    }

    private func stopSynchronouslyForTermination() {
        ipPollTimer?.invalidate()
        ipPollTimer = nil
        adbForwarder.stop()
        serial.stop()
        if let vm = virtualMachine, vm.canStop {
            vm.stop { _ in }
        }
        virtualMachine = nil
        isRunning = false
    }

    private func makeStateDirectory(name: String) throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("vDroid", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        if logHandle == nil {
            let logPath = base.appendingPathComponent("vdroid.log")
            FileManager.default.createFile(atPath: logPath.path, contents: nil)
            logHandle = try FileHandle(forWritingTo: logPath)
        }
        return base
    }

    private func appendLog(_ line: String) {
        let timestamp = Self.timeFormatter.string(from: Date())
        let message = "[\(timestamp)] \(line)\n"
        log.append(message)
        if log.count > 20000 {
            log = String(log.suffix(20000))
        }
        logHandle?.write(Data(message.utf8))
    }

    private static func parseResolution(_ value: String) -> (Int, Int) {
        let parts = value.lowercased().split(separator: "x")
        if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
            return (w, h)
        }
        return (720, 1280)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let screenshotFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()
}
