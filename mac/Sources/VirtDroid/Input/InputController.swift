import AppKit
import Foundation

/// Translates AppKit input events into QMP `input-send-event` commands.
/// All QMP traffic is funneled through a private serial queue so a burst of
/// mouse-move events cannot block the main thread; consecutive moves are
/// coalesced to the most recent position.
final class InputController {
    private let client: QmpClient
    private let queue = DispatchQueue(label: "com.virtdroid.input")

    private var pendingMove: (Double, Double)?
    private var moveScheduled = false
    private var modifierState: [String: Bool] = [:]
    private var trackpadTouch: (x: Double, y: Double)?

    init(client: QmpClient) {
        self.client = client
    }

    // MARK: Keyboard

    func keyDown(_ event: NSEvent) {
        guard let qcode = KeycodeMap.qcode(for: event.keyCode) else { return }
        send { try? self.client.sendKey(qcode, down: true) }
    }

    func keyUp(_ event: NSEvent) {
        guard let qcode = KeycodeMap.qcode(for: event.keyCode) else { return }
        send { try? self.client.sendKey(qcode, down: false) }
    }

    func flagsChanged(_ event: NSEvent) {
        guard let qcode = KeycodeMap.qcode(for: event.keyCode) else { return }

        // Caps lock behaves as a momentary press: emit a down/up pair so the
        // guest toggles its state instead of holding the key.
        if event.keyCode == 0x39 {
            send {
                try? self.client.sendKey(qcode, down: true)
                try? self.client.sendKey(qcode, down: false)
            }
            return
        }

        // Modifier flags are side-agnostic, so reconcile all four logical
        // groups from the current flag set. This keeps left/right variants
        // from leaving a key stuck when one side is released first.
        let flags = event.modifierFlags
        reconcile("shift", flags.contains(.shift))
        reconcile("ctrl", flags.contains(.control))
        reconcile("alt", flags.contains(.option))
        reconcile("meta_l", flags.contains(.command))
    }

    private func reconcile(_ qcode: String, _ down: Bool) {
        let current = modifierState[qcode] ?? false
        guard current != down else { return }
        modifierState[qcode] = down
        send { try? self.client.sendKey(qcode, down: down) }
    }

    // MARK: Pointer

    /// `normX`/`normY` are in the 0...1 range with the origin at the top-left.
    func mouseMoved(normX: Double, normY: Double) {
        let x = min(max(normX, 0), 1)
        let y = min(max(normY, 0), 1)
        queue.async {
            self.pendingMove = (x, y)
            guard !self.moveScheduled else { return }
            self.moveScheduled = true
            self.flushMoves()
        }
    }

    func mouseButton(_ button: String, down: Bool) {
        send { try? self.client.mouseButton(button, down: down) }
    }

    func mouseButton(_ button: String, down: Bool, normX: Double, normY: Double) {
        let x = min(max(normX, 0), 1)
        let y = min(max(normY, 0), 1)
        queue.async {
            if let touch = self.trackpadTouch {
                self.trackpadTouch = nil
                try? self.client.mouseAction(normalizedX: touch.x, normalizedY: touch.y,
                                             button: "left", down: false)
            }
            self.pendingMove = nil
            try? self.client.mouseAction(normalizedX: x, normalizedY: y,
                                         button: button, down: down)
        }
    }

    /// Translates MacBook trackpad two-finger scroll/swipe into a native touch drag
    /// (`left` down → move → up) so both vertical scrolling and horizontal swipes work
    /// smoothly with Android's `tablet2multitouch` driver and native fling physics.
    func trackpadScrollBegan(normX: Double, normY: Double) {
        let x = min(max(normX, 0.01), 0.99)
        let y = min(max(normY, 0.01), 0.99)
        queue.async {
            if let existing = self.trackpadTouch {
                try? self.client.mouseAction(normalizedX: existing.x, normalizedY: existing.y,
                                             button: "left", down: false)
            }
            self.pendingMove = nil
            self.trackpadTouch = (x, y)
            try? self.client.mouseAction(normalizedX: x, normalizedY: y,
                                         button: "left", down: true)
        }
    }

    func trackpadScrollChanged(deltaNormX: Double, deltaNormY: Double) {
        guard abs(deltaNormX) > 0.0001 || abs(deltaNormY) > 0.0001 else { return }
        queue.async {
            guard var touch = self.trackpadTouch else { return }
            touch.x = min(max(touch.x + deltaNormX, 0.01), 0.99)
            touch.y = min(max(touch.y + deltaNormY, 0.01), 0.99)
            self.trackpadTouch = touch
            self.pendingMove = (touch.x, touch.y)
            guard !self.moveScheduled else { return }
            self.moveScheduled = true
            self.flushMoves()
        }
    }

    func trackpadScrollEnded() {
        queue.async {
            guard let touch = self.trackpadTouch else { return }
            self.trackpadTouch = nil
            self.pendingMove = nil
            try? self.client.mouseAction(normalizedX: touch.x, normalizedY: touch.y,
                                         button: "left", down: false)
        }
    }

    func scroll(deltaY: Double) {
        guard abs(deltaY) > 0.001 else { return }
        let up = deltaY > 0
        let steps = max(1, min(5, Int(abs(deltaY).rounded())))
        send {
            for _ in 0..<steps {
                try? self.client.wheel(up: up)
            }
        }
    }

    /// Types printable ASCII text (plus newline and tab) into the guest using
    /// QMP key events. Works on any focused Android text field without needing
    /// `spice-vdagent` or ADB. Returns the number of characters queued.
    @discardableResult
    func typeText(_ text: String) -> Int {
        let sequence = text.compactMap { Self.qcodeMapping(for: $0) }
        guard !sequence.isEmpty else { return 0 }
        send {
            for (qcode, needsShift) in sequence {
                if needsShift {
                    try? self.client.sendKey("shift", down: true)
                }
                try? self.client.sendKey(qcode, down: true)
                try? self.client.sendKey(qcode, down: false)
                if needsShift {
                    try? self.client.sendKey("shift", down: false)
                }
                Thread.sleep(forTimeInterval: 0.008)
            }
        }
        return sequence.count
    }

    private static func qcodeMapping(for ch: Character) -> (String, Bool)? {
        switch ch {
        case "a"..."z": return (String(ch), false)
        case "A"..."Z": return (String(ch).lowercased(), true)
        case "0"..."9": return (String(ch), false)
        case " ": return ("spc", false)
        case "\n", "\r": return ("ret", false)
        case "\t": return ("tab", false)
        case "-": return ("minus", false)
        case "_": return ("minus", true)
        case "=": return ("equal", false)
        case "+": return ("equal", true)
        case "[": return ("bracket_left", false)
        case "{": return ("bracket_left", true)
        case "]": return ("bracket_right", false)
        case "}": return ("bracket_right", true)
        case "\\": return ("backslash", false)
        case "|": return ("backslash", true)
        case ";": return ("semicolon", false)
        case ":": return ("semicolon", true)
        case "'": return ("apostrophe", false)
        case "\"": return ("apostrophe", true)
        case "`": return ("grave_accent", false)
        case "~": return ("grave_accent", true)
        case ",": return ("comma", false)
        case "<": return ("comma", true)
        case ".": return ("dot", false)
        case ">": return ("dot", true)
        case "/": return ("slash", false)
        case "?": return ("slash", true)
        case "!": return ("1", true)
        case "@": return ("2", true)
        case "#": return ("3", true)
        case "$": return ("4", true)
        case "%": return ("5", true)
        case "^": return ("6", true)
        case "&": return ("7", true)
        case "*": return ("8", true)
        case "(": return ("9", true)
        case ")": return ("0", true)
        default: return nil
        }
    }

    // MARK: Internal

    private func flushMoves() {
        while let move = pendingMove {
            pendingMove = nil
            try? client.mouseAbsolute(normalizedX: move.0, normalizedY: move.1)
        }
        moveScheduled = false
    }

    private func send(_ block: @escaping () -> Void) {
        queue.async(execute: block)
    }
}
