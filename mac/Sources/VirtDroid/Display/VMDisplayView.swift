import SwiftUI

struct VMDisplayView: NSViewRepresentable {
    let bridge: DisplayBridge
    let input: InputController?
    @ObservedObject var options: DisplayViewOptions

    func makeNSView(context: Context) -> DisplayMTKView {
        DisplayMTKView(bridge: bridge)
    }

    func updateNSView(_ nsView: DisplayMTKView, context: Context) {
        nsView.setBridge(bridge)
        nsView.input = input
        nsView.apply(scaleMode: options.scaleMode, zoom: options.zoom)
    }

    static func dismantleNSView(_ nsView: DisplayMTKView, coordinator: ()) {
        nsView.detach()
    }
}
