import CryptoKit
import Foundation
import Virtualization

struct VMSettings: Codable, Equatable, Hashable {
    var displayName: String
    var cpus: Int
    var memoryMB: Int
    var resolution: String
    var lcdDensity: Int
    var displayCount: Int
    var adbPort: Int
    var fastbootPort: Int
    var audioEnabled: Bool
    var sharedFolderPath: String
    var sharedFolderReadOnly: Bool

    static let defaultResolution = "720x1280"
    static let defaultDensity = 320
    static let sharedFolderMountTag = "hostshare"

    init(
        displayName: String,
        cpus: Int,
        memoryMB: Int,
        resolution: String,
        lcdDensity: Int,
        displayCount: Int = 1,
        adbPort: Int,
        fastbootPort: Int,
        audioEnabled: Bool,
        sharedFolderPath: String = "",
        sharedFolderReadOnly: Bool = false
    ) {
        self.displayName = displayName
        self.cpus = cpus
        self.memoryMB = memoryMB
        self.resolution = resolution
        self.lcdDensity = lcdDensity
        self.displayCount = max(1, min(4, displayCount))
        self.adbPort = adbPort
        self.fastbootPort = fastbootPort
        self.audioEnabled = audioEnabled
        self.sharedFolderPath = sharedFolderPath
        self.sharedFolderReadOnly = sharedFolderReadOnly
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displayName = try c.decode(String.self, forKey: .displayName)
        cpus = try c.decode(Int.self, forKey: .cpus)
        memoryMB = try c.decode(Int.self, forKey: .memoryMB)
        resolution = try c.decodeIfPresent(String.self, forKey: .resolution) ?? Self.defaultResolution
        lcdDensity = try c.decodeIfPresent(Int.self, forKey: .lcdDensity) ?? Self.defaultDensity
        displayCount = max(1, min(4, try c.decodeIfPresent(Int.self, forKey: .displayCount) ?? 1))
        adbPort = try c.decodeIfPresent(Int.self, forKey: .adbPort) ?? 5556
        fastbootPort = try c.decodeIfPresent(Int.self, forKey: .fastbootPort) ?? 5557
        audioEnabled = try c.decodeIfPresent(Bool.self, forKey: .audioEnabled) ?? true
        sharedFolderPath = try c.decodeIfPresent(String.self, forKey: .sharedFolderPath) ?? ""
        sharedFolderReadOnly = try c.decodeIfPresent(Bool.self, forKey: .sharedFolderReadOnly) ?? false
    }

    static func defaults(name: String, memoryMB: Int? = nil, cpus: Int? = nil) -> VMSettings {
        let hostCPUs = max(2, ProcessInfo.processInfo.activeProcessorCount)
        let hostRAMMB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        let maxRAM = max(2048, hostRAMMB / 2)
        let resolvedRAM = min(maxRAM, max(2048, memoryMB ?? 2048))
        let resolvedCPUs = min(hostCPUs, max(4, cpus ?? 4))
        return VMSettings(
            displayName: name,
            cpus: resolvedCPUs,
            memoryMB: resolvedRAM,
            resolution: defaultResolution,
            lcdDensity: defaultDensity,
            displayCount: 1,
            adbPort: 5556,
            fastbootPort: 5557,
            audioEnabled: true,
            sharedFolderPath: "",
            sharedFolderReadOnly: false
        )
    }
}

struct VMEntry: Identifiable, Equatable, Hashable {
    let url: URL
    let isManaged: Bool
    var settings: VMSettings

    var id: String { url.standardizedFileURL.path }
    var name: String { settings.displayName }
    var memoryMB: Int { settings.memoryMB }
    var cpus: Int { settings.cpus }
}

enum VMImportError: LocalizedError {
    case unsupportedFile(String)
    case extractionFailed(String)
    case missingRequiredFiles([String])

    var errorDescription: String? {
        switch self {
        case .unsupportedFile(let path):
            return "Unsupported archive or VM bundle: \(path)"
        case .extractionFailed(let message):
            return "Failed to extract archive: \(message)"
        case .missingRequiredFiles(let files):
            return "Archive is not a valid Android UTM image (missing \(files.joined(separator: ", ")))."
        }
    }
}

/// Manages the local VM library at `~/Library/Application Support/vDroid/VMs/`
/// and imports `UTM-VM-*.zip` archives into APFS-sparse raw `.utm` bundles ready
/// for Apple `Virtualization.framework` (zero QEMU / `qemu-img` dependency).
enum VMImporter {
    static var libraryDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("vDroid", isDirectory: true)
            .appendingPathComponent("VMs", isDirectory: true)
    }

    private static var legacyLibraryDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VirtDroid", isDirectory: true)
            .appendingPathComponent("VMs", isDirectory: true)
    }

    static func migrateLegacyLibraryIfNeeded() {
        let fm = FileManager.default
        let legacy = legacyLibraryDirectory
        let current = libraryDirectory
        guard fm.fileExists(atPath: legacy.path),
              let items = try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil),
              !items.isEmpty else {
            return
        }
        try? fm.createDirectory(at: current, withIntermediateDirectories: true)
        for item in items where item.pathExtension.lowercased() == "utm" {
            let dest = current.appendingPathComponent(item.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) {
                try? fm.moveItem(at: item, to: dest)
            }
        }
    }

    static func ensureLibraryDirectory() throws -> URL {
        migrateLegacyLibraryIfNeeded()
        let dir = libraryDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func listManagedVMs(in directory: URL? = nil) -> [VMEntry] {
        if directory == nil {
            migrateLegacyLibraryIfNeeded()
        }
        let dir = directory ?? libraryDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return entries
            .filter { $0.pathExtension.lowercased() == "utm" && isValidUTMBundle($0) }
            .map { makeEntry(for: $0, isManaged: true) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func isValidUTMBundle(_ url: URL) -> Bool {
        missingFiles(inUTMBundle: url).isEmpty
    }

    /// Accepts either raw (`vda.raw`/`vdb.raw`) or qcow2 (`vda.qcow2`/`vdb.qcow2`) disks.
    static func missingFiles(inUTMBundle url: URL) -> [String] {
        let fm = FileManager.default
        let dataDir = url.appendingPathComponent("Data", isDirectory: true)
        var missing: [String] = []
        for stem in ["vda", "vdb"] {
            let hasRaw = fm.fileExists(atPath: dataDir.appendingPathComponent("\(stem).raw").path)
            let hasQcow2 = fm.fileExists(atPath: dataDir.appendingPathComponent("\(stem).qcow2").path)
            if !hasRaw && !hasQcow2 {
                missing.append("\(stem).raw/\(stem).qcow2")
            }
        }
        return missing
    }

    static func needsDiskConversion(in bundleURL: URL) -> Bool {
        let fm = FileManager.default
        let dataDir = bundleURL.appendingPathComponent("Data", isDirectory: true)
        for stem in ["vda", "vdb"] {
            let raw = dataDir.appendingPathComponent("\(stem).raw")
            let qcow2 = dataDir.appendingPathComponent("\(stem).qcow2")
            if !fm.fileExists(atPath: raw.path), fm.fileExists(atPath: qcow2.path) {
                return true
            }
        }
        return false
    }

    /// Converts any remaining `vda.qcow2` / `vdb.qcow2` disks in `bundleURL/Data/`
    /// into APFS sparse `vda.raw` / `vdb.raw` using our pure-Swift converter.
    static func ensureRawDisks(
        in bundleURL: URL,
        removeQcow2AfterConvert: Bool = false,
        statusCallback: ((String) -> Void)? = nil
    ) throws {
        let fm = FileManager.default
        let dataDir = bundleURL.appendingPathComponent("Data", isDirectory: true)
        for stem in ["vda", "vdb"] {
            let raw = dataDir.appendingPathComponent("\(stem).raw")
            let qcow2 = dataDir.appendingPathComponent("\(stem).qcow2")
            guard !fm.fileExists(atPath: raw.path) else { continue }
            guard fm.fileExists(atPath: qcow2.path) else {
                throw VMImportError.missingRequiredFiles(["\(stem).qcow2"])
            }
            statusCallback?("Converting \(stem).qcow2 → sparse raw…")
            let tempRaw = dataDir.appendingPathComponent(".\(stem).raw.tmp")
            try? fm.removeItem(at: tempRaw)
            do {
                try Qcow2Converter.convertToSparseRaw(source: qcow2, destination: tempRaw) { fraction in
                    let pct = Int((fraction * 100).rounded())
                    statusCallback?("Converting \(stem).qcow2 (\(pct)%)…")
                }
                try fm.moveItem(at: tempRaw, to: raw)
                if removeQcow2AfterConvert {
                    try? fm.removeItem(at: qcow2)
                }
            } catch {
                try? fm.removeItem(at: tempRaw)
                throw error
            }
        }
        if removeQcow2AfterConvert {
            try? fm.removeItem(at: dataDir.appendingPathComponent("efi_vars.fd"))
        }
    }

    @discardableResult
    static func applyDisplayConfigIfNeeded(
        in bundleURL: URL,
        resolution: String,
        lcdDensity: Int
    ) -> Bool {
        let vdaRaw = bundleURL.appendingPathComponent("Data/vda.raw")
        guard FileManager.default.fileExists(atPath: vdaRaw.path) else { return false }
        return Qcow2Converter.applyDisplayConfigInRawDisk(
            vdaRaw,
            resolution: resolution,
            lcdDensity: lcdDensity
        )
    }

    @discardableResult
    static func applyAppleInputPatchIfNeeded(in bundleURL: URL) -> Bool {
        let vdaRaw = bundleURL.appendingPathComponent("Data/vda.raw")
        guard FileManager.default.fileExists(atPath: vdaRaw.path) else { return false }
        return Qcow2Converter.patchAppleVirtualInputInRawDisk(vdaRaw)
    }

    static func loadOrCreateMachineIdentifier(in bundleURL: URL) throws -> VZGenericMachineIdentifier {
        let url = bundleURL.appendingPathComponent("Data/machine_id.bin")
        if let data = try? Data(contentsOf: url),
           let existing = VZGenericMachineIdentifier(dataRepresentation: data) {
            return existing
        }
        let fresh = VZGenericMachineIdentifier()
        try fresh.dataRepresentation.write(to: url, options: .atomic)
        return fresh
    }

    static func loadOrCreateMACAddress(in bundleURL: URL) -> VZMACAddress {
        let url = bundleURL.appendingPathComponent("Data/mac_address.txt")
        if let saved = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = VZMACAddress(string: saved) {
            return parsed
        }
        let fresh = VZMACAddress.randomLocallyAdministered()
        try? fresh.string.write(to: url, atomically: true, encoding: .utf8)
        return fresh
    }

    static func makeEntry(for url: URL, isManaged: Bool? = nil) -> VMEntry {
        let standardized = url.standardizedFileURL
        let managed = isManaged ?? standardized.path.hasPrefix(libraryDirectory.standardizedFileURL.path + "/")
        let folderName = standardized.deletingPathExtension().lastPathComponent
        let settings = loadSettings(in: standardized, fallbackName: folderName)
        return VMEntry(url: standardized, isManaged: managed, settings: settings)
    }

    static func defaultNameForArchive(_ zipURL: URL) -> String {
        var stem = zipURL.deletingPathExtension().lastPathComponent
        if stem.hasPrefix("UTM-VM-") {
            stem = String(stem.dropFirst("UTM-VM-".count))
        }
        return sanitizedVMName(stem.isEmpty ? "Android-VM" : stem)
    }

    static func loadSettings(in bundleURL: URL, fallbackName: String) -> VMSettings {
        for filename in ["vdroid.json", "virtdroid.json"] {
            let settingsURL = bundleURL.appendingPathComponent(filename)
            if let data = try? Data(contentsOf: settingsURL),
               var decoded = try? JSONDecoder().decode(VMSettings.self, from: data) {
                if decoded.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    decoded.displayName = fallbackName
                }
                return decoded
            }
        }
        let metadata = readConfigPlist(in: bundleURL)
        return VMSettings.defaults(name: fallbackName, memoryMB: metadata.memoryMB, cpus: metadata.cpus)
    }

    static func saveSettings(_ settings: VMSettings, in bundleURL: URL) throws {
        let settingsURL = bundleURL.appendingPathComponent("vdroid.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        try data.write(to: settingsURL, options: .atomic)
    }

    /// Extracts a `UTM-VM-*.zip`, converts `.qcow2` disks to APFS sparse `.raw`,
    /// patches `vendor_boot` for `virtio-gpu` + `console=hvc0`, and persists `vdroid.json`.
    static func importZip(
        at zipURL: URL,
        settings: VMSettings? = nil,
        into targetLibrary: URL? = nil,
        statusCallback: ((String) -> Void)? = nil
    ) throws -> VMEntry {
        guard zipURL.pathExtension.lowercased() == "zip" else {
            throw VMImportError.unsupportedFile(zipURL.lastPathComponent)
        }

        let library: URL
        if let targetLibrary {
            try FileManager.default.createDirectory(at: targetLibrary, withIntermediateDirectories: true)
            library = targetLibrary
        } else {
            library = try ensureLibraryDirectory()
        }
        let staging = library.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: staging)
        }

        statusCallback?("Extracting \(zipURL.lastPathComponent)…")
        try extractZip(zipURL, to: staging)

        let extractedBundle = try locateOrAssembleBundle(in: staging, zipURL: zipURL)
        let missing = missingFiles(inUTMBundle: extractedBundle)
        guard missing.isEmpty else {
            throw VMImportError.missingRequiredFiles(missing)
        }

        try ensureRawDisks(in: extractedBundle, removeQcow2AfterConvert: true, statusCallback: statusCallback)

        let preferredName = settings?.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = sanitizedVMName(
            (preferredName?.isEmpty == false ? preferredName : nil)
                ?? defaultName(for: zipURL, bundle: extractedBundle)
        )
        let destination = uniqueBundleURL(baseName: baseName, in: library)
        try FileManager.default.moveItem(at: extractedBundle, to: destination)

        let finalFolderName = destination.deletingPathExtension().lastPathComponent
        var finalSettings = settings ?? loadSettings(in: destination, fallbackName: finalFolderName)
        if finalSettings.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            finalSettings.displayName = finalFolderName
        }
        try saveSettings(finalSettings, in: destination)
        statusCallback?("Configuring Android display & input…")
        _ = applyDisplayConfigIfNeeded(
            in: destination,
            resolution: finalSettings.resolution,
            lcdDensity: finalSettings.lcdDensity
        )
        _ = applyAppleInputPatchIfNeeded(in: destination)
        return makeEntry(for: destination, isManaged: true)
    }

    // MARK: Extraction & bundle discovery

    private static func extractZip(_ zipURL: URL, to destination: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zipURL.path, destination.path]

        let stderrPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        try process.run()

        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let message = String(decoding: stderrData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw VMImportError.extractionFailed(
                message.isEmpty ? "ditto exited with status \(process.terminationStatus)" : message
            )
        }
    }

    private static func locateOrAssembleBundle(in staging: URL, zipURL: URL) throws -> URL {
        let fm = FileManager.default

        if let enumerator = fm.enumerator(
            at: staging,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            var candidateBundles: [URL] = []
            for case let item as URL in enumerator {
                if item.lastPathComponent == "__MACOSX" {
                    enumerator.skipDescendants()
                    continue
                }
                if item.pathExtension.lowercased() == "utm" {
                    candidateBundles.append(item)
                    enumerator.skipDescendants()
                }
            }
            if let valid = candidateBundles.first(where: { isValidUTMBundle($0) }) {
                return valid
            }
            if let first = candidateBundles.first {
                return first
            }
        }

        if let enumerator = fm.enumerator(
            at: staging,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let item as URL in enumerator {
                if item.lastPathComponent == "__MACOSX" {
                    enumerator.skipDescendants()
                    continue
                }
                if item.lastPathComponent == "Data" {
                    let parent = item.deletingLastPathComponent()
                    if isValidUTMBundle(parent) {
                        let wrapped = staging.appendingPathComponent(
                            "\(sanitizedVMName(zipURL.deletingPathExtension().lastPathComponent)).utm",
                            isDirectory: true
                        )
                        try fm.createDirectory(at: wrapped, withIntermediateDirectories: true)
                        try fm.moveItem(at: item, to: wrapped.appendingPathComponent("Data"))
                        let plist = parent.appendingPathComponent("config.plist")
                        if fm.fileExists(atPath: plist.path) {
                            try? fm.moveItem(at: plist, to: wrapped.appendingPathComponent("config.plist"))
                        }
                        return wrapped
                    }
                }
            }
        }

        throw VMImportError.missingRequiredFiles(["vda.raw/vda.qcow2", "vdb.raw/vdb.qcow2"])
    }

    private static func defaultName(for zipURL: URL, bundle: URL) -> String {
        var stem = zipURL.deletingPathExtension().lastPathComponent
        if stem.hasPrefix("UTM-VM-") {
            stem = String(stem.dropFirst("UTM-VM-".count))
        }
        if !stem.isEmpty {
            return stem
        }
        return bundle.deletingPathExtension().lastPathComponent
    }

    private static func sanitizedVMName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = trimmed
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return cleaned.isEmpty ? "Android-VM" : cleaned
    }

    private static func uniqueBundleURL(baseName: String, in library: URL) -> URL {
        let fm = FileManager.default
        var candidate = library.appendingPathComponent("\(baseName).utm", isDirectory: true)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        var suffix = 2
        while true {
            candidate = library.appendingPathComponent("\(baseName)-\(suffix).utm", isDirectory: true)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            suffix += 1
        }
    }

    private static func readConfigPlist(in bundleURL: URL) -> (memoryMB: Int?, cpus: Int?) {
        let plistURL = bundleURL.appendingPathComponent("config.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let system = plist["System"] as? [String: Any] else {
            return (nil, nil)
        }
        let memory = (system["MemorySize"] as? NSNumber)?.intValue
        let cpus = (system["CPUCount"] as? NSNumber)?.intValue
        return (memory, cpus)
    }
}
