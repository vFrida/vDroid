import SwiftUI

struct SnapshotsView: View {
    @ObservedObject var snapshots: SnapshotManager
    let isVMRunning: Bool
    let hasImage: Bool

    @State private var newName = ""
    @State private var pendingRestore: VMSnapshot?
    @State private var pendingDelete: VMSnapshot?

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let error = snapshots.lastError {
                errorBanner(error)
                Divider()
            }

            if snapshots.snapshots.isEmpty {
                emptyState
            } else {
                snapshotList
            }

            Divider()
            createBar
        }
        .background(Color(nsColor: .textBackgroundColor))
        .confirmationDialog(
            "Restore snapshot '\(pendingRestore?.name ?? "")'?",
            isPresented: Binding(
                get: { pendingRestore != nil },
                set: { if !$0 { pendingRestore = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Restore", role: .destructive) {
                if let target = pendingRestore {
                    snapshots.restore(target)
                }
                pendingRestore = nil
            }
            Button("Cancel", role: .cancel) {
                pendingRestore = nil
            }
        } message: {
            Text(isVMRunning
                 ? "Current VM memory and unsaved disk changes will be replaced."
                 : "Current disk state will be reverted to this snapshot.")
        }
        .confirmationDialog(
            "Delete snapshot '\(pendingDelete?.name ?? "")'?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let target = pendingDelete {
                    snapshots.delete(target)
                }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDelete = nil
            }
        } message: {
            Text("This removes the snapshot from the VM disk images and cannot be undone.")
        }
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            if snapshots.isBusy {
                ProgressView()
                    .controlSize(.small)
                Text(snapshots.busyMessage ?? "Working…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Circle()
                    .fill(isVMRunning ? Color.green : Color.secondary)
                    .frame(width: 7, height: 7)
                Text("\(snapshots.snapshots.count) snapshot\(snapshots.snapshots.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(isVMRunning ? "(Live)" : "(Offline)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Button("Refresh") { snapshots.refresh() }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(snapshots.isBusy || !hasImage)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            Button {
                snapshots.clearError()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Text("No snapshots")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(isVMRunning
                 ? "Save a live snapshot to capture RAM, CPU and disk state."
                 : "Save a disk snapshot while stopped, or start the VM for live snapshots.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var snapshotList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(snapshots.snapshots) { snapshot in
                    snapshotRow(snapshot)
                    Divider()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func snapshotRow(_ snapshot: VMSnapshot) -> some View {
        let canRestore = isVMRunning ? snapshot.hasVMState : !snapshot.hasVMState
        let restoreHelp: String = {
            if canRestore { return "Restore '\(snapshot.name)'" }
            return isVMRunning
                ? "Stop the VM to restore a disk-only snapshot"
                : "Start the VM to restore a live snapshot"
        }()

        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(snapshot.name)
                        .font(.system(.callout, design: .monospaced).weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(snapshot.hasVMState ? "Live" : "Disk")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            (snapshot.hasVMState ? Color.blue : Color.secondary).opacity(0.15),
                            in: Capsule()
                        )
                        .foregroundStyle(snapshot.hasVMState ? .blue : .secondary)
                }

                HStack(spacing: 8) {
                    Text(Self.dateFormatter.string(from: snapshot.date))
                    if snapshot.hasVMState {
                        Text(Self.byteFormatter.string(fromByteCount: snapshot.vmStateSize))
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button("Restore") {
                pendingRestore = snapshot
            }
            .controlSize(.small)
            .disabled(snapshots.isBusy || !canRestore)
            .help(restoreHelp)

            Button("Delete") {
                pendingDelete = snapshot
            }
            .controlSize(.small)
            .disabled(snapshots.isBusy)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var createBar: some View {
        HStack(spacing: 6) {
            TextField("Snapshot name (optional)…", text: $newName)
                .textFieldStyle(.roundedBorder)
                .font(.system(.caption, design: .monospaced))
                .disabled(snapshots.isBusy || !hasImage)
                .onSubmit(saveSnapshot)
            Button(isVMRunning ? "Save" : "Save Disk", action: saveSnapshot)
                .disabled(snapshots.isBusy || !hasImage)
        }
        .padding(8)
    }

    private func saveSnapshot() {
        let name = newName
        newName = ""
        snapshots.save(name: name)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()
}
