import AppKit
import SwiftUI

enum VMConfigSheetMode {
    case create(archiveURL: URL)
    case edit(bundleURL: URL)

    var title: String {
        switch self {
        case .create: return "Create Android VM"
        case .edit: return "VM Settings"
        }
    }

    var icon: String {
        switch self {
        case .create: return "plus.rectangle.on.folder"
        case .edit: return "slider.horizontal.3"
        }
    }

    var confirmTitle: String {
        switch self {
        case .create: return "Create VM"
        case .edit: return "Save Changes"
        }
    }

    var subtitleLabel: String {
        switch self {
        case .create: return "Archive"
        case .edit: return "Bundle"
        }
    }

    var subtitleValue: String {
        switch self {
        case .create(let url): return url.lastPathComponent
        case .edit(let url): return url.path
        }
    }

    var revealURL: URL? {
        switch self {
        case .create(let url): return url
        case .edit(let url): return url
        }
    }
}

private struct DisplayPreset: Identifiable, Hashable {
    let id: String
    let title: String
    let icon: String
    let width: Int
    let height: Int
    let dpi: Int

    var resolutionLabel: String { "\(width)×\(height)" }

    static let all: [DisplayPreset] = [
        DisplayPreset(id: "720x1280", title: "Phone HD", icon: "iphone", width: 720, height: 1280, dpi: 320),
        DisplayPreset(id: "1080x1920", title: "Phone FHD", icon: "iphone", width: 1080, height: 1920, dpi: 420),
        DisplayPreset(id: "1080x2400", title: "Phone Tall", icon: "iphone.gen3", width: 1080, height: 2400, dpi: 440),
        DisplayPreset(id: "1280x800", title: "Tablet", icon: "ipad.landscape", width: 1280, height: 800, dpi: 240),
        DisplayPreset(id: "1920x1080", title: "Desktop", icon: "display", width: 1920, height: 1080, dpi: 240),
    ]
}

struct VMConfigSheet: View {
    let mode: VMConfigSheetMode
    let onCancel: () -> Void
    let onConfirm: (VMSettings) -> Void

    @State private var displayName: String
    @State private var cpus: Int
    @State private var memoryMB: Int
    @State private var selectedPresetID: String
    @State private var displayWidth: Int
    @State private var displayHeight: Int
    @State private var lcdDensity: Int
    @State private var displayCount: Int
    @State private var adbPort: Int
    @State private var fastbootPort: Int
    @State private var audioEnabled: Bool
    @State private var sharedFolderPath: String
    @State private var sharedFolderReadOnly: Bool
    @State private var copiedMountCommand = false

    private let hostCPUs = max(2, ProcessInfo.processInfo.activeProcessorCount)
    private let hostRAMMB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
    private let memoryChoices: [Int]

    init(
        mode: VMConfigSheetMode,
        initialSettings: VMSettings,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping (VMSettings) -> Void
    ) {
        self.mode = mode
        self.onCancel = onCancel
        self.onConfirm = onConfirm

        let hostRAM = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        let maxSelectableRAM = max(4096, (hostRAM * 3) / 4)
        var choices = [2048, 3072, 4096, 6144, 8192, 12288, 16384].filter { $0 <= maxSelectableRAM }
        if !choices.contains(initialSettings.memoryMB) {
            choices.append(initialSettings.memoryMB)
            choices.sort()
        }
        self.memoryChoices = choices

        let parsed = UIFormatters.parseResolution(initialSettings.resolution)
        let matchedPreset = DisplayPreset.all.first {
            $0.width == parsed.width && $0.height == parsed.height && $0.dpi == initialSettings.lcdDensity
        }

        _displayName = State(initialValue: initialSettings.displayName)
        _cpus = State(initialValue: initialSettings.cpus)
        _memoryMB = State(initialValue: initialSettings.memoryMB)
        _selectedPresetID = State(initialValue: matchedPreset?.id ?? "custom")
        _displayWidth = State(initialValue: parsed.width)
        _displayHeight = State(initialValue: parsed.height)
        _lcdDensity = State(initialValue: initialSettings.lcdDensity > 0 ? initialSettings.lcdDensity : VMSettings.defaultDensity)
        _displayCount = State(initialValue: max(1, min(4, initialSettings.displayCount)))
        _adbPort = State(initialValue: initialSettings.adbPort)
        _fastbootPort = State(initialValue: initialSettings.fastbootPort)
        _audioEnabled = State(initialValue: initialSettings.audioEnabled)
        _sharedFolderPath = State(initialValue: initialSettings.sharedFolderPath)
        _sharedFolderReadOnly = State(initialValue: initialSettings.sharedFolderReadOnly)
    }

    private var validationError: String? {
        if displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "VM name cannot be empty."
        }
        if displayWidth < 320 || displayWidth > 4096 || displayHeight < 320 || displayHeight > 4096 {
            return "Resolution must be between 320 and 4096 pixels."
        }
        if lcdDensity < 120 || lcdDensity > 640 {
            return "LCD density (DPI) must be between 120 and 640."
        }
        if adbPort < 1024 || adbPort > 65535 || fastbootPort < 1024 || fastbootPort > 65535 {
            return "ADB and Fastboot ports must be between 1024 and 65535."
        }
        if adbPort == fastbootPort {
            return "ADB and Fastboot ports must be different."
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader
            Divider()

            Form {
                generalSection
                hardwareSection
                displaySection
                networkAndAudioSection
                sharedFolderSection
            }
            .formStyle(.grouped)

            if let error = validationError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption.weight(.medium))
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.11))
            }

            Divider()
            sheetFooter
        }
        .frame(width: 560, height: 670)
    }

    // MARK: - Header & Footer

    private var sheetHeader: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 36, height: 36)
                Image(systemName: mode.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(mode.title)
                    .font(.headline)
                Text(mode.subtitleValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            if let url = mode.revealURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Reveal in Finder")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sheetFooter: some View {
        HStack {
            Text("Changes apply on next VM start")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Cancel", role: .cancel, action: onCancel)
                .keyboardShortcut(.cancelAction)
            Button(mode.confirmTitle) {
                let settings = VMSettings(
                    displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                    cpus: cpus,
                    memoryMB: memoryMB,
                    resolution: "\(displayWidth)x\(displayHeight)",
                    lcdDensity: lcdDensity,
                    displayCount: displayCount,
                    adbPort: adbPort,
                    fastbootPort: fastbootPort,
                    audioEnabled: audioEnabled,
                    sharedFolderPath: sharedFolderPath,
                    sharedFolderReadOnly: sharedFolderReadOnly
                )
                onConfirm(settings)
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(validationError != nil)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Form Sections

    private var generalSection: some View {
        Section {
            TextField("Display Name", text: $displayName)
        } header: {
            Label("General", systemImage: "tag")
        }
    }

    private var hardwareSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Stepper(value: $cpus, in: 1...hostCPUs) {
                    HStack {
                        Text("CPU Cores")
                        Spacer()
                        Text("\(cpus) of \(hostCPUs) cores")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                ProgressView(value: Double(cpus), total: Double(hostCPUs))
                    .tint(.accentColor)
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 6) {
                Picker("Memory (RAM)", selection: $memoryMB) {
                    ForEach(memoryChoices, id: \.self) { mb in
                        Text("\(UIFormatters.memoryString(mb)) (\(mb) MB)").tag(mb)
                    }
                }
                HStack {
                    ProgressView(value: Double(memoryMB), total: Double(max(memoryMB, hostRAMMB)))
                        .tint(.purple)
                        .controlSize(.small)
                    Text("Host: \(UIFormatters.memoryString(hostRAMMB))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Label("Hardware", systemImage: "cpu")
        }
    }

    private var displaySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    ForEach(DisplayPreset.all) { preset in
                        let isSelected = selectedPresetID == preset.id
                        Button {
                            selectedPresetID = preset.id
                            displayWidth = preset.width
                            displayHeight = preset.height
                            lcdDensity = preset.dpi
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: preset.icon)
                                    .font(.system(size: 16, weight: .medium))
                                    .frame(height: 20)
                                Text(preset.title)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .lineLimit(1)
                                Text(preset.resolutionLabel)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? Color.accentColor : Color.primary.opacity(0.1),
                                                lineWidth: isSelected ? 1.5 : 0.75
                                            )
                                    )
                            )
                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                HStack(spacing: 8) {
                    Text("Resolution")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                    Spacer()

                    TextField("W", value: $displayWidth, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 72)
                        .onChange(of: displayWidth) { _, _ in syncPresetSelection() }

                    Text("×")
                        .foregroundStyle(.secondary)

                    TextField("H", value: $displayHeight, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 72)
                        .onChange(of: displayHeight) { _, _ in syncPresetSelection() }

                    Button {
                        swap(&displayWidth, &displayHeight)
                        syncPresetSelection()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Swap portrait / landscape orientation")

                    Divider().frame(height: 16)

                    Text("DPI")
                        .foregroundStyle(.secondary)
                        .font(.callout)

                    TextField("DPI", value: $lcdDensity, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                        .frame(width: 60)
                        .onChange(of: lcdDensity) { _, _ in syncPresetSelection() }
                }
            }

            Stepper(value: $displayCount, in: 1...4) {
                LabeledContent("Virtual Displays") {
                    Text("\(displayCount)")
                        .monospacedDigit()
                }
            }
        } header: {
            Label("Display", systemImage: "display")
        }
    }

    private var networkAndAudioSection: some View {
        Section {
            HStack(spacing: 16) {
                LabeledContent("ADB Port") {
                    TextField("5556", value: $adbPort, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 82)
                }
                Spacer()
                LabeledContent("Fastboot Port") {
                    TextField("5557", value: $fastbootPort, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 82)
                }
            }

            Text("Local forwarding: adb connect 127.0.0.1:\(adbPort)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)

            Toggle("Enable CoreAudio Output (virtio-sound)", isOn: $audioEnabled)
        } header: {
            Label("Network & Audio", systemImage: "network")
        }
    }

    private var sharedFolderSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: sharedFolderPath.isEmpty ? "folder" : "folder.fill")
                    .foregroundStyle(sharedFolderPath.isEmpty ? Color.secondary : Color.accentColor)
                Text(sharedFolderPath.isEmpty ? "Not configured" : sharedFolderPath)
                    .font(.caption)
                    .foregroundStyle(sharedFolderPath.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Choose…") {
                    chooseSharedFolder()
                }
                .controlSize(.small)
                if !sharedFolderPath.isEmpty {
                    Button("Clear") {
                        sharedFolderPath = ""
                    }
                    .controlSize(.small)
                }
            }

            if !sharedFolderPath.isEmpty {
                Toggle("Mount Read-Only", isOn: $sharedFolderReadOnly)

                let mountCmd = "mount -t virtiofs \(VMSettings.sharedFolderMountTag) /mnt/\(VMSettings.sharedFolderMountTag)"
                HStack(spacing: 8) {
                    Text(mountCmd)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        UIFormatters.copyToPasteboard(mountCmd)
                        copiedMountCommand = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                            copiedMountCommand = false
                        }
                    } label: {
                        Label(copiedMountCommand ? "Copied" : "Copy", systemImage: copiedMountCommand ? "checkmark" : "doc.on.doc")
                            .font(.caption2.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
        } header: {
            Label("Shared Folder (virtiofs)", systemImage: "folder.badge.person.crop")
        }
    }

    // MARK: - Helpers

    private func chooseSharedFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a host folder to share with Android (virtiofs)"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            sharedFolderPath = url.standardizedFileURL.path
        }
    }

    private func syncPresetSelection() {
        if let preset = DisplayPreset.all.first(where: {
            $0.width == displayWidth && $0.height == displayHeight && $0.dpi == lcdDensity
        }) {
            selectedPresetID = preset.id
        } else {
            selectedPresetID = "custom"
        }
    }
}
