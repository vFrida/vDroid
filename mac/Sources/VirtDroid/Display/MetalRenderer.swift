import AppKit
import MetalKit

/// Metal-backed guest display. Uploads only the dirty region supplied by
/// `DisplayBridge` into a shared texture and presents it aspect-fit.
final class DisplayMTKView: MTKView, MTKViewDelegate {
    private var bridge: DisplayBridge
    var input: InputController?

    private var commandQueue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var sampler: MTLSamplerState?
    private var texture: MTLTexture?
    private var scaleMode: DisplayScaleMode = .fit
    private var zoom: CGFloat = 1
    private var activeButtons: Set<String> = []
    private var isTrackpadScrolling = false

    init(bridge: DisplayBridge) {
        self.bridge = bridge
        super.init(frame: .zero, device: MTLCreateSystemDefaultDevice())

        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = true
        delegate = self
        wantsLayer = true

        setUpMetal()
        bridge.onFrameUpdated = { [weak self] in
            self?.needsDisplay = true
        }
        needsDisplay = true
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func detach() {
        bridge.onFrameUpdated = nil
    }

    func setBridge(_ newBridge: DisplayBridge) {
        guard newBridge !== bridge else { return }
        bridge.onFrameUpdated = nil
        bridge = newBridge
        texture = nil
        bridge.onFrameUpdated = { [weak self] in
            self?.needsDisplay = true
        }
        needsDisplay = true
    }

    func apply(scaleMode: DisplayScaleMode, zoom: CGFloat) {
        guard self.scaleMode != scaleMode || self.zoom != zoom else { return }
        self.scaleMode = scaleMode
        self.zoom = zoom
        needsDisplay = true
    }

    private func setUpMetal() {
        guard let device else { return }
        commandQueue = device.makeCommandQueue()

        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "vd_vertex")
            descriptor.fragmentFunction = library.makeFunction(name: "vd_fragment")
            descriptor.colorAttachments[0].pixelFormat = colorPixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            NSLog("VirtDroid: Metal pipeline setup failed: %@", error.localizedDescription)
            return
        }

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        sampler = device.makeSamplerState(descriptor: samplerDescriptor)
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        needsDisplay = true
    }

    func draw(in view: MTKView) {
        guard let commandQueue,
              let drawable = currentDrawable,
              let pass = currentRenderPassDescriptor else { return }

        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        if let update = bridge.takeFrame(forceFull: texture == nil) {
            upload(update)
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }

        if let pipeline, let texture, let sampler {
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)

            let target = drawableSize
            if target.width > 0, target.height > 0,
               bounds.width > 0, bounds.height > 0 {
                let backing = target.width / bounds.width
                let scale = pointScale(imageWidth: CGFloat(texture.width),
                                       imageHeight: CGFloat(texture.height)) * backing
                let drawWidth = CGFloat(texture.width) * scale
                let drawHeight = CGFloat(texture.height) * scale
                if drawWidth > 0, drawHeight > 0 {
                    encoder.setViewport(MTLViewport(
                        originX: Double((target.width - drawWidth) / 2),
                        originY: Double((target.height - drawHeight) / 2),
                        width: Double(drawWidth),
                        height: Double(drawHeight),
                        znear: 0,
                        zfar: 1
                    ))
                    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                }
            }
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func upload(_ frame: DisplayFrame) {
        guard let device else { return }

        if texture == nil || texture!.width != frame.width || texture!.height != frame.height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: frame.width,
                height: frame.height,
                mipmapped: false
            )
            descriptor.usage = .shaderRead
            descriptor.storageMode = .shared
            texture = device.makeTexture(descriptor: descriptor)
            texture?.label = "VirtDroid scanout"
        }
        guard let texture else { return }

        let bounds = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
        let dirty = frame.dirty.integral.intersection(bounds)
        guard !dirty.isNull, dirty.width >= 1, dirty.height >= 1 else { return }

        let x = Int(dirty.minX)
        let y = Int(dirty.minY)
        let width = Int(dirty.width)
        let height = Int(dirty.height)

        frame.data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            if x == 0, y == 0, width == frame.width, height == frame.height {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, frame.width, frame.height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: frame.stride
                )
            } else {
                let source = base.advanced(by: y * frame.stride + x * 4)
                texture.replace(
                    region: MTLRegionMake2D(x, y, width, height),
                    mipmapLevel: 0,
                    withBytes: source,
                    bytesPerRow: frame.stride
                )
            }
        }
    }

    private func pointScale(imageWidth: CGFloat, imageHeight: CGFloat) -> CGFloat {
        guard imageWidth > 0, imageHeight > 0,
              bounds.width > 0, bounds.height > 0 else { return 1 }
        let base: CGFloat
        switch scaleMode {
        case .fit:
            base = min(bounds.width / imageWidth, bounds.height / imageHeight)
        case .actual:
            base = 1
        }
        return max(0.01, base * zoom)
    }

    private static let shaderSource = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut vd_vertex(uint vertexID [[vertex_id]]) {
        const float2 positions[4] = {
            float2(-1.0, 1.0), float2(1.0, 1.0),
            float2(-1.0, -1.0), float2(1.0, -1.0)
        };
        const float2 uvs[4] = {
            float2(0.0, 0.0), float2(1.0, 0.0),
            float2(0.0, 1.0), float2(1.0, 1.0)
        };
        VertexOut out;
        out.position = float4(positions[vertexID], 0.0, 1.0);
        out.uv = uvs[vertexID];
        return out;
    }

    fragment float4 vd_fragment(VertexOut in [[stage_in]],
                                texture2d<float> scanout [[texture(0)]],
                                sampler linearSampler [[sampler(0)]]) {
        float4 color = scanout.sample(linearSampler, in.uv);
        return float4(color.rgb, 1.0);
    }
    """#
}

// MARK: - Input

extension DisplayMTKView {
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

    /// The on-screen rect the guest framebuffer is drawn into, preserving aspect ratio.
    private func imageRect() -> CGRect? {
        guard bridge.width > 0, bridge.height > 0,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let imageSize = NSSize(width: bridge.width, height: bridge.height)
        let scale = pointScale(imageWidth: imageSize.width, imageHeight: imageSize.height)
        let drawSize = NSSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: bounds.midX - drawSize.width / 2,
            y: bounds.midY - drawSize.height / 2,
            width: drawSize.width,
            height: drawSize.height
        )
    }

    /// Normalized (0...1, top-left origin) pointer position for the given event.
    /// When `clamp` is true, coordinates outside the letterboxed guest rect are
    /// clamped to `0...1` so edge drags (notification shade, bottom swipe) stay smooth.
    private func normalizedPoint(for event: NSEvent, clamp: Bool = false) -> (Double, Double)? {
        guard let rect = imageRect(), rect.width > 0, rect.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let nx = (point.x - rect.minX) / rect.width
        // NSView is bottom-left origin; guest framebuffer is top-left origin.
        let ny = 1.0 - (point.y - rect.minY) / rect.height
        if clamp {
            return (Double(min(max(nx, 0), 1)), Double(min(max(ny, 0), 1)))
        }
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        return (Double(nx), Double(ny))
    }

    override func magnify(with event: NSEvent) {
        let options = DisplayViewOptions.shared
        let factor = 1 + event.magnification
        options.zoom = min(options.maxZoom, max(options.minZoom, options.zoom * factor))
    }

    override func mouseMoved(with event: NSEvent) {
        guard let input, let p = normalizedPoint(for: event) else { return }
        input.mouseMoved(normX: p.0, normY: p.1)
    }

    override func mouseDragged(with event: NSEvent) {
        guard activeButtons.contains("left"),
              let input,
              let p = normalizedPoint(for: event, clamp: true) else { return }
        input.mouseMoved(normX: p.0, normY: p.1)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard activeButtons.contains("right"),
              let input,
              let p = normalizedPoint(for: event, clamp: true) else { return }
        input.mouseMoved(normX: p.0, normY: p.1)
    }

    override func otherMouseDragged(with event: NSEvent) {
        guard activeButtons.contains("middle"),
              let input,
              let p = normalizedPoint(for: event, clamp: true) else { return }
        input.mouseMoved(normX: p.0, normY: p.1)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let input, let p = normalizedPoint(for: event) else { return }
        if isTrackpadScrolling {
            isTrackpadScrolling = false
            input.trackpadScrollEnded()
        }
        activeButtons.insert("left")
        input.mouseButton("left", down: true, normX: p.0, normY: p.1)
    }

    override func mouseUp(with event: NSEvent) {
        guard activeButtons.remove("left") != nil, let input else { return }
        if let p = normalizedPoint(for: event, clamp: true) {
            input.mouseButton("left", down: false, normX: p.0, normY: p.1)
        } else {
            input.mouseButton("left", down: false)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let input, let p = normalizedPoint(for: event) else { return }
        activeButtons.insert("right")
        input.mouseButton("right", down: true, normX: p.0, normY: p.1)
    }

    override func rightMouseUp(with event: NSEvent) {
        guard activeButtons.remove("right") != nil, let input else { return }
        if let p = normalizedPoint(for: event, clamp: true) {
            input.mouseButton("right", down: false, normX: p.0, normY: p.1)
        } else {
            input.mouseButton("right", down: false)
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let input, let p = normalizedPoint(for: event) else { return }
        activeButtons.insert("middle")
        input.mouseButton("middle", down: true, normX: p.0, normY: p.1)
    }

    override func otherMouseUp(with event: NSEvent) {
        guard activeButtons.remove("middle") != nil, let input else { return }
        if let p = normalizedPoint(for: event, clamp: true) {
            input.mouseButton("middle", down: false, normX: p.0, normY: p.1)
        } else {
            input.mouseButton("middle", down: false)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard let input else { return }
        if event.hasPreciseScrollingDeltas {
            // Let Android's own fling physics handle inertia after fingers lift.
            guard event.momentumPhase.isEmpty else { return }
            guard let rect = imageRect(), rect.width > 0, rect.height > 0 else { return }

            switch event.phase {
            case .began:
                guard let p = normalizedPoint(for: event) else { return }
                isTrackpadScrolling = true
                input.trackpadScrollBegan(normX: p.0, normY: p.1)
                input.trackpadScrollChanged(
                    deltaNormX: Double(event.scrollingDeltaX / rect.width),
                    deltaNormY: Double(event.scrollingDeltaY / rect.height)
                )
            case .changed:
                if !isTrackpadScrolling {
                    guard let p = normalizedPoint(for: event) else { return }
                    isTrackpadScrolling = true
                    input.trackpadScrollBegan(normX: p.0, normY: p.1)
                }
                input.trackpadScrollChanged(
                    deltaNormX: Double(event.scrollingDeltaX / rect.width),
                    deltaNormY: Double(event.scrollingDeltaY / rect.height)
                )
            case .ended, .cancelled:
                if isTrackpadScrolling {
                    isTrackpadScrolling = false
                    input.trackpadScrollEnded()
                }
            default:
                break
            }
        } else {
            guard normalizedPoint(for: event) != nil else { return }
            input.scroll(deltaY: event.scrollingDeltaY)
        }
    }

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
