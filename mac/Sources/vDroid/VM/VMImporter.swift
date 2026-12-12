import CryptoKit
import Foundation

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

    /// Short, fixed-length identifier safe for Unix domain socket paths
    /// (macOS `sockaddr_un.sun_path` is limited to 104 bytes).
    var runtimeID: String {
        let digest = SHA256.hash(data: Data(id.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }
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
/// and imports `UTM-VM-*.zip` archives into ready-to-run `.utm` bundles.
enum VMImporter {
    static let requiredDataFiles = ["vda.qcow2", "vdb.qcow2", "efi_vars.fd"]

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

    /// Migrates VMs from the previous `Application Support/VirtDroid/VMs` folder
    /// into `Application Support/vDroid/VMs` on first run after the rename.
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

    /// Lists all valid `.utm` bundles stored in the managed VM library.
    static func listManagedVMs(in directory: URL? = nil) -> [VMEntry] {
        if directory == nil {
            migrateLegacyLibraryIfNeeded()
        }
        let dir = directory ?? libraryDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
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

    static func missingFiles(inUTMBundle url: URL) -> [String] {
        let dataDir = url.appendingPathComponent("Data", isDirectory: true)
        return requiredDataFiles.filter {
            !FileManager.default.fileExists(atPath: dataDir.appendingPathComponent($0).path)
        }
    }

    static func makeEntry(for url: URL, isManaged: Bool? = nil) -> VMEntry {
        let standardized = url.standardizedFileURL
        let managed = isManaged ?? standardized.path.hasPrefix(libraryDirectory.standardizedFileURL.path + "/")
        let folderName = standardized.deletingPathExtension().lastPathComponent
        let settings = loadSettings(in: standardized, fallbackName: folderName)
        return VMEntry(
            url: standardized,
            isManaged: managed,
            settings: settings
        )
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

    /// Extracts a `UTM-VM-*.zip` archive into `~/Library/Application Support/vDroid/VMs/<name>.utm`,
    /// persists `settings` into `vdroid.json`, and patches `vendor_boot` display parameters.
    /// Runs synchronously; call from a background task.
    static func importZip(
        at zipURL: URL,
        settings: VMSettings? = nil,
        into targetLibrary: URL? = nil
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

        try extractZip(zipURL, to: staging)

        let extractedBundle = try locateOrAssembleBundle(in: staging, zipURL: zipURL)
        let missing = missingFiles(inUTMBundle: extractedBundle)
        guard missing.isEmpty else {
            throw VMImportError.missingRequiredFiles(missing)
        }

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
        _ = applyDisplayConfigIfNeeded(
            in: destination,
            resolution: finalSettings.resolution,
            lcdDensity: finalSettings.lcdDensity
        )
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

        // 1. Look for an extracted `.utm` directory (skipping `__MACOSX`).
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

        // 2. Fallback: archive has `Data/` at the root or inside a plain folder without `.utm`.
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

        throw VMImportError.missingRequiredFiles(requiredDataFiles)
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

    /// Ensures `vendor_boot` is configured for vDroid's `virtio-gpu-pci` display:
    /// - Strips headless VKMS parameters (`androidboot.gpu=vkms`, `virtio_gpu.modeset=0`)
    ///   shipped in some `UTM-VM-*.zip` archives.
    /// - Applies the chosen `virtio_gpu.force_resolution` and `androidboot.lcd_density`
    ///   when specified.
    ///
    /// Writes in-place only when the `vendor_boot` cluster is exclusively owned
    /// (`QCOW_OFLAG_COPIED`) and uncompressed.
    @discardableResult
    static func applyDisplayConfigIfNeeded(
        in bundleURL: URL,
        resolution: String,
        lcdDensity: Int
    ) -> Bool {
        let vda = bundleURL.appendingPathComponent("Data/vda.qcow2")
        guard let handle = try? FileHandle(forUpdating: vda) else { return false }
        defer { try? handle.close() }

        guard let qcow2 = Qcow2Reader(handle: handle) else { return false }
        guard let gpt = qcow2.read(virtualOffset: 512, count: 512),
              gpt.count >= 92,
              gpt.prefix(8) == Data("EFI PART".utf8) else {
            return false
        }

        let entriesLBA = gpt.readUInt64LE(at: 72)
        let numEntries = min(Int(gpt.readUInt32LE(at: 80)), 128)
        let entrySize = Int(gpt.readUInt32LE(at: 84))
        guard entrySize >= 128, entrySize <= 1024, numEntries > 0 else { return false }

        guard let table = qcow2.read(virtualOffset: entriesLBA * 512, count: numEntries * entrySize) else {
            return false
        }

        let targetNames: Set<String> = ["vendor_boot", "vendor_boot_a", "vendor_boot_b"]
        var patchedAny = false

        for index in 0..<numEntries {
            let base = index * entrySize
            guard base + 128 <= table.count else { break }
            let firstLBA = table.readUInt64LE(at: base + 32)
            let lastLBA = table.readUInt64LE(at: base + 40)
            guard firstLBA > 0, lastLBA >= firstLBA else { continue }

            let name = decodeUTF16LE(table.subdata(in: (base + 56)..<(base + 128)))
            guard targetNames.contains(name) else { continue }

            let vbVirtualOffset = firstLBA * 512
            guard let hostOffset = qcow2.writableHostOffset(forVirtualOffset: vbVirtualOffset, length: 2076) else {
                continue
            }

            try? handle.seek(toOffset: hostOffset)
            guard let header = try? handle.read(upToCount: 2076),
                  header.count == 2076,
                  header.prefix(8) == Data("VNDRBOOT".utf8) else {
                continue
            }

            let headerVersion = header.readUInt32LE(at: 8)
            guard headerVersion == 3 || headerVersion == 4 else { continue }

            let cmdlineField = header.subdata(in: 28..<2076)
            let rawLength = cmdlineField.firstIndex(of: 0) ?? cmdlineField.count
            guard let original = String(data: cmdlineField.prefix(rawLength), encoding: .utf8) else {
                continue
            }

            guard let patched = patchVendorBootCmdline(
                original,
                resolution: resolution,
                lcdDensity: lcdDensity
            ) else { continue }
            var replacement = Data(patched.utf8)
            guard replacement.count < 2048 else { continue }
            replacement.append(Data(repeating: 0, count: 2048 - replacement.count))

            do {
                try handle.seek(toOffset: hostOffset + 28)
                try handle.write(contentsOf: replacement)
                try handle.synchronize()
                patchedAny = true
            } catch {
                continue
            }
        }

        return patchedAny
    }

    static func patchVendorBootCmdline(
        _ cmdline: String,
        resolution: String,
        lcdDensity: Int
    ) -> String? {
        let tokens = cmdline.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        let headlessTokens: Set<String> = ["virtio_gpu.modeset=0", "androidboot.gpu=vkms"]
        let hadHeadless = tokens.contains(where: { headlessTokens.contains($0) })

        let trimmedRes = resolution.trimmingCharacters(in: .whitespacesAndNewlines)
        var filtered = tokens.filter { token in
            if headlessTokens.contains(token) { return false }
            if !trimmedRes.isEmpty, token.hasPrefix("virtio_gpu.force_resolution=") { return false }
            if lcdDensity > 0, token.hasPrefix("androidboot.lcd_density=") { return false }
            return true
        }

        let insertIndex = filtered.firstIndex(of: "arm64.nobti") ?? filtered.endIndex
        var additions: [String] = []
        if hadHeadless, !filtered.contains(where: { $0.hasPrefix("androidboot.graphics=") }) {
            additions.append("androidboot.graphics=swiftshader")
        }
        if !trimmedRes.isEmpty {
            additions.append("virtio_gpu.force_resolution=\(trimmedRes)")
        }
        if lcdDensity > 0 {
            additions.append("androidboot.lcd_density=\(lcdDensity)")
        }
        filtered.insert(contentsOf: additions, at: insertIndex)

        let updated = filtered.joined(separator: " ")
        return updated == cmdline ? nil : updated
    }

    private static func decodeUTF16LE(_ data: Data) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(data.count / 2)
        var i = data.startIndex
        while i + 1 < data.endIndex {
            let unit = UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
            if unit == 0 { break }
            units.append(unit)
            i += 2
        }
        return String(decoding: units, as: UTF16.self)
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

private struct Qcow2Reader {
    let handle: FileHandle
    let clusterSize: UInt64
    let l1Size: UInt64
    let l1TableOffset: UInt64

    private static let magic: UInt32 = 0x5146_49FB
    private static let offsetMask: UInt64 = 0x00FF_FFFF_FFFF_FE00
    private static let copiedFlag: UInt64 = 1 << 63
    private static let compressedFlag: UInt64 = 1 << 62

    init?(handle: FileHandle) {
        try? handle.seek(toOffset: 0)
        guard let header = try? handle.read(upToCount: 104), header.count >= 72 else {
            return nil
        }
        guard header.readUInt32BE(at: 0) == Self.magic else { return nil }
        let version = header.readUInt32BE(at: 4)
        guard version == 2 || version == 3 else { return nil }
        if version == 3, header.count >= 80 {
            let incompatibleFeatures = header.readUInt64BE(at: 72)
            // Bit 4 = extended L2 entries (128-bit); skip patching if enabled.
            if (incompatibleFeatures & (1 << 4)) != 0 {
                return nil
            }
        }
        let clusterBits = header.readUInt32BE(at: 20)
        guard clusterBits >= 12, clusterBits <= 21 else { return nil }

        self.handle = handle
        self.clusterSize = 1 << UInt64(clusterBits)
        self.l1Size = UInt64(header.readUInt32BE(at: 36))
        self.l1TableOffset = header.readUInt64BE(at: 40)
    }

    func l2Entry(forVirtualOffset virtualOffset: UInt64) -> UInt64? {
        let l2Entries = clusterSize / 8
        let clusterIndex = virtualOffset / clusterSize
        let l1Index = clusterIndex / l2Entries
        let l2Index = clusterIndex % l2Entries
        guard l1Index < l1Size else { return nil }

        try? handle.seek(toOffset: l1TableOffset + l1Index * 8)
        guard let l1Data = try? handle.read(upToCount: 8), l1Data.count == 8 else { return nil }
        let l2TableOffset = l1Data.readUInt64BE(at: 0) & Self.offsetMask
        guard l2TableOffset > 0 else { return nil }

        try? handle.seek(toOffset: l2TableOffset + l2Index * 8)
        guard let l2Data = try? handle.read(upToCount: 8), l2Data.count == 8 else { return nil }
        return l2Data.readUInt64BE(at: 0)
    }

    func read(virtualOffset: UInt64, count: Int) -> Data? {
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            let pos = virtualOffset + UInt64(result.count)
            let offsetInCluster = pos % clusterSize
            let chunk = min(count - result.count, Int(clusterSize - offsetInCluster))
            guard let l2 = l2Entry(forVirtualOffset: pos),
                  (l2 & Self.compressedFlag) == 0 else {
                return nil
            }
            let dataOffset = l2 & Self.offsetMask
            if dataOffset == 0 {
                result.append(Data(repeating: 0, count: chunk))
            } else {
                try? handle.seek(toOffset: dataOffset + offsetInCluster)
                guard let bytes = try? handle.read(upToCount: chunk), bytes.count == chunk else {
                    return nil
                }
                result.append(bytes)
            }
        }
        return result
    }

    /// Returns the host file offset if `[virtualOffset, virtualOffset + length)` lies
    /// within a single allocated, uncompressed, exclusively-owned (`QCOW_OFLAG_COPIED`) cluster.
    func writableHostOffset(forVirtualOffset virtualOffset: UInt64, length: UInt64) -> UInt64? {
        let offsetInCluster = virtualOffset % clusterSize
        guard offsetInCluster + length <= clusterSize else { return nil }
        guard let l2 = l2Entry(forVirtualOffset: virtualOffset) else { return nil }
        guard (l2 & Self.copiedFlag) != 0, (l2 & Self.compressedFlag) == 0 else { return nil }
        let dataOffset = l2 & Self.offsetMask
        guard dataOffset > 0 else { return nil }
        return dataOffset + offsetInCluster
    }
}

private extension Data {
    func readUInt32BE(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return (UInt32(self[i]) << 24)
            | (UInt32(self[i + 1]) << 16)
            | (UInt32(self[i + 2]) << 8)
            | UInt32(self[i + 3])
    }

    func readUInt64BE(at offset: Int) -> UInt64 {
        (UInt64(readUInt32BE(at: offset)) << 32) | UInt64(readUInt32BE(at: offset + 4))
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i])
            | (UInt32(self[i + 1]) << 8)
            | (UInt32(self[i + 2]) << 16)
            | (UInt32(self[i + 3]) << 24)
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(at: offset)) | (UInt64(readUInt32LE(at: offset + 4)) << 32)
    }
}
