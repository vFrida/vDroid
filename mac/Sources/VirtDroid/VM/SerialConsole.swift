import Darwin
import Foundation

/// Bidirectional connection to the guest's PL011 serial port, exposed by
/// QEMU as a Unix socket chardev. Output is buffered and published at 10 Hz
/// so a chatty boot console cannot starve the UI.
final class SerialConsole: ObservableObject {
    @Published private(set) var text = ""
    @Published private(set) var connected = false

    /// Called on the main thread once per session when the first bytes arrive.
    var onFirstData: (() -> Void)?

    private final class Session {
        var running = true
        var fd: Int32 = -1
    }

    private let lock = NSLock()
    private var session: Session?
    private var pendingText = ""
    private var publishScheduled = false
    private var announcedFirstData = false

    private let maxCharacters = 120_000
    private let publishInterval: TimeInterval = 0.1

    func start(socketPath: String) {
        stop()

        text = ""
        lock.lock()
        announcedFirstData = false
        lock.unlock()
        let newSession = Session()
        lock.lock()
        session = newSession
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.run(session: newSession, socketPath: socketPath)
        }
        thread.name = "VirtDroid serial"
        thread.start()
    }

    func stop() {
        lock.lock()
        let current = session
        session = nil
        let fd = current?.fd ?? -1
        current?.fd = -1
        current?.running = false
        lock.unlock()

        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isIdle = self.session == nil
            self.lock.unlock()
            if isIdle {
                self.connected = false
            }
        }
    }

    func send(_ command: String) {
        let payload = Data((command + "\n").utf8)
        lock.lock()
        let fd = session?.fd ?? -1
        lock.unlock()
        guard fd >= 0, !payload.isEmpty else { return }

        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
    }

    func clear() {
        text = ""
    }

    // MARK: Connection loop

    private func run(session: Session, socketPath: String) {
        while session.running {
            guard let fd = connect(path: socketPath) else {
                Thread.sleep(forTimeInterval: 0.3)
                continue
            }

            lock.lock()
            if session.running {
                session.fd = fd
            }
            let active = session.running
            lock.unlock()

            guard active else {
                close(fd)
                return
            }
            setConnected(true, for: session)

            readLoop(session: session, fd: fd)

            lock.lock()
            let ownsFD = session.fd == fd
            if ownsFD {
                session.fd = -1
            }
            lock.unlock()

            if ownsFD {
                shutdown(fd, SHUT_RDWR)
                close(fd)
            }
            setConnected(false, for: session)

            if session.running {
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    private func connect(path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let destination = raw.bindMemory(to: CChar.self)
            _ = path.withCString { source in
                strncpy(destination.baseAddress!, source, destination.count - 1)
            }
        }

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    private func readLoop(session: Session, fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 8192)
        while session.running {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count <= 0 { return }
            append(Data(chunk[0..<count]))
        }
    }

    private func setConnected(_ connected: Bool, for session: Session) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isCurrent = self.session === session
            self.lock.unlock()
            if isCurrent {
                self.connected = connected
            }
        }
    }

    // MARK: Output

    private func append(_ data: Data) {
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
