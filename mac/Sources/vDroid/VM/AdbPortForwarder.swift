import Foundation
import Network

/// Discovers the VM's vmnet IP address from `/var/db/dhcpd_leases` by MAC address
/// and forwards `127.0.0.1:<localPort>` → `<vmIP>:5555` using Apple `Network.framework`
/// so `adb connect 127.0.0.1:<adbPort>` continues to work identically to QEMU hostfwd.
final class AdbPortForwarder {
    private let queue = DispatchQueue(label: "com.vdroid.adb-forward")
    private var listener: NWListener?
    private var activeConnections: [UUID: (NWConnection, NWConnection)] = [:]
    private var targetIP: String?
    private var targetPort: UInt16 = 5555

    func start(localPort: Int, targetIP: String, targetPort: UInt16 = 5555) throws {
        stop()
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: localPort)) else { return }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)

        let newListener = try NWListener(using: params)
        queue.sync {
            self.targetIP = targetIP
            self.targetPort = targetPort
            self.listener = newListener
        }

        newListener.newConnectionHandler = { [weak self] client in
            self?.handleClient(client)
        }
        newListener.start(queue: queue)
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for (_, pair) in activeConnections {
                pair.0.cancel()
                pair.1.cancel()
            }
            activeConnections.removeAll()
            targetIP = nil
        }
    }

    private func handleClient(_ client: NWConnection) {
        guard let ip = targetIP,
              let port = NWEndpoint.Port(rawValue: targetPort) else {
            client.cancel()
            return
        }
        let remote = NWConnection(host: NWEndpoint.Host(ip), port: port, using: .tcp)
        let id = UUID()
        activeConnections[id] = (client, remote)

        let cleanup: () -> Void = { [weak self] in
            guard let self else { return }
            if let pair = self.activeConnections.removeValue(forKey: id) {
                pair.0.cancel()
                pair.1.cancel()
            }
        }

        client.stateUpdateHandler = { state in
            if case .failed = state { cleanup() }
            if case .cancelled = state { cleanup() }
        }
        remote.stateUpdateHandler = { state in
            if case .failed = state { cleanup() }
            if case .cancelled = state { cleanup() }
        }

        client.start(queue: queue)
        remote.start(queue: queue)

        pump(from: client, to: remote, onEnd: cleanup)
        pump(from: remote, to: client, onEnd: cleanup)
    }

    private func pump(from src: NWConnection, to dst: NWConnection, onEnd: @escaping () -> Void) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                dst.send(content: data, completion: .contentProcessed { sendErr in
                    if sendErr != nil {
                        onEnd()
                        return
                    }
                    if isComplete {
                        onEnd()
                    } else {
                        self?.pump(from: src, to: dst, onEnd: onEnd)
                    }
                })
            } else if isComplete || error != nil {
                onEnd()
            } else {
                self?.pump(from: src, to: dst, onEnd: onEnd)
            }
        }
    }

    /// Looks up the most recent IPv4 address leased to `macAddress` in macOS's
    /// `/var/db/dhcpd_leases` file (used by Apple's `VZNATNetworkDeviceAttachment`).
    static func lookupIPAddress(forMAC macAddress: String) -> String? {
        guard let content = try? String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8) else {
            return nil
        }
        let target = normalizeMAC(macAddress)
        var currentIP: String?
        var currentMAC: String?
        var matchedIP: String?

        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "{" {
                currentIP = nil
                currentMAC = nil
            } else if line == "}" {
                if let ip = currentIP, let mac = currentMAC, mac == target {
                    matchedIP = ip
                }
            } else if line.hasPrefix("ip_address=") {
                currentIP = String(line.dropFirst("ip_address=".count))
            } else if line.hasPrefix("hw_address=") {
                // Format is "1,a2:2b:1:62:57:bc" (hardware type prefix + unpadded hex octets)
                let val = String(line.dropFirst("hw_address=".count))
                let macPart = val.split(separator: ",").last.map(String.init) ?? val
                currentMAC = normalizeMAC(macPart)
            }
        }
        return matchedIP
    }

    private static func normalizeMAC(_ raw: String) -> String {
        raw.lowercased()
            .split(separator: ":")
            .map { part in
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                return trimmed.count == 1 ? "0\(trimmed)" : trimmed
            }
            .joined(separator: ":")
    }
}
