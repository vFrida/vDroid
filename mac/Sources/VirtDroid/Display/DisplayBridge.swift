import CDBusDisplay
import CoreGraphics
import Foundation
import ImageIO

/// An immutable view of one guest framebuffer update.
struct DisplayFrame {
    let data: Data
    let width: Int
    let height: Int
    let stride: Int
    /// Dirty region in framebuffer pixels since the previous `takeFrame()`.
    let dirty: CGRect
}

final class DisplayBridge: ObservableObject, Identifiable {
    let id = UUID()
    @Published private(set) var width: Int = 0
    @Published private(set) var height: Int = 0
    @Published private(set) var connected = false

    /// Called on the main thread when a new update is available.
    var onFrameUpdated: (() -> Void)?

    private final class FrameBuffer {
        var data: Data
        let width: Int
        let height: Int
        let stride: Int

        init(width: Int, height: Int, stride: Int) {
            self.width = width
            self.height = height
            self.stride = stride
            self.data = Data(count: stride * height)
        }
    }

    private let lock = NSLock()
    private var buffer: FrameBuffer?
    private var generation: UInt64 = 0
    private var deliveredGeneration: UInt64 = 0
    private var pendingDirty: CGRect?
    private var notifyScheduled = false
    private var handle: OpaquePointer?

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

    func setUIInfo(width: Int, height: Int) throws {
        guard let handle else { return }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let ok = vd_dbus_display_set_ui_info(handle, UInt32(max(0, width)), UInt32(max(0, height)), &errorMessage)
        if ok == 0 {
            let message = errorMessage.map { String(cString: $0) } ?? "SetUIInfo failed"
            if let errorMessage {
                vd_dbus_display_free_error(errorMessage)
            }
            throw NSError(domain: "VirtDroid.Display", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    func stop() {
        if let handle {
            vd_dbus_display_stop(handle)
        }
        handle = nil
        connected = false

        lock.lock()
        buffer = nil
        generation = 0
        deliveredGeneration = 0
        pendingDirty = nil
        lock.unlock()

        publishSize(0, 0)
    }

    /// Latest frame plus the dirty region accumulated since the last call.
    /// Returns nil when no new update has arrived (unless `forceFull` is true).
    func takeFrame(forceFull: Bool = false) -> DisplayFrame? {
        lock.lock()
        defer { lock.unlock() }
        guard let buffer else { return nil }
        guard forceFull || generation != deliveredGeneration else { return nil }

        deliveredGeneration = generation
        let full = CGRect(x: 0, y: 0, width: buffer.width, height: buffer.height)
        let dirty = forceFull ? full : (pendingDirty ?? full)
        pendingDirty = nil
        return DisplayFrame(data: buffer.data, width: buffer.width,
                            height: buffer.height, stride: buffer.stride,
                            dirty: dirty.integral)
    }

    func makeSnapshotImage() -> CGImage? {
        lock.lock()
        guard let buffer else {
            lock.unlock()
            return nil
        }
        let data = buffer.data
        let width = buffer.width
        let height = buffer.height
        let stride = buffer.stride
        lock.unlock()

        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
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

    func saveSnapshot(to url: URL) throws {
        guard let image = makeSnapshotImage() else {
            throw NSError(domain: "VirtDroid.Display", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "还没有收到画面帧"])
        }
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, "public.png" as CFString, 1, nil
        ) else {
            throw NSError(domain: "VirtDroid.Display", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建 PNG 文件"])
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "VirtDroid.Display", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "写入 PNG 失败"])
        }
    }

    // MARK: Frame intake (D-Bus thread)

    private func receiveFrame(data: UnsafePointer<UInt8>, width: UInt32, height: UInt32,
                              stride: UInt32, format: UInt32,
                              dirtyX: Int32, dirtyY: Int32,
                              dirtyWidth: Int32, dirtyHeight: Int32) {
        let frameWidth = Int(width)
        let frameHeight = Int(height)
        let frameStride = Int(stride)
        let bytesPerPixel = 4
        guard frameWidth > 0, frameHeight > 0,
              frameStride >= frameWidth * bytesPerPixel else { return }

        let x0 = max(0, min(frameWidth, Int(dirtyX)))
        let y0 = max(0, min(frameHeight, Int(dirtyY)))
        let x1 = max(x0, min(frameWidth, Int(dirtyX) + Int(dirtyWidth)))
        let y1 = max(y0, min(frameHeight, Int(dirtyY) + Int(dirtyHeight)))
        guard x1 > x0, y1 > y0 else { return }

        let dirty = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        let fullFrame = x0 == 0 && y0 == 0 && x1 == frameWidth && y1 == frameHeight
        var sizeChanged = false

        lock.lock()
        if buffer == nil || buffer!.width != frameWidth
            || buffer!.height != frameHeight || buffer!.stride != frameStride {
            buffer = FrameBuffer(width: frameWidth, height: frameHeight, stride: frameStride)
            sizeChanged = true
        }
        let target = buffer!
        target.data.withUnsafeMutableBytes { raw in
            guard let destination = raw.baseAddress else { return }
            if sizeChanged || fullFrame {
                for row in 0..<frameHeight {
                    memcpy(destination + row * frameStride,
                           data + row * frameStride,
                           frameWidth * bytesPerPixel)
                }
            } else {
                let rowBytes = dirty.width > 0 ? Int(dirty.width) * bytesPerPixel : 0
                for row in y0..<y1 {
                    memcpy(destination + row * frameStride + x0 * bytesPerPixel,
                           data + row * frameStride + x0 * bytesPerPixel,
                           rowBytes)
                }
            }
        }
        generation &+= 1
        pendingDirty = pendingDirty.map { $0.union(dirty) } ?? dirty
        lock.unlock()

        if sizeChanged {
            publishSize(frameWidth, frameHeight)
        }
        scheduleFrameNotification()
    }

    private func scheduleFrameNotification() {
        lock.lock()
        if notifyScheduled {
            lock.unlock()
            return
        }
        notifyScheduled = true
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.notifyScheduled = false
            self.lock.unlock()
            self.onFrameUpdated?()
        }
    }

    private func publishSize(_ width: Int, _ height: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.width != width { self.width = width }
            if self.height != height { self.height = height }
        }
    }
}
