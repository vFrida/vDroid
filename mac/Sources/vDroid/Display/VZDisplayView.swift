import AppKit
import SwiftUI
import Virtualization

/// Native `VZVirtualMachineView` host supporting keyboard focus, trackpad/wheel
/// touch-drag scrolling, pinch-to-zoom, PNG screenshot capture, and clipboard paste.
final class VZDisplayHostController: ObservableObject {
    weak var vmView: VZVirtualMachineView?

    func focusDisplay() {
        DispatchQueue.main.async { [weak self] in
            guard let view = self?.vmView, let window = view.window else { return }
            window.makeFirstResponder(view)
        }
    }

    func saveScreenshot(to url: URL) throws {
        guard let view = vmView else {
            throw NSError(domain: "vDroid.Display", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Display view is not active."])
        }
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw NSError(domain: "vDroid.Display", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Unable to capture display frame."])
        }
        view.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "vDroid.Display", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG screenshot."])
        }
        try png.write(to: url, options: .atomic)
    }

    /// Sends ASCII text as synthetic keyboard events to `VZVirtualMachineView`.
    @discardableResult
    func typeText(_ text: String) -> Int {
        guard let view = vmView, let window = view.window else { return 0 }
        window.makeFirstResponder(view)

        var sent = 0
        var shiftDown = false
        let shiftKeyCode: UInt16 = 0x38

        func setShift(_ pressed: Bool) {
            guard pressed != shiftDown else { return }
            shiftDown = pressed
            if let ev = NSEvent.keyEvent(
                with: .flagsChanged,
                location: .zero,
                modifierFlags: pressed ? [.shift] : [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: shiftKeyCode
            ) {
                view.flagsChanged(with: ev)
            }
        }

        for scalar in text.unicodeScalars {
            guard scalar.isASCII else { continue }
            let ch = Character(scalar)
            guard let (keyCode, shifted) = Self.macKeyCode(for: ch) else { continue }
            setShift(shifted)

            let str = String(ch)
            let flags: NSEvent.ModifierFlags = shifted ? [.shift] : []

            if let down = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: str,
                charactersIgnoringModifiers: str.lowercased(),
                isARepeat: false,
                keyCode: keyCode
            ) {
                view.keyDown(with: down)
            }
            if let up = NSEvent.keyEvent(
                with: .keyUp,
                location: .zero,
                modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: str,
                charactersIgnoringModifiers: str.lowercased(),
                isARepeat: false,
                keyCode: keyCode
            ) {
                view.keyUp(with: up)
            }
            sent += 1
        }
        setShift(false)
        return sent
    }

    private static func macKeyCode(for ch: Character) -> (UInt16, Bool)? {
        switch ch {
        case "a": return (0x00, false); case "A": return (0x00, true)
        case "s": return (0x01, false); case "S": return (0x01, true)
        case "d": return (0x02, false); case "D": return (0x02, true)
        case "f": return (0x03, false); case "F": return (0x03, true)
        case "h": return (0x04, false); case "H": return (0x04, true)
        case "g": return (0x05, false); case "G": return (0x05, true)
        case "z": return (0x06, false); case "Z": return (0x06, true)
        case "x": return (0x07, false); case "X": return (0x07, true)
        case "c": return (0x08, false); case "C": return (0x08, true)
        case "v": return (0x09, false); case "V": return (0x09, true)
        case "b": return (0x0B, false); case "B": return (0x0B, true)
        case "q": return (0x0C, false); case "Q": return (0x0C, true)
        case "w": return (0x0D, false); case "W": return (0x0D, true)
        case "e": return (0x0E, false); case "E": return (0x0E, true)
        case "r": return (0x0F, false); case "R": return (0x0F, true)
        case "y": return (0x10, false); case "Y": return (0x10, true)
        case "t": return (0x11, false); case "T": return (0x11, true)
        case "1": return (0x12, false); case "!": return (0x12, true)
        case "2": return (0x13, false); case "@": return (0x13, true)
        case "3": return (0x14, false); case "#": return (0x14, true)
        case "4": return (0x15, false); case "$": return (0x15, true)
        case "6": return (0x16, false); case "^": return (0x16, true)
        case "5": return (0x17, false); case "%": return (0x17, true)
        case "=": return (0x18, false); case "+": return (0x18, true)
        case "9": return (0x19, false); case "(": return (0x19, true)
        case "7": return (0x1A, false); case "&": return (0x1A, true)
        case "-": return (0x1B, false); case "_": return (0x1B, true)
        case "8": return (0x1C, false); case "*": return (0x1C, true)
        case "0": return (0x1D, false); case ")": return (0x1D, true)
        case "]": return (0x1E, false); case "}": return (0x1E, true)
        case "o": return (0x1F, false); case "O": return (0x1F, true)
        case "u": return (0x20, false); case "U": return (0x20, true)
        case "[": return (0x21, false); case "{": return (0x21, true)
        case "i": return (0x22, false); case "I": return (0x22, true)
        case "p": return (0x23, false); case "P": return (0x23, true)
        case "\n", "\r": return (0x24, false)
        case "l": return (0x25, false); case "L": return (0x25, true)
        case "j": return (0x26, false); case "J": return (0x26, true)
        case "'": return (0x27, false); case "\"": return (0x27, true)
        case "k": return (0x28, false); case "K": return (0x28, true)
        case ";": return (0x29, false); case ":": return (0x29, true)
        case "\\": return (0x2A, false); case "|": return (0x2A, true)
        case ",": return (0x2B, false); case "<": return (0x2B, true)
        case "/": return (0x2C, false); case "?": return (0x2C, true)
        case "n": return (0x2D, false); case "N": return (0x2D, true)
        case "m": return (0x2E, false); case "M": return (0x2E, true)
        case ".": return (0x2F, false); case ">": return (0x2F, true)
        case "\t": return (0x30, false)
        case " ": return (0x31, false)
        case "`": return (0x32, false); case "~": return (0x32, true)
        default: return nil
        }
    }
}

struct VZDisplayView: NSViewRepresentable {
    let virtualMachine: VZVirtualMachine?
    let hostController: VZDisplayHostController
    @ObservedObject var options: DisplayViewOptions

    func makeNSView(context: Context) -> VZVirtualMachineView {
        let view = ZoomableVZView()
        view.capturesSystemKeys = false
        view.automaticallyReconfiguresDisplay = false
        view.virtualMachine = virtualMachine
        hostController.vmView = view
        return view
    }

    func updateNSView(_ nsView: VZVirtualMachineView, context: Context) {
        let vmChanged = nsView.virtualMachine !== virtualMachine
        if vmChanged {
            nsView.virtualMachine = virtualMachine
        }
        hostController.vmView = nsView
        if vmChanged, virtualMachine != nil {
            DispatchQueue.main.async {
                nsView.window?.makeFirstResponder(nsView)
            }
        }
    }
}

private final class ZoomableVZView: VZVirtualMachineView {
    private var isTrackpadScrolling = false
    private var trackpadTouchWindowPoint: CGPoint = .zero

    private var isWheelScrolling = false
    private var wheelTouchWindowPoint: CGPoint = .zero
    private var wheelEndTimer: Timer?

    private var syntheticEventNumber = 10_000

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if virtualMachine != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.virtualMachine != nil else { return }
                self.window?.makeFirstResponder(self)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        cancelSyntheticScrollDrag()
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        cancelSyntheticScrollDrag()
        window?.makeFirstResponder(self)
        super.rightMouseDown(with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        cancelSyntheticScrollDrag()
        window?.makeFirstResponder(self)
        super.otherMouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        guard virtualMachine != nil, window != nil else {
            super.scrollWheel(with: event)
            return
        }

        if event.hasPreciseScrollingDeltas {
            handleTrackpadScroll(event)
        } else {
            handleMouseWheelScroll(event)
        }
    }

    override func magnify(with event: NSEvent) {
        let options = DisplayViewOptions.shared
        let factor = 1 + event.magnification
        options.zoom = min(options.maxZoom, max(options.minZoom, options.zoom * factor))
    }

    // MARK: Trackpad & Wheel Touch-Drag Translation

    /// Translates macOS two-finger trackpad scroll into smooth Android touchscreen
    /// drag gestures so vertical lists, notification shade, and horizontal home-screen
    /// swipes work with native Android fling physics.
    private func handleTrackpadScroll(_ event: NSEvent) {
        // Ignore macOS momentum phase — Android generates native fling inertia on touch release.
        if !event.momentumPhase.isEmpty { return }
        if event.phase == .mayBegin { return }

        if event.phase == .ended || event.phase == .cancelled {
            if isTrackpadScrolling {
                sendSyntheticMouse(.leftMouseUp, at: trackpadTouchWindowPoint, timestamp: event.timestamp)
                isTrackpadScrolling = false
            }
            return
        }

        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY

        if !isTrackpadScrolling {
            guard event.phase == .began || abs(dx) > 0.1 || abs(dy) > 0.1 else { return }
            cancelMouseWheelDrag()
            window?.makeFirstResponder(self)
            isTrackpadScrolling = true
            trackpadTouchWindowPoint = clampedWindowPoint(event.locationInWindow)
            sendSyntheticMouse(.leftMouseDown, at: trackpadTouchWindowPoint, timestamp: event.timestamp)
        }

        guard abs(dx) > 0.05 || abs(dy) > 0.05 else { return }

        // AppKit window Y grows upward while scrollingDeltaY < 0 means swipe content up
        // (natural scrolling). Moving finger up in window coords is +Y = -scrollingDeltaY.
        let proposed = CGPoint(
            x: trackpadTouchWindowPoint.x + dx,
            y: trackpadTouchWindowPoint.y - dy
        )
        let clamped = clampedWindowPoint(proposed)

        // If a long continuous swipe hits the edge of the view, cleanly lift and re-anchor
        // near the center so scrolling never stalls at the boundary.
        if abs(proposed.x - clamped.x) > 4 || abs(proposed.y - clamped.y) > 4 {
            sendSyntheticMouse(.leftMouseUp, at: trackpadTouchWindowPoint, timestamp: event.timestamp)
            let centerWindow = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil)
            trackpadTouchWindowPoint = clampedWindowPoint(centerWindow)
            sendSyntheticMouse(.leftMouseDown, at: trackpadTouchWindowPoint, timestamp: event.timestamp)
            let stepped = clampedWindowPoint(CGPoint(
                x: trackpadTouchWindowPoint.x + dx,
                y: trackpadTouchWindowPoint.y - dy
            ))
            trackpadTouchWindowPoint = stepped
            sendSyntheticMouse(.leftMouseDragged, at: stepped, timestamp: event.timestamp)
        } else {
            trackpadTouchWindowPoint = clamped
            sendSyntheticMouse(.leftMouseDragged, at: clamped, timestamp: event.timestamp)
        }
    }

    /// Translates discrete mouse wheel ticks into smooth short Android touch drags.
    private func handleMouseWheelScroll(_ event: NSEvent) {
        let dx = event.scrollingDeltaX * 28.0
        let dy = event.scrollingDeltaY * 28.0
        guard abs(dx) > 0.1 || abs(dy) > 0.1 else { return }

        if isTrackpadScrolling {
            sendSyntheticMouse(.leftMouseUp, at: trackpadTouchWindowPoint, timestamp: event.timestamp)
            isTrackpadScrolling = false
        }

        if !isWheelScrolling {
            window?.makeFirstResponder(self)
            isWheelScrolling = true
            wheelTouchWindowPoint = clampedWindowPoint(event.locationInWindow)
            sendSyntheticMouse(.leftMouseDown, at: wheelTouchWindowPoint, timestamp: event.timestamp)
        }

        let proposed = CGPoint(
            x: wheelTouchWindowPoint.x + dx,
            y: wheelTouchWindowPoint.y - dy
        )
        wheelTouchWindowPoint = clampedWindowPoint(proposed)
        sendSyntheticMouse(.leftMouseDragged, at: wheelTouchWindowPoint, timestamp: event.timestamp)

        wheelEndTimer?.invalidate()
        wheelEndTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
            self?.cancelMouseWheelDrag()
        }
    }

    private func cancelSyntheticScrollDrag() {
        if isTrackpadScrolling {
            sendSyntheticMouse(
                .leftMouseUp,
                at: trackpadTouchWindowPoint,
                timestamp: ProcessInfo.processInfo.systemUptime
            )
            isTrackpadScrolling = false
        }
        cancelMouseWheelDrag()
    }

    private func cancelMouseWheelDrag() {
        wheelEndTimer?.invalidate()
        wheelEndTimer = nil
        if isWheelScrolling {
            sendSyntheticMouse(
                .leftMouseUp,
                at: wheelTouchWindowPoint,
                timestamp: ProcessInfo.processInfo.systemUptime
            )
            isWheelScrolling = false
        }
    }

    private func clampedWindowPoint(_ windowPoint: CGPoint) -> CGPoint {
        let local = convert(windowPoint, from: nil)
        let margin: CGFloat = 12
        let minX = min(margin, bounds.width / 2)
        let maxX = max(minX, bounds.width - margin)
        let minY = min(margin, bounds.height / 2)
        let maxY = max(minY, bounds.height - margin)
        let clampedLocal = CGPoint(
            x: min(maxX, max(minX, local.x)),
            y: min(maxY, max(minY, local.y))
        )
        return convert(clampedLocal, to: nil)
    }

    private func sendSyntheticMouse(
        _ type: NSEvent.EventType,
        at windowPoint: CGPoint,
        timestamp: TimeInterval
    ) {
        guard let window else { return }
        if type == .leftMouseDown {
            syntheticEventNumber += 1
        }
        let pressure: Float = (type == .leftMouseUp) ? 0.0 : 1.0
        guard let synthetic = NSEvent.mouseEvent(
            with: type,
            location: windowPoint,
            modifierFlags: [],
            timestamp: timestamp,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: syntheticEventNumber,
            clickCount: 1,
            pressure: pressure
        ) else { return }

        switch type {
        case .leftMouseDown:
            super.mouseDown(with: synthetic)
        case .leftMouseDragged:
            super.mouseDragged(with: synthetic)
        case .leftMouseUp:
            super.mouseUp(with: synthetic)
        default:
            break
        }
    }
}
