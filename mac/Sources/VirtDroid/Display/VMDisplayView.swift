import AppKit
import SwiftUI

struct VMDisplayView: NSViewRepresentable {
    let image: CGImage?

    func makeNSView(context: Context) -> DisplayNSView {
        DisplayNSView()
    }

    func updateNSView(_ nsView: DisplayNSView, context: Context) {
        nsView.image = image
    }
}

final class DisplayNSView: NSView {
    var image: CGImage? {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        bounds.fill()

        guard let image else { return }
        let imageSize = NSSize(width: image.width, height: image.height)
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let drawSize = NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let origin = NSPoint(
            x: bounds.midX - drawSize.width / 2,
            y: bounds.midY - drawSize.height / 2
        )
        let rect = NSRect(origin: origin, size: drawSize)

        if let context = NSGraphicsContext.current?.cgContext {
            context.interpolationQuality = .none
            context.draw(image, in: rect)
        }
    }
}
