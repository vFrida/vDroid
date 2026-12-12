import SwiftUI

struct VMDisplayView: NSViewRepresentable {
    let bridge: DisplayBridge
    let input: InputController?

    func makeNSView(context: Context) -> DisplayMTKView {
        DisplayMTKView(bridge: bridge)
    }

    func updateNSView(_ nsView: DisplayMTKView, context: Context) {
        nsView.input = input
    }

    static func dismantleNSView(_ nsView: DisplayMTKView, coordinator: ()) {
        nsView.detach()
    }
}
