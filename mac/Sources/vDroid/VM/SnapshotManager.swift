import Foundation

struct VMSnapshot: Identifiable, Equatable, Sendable {
    let rawID: String
    let name: String
    let vmStateSize: Int64
    let date: Date
    let vmClockSeconds: Double

    var id: String { "\(rawID)-\(name)" }
    var hasVMState: Bool { vmStateSize > 0 }

    static func parse(from list: [[String: Any]]) -> [VMSnapshot] {
        let items: [VMSnapshot] = list.compactMap { entry in
            guard let name = entry["name"] as? String, !name.isEmpty else { return nil }
            let rawID = (entry["id"] as? String)
                ?? (entry["id"] as? NSNumber)?.stringValue
                ?? name
            let vmStateSize = (entry["vm-state-size"] as? NSNumber)?.int64Value ?? 0
            let dateSec = (entry["date-sec"] as? NSNumber)?.doubleValue ?? 0
            let dateNsec = (entry["date-nsec"] as? NSNumber)?.doubleValue ?? 0
            let clockSec = (entry["vm-clock-sec"] as? NSNumber)?.doubleValue ?? 0
            let clockNsec = (entry["vm-clock-nsec"] as? NSNumber)?.doubleValue ?? 0
            return VMSnapshot(
                rawID: rawID,
                name: name,
                vmStateSize: vmStateSize,
                date: Date(timeIntervalSince1970: dateSec + dateNsec / 1_000_000_000.0),
                vmClockSeconds: clockSec + clockNsec / 1_000_000_000.0
            )
        }
        return items.sorted { lhs, rhs in
            if lhs.date != rhs.date {
                return lhs.date > rhs.date
            }
            return (Int(lhs.rawID) ?? 0) > (Int(rhs.rawID) ?? 0)
        }
    }
}

enum SnapshotError: LocalizedError {
    case noImage
    case invalidName(String)
    case duplicateName(String)
    case requiresRunningVM
    case requiresStoppedVM
    case qemuImgFailed(String)

    var errorDescription: String? {
        switch self {
        case .noImage:
            return "Select a .utm image first."
        case .invalidName(let reason):
            return reason
        case .duplicateName(let name):
            return "Snapshot '\(name)' already exists."
        case .requiresRunningVM:
            return "Start the VM to restore a live snapshot (RAM + disk)."
        case .requiresStoppedVM:
            return "Stop the VM to restore a disk-only snapshot."
        case .qemuImgFailed(let message):
            return message
        }
    }
}

/// Manages internal qcow2 snapshots:
/// - While the VM is running, uses QMP `snapshot-save` / `snapshot-load` /
///   `snapshot-delete` and `query-named-block-nodes`.
/// - While the VM is stopped, uses `qemu-img info --output=json` and
///   `qemu-img snapshot` across all qcow2 drives in the `.utm` bundle.
@MainActor
final class SnapshotManager: ObservableObject {
    @Published private(set) var snapshots: [VMSnapshot] = []
    @Published private(set) var isBusy = false
    @Published private(set) var busyMessage: String?
    @Published private(set) var lastError: String?

    var onLog: ((String) -> Void)?

    private var imageURL: URL?
    private var qmp: QmpClient?
    private var snapshotDevices: [String] = []
    private var vmstateNode = "vda-node"
    private var configGeneration: UInt64 = 0

    func configure(imageURL: URL?, qmp: QmpClient?,
                   snapshotDevices: [String], vmstateNode: String = "vda-node") {
        self.imageURL = imageURL
        self.qmp = qmp
        self.snapshotDevices = snapshotDevices
        self.vmstateNode = vmstateNode
        self.configGeneration &+= 1
        self.lastError = nil
        if imageURL == nil {
            self.snapshots = []
        }
    }

    func refresh() {
        guard !isBusy else { return }
        let generation = configGeneration
        let currentImage = imageURL
        let currentQmp = qmp
        let currentNode = vmstateNode

        Task {
            do {
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try Self.fetchSnapshots(imageURL: currentImage, qmp: currentQmp, vmstateNode: currentNode)
                }.value
                guard generation == self.configGeneration else { return }
                self.snapshots = loaded
            } catch {
                guard generation == self.configGeneration else { return }
                self.lastError = error.localizedDescription
            }
        }
    }

    func save(name rawName: String) {
        guard !isBusy else { return }
        do {
            let name = try validatedName(rawName)
            if snapshots.contains(where: { $0.name == name }) {
                throw SnapshotError.duplicateName(name)
            }
            guard let currentImage = imageURL else {
                throw SnapshotError.noImage
            }

            let currentQmp = qmp
            let devices = snapshotDevices
            let node = vmstateNode
            let isLive = currentQmp != nil
            let generation = configGeneration

            beginOperation("Saving '\(name)'…")
            Task {
                do {
                    let updated = try await Task.detached(priority: .userInitiated) {
                        if let currentQmp {
                            let jobId = "vd-save-\(UUID().uuidString.prefix(8))"
                            try currentQmp.snapshotSave(
                                jobId: jobId,
                                tag: name,
                                vmstateNode: node,
                                devices: devices
                            )
                        } else {
                            try Self.createOfflineSnapshot(name: name, imageURL: currentImage)
                        }
                        return try Self.fetchSnapshots(imageURL: currentImage, qmp: currentQmp, vmstateNode: node)
                    }.value
                    guard generation == self.configGeneration else {
                        self.endOperation()
                        return
                    }
                    self.snapshots = updated
                    self.onLog?("snapshot saved: \(name) (\(isLive ? "live" : "disk"))")
                } catch {
                    self.lastError = error.localizedDescription
                    self.onLog?("snapshot save failed (\(name)): \(error.localizedDescription)")
                }
                self.endOperation()
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func restore(_ snapshot: VMSnapshot) {
        guard !isBusy else { return }
        guard let currentImage = imageURL else {
            lastError = SnapshotError.noImage.localizedDescription
            return
        }

        let currentQmp = qmp
        if currentQmp != nil, !snapshot.hasVMState {
            lastError = SnapshotError.requiresStoppedVM.localizedDescription
            return
        }
        if currentQmp == nil, snapshot.hasVMState {
            lastError = SnapshotError.requiresRunningVM.localizedDescription
            return
        }

        let devices = snapshotDevices
        let node = vmstateNode
        let generation = configGeneration

        beginOperation("Restoring '\(snapshot.name)'…")
        Task {
            do {
                let updated = try await Task.detached(priority: .userInitiated) {
                    if let currentQmp {
                        let targetDevices = Self.liveDevicesContaining(
                            tag: snapshot.name,
                            among: devices,
                            qmp: currentQmp
                        )
                        let jobId = "vd-load-\(UUID().uuidString.prefix(8))"
                        try currentQmp.snapshotLoad(
                            jobId: jobId,
                            tag: snapshot.name,
                            vmstateNode: node,
                            devices: targetDevices
                        )
                    } else {
                        try Self.applyOfflineSnapshot(name: snapshot.name, imageURL: currentImage)
                    }
                    return try Self.fetchSnapshots(imageURL: currentImage, qmp: currentQmp, vmstateNode: node)
                }.value
                guard generation == self.configGeneration else {
                    self.endOperation()
                    return
                }
                self.snapshots = updated
                self.onLog?("snapshot restored: \(snapshot.name)")
            } catch {
                self.lastError = error.localizedDescription
                self.onLog?("snapshot restore failed (\(snapshot.name)): \(error.localizedDescription)")
            }
            self.endOperation()
        }
    }

    func delete(_ snapshot: VMSnapshot) {
        guard !isBusy else { return }
        guard let currentImage = imageURL else {
            lastError = SnapshotError.noImage.localizedDescription
            return
        }

        let currentQmp = qmp
        let devices = snapshotDevices
        let node = vmstateNode
        let generation = configGeneration

        beginOperation("Deleting '\(snapshot.name)'…")
        Task {
            do {
                let updated = try await Task.detached(priority: .userInitiated) {
                    if let currentQmp {
                        let targetDevices = Self.liveDevicesContaining(
                            tag: snapshot.name,
                            among: devices,
                            qmp: currentQmp
                        )
                        let jobId = "vd-del-\(UUID().uuidString.prefix(8))"
                        try currentQmp.snapshotDelete(
                            jobId: jobId,
                            tag: snapshot.name,
                            devices: targetDevices
                        )
                    } else {
                        try Self.deleteOfflineSnapshot(name: snapshot.name, imageURL: currentImage)
                    }
                    return try Self.fetchSnapshots(imageURL: currentImage, qmp: currentQmp, vmstateNode: node)
                }.value
                guard generation == self.configGeneration else {
                    self.endOperation()
                    return
                }
                self.snapshots = updated
                self.onLog?("snapshot deleted: \(snapshot.name)")
            } catch {
                self.lastError = error.localizedDescription
                self.onLog?("snapshot delete failed (\(snapshot.name)): \(error.localizedDescription)")
            }
            self.endOperation()
        }
    }

    func clearError() {
        lastError = nil
    }

    // MARK: Helpers

    nonisolated static func isQcow2File(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4), magic.count == 4 else { return false }
        return magic[0] == 0x51 && magic[1] == 0x46 && magic[2] == 0x49 && magic[3] == 0xFB
    }

    private func beginOperation(_ message: String) {
        isBusy = true
        busyMessage = message
        lastError = nil
    }

    private func endOperation() {
        isBusy = false
        busyMessage = nil
    }

    private func validatedName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "snap-\(Self.defaultNameFormatter.string(from: Date()))"
        }
        guard trimmed.count <= 128 else {
            throw SnapshotError.invalidName("Snapshot name must be 128 characters or fewer.")
        }
        let invalid = CharacterSet.controlCharacters.union(.newlines)
        if trimmed.rangeOfCharacter(from: invalid) != nil {
            throw SnapshotError.invalidName("Snapshot name cannot contain control characters.")
        }
        return trimmed
    }

    // MARK: Background QMP / qemu-img operations

    private nonisolated static func fetchSnapshots(
        imageURL: URL?,
        qmp: QmpClient?,
        vmstateNode: String
    ) throws -> [VMSnapshot] {
        if let qmp {
            let nodes = try qmp.queryNamedBlockNodes()
            guard let node = nodes.first(where: { ($0["node-name"] as? String) == vmstateNode }),
                  let image = node["image"] as? [String: Any],
                  let rawList = image["snapshots"] as? [[String: Any]] else {
                return []
            }
            return VMSnapshot.parse(from: rawList)
        }

        guard let imageURL else { return [] }
        let vda = imageURL.appendingPathComponent("Data/vda.qcow2")
        guard FileManager.default.fileExists(atPath: vda.path) else { return [] }
        return try readOfflineSnapshots(of: vda)
    }

    private nonisolated static func liveDevicesContaining(
        tag: String,
        among devices: [String],
        qmp: QmpClient
    ) -> [String] {
        guard let nodes = try? qmp.queryNamedBlockNodes() else { return devices }
        var matched: [String] = []
        for device in devices {
            guard let node = nodes.first(where: { ($0["node-name"] as? String) == device }),
                  let image = node["image"] as? [String: Any],
                  let snaps = image["snapshots"] as? [[String: Any]] else { continue }
            if snaps.contains(where: { ($0["name"] as? String) == tag }) {
                matched.append(device)
            }
        }
        return matched.isEmpty ? devices : matched
    }

    private nonisolated static func offlineQcow2Files(in imageURL: URL) -> [URL] {
        let dataDir = imageURL.appendingPathComponent("Data")
        let candidates = [
            dataDir.appendingPathComponent("efi_vars.fd"),
            dataDir.appendingPathComponent("vda.qcow2"),
            dataDir.appendingPathComponent("vdb.qcow2"),
        ]
        return candidates.filter {
            FileManager.default.fileExists(atPath: $0.path) && isQcow2File($0)
        }
    }

    private nonisolated static func readOfflineSnapshots(of file: URL) throws -> [VMSnapshot] {
        let data = try runQemuImg(["info", "--output=json", "-U", file.path])
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawList = json["snapshots"] as? [[String: Any]] else {
            return []
        }
        return VMSnapshot.parse(from: rawList)
    }

    private nonisolated static func createOfflineSnapshot(name: String, imageURL: URL) throws {
        let files = offlineQcow2Files(in: imageURL)
        guard !files.isEmpty else {
            throw SnapshotError.qemuImgFailed("No qcow2 disk images found.")
        }
        var created: [URL] = []
        do {
            for file in files {
                _ = try runQemuImg(["snapshot", "-c", name, file.path])
                created.append(file)
            }
        } catch {
            for file in created {
                _ = try? runQemuImg(["snapshot", "-d", name, file.path])
            }
            throw error
        }
    }

    private nonisolated static func applyOfflineSnapshot(name: String, imageURL: URL) throws {
        let files = offlineQcow2Files(in: imageURL)
        for file in files {
            let existing = (try? readOfflineSnapshots(of: file)) ?? []
            if existing.contains(where: { $0.name == name }) {
                _ = try runQemuImg(["snapshot", "-a", name, file.path])
            }
        }
    }

    private nonisolated static func deleteOfflineSnapshot(name: String, imageURL: URL) throws {
        let files = offlineQcow2Files(in: imageURL)
        for file in files {
            let existing = (try? readOfflineSnapshots(of: file)) ?? []
            if existing.contains(where: { $0.name == name }) {
                _ = try runQemuImg(["snapshot", "-d", name, file.path])
            }
        }
    }

    private nonisolated static func runQemuImg(_ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: qemuImgBinaryPath())
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()

        // Drain stdout and stderr concurrently to avoid pipe buffer deadlocks.
        var stdoutData = Data()
        var stderrData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        process.waitUntilExit()
        group.wait()

        guard process.terminationStatus == 0 else {
            let message = String(decoding: stderrData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw SnapshotError.qemuImgFailed(
                message.isEmpty ? "qemu-img exited with status \(process.terminationStatus)" : message
            )
        }
        return stdoutData
    }

    private nonisolated static func qemuImgBinaryPath() -> String {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/qemu-img").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        for path in ["/opt/homebrew/bin/qemu-img", "/usr/local/bin/qemu-img"] {
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/opt/homebrew/bin/qemu-img"
    }

    private static let defaultNameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()
}
