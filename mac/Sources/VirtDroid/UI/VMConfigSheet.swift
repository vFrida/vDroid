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

    var confirmTitle: String {
        switch self {
        case .create: return "Create VM"
        case .edit: return "Save"
        }
    }

    var subtitleLabel: String {
        switch self {
        case .create: return "Archive"
        case .edit: return "Location"
        }
    }

    var subtitleValue: String {
        switch self {
        case .create(let url): return url.lastPathComponent
        case .edit(let url): return url.path
        }
    }
}

private struct DisplayPreset: Identifiable, Hashable {
    let id: String
    let label: String
    let width: Int
    let height: Int
    let dpi: Int

    var resolution: String { "\(width)x\(height)" }

    static let all: [DisplayPreset] = [
        DisplayPreset(id: "720x1280", label: "Phone HD (720×1280, 320 dpi)", width: 720, height: 1280, dpi: 320),
        DisplayPreset(id: "1080x1920", label: "Phone FHD (1080×1920, 420 dpi)", width: 1080, height: 1920, dpi: 420),
        DisplayPreset(id: "1080x2400", label: "Phone Tall (1080×2400, 440 dpi)", width: 1080, height: 2400, dpi: 440),
        DisplayPreset(id: "1280x800", label: "Tablet (1280×800, 240 dpi)", width: 1280, height: 800, dpi: 240),
        DisplayPreset(id: "1920x1080", label: "Desktop (1920×1080, 240 dpi)", width: 1920, height: 1080, dpi: 240),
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

    private let hostCPUs = max(2, ProcessInfo.processInfo.activeProcessorCount)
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

        let hostRAMMB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        let maxSelectableRAM = max(4096, (hostRAMMB * 3) / 4)
        var choices = [2048, 3072, 4096, 6144, 8192, 12288, 16384].filter { $0 <= maxSelectableRAM }
        if !choices.contains(initialSettings.memoryMB) {
            choices.append(initialSettings.memoryMB)
            choices.sort()
        }
        self.memoryChoices = choices

        let parsed = Self.parseResolution(initialSettings.resolution)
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
            HStack {
                Text(mode.title)
                    .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Divider()

            Form {
                Section("General") {
                    TextField("VM Name", text: $displayName)
                    LabeledContent(mode.subtitleLabel) {
                        Text(mode.subtitleValue)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Section("Hardware") {
                    Stepper(value: $cpus, in: 1...hostCPUs) {
                        LabeledContent("CPU Cores") {
                            Text("\(cpus) / \(hostCPUs)")
                                .monospacedDigit()
                        }
                    }

                    Picker("Memory (RAM)", selection: $memoryMB) {
                        ForEach(memoryChoices, id: \.self) { mb in
                            Text(Self.formatMemory(mb)).tag(mb)
                        }
                    }
                }

                Section("Display") {
                    Picker("Preset", selection: $selectedPresetID) {
                        ForEach(DisplayPreset.all) { preset in
                            Text(preset.label).tag(preset.id)
                        }
                        Text("Custom").tag("custom")
                    }
                    .onChange(of: selectedPresetID) { _, newValue in
                        if let preset = DisplayPreset.all.first(where: { $0.id == newValue }) {
                            displayWidth = preset.width
                            displayHeight = preset.height
                            lcdDensity = preset.dpi
                        }
                    }

                    HStack(spacing: 12) {
                        TextField("Width", value: $displayWidth, format: .number.grouping(.never))
                            .frame(width: 80)
                            .onChange(of: displayWidth) { _, _ in syncPresetSelection() }
                        Text("×")
                            .foregroundStyle(.secondary)
                        TextField("Height", value: $displayHeight, format: .number.grouping(.never))
                            .frame(width: 80)
                            .onChange(of: displayHeight) { _, _ in syncPresetSelection() }
                        Spacer()
                        Text("DPI")
                            .foregroundStyle(.secondary)
                        TextField("DPI", value: $lcdDensity, format: .number.grouping(.never))
                            .frame(width: 64)
                            .onChange(of: lcdDensity) { _, _ in syncPresetSelection() }
                    }

                    Stepper(value: $displayCount, in: 1...4) {
                        LabeledContent("Displays") {
                            Text("\(displayCount)")
                                .monospacedDigit()
                        }
                    }
                }

                Section("Network & Audio") {
                    HStack(spacing: 16) {
                        LabeledContent("ADB Port") {
                            TextField("5556", value: $adbPort, format: .number.grouping(.never))
                                .frame(width: 80)
                        }
                        LabeledContent("Fastboot Port") {
                            TextField("5557", value: $fastbootPort, format: .number.grouping(.never))
                                .frame(width: 80)
                        }
                    }

                    Toggle("Enable Audio Output (D-Bus → AVAudioEngine)", isOn: $audioEnabled)
                }

                Section("Shared Folder (virtio-9p)") {
                    HStack(spacing: 8) {
                        Text(sharedFolderPath.isEmpty ? "Not configured" : sharedFolderPath)
                            .font(.caption)
                            .foregroundStyle(sharedFolderPath.isEmpty ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Choose…") {
                            chooseSharedFolder()
                        }
                        if !sharedFolderPath.isEmpty {
                            Button("Clear") {
                                sharedFolderPath = ""
                            }
                        }
                    }

                    if !sharedFolderPath.isEmpty {
                        Toggle("Read-Only", isOn: $sharedFolderReadOnly)
                        Text("Guest mount: mount -t 9p -o trans=virtio,version=9p2000.L \(VMSettings.sharedFolderMountTag) /mnt/\(VMSettings.sharedFolderMountTag)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)

            if let error = validationError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.1))
            }

            Divider()

            HStack {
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
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 610)
    }

    private func chooseSharedFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a host folder to share with Android (virtio-9p)"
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

    private static func parseResolution(_ value: String) -> (width: Int, height: Int) {
        let parts = value.lowercased().split(separator: "x")
        if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
            return (w, h)
        }
        return (720, 1280)
    }

    private static func formatMemory(_ mb: Int) -> String {
        if mb % 1024 == 0 {
            return "\(mb / 1024) GB (\(mb) MB)"
        }
        return "\(mb) MB"
    }
}
