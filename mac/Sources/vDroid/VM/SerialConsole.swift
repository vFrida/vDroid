import Foundation

/// Bidirectional serial console attached to `VZVirtioConsoleDeviceSerialPortConfiguration`
/// via in-process macOS Pipes. Output is sanitized and published at 10 Hz so chatty boot
/// logs never starve SwiftUI.
final class SerialConsole: ObservableObject {
    @Published private(set) var text = ""
    @Published private(set) var connected = false

    /// Called on the main thread once per session when the first bytes arrive.
    var onFirstData: (() -> Void)?

    private let lock = NSLock()
    private var readHandle: FileHandle?
    private var writeHandle: FileHandle?
    private var logHandle: FileHandle?
    private var pendingText = ""
    private var publishScheduled = false
    private var announcedFirstData = false

    private let maxCharacters = 120_000
    private let publishInterval: TimeInterval = 0.1

    /// Creates a pair of pipes for `VZFileHandleSerialPortAttachment` and begins reading
    /// guest output immediately. Returns `(guestReadHandle, guestWriteHandle)` to pass to VZ.
    func attach(logFileURL: URL?) -> (guestRead: FileHandle, guestWrite: FileHandle) {
        stop()

        let hostToGuest = Pipe()
        let guestToHost = Pipe()

        var fileLog: FileHandle?
        if let logFileURL {
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
            fileLog = try? FileHandle(forWritingTo: logFileURL)
        }

        lock.lock()
        readHandle = guestToHost.fileHandleForReading
        writeHandle = hostToGuest.fileHandleForWriting
        logHandle = fileLog
        pendingText = ""
        announcedFirstData = false
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.text = ""
            self?.connected = true
        }

        guestToHost.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.append(data)
        }

        return (hostToGuest.fileHandleForReading, guestToHost.fileHandleForWriting)
    }

    func stop() {
        lock.lock()
        let currentRead = readHandle
        let currentWrite = writeHandle
        let currentLog = logHandle
        readHandle = nil
        writeHandle = nil
        logHandle = nil
        pendingText = ""
        publishScheduled = false
        lock.unlock()

        currentRead?.readabilityHandler = nil
        try? currentRead?.close()
        try? currentWrite?.close()
        try? currentLog?.close()

        DispatchQueue.main.async { [weak self] in
            self?.connected = false
        }
    }

    func send(_ command: String) {
        let payload = Data((command + "\n").utf8)
        lock.lock()
        let handle = writeHandle
        lock.unlock()
        guard let handle, !payload.isEmpty else { return }
        try? handle.write(contentsOf: payload)
    }

    func clear() {
        text = ""
    }

    // MARK: Output

    private func append(_ data: Data) {
        lock.lock()
        logHandle?.write(data)
        lock.unlock()

        let chunk = Self.sanitize(data)
        guard !chunk.isEmpty else { return }

        lock.lock()
        let shouldAnnounce = !announcedFirstData
        if shouldAnnounce {
            announcedFirstData = true
        }
        pendingText += chunk
        if pendingText.count > maxCharacters {
            pendingText = String(pendingText.suffix(maxCharacters))
        }
        if publishScheduled {
            lock.unlock()
            if shouldAnnounce {
                DispatchQueue.main.async { [weak self] in
                    self?.onFirstData?()
                }
            }
            return
        }
        publishScheduled = true
        lock.unlock()

        if shouldAnnounce {
            DispatchQueue.main.async { [weak self] in
                self?.onFirstData?()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + publishInterval) { [weak self] in
            self?.publish()
        }
    }

    private func publish() {
        lock.lock()
        let chunk = pendingText
        pendingText = ""
        publishScheduled = false
        lock.unlock()

        guard !chunk.isEmpty else { return }
        text += chunk
        if text.count > maxCharacters {
            text = String(text.suffix(maxCharacters))
        }
    }

    private static func sanitize(_ data: Data) -> String {
        let raw = String(decoding: data, as: UTF8.self)
        var text = raw
        if let regex = ansiRegex {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..<text.endIndex, in: text),
                withTemplate: ""
            )
        }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        text = text.replacingOccurrences(of: "\r", with: "")
        if let regex = controlRegex {
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..<text.endIndex, in: text),
                withTemplate: ""
            )
        }
        return text
    }

    private static let ansiRegex = try? NSRegularExpression(
        pattern: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]|\u{001B}\\].*?\u{0007}|\u{001B}.",
        options: [.dotMatchesLineSeparators]
    )

    private static let controlRegex = try? NSRegularExpression(
        pattern: "[\u{0000}-\u{0008}\u{000B}\u{000C}\u{000E}-\u{001F}\u{007F}]"
    )
}
