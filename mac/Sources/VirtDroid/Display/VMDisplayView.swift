import AppKit
import SwiftUI

struct VMDisplayView: NSViewRepresentable {
    let image: CGImage?
    let input: InputController?

    func makeNSView(context: Context) -> DisplayNSView {
        DisplayNSView()
    }

    func updateNSView(_ nsView: DisplayNSView, context: Context) {
        nsView.image = image
        nsView.input = input
    }
}

final class DisplayNSView: NSView {
    var image: CGImage? {
        didSet { needsDisplay = true }
    }
    var input: InputController?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        window?.makeFirstResponder(self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()

        guard let image, let rect = imageRect() else { return }
        if let context = NSGraphicsContext.current?.cgContext {
            context.interpolationQuality = .none
            context.draw(image, in: rect)
        }
    }

    /// The on-screen rect the guest framebuffer is drawn into, preserving aspect ratio.
    private func imageRect() -> CGRect? {
        guard let image else { return nil }
        let imageSize = NSSize(width: image.width, height: image.height)
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let drawSize = NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = NSPoint(
            x: bounds.midX - drawSize.width / 2,
            y: bounds.midY - drawSize.height / 2
        )
        return CGRect(origin: origin, size: drawSize)
    }

    /// Normalized (0...1, top-left origin) pointer position for the given event.
    private func normalizedPoint(for event: NSEvent) -> (Double, Double)? {
        guard let rect = imageRect(), rect.width > 0, rect.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let nx = (point.x - rect.minX) / rect.width
        // NSView is bottom-left origin; guest framebuffer is top-left origin.
        let ny = 1.0 - (point.y - rect.minY) / rect.height
        return (Double(nx), Double(ny))
    }

    // MARK: Mouse

    override func mouseMoved(with event: NSEvent) {
        guard let input, let p = normalizedPoint(for: event) else { return }
        input.mouseMoved(normX: p.0, normY: p.1)
    }

    override func mouseDragged(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        mouseMoved(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        mouseMoved(with: event)
        input?.mouseButton("left", down: true)
    }

    override func mouseUp(with event: NSEvent) {
        input?.mouseButton("left", down: false)
    }

    override func rightMouseDown(with event: NSEvent) {
        mouseMoved(with: event)
        input?.mouseButton("right", down: true)
    }

    override func rightMouseUp(with event: NSEvent) {
        input?.mouseButton("right", down: false)
    }

    override func otherMouseDown(with event: NSEvent) {
        mouseMoved(with: event)
        input?.mouseButton("middle", down: true)
    }

    override func otherMouseUp(with event: NSEvent) {
        input?.mouseButton("middle", down: false)
    }

    override func scrollWheel(with event: NSEvent) {
        input?.scroll(deltaY: event.scrollingDeltaY)
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        input?.keyDown(event)
    }

    override func keyUp(with event: NSEvent) {
        input?.keyUp(event)
    }

    override func flagsChanged(with event: NSEvent) {
        input?.flagsChanged(event)
    }
}
