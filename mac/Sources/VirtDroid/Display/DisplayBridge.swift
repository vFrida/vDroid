import CDBusDisplay
import CoreGraphics
import QuartzCore
import Foundation

final class DisplayBridge: ObservableObject {
    @Published private(set) var image: CGImage?
    @Published private(set) var width: Int = 0
    @Published private(set) var height: Int = 0
    @Published private(set) var connected = false

    private var handle: OpaquePointer?
    private var lastFrameTime: CFTimeInterval = 0

    func start(busAddress: String, consolePath: String) throws {
        stop()

        var errorMessage: UnsafeMutablePointer<CChar>?
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: VDFrameCallback = { userData, data, width, height, stride, format, x, y, w, h in
            guard let userData, let data else { return }
            let bridge = Unmanaged<DisplayBridge>.fromOpaque(userData).takeUnretainedValue()
            bridge.receiveFrame(data: data, width: width, height: height,
                                stride: stride, format: format,
                                dirtyX: x, dirtyY: y, dirtyWidth: w, dirtyHeight: h)
        }

        let display = busAddress.withCString { bus in
            consolePath.withCString { console in
                vd_dbus_display_start(bus, console, callback, context, &errorMessage)
            }
        }

        guard let display else {
            let message = errorMessage.map { String(cString: $0) } ?? "failed to start D-Bus display"
            if let errorMessage {
                vd_dbus_display_free_error(errorMessage)
            }
            throw NSError(domain: "VirtDroid.Display", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }

        handle = display
        connected = true
    }

    func stop() {
        if let handle {
            vd_dbus_display_stop(handle)
        }
        handle = nil
        connected = false
    }

    private func receiveFrame(data: UnsafePointer<UInt8>, width: UInt32, height: UInt32,
                              stride: UInt32, format: UInt32,
                              dirtyX: Int32, dirtyY: Int32,
                              dirtyWidth: Int32, dirtyHeight: Int32) {
        let now = CACurrentMediaTime()
        guard now - lastFrameTime >= 1.0 / 30.0 else { return }
        lastFrameTime = now

        let length = Int(stride) * Int(height)
        let buffer = Data(bytes: data, count: length)
        let imageWidth = Int(width)
        let imageHeight = Int(height)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let image = Self.makeImage(buffer: buffer, width: imageWidth,
                                          height: imageHeight, stride: Int(stride)) {
                self.image = image
                self.width = imageWidth
                self.height = imageHeight
            }
        }
    }

    private static func makeImage(buffer: Data, width: Int, height: Int, stride: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: buffer as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
