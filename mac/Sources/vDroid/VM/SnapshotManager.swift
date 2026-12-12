import Darwin
import Foundation
import Virtualization

struct VMSnapshot: Identifiable, Equatable, Sendable, Codable {
    let rawID: String
    let name: String
    let vmStateSize: Int64
    let date: Date
    let vmClockSeconds: Double

    var id: String { "\(rawID)-\(name)" }
    var hasVMState: Bool { vmStateSize > 0 }
}

enum SnapshotError: LocalizedError {
    case noImage
    case invalidName(String)
    case duplicateName(String)
    case requiresStoppedVM
    case snapshotCorrupt(String)

    var errorDescription: String? {
        switch self {
        case .noImage:
            return "Select an Android VM first."
        case .invalidName(let reason):
            return reason
        case .duplicateName(let name):
            return "Snapshot '\(name)' already exists."
        case .requiresStoppedVM:
            return "Stop the VM to restore a disk-only snapshot."
        case .snapshotCorrupt(let message):
            return message
        }
    }
}

/// Manages instant copy-on-write VM snapshots stored under `<vm>.utm/Snapshots/<name>/`
/// using APFS `clonefile()` for disks and macOS 14 `VZVirtualMachine.saveMachineStateTo`
/// / `restoreMachineStateFrom` for live RAM + CPU state.
@MainActor
final class SnapshotManager: ObservableObject {
    @Published private(set) var snapshots: [VMSnapshot] = []
    @Published private(set) var isBusy = false
    @Published private(set) var busyMessage: String?
    @Published private(set) var lastError: String?

    var onLog: ((String) -> Void)?
    /// Called by `SnapshotManager` when restoring a live snapshot (`state.vzvmsave`).
    var onRestoreLiveSnapshot: ((URL) async throws -> Void)?

    private var imageURL: URL?
    private weak var vm: VZVirtualMachine?
    private var configGeneration: UInt64 = 0

    nonisolated static let diskFiles = ["vda.raw", "vdb.raw", "efi_vars_vz.bin", "machine_id.bin"]
    nonisolated static let stateFileName = "state.vzvmsave"
    private nonisolated static let metadataFileName = "snapshot.json"

    func configure(imageURL: URL?, vm: VZVirtualMachine?) {
        self.imageURL = imageURL
        self.vm = vm
        self.configGeneration &+= 1
        self.lastError = nil
        if imageURL == nil {
            self.snapshots = []
        }
    }

    func refresh() {
        guard !isBusy else { return }
        guard let currentImage = imageURL else {
            snapshots = []
            return
        }
        let generation = configGeneration
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                Self.loadSnapshots(in: currentImage)
            }.value
            guard generation == self.configGeneration else { return }
            self.snapshots = loaded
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

            let activeVM = vm
            let isLive = activeVM != nil && (activeVM?.state == .running || activeVM?.state == .paused)
            let generation = configGeneration

            beginOperation("Saving '\(name)'…")
            Task {
                let snapDir = Self.snapshotDirectory(for: name, in: currentImage)
                var wasRunning = false
                do {
                    try FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true)

                    var vmStateSize: Int64 = 0
                    if let activeVM, isLive {
                        wasRunning = activeVM.state == .running
                        if wasRunning {
                            try await activeVM.pause()
                        }
                        let stateURL = snapDir.appendingPathComponent(Self.stateFileName)
                        try await activeVM.saveMachineStateTo(url: stateURL)
                        let attrs = try? FileManager.default.attributesOfItem(atPath: stateURL.path)
                        vmStateSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 1
                    }

                    try await Task.detached(priority: .userInitiated) {
                        try Self.cloneDisks(from: currentImage.appendingPathComponent("Data"), to: snapDir)
                        let meta = VMSnapshot(
                            rawID: UUID().uuidString.prefix(8).lowercased(),
                            name: name,
                            vmStateSize: vmStateSize,
                            date: Date(),
                            vmClockSeconds: 0
                        )
                        let data = try JSONEncoder().encode(meta)
                        try data.write(to: snapDir.appendingPathComponent(Self.metadataFileName), options: .atomic)
                    }.value

                    if let activeVM, wasRunning {
                        try await activeVM.resume()
                    }

                    guard generation == self.configGeneration else {
                        self.endOperation()
                        return
                    }
                    self.snapshots = Self.loadSnapshots(in: currentImage)
                    self.onLog?("snapshot saved: \(name) (\(isLive ? "live" : "disk"))")
                } catch {
                    try? FileManager.default.removeItem(at: snapDir)
                    if let activeVM, wasRunning, activeVM.state == .paused {
                        try? await activeVM.resume()
                    }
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

        let snapDir = Self.snapshotDirectory(for: snapshot.name, in: currentImage)
        if !snapshot.hasVMState, vm != nil {
            lastError = SnapshotError.requiresStoppedVM.localizedDescription
            return
        }

        beginOperation("Restoring '\(snapshot.name)'…")
        Task {
            do {
                if snapshot.hasVMState {
                    guard let onRestoreLiveSnapshot else {
                        throw SnapshotError.snapshotCorrupt("Live restore handler not configured.")
                    }
                    try await onRestoreLiveSnapshot(snapDir)
                } else {
                    try await Task.detached(priority: .userInitiated) {
                        try Self.cloneDisks(from: snapDir, to: currentImage.appendingPathComponent("Data"))
                    }.value
                }
                self.snapshots = Self.loadSnapshots(in: currentImage)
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

        let snapDir = Self.snapshotDirectory(for: snapshot.name, in: currentImage)
        beginOperation("Deleting '\(snapshot.name)'…")
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    if FileManager.default.fileExists(atPath: snapDir.path) {
                        try FileManager.default.removeItem(at: snapDir)
                    }
                }.value
                self.snapshots = Self.loadSnapshots(in: currentImage)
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

    // MARK: APFS copy-on-write helpers

    nonisolated static func cloneDisks(from sourceDir: URL, to destDir: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        for file in diskFiles {
            let src = sourceDir.appendingPathComponent(file)
            guard fm.fileExists(atPath: src.path) else { continue }
            let dst = destDir.appendingPathComponent(file)
            if fm.fileExists(atPath: dst.path) {
                try fm.removeItem(at: dst)
            }
            // Instant zero-copy clone on APFS; falls back to standard copy on other filesystems.
            let rc = src.path.withCString { s in
                dst.path.withCString { d in
                    clonefile(s, d, 0)
                }
            }
            if rc != 0 {
                try fm.copyItem(at: src, to: dst)
            }
        }
    }

    private nonisolated static func snapshotsRoot(in imageURL: URL) -> URL {
        imageURL.appendingPathComponent("Snapshots", isDirectory: true)
    }

    private nonisolated static func snapshotDirectory(for name: String, in imageURL: URL) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-")
        return snapshotsRoot(in: imageURL).appendingPathComponent(safe, isDirectory: true)
    }

    private nonisolated static func loadSnapshots(in imageURL: URL) -> [VMSnapshot] {
        let root = snapshotsRoot(in: imageURL)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [VMSnapshot] = []
        for dir in entries {
            let metaURL = dir.appendingPathComponent(metadataFileName)
            guard let data = try? Data(contentsOf: metaURL),
                  let snap = try? JSONDecoder().decode(VMSnapshot.self, from: data) else {
                continue
            }
            items.append(snap)
        }
        return items.sorted { $0.date > $1.date }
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
        let invalid = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "/:"))
        if trimmed.rangeOfCharacter(from: invalid) != nil {
            throw SnapshotError.invalidName("Snapshot name cannot contain '/', ':', or control characters.")
        }
        return trimmed
    }

    private static let defaultNameFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()
}
