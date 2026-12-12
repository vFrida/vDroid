import AppKit
import CDBusDisplay
import Foundation

/// Synchronizes macOS `NSPasteboard` with QEMU's `org.qemu.Display1.Clipboard`
/// (for guests running `spice-vdagent`) and also provides direct host-to-guest
/// paste via QMP keyboard typing so Android text fields work out of the box.
@MainActor
final class ClipboardBridge: ObservableObject {
    @Published private(set) var connected = false

    var onLog: ((String) -> Void)?

    private var handle: OpaquePointer?
    private var pollTimer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount

    func start(busAddress: String) throws {
        stop()

        var errorMessage: UnsafeMutablePointer<CChar>?
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: VDClipboardGuestTextCallback = { userData, utf8, length in
            guard let userData, let utf8, length > 0 else { return }
            let data = Data(bytes: utf8, count: Int(length))
            guard let text = String(data: data, encoding: .utf8) else { return }
            let bridge = Unmanaged<ClipboardBridge>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                bridge.applyGuestText(text)
            }
        }

        let cb = busAddress.withCString { bus in
            vd_dbus_clipboard_start(bus, callback, context, &errorMessage)
        }
        guard let cb else {
            let message = errorMessage.map { String(cString: $0) } ?? "failed to start D-Bus clipboard"
            if let errorMessage {
                vd_dbus_display_free_error(errorMessage)
            }
            throw NSError(domain: "VirtDroid.Clipboard", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }

        handle = cb
        connected = true
        lastChangeCount = NSPasteboard.general.changeCount
        pushHostPasteboard()

        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkHostPasteboard()
            }
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let handle {
            vd_dbus_clipboard_stop(handle)
        }
        handle = nil
        connected = false
    }

    /// Pastes the current macOS clipboard text directly into the focused Android
    /// input field using QMP key typing (works even without `spice-vdagent`).
    func pasteHostClipboard(into input: InputController?) {
        guard let input else { return }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            onLog?("clipboard paste skipped: macOS clipboard is empty")
            return
        }
        let typed = input.typeText(text)
        if typed == 0 {
            onLog?("clipboard paste: no printable ASCII characters to type")
        } else if typed < text.count {
            onLog?("pasted \(typed)/\(text.count) ASCII characters from clipboard")
        } else {
            onLog?("pasted \(typed) characters from clipboard")
        }
    }

    private func checkHostPasteboard() {
        let current = NSPasteboard.general.changeCount
        guard current != lastChangeCount else { return }
        lastChangeCount = current
        pushHostPasteboard()
    }

    private func pushHostPasteboard() {
        guard let handle else { return }
        if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
            let data = Data(text.utf8)
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                vd_dbus_clipboard_set_host_text(handle, base, UInt32(data.count))
            }
        } else {
            vd_dbus_clipboard_set_host_text(handle, nil, 0)
        }
    }

    private func applyGuestText(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastChangeCount = pb.changeCount
        onLog?("clipboard updated from guest (\(text.count) chars)")
    }
}
