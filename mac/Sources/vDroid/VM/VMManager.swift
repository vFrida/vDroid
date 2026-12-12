import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum DisplayLayout: Equatable, Hashable {
    case single(Int)
    case sideBySide
}

extension Notification.Name {
    static let vDroidPasteClipboard = Notification.Name("vDroid.pasteClipboard")
}

struct PendingZipImport: Identifiable {
    let id = UUID()
    let zipURL: URL
    let initialSettings: VMSettings
}

struct VMConfig {
    var name: String
    var runtimeID: String
    var image: URL
    var memoryMB: Int = 2048
    var cpus: Int = 4
    var resolution: String = VMSettings.defaultResolution
    var lcdDensity: Int = VMSettings.defaultDensity
    var displayCount: Int = 1
    var adbPort: Int = 5556
    var fastbootPort: Int = 5557
    var audioEnabled: Bool = true
    var sharedFolderPath: String = ""
    var sharedFolderReadOnly: Bool = false
}

@MainActor
final class VMManager: ObservableObject {
    @Published private(set) var status = "Stopped"
    @Published private(set) var isRunning = false
    @Published private(set) var isImporting = false
    @Published private(set) var importStatus: String?
    @Published private(set) var importError: String?
    @Published private(set) var log = ""
    @Published private(set) var imagePath = "No VM selected"
    @Published private(set) var availableVMs: [VMEntry] = []
    @Published private(set) var selectedVM: VMEntry?
    @Published var pendingZipImport: PendingZipImport?
    @Published var isEditingSettings = false
    @Published private(set) var qemuPath = ""
    @Published private(set) var input: InputController?

    @Published private(set) var displays: [DisplayBridge] = [DisplayBridge()]
    @Published var displayLayout: DisplayLayout = .single(0)

    var display: DisplayBridge {
        switch displayLayout {
        case .single(let idx) where idx >= 0 && idx < displays.count:
            return displays[idx]
        default:
            return displays[0]
        }
    }

    let audio = AudioBridge()
    let clipboard = ClipboardBridge()
    let serial = SerialConsole()
    let snapshots = SnapshotManager()

    private var config: VMConfig?
    private var qmp: QmpClient?
    private var qemuProcess: Process?
    private var dbusProcess: Process?
    private var stateDirectory: URL?
    private var logHandle: FileHandle?

    private static let selectedImageKey = "vDroid.selectedImagePath"
    private static let legacySelectedImageKey = "VirtDroid.selectedImagePath"

    init() {
        serial.onFirstData = { [weak self] in
            self?.appendLog("serial output received")
        }
        snapshots.onLog = { [weak self] message in
            self?.appendLog(message)
        }
        clipboard.onLog = { [weak self] message in
            self?.appendLog(message)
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
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop()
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
            config = nil
            imagePath = "No VM selected"
            snapshots.configure(imageURL: nil, qmp: nil, snapshotDevices: [])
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
        guard !isRunning, !isImporting else { return }
        let missing = VMImporter.missingFiles(inUTMBundle: entry.url)
        guard missing.isEmpty else {
            importError = VMImportError.missingRequiredFiles(missing).localizedDescription
            appendLog("invalid .utm bundle (\(entry.url.path)): missing \(missing.joined(separator: ", "))")
            return
        }

        importError = nil
        selectedVM = entry
        config = VMConfig(
            name: entry.name,
            runtimeID: entry.runtimeID,
            image: entry.url,
            memoryMB: entry.settings.memoryMB,
            cpus: entry.settings.cpus,
            resolution: entry.settings.resolution,
            lcdDensity: entry.settings.lcdDensity,
            displayCount: entry.settings.displayCount,
            adbPort: entry.settings.adbPort,
            fastbootPort: entry.settings.fastbootPort,
            audioEnabled: entry.settings.audioEnabled,
            sharedFolderPath: entry.settings.sharedFolderPath,
            sharedFolderReadOnly: entry.settings.sharedFolderReadOnly
        )
        imagePath = entry.url.path
        logHandle = nil
        UserDefaults.standard.set(entry.url.path, forKey: Self.selectedImageKey)
        appendLog("selected VM: \(entry.name) (\(entry.settings.cpus) vCPU, \(entry.settings.memoryMB) MB, \(entry.settings.resolution.isEmpty ? "default" : entry.settings.resolution))")

        refreshLibrary()
        snapshots.configure(imageURL: entry.url, qmp: nil, snapshotDevices: [])
        snapshots.refresh()
    }

    func importZip() {
        guard !isRunning, !isImporting else { return }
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
        guard !isRunning, !isImporting else { return }
        let defaults = VMSettings.defaults(name: VMImporter.defaultNameForArchive(url))
        pendingZipImport = PendingZipImport(zipURL: url, initialSettings: defaults)
    }

    func confirmImportZip(from url: URL, settings: VMSettings) {
        guard !isRunning, !isImporting else { return }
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
                    try VMImporter.importZip(at: url, settings: settings)
                }.value
                self.isImporting = false
                self.importStatus = nil
                self.status = "Stopped"
                self.selectVM(entry)
                self.appendLog("created Android VM '\(entry.name)'")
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
        guard !isRunning, !isImporting, let current = selectedVM else { return }
        do {
            try VMImporter.saveSettings(settings, in: current.url)
            let patched = VMImporter.applyDisplayConfigIfNeeded(
                in: current.url,
                resolution: settings.resolution,
                lcdDensity: settings.lcdDensity
            )
            let updated = VMImporter.makeEntry(for: current.url, isManaged: current.isManaged)
            selectVM(updated)
            appendLog("updated VM settings: \(settings.cpus) vCPU, \(settings.memoryMB) MB, \(settings.resolution.isEmpty ? "default" : settings.resolution), ADB:\(settings.adbPort)\(patched ? " (vendor_boot updated)" : "")")
        } catch {
            importError = "Failed to save VM settings: \(error.localizedDescription)"
            appendLog("save settings failed: \(error.localizedDescription)")
        }
    }

    func chooseImage() {
        guard !isRunning, !isImporting else { return }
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
        guard !isRunning, !isImporting else { return false }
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

    func start() {
        guard !isRunning, !isImporting else { return }
        do {
            try startVM()
        } catch {
            appendLog("start failed: \(error.localizedDescription)")
            cleanup()
            status = "Error"
        }
    }

    func stop() {
        status = "Stopping"
        do {
            try qmp?.quit()
        } catch {
            appendLog("QMP quit failed: \(error.localizedDescription)")
        }
        qmp?.close()
        qmp = nil
        snapshots.configure(imageURL: config?.image, qmp: nil, snapshotDevices: [])
        clipboard.stop()
        audio.stop()
        for bridge in displays {
            bridge.stop()
        }
        displays = [DisplayBridge()]
        displayLayout = .single(0)
        serial.stop()
        input = nil

        if let qemuProcess, qemuProcess.isRunning {
            qemuProcess.terminate()
        }
        if let dbusProcess, dbusProcess.isRunning {
            dbusProcess.terminate()
        }
        qemuProcess = nil
        dbusProcess = nil
        isRunning = false
        status = "Stopped"
        appendLog("stopped")
        snapshots.refresh()
    }

    private func cleanup() {
        try? qmp?.quit()
        qmp?.close()
        qmp = nil
        snapshots.configure(imageURL: config?.image, qmp: nil, snapshotDevices: [])
        clipboard.stop()
        audio.stop()
        for bridge in displays {
            bridge.stop()
        }
        displays = [DisplayBridge()]
        displayLayout = .single(0)
        serial.stop()
        input = nil
        if let qemuProcess, qemuProcess.isRunning {
            qemuProcess.terminate()
        }
        if let dbusProcess, dbusProcess.isRunning {
            dbusProcess.terminate()
        }
        qemuProcess = nil
        dbusProcess = nil
        isRunning = false
    }

    func reset() {
        do {
            try qmp?.reset()
            status = "Running"
            appendLog("reset")
        } catch {
            appendLog("reset failed: \(error.localizedDescription)")
        }
    }

    func pasteClipboard() {
        guard isRunning else { return }
        clipboard.pasteHostClipboard(into: input)
    }

    func saveScreenshot() {
        let panel = NSSavePanel()
        panel.title = "Save screenshot"
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "vDroid-\(Self.screenshotFormatter.string(from: Date())).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try display.saveSnapshot(to: url)
            appendLog("screenshot: \(url.path)")
        } catch {
            appendLog("screenshot failed: \(error.localizedDescription)")
        }
    }

    private func startVM() throws {
        if config == nil {
            loadInitialState()
        }
        guard let config else {
            throw NSError(domain: "vDroid", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "请先导入 UTM-VM-*.zip 或选择 .utm 镜像"])
        }

        let dataDirectory = config.image.appendingPathComponent("Data")
        let vda = dataDirectory.appendingPathComponent("vda.qcow2")
        let vdb = dataDirectory.appendingPathComponent("vdb.qcow2")
        let efiVars = dataDirectory.appendingPathComponent("efi_vars.fd")
        for file in [vda, vdb, efiVars] {
            guard FileManager.default.fileExists(atPath: file.path) else {
                throw NSError(domain: "vDroid", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "缺少 \(file.lastPathComponent)"])
            }
        }

        if VMImporter.applyDisplayConfigIfNeeded(
            in: config.image,
            resolution: config.resolution,
            lcdDensity: config.lcdDensity
        ) {
            appendLog("updated vendor_boot display config (\(config.resolution.isEmpty ? "default" : config.resolution), \(config.lcdDensity) dpi)")
        }

        let state = try makeStateDirectory(name: config.name)
        stateDirectory = state
        // Keep the socket directory name short so Unix socket paths stay well
        // below macOS's 104-byte sockaddr_un.sun_path limit even for long VM names.
        let runtime = FileManager.default.temporaryDirectory
            .appendingPathComponent("vd-\(config.runtimeID)", isDirectory: true)
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        let busPath = runtime.appendingPathComponent("bus.sock").path
        let qmpPath = runtime.appendingPathComponent("qmp.sock").path
        let serialPath = runtime.appendingPathComponent("serial.log").path
        let serialSocketPath = runtime.appendingPathComponent("serial.sock").path
        let qemuLogPath = state.appendingPathComponent("qemu.log").path
        let dbusLogPath = state.appendingPathComponent("dbus.log").path
        for path in [busPath, qmpPath, serialSocketPath, serialPath] {
            try? FileManager.default.removeItem(atPath: path)
        }
        FileManager.default.createFile(atPath: qemuLogPath, contents: nil)
        FileManager.default.createFile(atPath: dbusLogPath, contents: nil)

        status = "Starting dbus"
        appendLog("starting private dbus")

        let dbus = Process()
        dbus.executableURL = URL(fileURLWithPath: Self.dbusDaemonPath())
        var dbusArgs: [String] = []
        if let dbusConfig = Self.dbusConfigPath() {
            dbusArgs.append("--config-file=\(dbusConfig)")
        } else {
            dbusArgs.append("--session")
        }
        dbusArgs.append(contentsOf: [
            "--address=unix:path=\(busPath)",
            "--nofork",
            "--print-pid",
        ])
        dbus.arguments = dbusArgs
        dbus.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: dbusLogPath))
        dbus.standardError = dbus.standardOutput
        try dbus.run()
        dbusProcess = dbus
        try waitForSocket(busPath, timeout: 3, process: dbus, logPath: dbusLogPath, processName: "dbus-daemon")

        status = "Starting QEMU"
        appendLog("starting qemu")

        let efiIsQcow2 = SnapshotManager.isQcow2File(efiVars)
        let efiVarsDrive = efiIsQcow2
            ? "if=pflash,unit=1,file=\(efiVars.path),format=qcow2,node-name=efi-vars-node"
            : "if=pflash,unit=1,file=\(efiVars.path)"
        let snapshotDevices = efiIsQcow2
            ? ["efi-vars-node", "vda-node", "vdb-node"]
            : ["vda-node", "vdb-node"]

        let qemu = Process()
        qemu.executableURL = URL(fileURLWithPath: Self.qemuBinaryPath())
        qemu.currentDirectoryURL = dataDirectory
        let displayCount = max(1, min(4, config.displayCount))
        let gpuDevice = displayCount > 1
            ? "virtio-gpu-pci,max_outputs=\(displayCount)"
            : "virtio-gpu-pci"

        var qemuArgs = [
            "-machine", "virt",
            "-accel", "hvf",
            "-cpu", "host",
            "-m", "\(config.memoryMB)",
            "-smp", "\(config.cpus)",
        ]
        if let qemuShareDir = Self.qemuShareDirectory() {
            qemuArgs.append(contentsOf: ["-L", qemuShareDir])
        }
        qemuArgs.append(contentsOf: [
            "-drive", "if=pflash,unit=0,file=\(Self.efiCodePath()),file.locking=off,format=raw,readonly=on",
            "-drive", efiVarsDrive,
            "-drive", "file=\(vda.path),if=none,id=vda,node-name=vda-node,format=qcow2,discard=unmap,detect-zeroes=unmap",
            "-drive", "file=\(vdb.path),if=none,id=vdb,node-name=vdb-node,format=qcow2,discard=unmap,detect-zeroes=unmap",
            "-device", "virtio-blk-pci,drive=vda,bootindex=0",
            "-device", "virtio-blk-pci,drive=vdb,bootindex=1",
            "-device", "virtio-net-pci,netdev=net0",
            "-netdev", "user,id=net0,hostfwd=tcp:127.0.0.1:\(config.adbPort)-:5555,hostfwd=tcp:127.0.0.1:\(config.fastbootPort)-:5554",
            "-device", "nec-usb-xhci,id=usb-bus",
            "-device", "usb-tablet,bus=usb-bus.0",
            "-device", "usb-kbd,bus=usb-bus.0",
            "-device", "virtio-rng-pci",
            "-device", gpuDevice,
            "-device", "virtio-serial-pci",
            "-chardev", "qemu-vdagent,id=ch1,name=vdagent,clipboard=on",
            "-device", "virtserialport,chardev=ch1,name=com.redhat.spice.0",
        ])
        if config.audioEnabled {
            qemuArgs.append(contentsOf: [
                "-device", "intel-hda",
                "-device", "hda-output,audiodev=audio0",
                "-audiodev", "dbus,id=audio0",
            ])
        }
        let sharedPath = config.sharedFolderPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sharedPath.isEmpty {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: sharedPath, isDirectory: &isDir), isDir.boolValue {
                let escaped = sharedPath.replacingOccurrences(of: ",", with: ",,")
                var fsdev = "local,id=fsdev0,path=\(escaped),security_model=mapped-xattr"
                if config.sharedFolderReadOnly {
                    fsdev += ",readonly=on"
                }
                qemuArgs.append(contentsOf: [
                    "-fsdev", fsdev,
                    "-device", "virtio-9p-pci,fsdev=fsdev0,mount_tag=\(VMSettings.sharedFolderMountTag)",
                ])
                appendLog("shared folder (9p tag=\(VMSettings.sharedFolderMountTag)\(config.sharedFolderReadOnly ? ", ro" : "")): \(sharedPath)")
            } else {
                appendLog("shared folder skipped (not found): \(sharedPath)")
            }
        }
        let displayArg = config.audioEnabled
            ? "dbus,addr=unix:path=\(busPath),gl=off,audiodev=audio0"
            : "dbus,addr=unix:path=\(busPath),gl=off"
        qemuArgs.append(contentsOf: [
            "-display", displayArg,
            "-qmp", "unix:\(qmpPath),server=on,wait=off",
            "-chardev", "socket,id=serial0,path=\(serialSocketPath),server=on,wait=off,logfile=\(serialPath),logappend=on",
            "-serial", "chardev:serial0",
            "-pidfile", runtime.appendingPathComponent("qemu.pid").path,
        ])
        qemu.arguments = qemuArgs
        qemu.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: qemuLogPath))
        qemu.standardError = qemu.standardOutput
        try qemu.run()
        qemuProcess = qemu
        qemuPath = qmpPath

        serial.start(socketPath: serialSocketPath)
        appendLog("serial console: \(serialSocketPath)")

        try waitForSocket(qmpPath, timeout: 15, process: qemu, logPath: qemuLogPath)

        if !qemu.isRunning {
            throw Self.processExitedError(name: "QEMU", process: qemu, logPath: qemuLogPath)
        }

        let client = QmpClient()
        do {
            try client.connect(path: qmpPath)
        } catch {
            if !qemu.isRunning {
                throw Self.processExitedError(name: "QEMU", process: qemu, logPath: qemuLogPath)
            }
            throw error
        }
        qmp = client
        let qemuStatus = try client.queryStatus()
        appendLog("qemu status: \(qemuStatus)")

        snapshots.configure(imageURL: config.image, qmp: client,
                            snapshotDevices: snapshotDevices, vmstateNode: "vda-node")
        snapshots.refresh()

        let busAddress = "unix:path=\(busPath)"
        let bridges = (0..<displayCount).map { _ in DisplayBridge() }
        displays = bridges
        displayLayout = displayCount > 1 ? .sideBySide : .single(0)

        try bridges[0].start(busAddress: busAddress, consolePath: "/org/qemu/Display1/Console_0")
        appendLog("display 1 listener registered (Console_0)")

        let (resW, resH) = Self.parseResolution(config.resolution)
        if displayCount > 1 {
            for idx in 1..<displayCount {
                let path = "/org/qemu/Display1/Console_\(idx)"
                do {
                    try bridges[idx].start(busAddress: busAddress, consolePath: path)
                    try? bridges[idx].setUIInfo(width: resW, height: resH)
                    appendLog("display \(idx + 1) listener registered (Console_\(idx))")
                } catch {
                    appendLog("display \(idx + 1) listener failed: \(error.localizedDescription)")
                }
            }
        }

        if config.audioEnabled {
            do {
                try audio.start(busAddress: busAddress)
                appendLog("audio listener registered")
            } catch {
                appendLog("audio listener failed: \(error.localizedDescription)")
            }
        }

        do {
            try clipboard.start(busAddress: busAddress)
            appendLog("clipboard listener registered")
        } catch {
            appendLog("clipboard listener failed: \(error.localizedDescription)")
        }

        input = InputController(client: client)

        isRunning = true
        status = "Running"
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

    private func waitForSocket(_ path: String, timeout: TimeInterval,
                               process: Process? = nil, logPath: String? = nil,
                               processName: String = "QEMU") throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let process, !process.isRunning {
                throw Self.processExitedError(name: processName, process: process, logPath: logPath)
            }
            if FileManager.default.fileExists(atPath: path) {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw NSError(domain: "vDroid", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "等待 socket 超时: \(path)"])
    }

    private static func processExitedError(name: String, process: Process, logPath: String?) -> NSError {
        var detail = "\(name) exited early (status \(process.terminationStatus))"
        if let logPath,
           let text = try? String(contentsOfFile: logPath, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                detail = trimmed
            }
        }
        return NSError(domain: "vDroid", code: 4, userInfo: [NSLocalizedDescriptionKey: detail])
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

    private static func parseResolution(_ value: String) -> (Int, Int) {
        let parts = value.lowercased().split(separator: "x")
        if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
            return (w, h)
        }
        return (720, 1280)
    }

    private static func bundledHelperPath(_ name: String) -> String? {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/\(name)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url.path : nil
    }

    private static func qemuBinaryPath() -> String {
        if let bundled = bundledHelperPath("qemu-system-aarch64") { return bundled }
        for path in ["/opt/homebrew/bin/qemu-system-aarch64", "/usr/local/bin/qemu-system-aarch64"] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/opt/homebrew/bin/qemu-system-aarch64"
    }

    private static func dbusDaemonPath() -> String {
        if let bundled = bundledHelperPath("dbus-daemon") { return bundled }
        for path in ["/opt/homebrew/bin/dbus-daemon", "/usr/local/bin/dbus-daemon"] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/opt/homebrew/bin/dbus-daemon"
    }

    private static func dbusConfigPath() -> String? {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Resources/dbus-session.conf").path
        return FileManager.default.fileExists(atPath: bundled) ? bundled : nil
    }

    private static func qemuShareDirectory() -> String? {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Resources/qemu").path
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: bundled, isDirectory: &isDir), isDir.boolValue {
            return bundled
        }
        return nil
    }

    private static func efiCodePath() -> String {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Resources/qemu/edk2-aarch64-code.fd").path
        if FileManager.default.fileExists(atPath: bundled) { return bundled }
        for path in [
            "/opt/homebrew/share/qemu/edk2-aarch64-code.fd",
            "/usr/local/share/qemu/edk2-aarch64-code.fd",
        ] {
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"
    }
}
