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
