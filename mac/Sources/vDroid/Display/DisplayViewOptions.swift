import SwiftUI

enum DisplayScaleMode: String, CaseIterable, Identifiable {
    case fit = "Fit to Window"
    case actual = "Actual Size"

    var id: String { rawValue }
}

final class DisplayViewOptions: ObservableObject {
    static let shared = DisplayViewOptions()

    @Published var scaleMode: DisplayScaleMode = .fit
    @Published var zoom: CGFloat = 1

    let minZoom: CGFloat = 0.25
    let maxZoom: CGFloat = 4

    func zoomIn() {
        zoom = min(maxZoom, zoom * 1.25)
    }

    func zoomOut() {
        zoom = max(minZoom, zoom / 1.25)
    }

    func fitToWindow() {
        scaleMode = .fit
        zoom = 1
    }

    func actualSize() {
        scaleMode = .actual
        zoom = 1
    }
}
