import Darwin
import Foundation

enum QmpError: LocalizedError {
    case socket(String)
    case protocolError(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .socket(let message): return "QMP socket: \(message)"
        case .protocolError(let message): return "QMP protocol: \(message)"
        case .commandFailed(let message): return message
        }
    }
}

final class QmpClient {
    private var fd: Int32 = -1
    private var buffer = Data()
    private let lock = NSLock()

    deinit {
        close()
    }

    func connect(path: String, timeout: TimeInterval = 10) throws {
        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error?
        while Date() < deadline {
            do {
                try open(path: path)
                let greeting = try readLine()
                guard greeting.contains("\"QMP\"") else {
                    throw QmpError.protocolError("unexpected greeting: \(greeting)")
                }
                _ = try execute("qmp_capabilities")
                return
            } catch {
                lastError = error
                close()
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        throw lastError ?? QmpError.socket("timeout connecting to \(path)")
    }

    private func open(path: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw QmpError.socket("socket() failed")
        }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            let destination = raw.bindMemory(to: CChar.self)
            _ = path.utf8CString.withUnsafeBufferPointer { source in
                strncpy(destination.baseAddress!, source.baseAddress!, destination.count - 1)
            }
        }

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            throw QmpError.socket("connect \(path) failed: \(String(cString: strerror(errno)))")
        }
        buffer.removeAll(keepingCapacity: true)
    }

    @discardableResult
    func execute(_ command: String, arguments: [String: Any]? = nil) throws -> Any? {
        lock.lock()
        defer { lock.unlock() }

        var payload: [String: Any] = ["execute": command]
        if let arguments {
            payload["arguments"] = arguments
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        try write(data + Data([0x0A]))

        while true {
            let line = try readLine()
            guard let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                continue
            }
            if object["event"] != nil {
                continue
            }
            if let error = object["error"] as? [String: Any] {
                throw QmpError.commandFailed(error["desc"] as? String ?? "\(error)")
            }
            return object["return"]
        }
    }

    func queryStatus() throws -> String {
        let result = try execute("query-status") as? [String: Any]
        return result?["status"] as? String ?? "unknown"
    }

    func quit() throws {
        _ = try execute("quit")
    }

    func reset() throws {
        _ = try execute("system_reset")
    }

    func powerdown() throws {
        _ = try execute("system_powerdown")
    }

    func sendKey(_ qcode: String, down: Bool) throws {
        let event: [String: Any] = [
            "type": "key",
            "data": [
                "down": down,
                "key": ["type": "qcode", "data": qcode],
            ],
        ]
        _ = try execute("input-send-event", arguments: ["events": [event]])
    }

    func mouseAbsolute(x: Int, y: Int, width: Int, height: Int) throws {
        let absX = max(0, min(0x7FFF, x * 0x7FFF / max(1, width)))
        let absY = max(0, min(0x7FFF, y * 0x7FFF / max(1, height)))
        let events: [[String: Any]] = [
            ["type": "abs", "data": ["axis": "x", "value": absX]],
            ["type": "abs", "data": ["axis": "y", "value": absY]],
        ]
        _ = try execute("input-send-event", arguments: ["events": events])
    }

    /// Absolute pointer move with coordinates already normalized to 0...1.
    func mouseAbsolute(normalizedX: Double, normalizedY: Double) throws {
        let absX = max(0, min(0x7FFF, Int(normalizedX * 32767.0)))
        let absY = max(0, min(0x7FFF, Int(normalizedY * 32767.0)))
        let events: [[String: Any]] = [
            ["type": "abs", "data": ["axis": "x", "value": absX]],
            ["type": "abs", "data": ["axis": "y", "value": absY]],
        ]
        _ = try execute("input-send-event", arguments: ["events": events])
    }

    func mouseButton(_ button: String, down: Bool) throws {
        let event: [String: Any] = [
            "type": "btn",
            "data": ["down": down, "button": button],
        ]
        _ = try execute("input-send-event", arguments: ["events": [event]])
    }

    /// Sends absolute coordinates and a button press/release atomically in one
    /// QMP `input-send-event` batch so the guest receives both in a single HID report.
    func mouseAction(normalizedX: Double, normalizedY: Double,
                     button: String, down: Bool) throws {
        let absX = max(0, min(0x7FFF, Int(normalizedX * 32767.0)))
        let absY = max(0, min(0x7FFF, Int(normalizedY * 32767.0)))
        let events: [[String: Any]] = [
            ["type": "abs", "data": ["axis": "x", "value": absX]],
            ["type": "abs", "data": ["axis": "y", "value": absY]],
            ["type": "btn", "data": ["down": down, "button": button]],
        ]
        _ = try execute("input-send-event", arguments: ["events": events])
    }

    func wheel(up: Bool) throws {
        let button = up ? "wheel-up" : "wheel-down"
        let events: [[String: Any]] = [
            ["type": "btn", "data": ["down": true, "button": button]],
            ["type": "btn", "data": ["down": false, "button": button]],
        ]
        _ = try execute("input-send-event", arguments: ["events": events])
    }

    // MARK: Block nodes & snapshot jobs

    func queryNamedBlockNodes() throws -> [[String: Any]] {
        let result = try execute("query-named-block-nodes")
        return result as? [[String: Any]] ?? []
    }

    func queryJobs() throws -> [[String: Any]] {
        let result = try execute("query-jobs")
        return result as? [[String: Any]] ?? []
    }

    func jobDismiss(id: String) throws {
        _ = try execute("job-dismiss", arguments: ["id": id])
    }

    func snapshotSave(jobId: String, tag: String, vmstateNode: String,
                      devices: [String], timeout: TimeInterval = 180) throws {
        try runJob(
            command: "snapshot-save",
            jobId: jobId,
            arguments: [
                "job-id": jobId,
                "tag": tag,
                "vmstate": vmstateNode,
                "devices": devices,
            ],
            timeout: timeout
        )
    }

    func snapshotLoad(jobId: String, tag: String, vmstateNode: String,
                      devices: [String], timeout: TimeInterval = 180) throws {
        try runJob(
            command: "snapshot-load",
            jobId: jobId,
            arguments: [
                "job-id": jobId,
                "tag": tag,
                "vmstate": vmstateNode,
                "devices": devices,
            ],
            timeout: timeout
        )
    }

    func snapshotDelete(jobId: String, tag: String, devices: [String],
                        timeout: TimeInterval = 180) throws {
        try runJob(
            command: "snapshot-delete",
            jobId: jobId,
            arguments: [
                "job-id": jobId,
                "tag": tag,
                "devices": devices,
            ],
            timeout: timeout
        )
    }

    private func runJob(command: String, jobId: String,
                        arguments: [String: Any], timeout: TimeInterval) throws {
        _ = try execute(command, arguments: arguments)

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let jobs = try queryJobs()
            if let job = jobs.first(where: { ($0["id"] as? String) == jobId }) {
                let status = job["status"] as? String ?? ""
                if status == "concluded" {
                    let errorMessage = job["error"] as? String
                    try? jobDismiss(id: jobId)
                    if let errorMessage, !errorMessage.isEmpty {
                        throw QmpError.commandFailed(errorMessage)
                    }
                    return
                }
            } else {
                // Job already auto-dismissed or gone.
                return
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw QmpError.commandFailed("\(command) timed out after \(Int(timeout))s")
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        buffer.removeAll(keepingCapacity: false)
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written <= 0 {
                    throw QmpError.socket("write failed: \(String(cString: strerror(errno)))")
                }
                offset += written
            }
        }
    }

    private func readLine() throws -> String {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                return String(decoding: line, as: UTF8.self)
            }

            var chunk = [UInt8](repeating: 0, count: 65536)
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count <= 0 {
                throw QmpError.socket("read failed or closed")
            }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }
}
