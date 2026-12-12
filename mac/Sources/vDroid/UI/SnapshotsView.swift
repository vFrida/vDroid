import SwiftUI

struct SnapshotsView: View {
    @ObservedObject var snapshots: SnapshotManager
    let isVMRunning: Bool
    let hasImage: Bool

    @State private var newName = ""
    @State private var hoveredID: String?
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
        HStack(spacing: 8) {
            if snapshots.isBusy {
                ProgressView()
                    .controlSize(.mini)
                Text(snapshots.busyMessage ?? "Working…")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .fill(isVMRunning ? Color.green : Color.secondary)
                        .frame(width: 7, height: 7)
                    Text("\(snapshots.snapshots.count) snapshot\(snapshots.snapshots.count == 1 ? "" : "s")")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                }
                Text(isVMRunning ? "Live mode" : "Disk mode")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        (isVMRunning ? Color.green : Color.secondary).opacity(0.12),
                        in: Capsule()
                    )
                    .foregroundStyle(isVMRunning ? .green : .secondary)
            }

            Spacer()

            Button {
                snapshots.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .disabled(snapshots.isBusy || !hasImage)
            .help("Refresh snapshots list")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.35))
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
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
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "camera.metering.matrix")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No snapshots yet")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(isVMRunning
                 ? "Save a live snapshot to freeze RAM, CPU, and APFS disk state for instant resume."
                 : "Save an instant APFS copy-on-write disk snapshot while stopped, or start the VM for live snapshots.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var snapshotList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(snapshots.snapshots) { snapshot in
                    snapshotCard(snapshot)
                }
            }
            .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func snapshotCard(_ snapshot: VMSnapshot) -> some View {
        let canRestore = snapshot.hasVMState || !isVMRunning
        let isHovered = hoveredID == snapshot.id
        let restoreHelp = canRestore
            ? "Restore '\(snapshot.name)'"
            : "Stop the VM first to restore a disk-only snapshot"

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: snapshot.hasVMState ? "bolt.circle.fill" : "internaldrive.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(snapshot.hasVMState ? Color.accentColor : Color.secondary)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(snapshot.name)
                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text(snapshot.hasVMState ? "Live" : "Disk")
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(
                                (snapshot.hasVMState ? Color.accentColor : Color.secondary).opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(snapshot.hasVMState ? Color.accentColor : Color.secondary)
                    }

                    HStack(spacing: 8) {
                        Label(Self.dateFormatter.string(from: snapshot.date), systemImage: "clock")
                        if snapshot.hasVMState {
                            Text("·")
                            Text(Self.byteFormatter.string(fromByteCount: snapshot.vmStateSize))
                                .monospacedDigit()
                        }
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .labelStyle(.titleOnly)
                }

                Spacer(minLength: 4)
            }

            HStack(spacing: 6) {
                Spacer()
                Button {
                    pendingRestore = snapshot
                } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(snapshots.isBusy || !canRestore)
                .help(restoreHelp)

                Button(role: .destructive) {
                    pendingDelete = snapshot
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(snapshots.isBusy)
                .help("Delete snapshot")
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.065) : Color(nsColor: .controlBackgroundColor).opacity(0.65))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isHovered ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.08),
                            lineWidth: 0.75
                        )
                )
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                hoveredID = hovering ? snapshot.id : nil
            }
        }
    }

    private var createBar: some View {
        HStack(spacing: 6) {
            TextField("Snapshot name (optional)…", text: $newName)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
                .disabled(snapshots.isBusy || !hasImage)
                .onSubmit(saveSnapshot)

            Button {
                saveSnapshot()
            } label: {
                Label(isVMRunning ? "Save Live" : "Save Disk", systemImage: "plus")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(snapshots.isBusy || !hasImage)
        }
        .padding(8)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
    }

    private func saveSnapshot() {
        let name = newName
        newName = ""
        snapshots.save(name: name)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()
}
