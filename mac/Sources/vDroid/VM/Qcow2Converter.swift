import Compression
import Foundation

enum Qcow2ConvertError: LocalizedError {
    case invalidHeader(String)
    case unsupportedFeature(String)
    case ioError(String)

    var errorDescription: String? {
        switch self {
        case .invalidHeader(let msg): return "Invalid qcow2 image: \(msg)"
        case .unsupportedFeature(let msg): return "Unsupported qcow2 feature: \(msg)"
        case .ioError(let msg): return "Disk conversion error: \(msg)"
        }
    }
}

/// Pure-Swift qcow2 (v2/v3) to APFS sparse raw disk converter plus raw GPT
/// `vendor_boot` display/console cmdline patcher. Eliminates any dependency on `qemu-img`.
enum Qcow2Converter {
    private static let qcow2Magic: UInt32 = 0x5146_49FB
    private static let offsetMask: UInt64 = 0x00FF_FFFF_FFFF_FE00
    private static let compressedFlag: UInt64 = 1 << 62

    static func isQcow2(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 4), magic.count == 4 else { return false }
        return magic[0] == 0x51 && magic[1] == 0x46 && magic[2] == 0x49 && magic[3] == 0xFB
    }

    /// Converts a standalone qcow2 v2/v3 image into an APFS sparse raw file.
    /// Zero/unallocated clusters are skipped so on-disk usage matches qcow2.
    static func convertToSparseRaw(
        source qcow2URL: URL,
        destination rawURL: URL,
        progress: ((Double) -> Void)? = nil
    ) throws {
        let src = try FileHandle(forReadingFrom: qcow2URL)
        defer { try? src.close() }

        guard let header = try src.read(upToCount: 104), header.count >= 72 else {
            throw Qcow2ConvertError.invalidHeader("header truncated")
        }
        guard header.beUInt32(at: 0) == qcow2Magic else {
            throw Qcow2ConvertError.invalidHeader("not a qcow2 file")
        }
        let version = header.beUInt32(at: 4)
        guard version == 2 || version == 3 else {
            throw Qcow2ConvertError.unsupportedFeature("qcow2 version \(version)")
        }
        let backingFileOffset = header.beUInt64(at: 8)
        if backingFileOffset != 0 {
            throw Qcow2ConvertError.unsupportedFeature("qcow2 backing files are not supported")
        }
        let clusterBits = Int(header.beUInt32(at: 20))
        guard clusterBits >= 9, clusterBits <= 21 else {
            throw Qcow2ConvertError.invalidHeader("invalid cluster_bits \(clusterBits)")
        }
        let virtualSize = header.beUInt64(at: 24)
        let cryptMethod = header.beUInt32(at: 32)
        if cryptMethod != 0 {
            throw Qcow2ConvertError.unsupportedFeature("encrypted qcow2 images are not supported")
        }
        let l1Size = Int(header.beUInt32(at: 36))
        let l1TableOffset = header.beUInt64(at: 40)

        var compressionType: UInt8 = 0
        if version == 3, header.count >= 104 {
            let incompatible = header.beUInt64(at: 72)
            // Bit 3 = compression_type field present; bit 4 = extended L2 (128-bit)
            if (incompatible & (1 << 4)) != 0 {
                throw Qcow2ConvertError.unsupportedFeature("extended L2 entries are not supported")
            }
            if (incompatible & (1 << 3)) != 0 {
                compressionType = header[104 - 1]
                if compressionType != 0 {
                    throw Qcow2ConvertError.unsupportedFeature("non-zlib compression type \(compressionType)")
                }
            }
        }

        let clusterSize = 1 << clusterBits
        let l2Entries = clusterSize / 8
        let totalClusters = Int((virtualSize + UInt64(clusterSize) - 1) / UInt64(clusterSize))

        let fm = FileManager.default
        if fm.fileExists(atPath: rawURL.path) {
            try fm.removeItem(at: rawURL)
        }
        guard fm.createFile(atPath: rawURL.path, contents: nil) else {
            throw Qcow2ConvertError.ioError("cannot create \(rawURL.path)")
        }
        let dst = try FileHandle(forWritingTo: rawURL)
        defer { try? dst.close() }
        try dst.truncate(atOffset: virtualSize)

        // Read L1 table
        try src.seek(toOffset: l1TableOffset)
        guard let l1Data = try src.read(upToCount: l1Size * 8), l1Data.count == l1Size * 8 else {
            throw Qcow2ConvertError.invalidHeader("L1 table truncated")
        }

        let csizeShift = 62 - (clusterBits - 8)
        let coffsetMask: UInt64 = (1 << csizeShift) - 1
        var inflateBuffer = [UInt8](repeating: 0, count: clusterSize)
        var lastReportedPercent = -1

        for l1Index in 0..<l1Size {
            let l1Entry = l1Data.beUInt64(at: l1Index * 8)
            let l2TableOffset = l1Entry & offsetMask
            if l2TableOffset == 0 { continue }

            try src.seek(toOffset: l2TableOffset)
            guard let l2Data = try src.read(upToCount: l2Entries * 8), l2Data.count == l2Entries * 8 else {
                throw Qcow2ConvertError.invalidHeader("L2 table truncated")
            }

            for l2Index in 0..<l2Entries {
                let clusterIndex = l1Index * l2Entries + l2Index
                if clusterIndex >= totalClusters { break }

                let l2Entry = l2Data.beUInt64(at: l2Index * 8)
                if l2Entry == 0 { continue }

                let guestOffset = UInt64(clusterIndex) * UInt64(clusterSize)
                let writeLen = Int(min(UInt64(clusterSize), virtualSize - guestOffset))

                if (l2Entry & compressedFlag) != 0 {
                    // Compressed cluster: standard qcow2 raw deflate stream
                    let hostOffset = l2Entry & coffsetMask
                    let nbSectors = Int((l2Entry >> csizeShift) & ((1 << (clusterBits - 8)) - 1)) + 1
                    let compressedSize = nbSectors * 512 - Int(hostOffset & 511)
                    try src.seek(toOffset: hostOffset)
                    guard let compData = try src.read(upToCount: compressedSize), !compData.isEmpty else {
                        continue
                    }
                    let decoded = compData.withUnsafeBytes { rawSrc -> Int in
                        guard let srcBase = rawSrc.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                            return 0
                        }
                        return inflateBuffer.withUnsafeMutableBufferPointer { dstBuf in
                            compression_decode_buffer(
                                dstBuf.baseAddress!, clusterSize,
                                srcBase, compData.count,
                                nil,
                                COMPRESSION_ZLIB
                            )
                        }
                    }
                    guard decoded > 0 else {
                        throw Qcow2ConvertError.ioError("failed to decompress cluster \(clusterIndex)")
                    }
                    if !isAllZero(inflateBuffer, count: min(decoded, writeLen)) {
                        try dst.seek(toOffset: guestOffset)
                        try dst.write(contentsOf: Data(inflateBuffer[0..<min(decoded, writeLen)]))
                    }
                } else {
                    // Standard cluster: bit 0 = all-zero cluster flag in v3
                    if (l2Entry & 1) != 0 { continue }
                    let hostOffset = l2Entry & offsetMask
                    if hostOffset == 0 { continue }

                    try src.seek(toOffset: hostOffset)
                    guard let clusterData = try src.read(upToCount: writeLen), !clusterData.isEmpty else {
                        continue
                    }
                    if !isAllZero(clusterData) {
                        try dst.seek(toOffset: guestOffset)
                        try dst.write(contentsOf: clusterData)
                    }
                }
            }

            if let progress, l1Size > 0 {
                let pct = (l1Index + 1) * 100 / l1Size
                if pct != lastReportedPercent {
                    lastReportedPercent = pct
                    progress(Double(pct) / 100.0)
                }
            }
        }
        try dst.synchronize()
    }

    /// Patches the Android `vendor_boot` (`VNDRBOOT`) cmdline directly inside a raw GPT disk:
    /// - Strips headless VKMS flags (`androidboot.gpu=vkms`, `virtio_gpu.modeset=0`)
    /// - Applies requested `virtio_gpu.force_resolution` and `androidboot.lcd_density`
    /// - Ensures `console=hvc0` so Apple Virtualization virtio-console captures kernel logs
    @discardableResult
    static func applyDisplayConfigInRawDisk(
        _ rawURL: URL,
        resolution: String,
        lcdDensity: Int
    ) -> Bool {
        guard let handle = try? FileHandle(forUpdating: rawURL) else { return false }
        defer { try? handle.close() }

        try? handle.seek(toOffset: 512)
        guard let gpt = try? handle.read(upToCount: 512),
              gpt.count >= 92,
              gpt.prefix(8) == Data("EFI PART".utf8) else {
            return false
        }

        let entriesLBA = gpt.leUInt64(at: 72)
        let numEntries = min(Int(gpt.leUInt32(at: 80)), 128)
        let entrySize = Int(gpt.leUInt32(at: 84))
        guard entrySize >= 128, entrySize <= 1024, numEntries > 0 else { return false }

        try? handle.seek(toOffset: entriesLBA * 512)
        guard let table = try? handle.read(upToCount: numEntries * entrySize) else { return false }

        let targetNames: Set<String> = ["vendor_boot", "vendor_boot_a", "vendor_boot_b"]
        var patchedAny = false

        for index in 0..<numEntries {
            let base = index * entrySize
            guard base + 128 <= table.count else { break }
            let firstLBA = table.leUInt64(at: base + 32)
            let lastLBA = table.leUInt64(at: base + 40)
            guard firstLBA > 0, lastLBA >= firstLBA else { continue }

            let name = decodeUTF16LE(table.subdata(in: (base + 56)..<(base + 128)))
            guard targetNames.contains(name) else { continue }

            let vbOffset = firstLBA * 512
            try? handle.seek(toOffset: vbOffset)
            guard let header = try? handle.read(upToCount: 2076),
                  header.count == 2076,
                  header.prefix(8) == Data("VNDRBOOT".utf8) else {
                continue
            }
            let version = header.leUInt32(at: 8)
            guard version == 3 || version == 4 else { continue }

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
                try handle.seek(toOffset: vbOffset + 28)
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
        if !filtered.contains("console=hvc0") {
            additions.append("console=hvc0")
        }
        filtered.insert(contentsOf: additions, at: insertIndex)

        let updated = filtered.joined(separator: " ")
        return updated == cmdline ? nil : updated
    }

    private static let appleDigitizerName = "Apple Inc. Virtual USB Digitizer"

    /// Patches Android's `/vendor/build.prop` and `excluded-input-devices.xml` in-place
    /// inside a raw GPT disk (`super` / `vendor`) so `vendor.tablet2multitouch` grabs
    /// Apple Virtualization.framework's USB digitizer (`Apple Inc. Virtual USB Digitizer`)
    /// and exposes a native Android multitouch touchscreen.
    ///
    /// Every replacement is strictly byte-length identical to the original bytes so ext4
    /// inode sizes and block layouts remain completely untouched.
    @discardableResult
    static func patchAppleVirtualInputInRawDisk(_ rawURL: URL) -> Bool {
        let markerURL = rawURL.deletingLastPathComponent().appendingPathComponent(".vz_input_patched")
        let keyBytes = Data("vendor.tablet2multitouch.device_names=".utf8)
        let expectedPatched = Data("vendor.tablet2multitouch.device_names=\(appleDigitizerName)".utf8)

        // Fast path: verify cached offset in <1ms so subsequent VM boots skip scanning `super`.
        if let cachedText = try? String(contentsOf: markerURL, encoding: .utf8),
           let cachedOffset = UInt64(cachedText.trimmingCharacters(in: .whitespacesAndNewlines)),
           let readHandle = try? FileHandle(forReadingFrom: rawURL) {
            defer { try? readHandle.close() }
            try? readHandle.seek(toOffset: cachedOffset)
            if let probe = try? readHandle.read(upToCount: expectedPatched.count),
               probe == expectedPatched {
                return false
            }
        }

        guard let handle = try? FileHandle(forUpdating: rawURL) else { return false }
        defer { try? handle.close() }

        try? handle.seek(toOffset: 512)
        guard let gpt = try? handle.read(upToCount: 512),
              gpt.count >= 92,
              gpt.prefix(8) == Data("EFI PART".utf8) else {
            return false
        }

        let entriesLBA = gpt.leUInt64(at: 72)
        let numEntries = min(Int(gpt.leUInt32(at: 80)), 128)
        let entrySize = Int(gpt.leUInt32(at: 84))
        guard entrySize >= 128, entrySize <= 1024, numEntries > 0 else { return false }

        try? handle.seek(toOffset: entriesLBA * 512)
        guard let table = try? handle.read(upToCount: numEntries * entrySize) else { return false }

        let targetPartitions: Set<String> = ["super", "vendor", "vendor_a", "vendor_b"]
        let blacklistKeyBytes = Data("ro.minui.blacklist_input_devices=".utf8)
        let xmlOld = Data(
            "    <device name=\"QEMU QEMU USB Tablet\"/>\n    <device name=\"QEMU Virtio Tablet\"/>\n".utf8
        )
        let xmlNewFirst = Data("    <device name=\"\(appleDigitizerName)\"/>\n".utf8)
        let xmlPadSpaces = xmlOld.count - xmlNewFirst.count - 12 // "    <!--" (8) + "-->\n" (4)
        let xmlNew: Data? = xmlPadSpaces >= 0
            ? (xmlNewFirst + Data(("    <!--" + String(repeating: " ", count: xmlPadSpaces) + "-->\n").utf8))
            : nil

        let chunkSize = 8 * 1024 * 1024
        let overlap = 256
        var patchedAny = false
        var verifiedPropOffset: UInt64?

        for index in 0..<numEntries {
            let base = index * entrySize
            guard base + 128 <= table.count else { break }
            let firstLBA = table.leUInt64(at: base + 32)
            let lastLBA = table.leUInt64(at: base + 40)
            guard firstLBA > 0, lastLBA >= firstLBA else { continue }

            let name = decodeUTF16LE(table.subdata(in: (base + 56)..<(base + 128)))
            guard targetPartitions.contains(name) else { continue }

            let partStart = firstLBA * 512
            let partEnd = (lastLBA + 1) * 512
            var pos = partStart
            var tail = Data()

            while pos < partEnd {
                let toRead = Int(min(UInt64(chunkSize), partEnd - pos))
                try? handle.seek(toOffset: pos)
                guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty else { break }

                var buffer: Data
                let bufferStartOffset: UInt64
                if tail.isEmpty {
                    buffer = chunk
                    bufferStartOffset = pos
                } else {
                    buffer = tail
                    buffer.append(chunk)
                    bufferStartOffset = pos - UInt64(tail.count)
                }

                // 1. Patch `vendor.tablet2multitouch.device_names=`
                if let offset = patchPropertyLine(
                    in: buffer,
                    bufferStartOffset: bufferStartOffset,
                    keyBytes: keyBytes,
                    targetValue: appleDigitizerName,
                    handle: handle,
                    patchedAny: &patchedAny
                ) {
                    if verifiedPropOffset == nil {
                        verifiedPropOffset = offset
                    }
                }

                // 2. Patch `ro.minui.blacklist_input_devices=`
                _ = patchPropertyLine(
                    in: buffer,
                    bufferStartOffset: bufferStartOffset,
                    keyBytes: blacklistKeyBytes,
                    targetValue: appleDigitizerName,
                    handle: handle,
                    patchedAny: &patchedAny
                )

                // 3. Patch `excluded-input-devices.xml`
                if let xmlNew, xmlNew.count == xmlOld.count {
                    var searchStart = buffer.startIndex
                    while let range = buffer.range(of: xmlOld, in: searchStart..<buffer.endIndex) {
                        let absOffset = bufferStartOffset + UInt64(range.lowerBound - buffer.startIndex)
                        do {
                            try handle.seek(toOffset: absOffset)
                            try handle.write(contentsOf: xmlNew)
                            patchedAny = true
                        } catch {
                            // Ignore write errors on unexpected regions
                        }
                        searchStart = range.upperBound
                    }
                }

                if buffer.count > overlap {
                    tail = Data(buffer.suffix(overlap))
                } else {
                    tail = buffer
                }
                pos += UInt64(chunk.count)
            }
        }

        if patchedAny {
            try? handle.synchronize()
        }
        if let verifiedPropOffset {
            try? "\(verifiedPropOffset)\n".write(to: markerURL, atomically: true, encoding: .utf8)
        }
        return patchedAny
    }

    /// Finds `keyBytes` followed by a QEMU value line ending in `\n` and replaces the value
    /// in-place with an exact-length `targetValue` + comment padding. Returns the absolute
    /// offset of the property key if found (already patched or newly patched).
    private static func patchPropertyLine(
        in buffer: Data,
        bufferStartOffset: UInt64,
        keyBytes: Data,
        targetValue: String,
        handle: FileHandle,
        patchedAny: inout Bool
    ) -> UInt64? {
        var foundOffset: UInt64?
        var searchStart = buffer.startIndex
        let targetBytes = Data(targetValue.utf8)

        while let keyRange = buffer.range(of: keyBytes, in: searchStart..<buffer.endIndex) {
            let valueStart = keyRange.upperBound
            let maxLineEnd = min(buffer.endIndex, valueStart + 200)
            guard let newlineIdx = buffer[valueStart..<maxLineEnd].firstIndex(of: 0x0A) else {
                searchStart = keyRange.upperBound
                continue
            }

            let absKeyOffset = bufferStartOffset + UInt64(keyRange.lowerBound - buffer.startIndex)
            let valueSlice = buffer[valueStart..<newlineIdx]

            if valueSlice.starts(with: targetBytes) {
                if foundOffset == nil {
                    foundOffset = absKeyOffset
                }
                searchStart = newlineIdx + 1
                continue
            }

            if let valueStr = String(data: valueSlice, encoding: .utf8),
               valueStr.contains("QEMU") {
                let oldTailLen = (newlineIdx - valueStart) + 1 // includes trailing '\n'
                let replacementStr: String?
                if oldTailLen == targetBytes.count + 1 {
                    replacementStr = targetValue + "\n"
                } else if oldTailLen == targetBytes.count + 2 {
                    replacementStr = targetValue + "\n\n"
                } else if oldTailLen >= targetBytes.count + 3 {
                    let spaces = String(repeating: " ", count: oldTailLen - targetBytes.count - 3)
                    replacementStr = "\(targetValue)\n#\(spaces)\n"
                } else {
                    replacementStr = nil
                }

                if let replacementStr {
                    let replacement = Data(replacementStr.utf8)
                    if replacement.count == oldTailLen {
                        let absValueOffset = bufferStartOffset + UInt64(valueStart - buffer.startIndex)
                        do {
                            try handle.seek(toOffset: absValueOffset)
                            try handle.write(contentsOf: replacement)
                            patchedAny = true
                            if foundOffset == nil {
                                foundOffset = absKeyOffset
                            }
                        } catch {
                            // Continue scanning
                        }
                    }
                }
            }
            searchStart = newlineIdx + 1
        }
        return foundOffset
    }

    private static func isAllZero(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            for w in words where w != 0 { return false }
            let tailStart = words.count * MemoryLayout<UInt64>.size
            for i in tailStart..<raw.count where raw[i] != 0 { return false }
            return true
        }
    }

    private static func isAllZero(_ bytes: [UInt8], count: Int) -> Bool {
        for i in 0..<count where bytes[i] != 0 { return false }
        return true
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
}

private extension Data {
    func beUInt32(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return (UInt32(self[i]) << 24) | (UInt32(self[i + 1]) << 16)
            | (UInt32(self[i + 2]) << 8) | UInt32(self[i + 3])
    }

    func beUInt64(at offset: Int) -> UInt64 {
        (UInt64(beUInt32(at: offset)) << 32) | UInt64(beUInt32(at: offset + 4))
    }

    func leUInt32(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) | (UInt32(self[i + 1]) << 8)
            | (UInt32(self[i + 2]) << 16) | (UInt32(self[i + 3]) << 24)
    }

    func leUInt64(at offset: Int) -> UInt64 {
        UInt64(leUInt32(at: offset)) | (UInt64(leUInt32(at: offset + 4)) << 32)
    }
}
