import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct VMConfig {
    var name: String
    var image: URL
    var memoryMB: Int = 2048
    var cpus: Int = 4
    var adbPort: Int = 5556
    var fastbootPort: Int = 5557
}

@MainActor
final class VMManager: ObservableObject {
    @Published private(set) var status = "Stopped"
    @Published private(set) var isRunning = false
    @Published private(set) var log = ""
    @Published private(set) var imagePath = "Not selected"
    @Published private(set) var qemuPath = ""
    @Published private(set) var input: InputController?

    let display = DisplayBridge()
    let serial = SerialConsole()
    let snapshots = SnapshotManager()

    private var config: VMConfig?
    private var qmp: QmpClient?
    private var qemuProcess: Process?
    private var dbusProcess: Process?
    private var stateDirectory: URL?
    private var logHandle: FileHandle?

    private static let selectedImageKey = "VirtDroid.selectedImagePath"

    init() {
        serial.onFirstData = { [weak self] in
            self?.appendLog("serial output received")
        }
        snapshots.onLog = { [weak self] message in
            self?.appendLog(message)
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

    func selectDefaultImage() {
        if let override = ProcessInfo.processInfo.environment["VIRTDROID_IMAGE"], !override.isEmpty {
            let url = URL(fileURLWithPath: override).standardizedFileURL
            if FileManager.default.fileExists(atPath: url.path) {
                applyImage(url)
                return
            }
        }
        if let saved = UserDefaults.standard.string(forKey: Self.selectedImageKey) {
            let url = URL(fileURLWithPath: saved).standardizedFileURL
            if FileManager.default.fileExists(atPath: url.path) {
                applyImage(url)
                return
            }
        }
        guard let image = Self.findDefaultImage() else {
            imagePath = "No .utm image found"
            return
        }
        applyImage(image)
    }

    func chooseImage() {
        let panel = NSOpenPanel()
        panel.title = "Select a UTM virtual machine (.utm)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        applyImage(url.standardizedFileURL)
    }

    private func applyImage(_ url: URL) {
        guard url.pathExtension.lowercased() == "utm" else {
            appendLog("not a .utm bundle: \(url.path)")
            return
        }
        config = VMConfig(name: url.deletingPathExtension().lastPathComponent, image: url)
        imagePath = url.path
        UserDefaults.standard.set(url.path, forKey: Self.selectedImageKey)
        appendLog("image: \(url.path)")
        snapshots.configure(imageURL: url, qmp: nil, snapshotDevices: [])
        snapshots.refresh()
    }

    func start() {
        guard !isRunning else { return }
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
        display.stop()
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
        display.stop()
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

    func saveScreenshot() {
        let panel = NSSavePanel()
        panel.title = "Save screenshot"
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "VirtDroid-\(Self.screenshotFormatter.string(from: Date())).png"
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
            selectDefaultImage()
        }
        guard let config else {
            throw NSError(domain: "VirtDroid", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "请先选择 .utm 镜像"])
        }

        let dataDirectory = config.image.appendingPathComponent("Data")
        let vda = dataDirectory.appendingPathComponent("vda.qcow2")
        let vdb = dataDirectory.appendingPathComponent("vdb.qcow2")
        let efiVars = dataDirectory.appendingPathComponent("efi_vars.fd")
        for file in [vda, vdb, efiVars] {
            guard FileManager.default.fileExists(atPath: file.path) else {
                throw NSError(domain: "VirtDroid", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "缺少 \(file.lastPathComponent)"])
            }
        }

        let state = try makeStateDirectory(name: config.name)
        stateDirectory = state
        let runtime = FileManager.default.temporaryDirectory
            .appendingPathComponent("VirtDroid-\(config.name)", isDirectory: true)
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
        dbus.arguments = [
            "--session",
            "--address=unix:path=\(busPath)",
            "--nofork",
            "--print-pid",
        ]
        dbus.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: dbusLogPath))
        dbus.standardError = dbus.standardOutput
        try dbus.run()
        dbusProcess = dbus
        try waitForSocket(busPath, timeout: 3)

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
        qemu.arguments = [
            "-machine", "virt",
            "-accel", "hvf",
            "-cpu", "host",
            "-m", "\(config.memoryMB)",
            "-smp", "\(config.cpus)",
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
            "-device", "usb-mouse,bus=usb-bus.0",
            "-device", "virtio-rng-pci",
            "-device", "virtio-gpu-pci",
            "-device", "intel-hda",
            "-device", "hda-output,audiodev=audio0",
            "-audiodev", "coreaudio,id=audio0",
            "-display", "dbus,addr=unix:path=\(busPath),gl=off",
            "-qmp", "unix:\(qmpPath),server=on,wait=off",
            "-chardev", "socket,id=serial0,path=\(serialSocketPath),server=on,wait=off,logfile=\(serialPath),logappend=on",
            "-serial", "chardev:serial0",
            "-pidfile", runtime.appendingPathComponent("qemu.pid").path,
        ]
        qemu.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: qemuLogPath))
        qemu.standardError = qemu.standardOutput
        try qemu.run()
        qemuProcess = qemu
        qemuPath = qmpPath

        serial.start(socketPath: serialSocketPath)
        appendLog("serial console: \(serialSocketPath)")

        try waitForSocket(qmpPath, timeout: 15)

        let client = QmpClient()
        try client.connect(path: qmpPath)
        qmp = client
        let qemuStatus = try client.queryStatus()
        appendLog("qemu status: \(qemuStatus)")

        snapshots.configure(imageURL: config.image, qmp: client,
                            snapshotDevices: snapshotDevices, vmstateNode: "vda-node")
        snapshots.refresh()

        try display.start(busAddress: "unix:path=\(busPath)",
                          consolePath: "/org/qemu/Display1/Console_0")
        appendLog("display listener registered")

        input = InputController(client: client)

        isRunning = true
        status = "Running"
    }

    private func makeStateDirectory(name: String) throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VirtDroid", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        if logHandle == nil {
            let logPath = base.appendingPathComponent("virtdroid.log")
            FileManager.default.createFile(atPath: logPath.path, contents: nil)
            logHandle = try FileHandle(forWritingTo: logPath)
        }
        return base
    }

    private func waitForSocket(_ path: String, timeout: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) {
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw NSError(domain: "VirtDroid", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "等待 socket 超时: \(path)"])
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

    private static func findDefaultImage() -> URL? {
        if let override = ProcessInfo.processInfo.environment["VIRTDROID_IMAGE"], !override.isEmpty {
            return URL(fileURLWithPath: override).standardizedFileURL
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            cwd.appendingPathComponent("../EX16"),
            cwd.appendingPathComponent("EX16"),
            cwd.appendingPathComponent("../LOS"),
            cwd.appendingPathComponent("LOS"),
            home.appendingPathComponent("android-lineage-qemu/EX16"),
        ]
        for directory in candidates {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            ) else { continue }
            if let image = entries.first(where: { $0.pathExtension == "utm" }) {
                return image.standardizedFileURL
            }
        }
        return nil
    }

    private static func qemuBinaryPath() -> String {
        for path in ["/opt/homebrew/bin/qemu-system-aarch64", "/usr/local/bin/qemu-system-aarch64"] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/opt/homebrew/bin/qemu-system-aarch64"
    }

    private static func dbusDaemonPath() -> String {
        for path in ["/opt/homebrew/bin/dbus-daemon", "/usr/local/bin/dbus-daemon"] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/opt/homebrew/bin/dbus-daemon"
    }

    private static func efiCodePath() -> String {
        for path in [
            "/opt/homebrew/share/qemu/edk2-aarch64-code.fd",
            "/usr/local/share/qemu/edk2-aarch64-code.fd",
        ] {
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"
    }
}
