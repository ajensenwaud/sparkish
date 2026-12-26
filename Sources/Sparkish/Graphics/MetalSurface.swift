import MetalKit
import os
import SwiftUI

/// Shared GPU objects. Shaders are compiled from source once at launch, which keeps the app a single
/// binary with no resource bundle to ship.
@MainActor
final class GPU {
    static let shared = GPU()

    static let pixelFormat = MTLPixelFormat.bgra8Unorm
    static let log = Logger(subsystem: "com.ajensenwaud.Sparkish", category: "graphics")

    let device: MTLDevice
    let queue: MTLCommandQueue
    private let library: MTLLibrary

    enum Blend { case over, max }

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            Self.log.error("Metal is unavailable; graphics are disabled")
            return nil
        }
        do {
            library = try device.makeLibrary(source: chartShaders + stageShaders, options: nil)
        } catch {
            Self.log.fault("Shader compilation failed: \(error.localizedDescription)")
            assertionFailure("Shader compilation failed: \(error)")
            return nil
        }
        self.device = device
        self.queue = queue
    }

    /// Pipeline for premultiplied colour. `max` keeps overlapping pieces of one line from doubling up.
    func pipeline(vertex: String, fragment: String, blend: Blend) -> MTLRenderPipelineState? {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: vertex)
        descriptor.fragmentFunction = library.makeFunction(name: fragment)
        let target = descriptor.colorAttachments[0]!
        target.pixelFormat = Self.pixelFormat
        target.isBlendingEnabled = true
        target.rgbBlendOperation = blend == .max ? .max : .add
        target.alphaBlendOperation = blend == .max ? .max : .add
        target.sourceRGBBlendFactor = .one
        target.sourceAlphaBlendFactor = .one
        target.destinationRGBBlendFactor = blend == .max ? .one : .oneMinusSourceAlpha
        target.destinationAlphaBlendFactor = blend == .max ? .one : .oneMinusSourceAlpha
        do {
            return try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            Self.log.fault("Pipeline \(vertex)/\(fragment) failed: \(error.localizedDescription)")
            return nil
        }
    }
}

/// Transparent, click-through Metal view that stops drawing whenever nobody can see it.
final class SurfaceView: MTKView {
    private var observer: NSObjectProtocol?

    init(fps: Int) {
        super.init(frame: .zero, device: GPU.shared?.device)
        colorPixelFormat = GPU.pixelFormat
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        layer?.isOpaque = false
        (layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        preferredFramesPerSecond = fps
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// SwiftUI handles all input.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// True when scrolled out of view.
    var isOffscreen: Bool { visibleRect.isEmpty }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let window else { return isPaused = true }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updatePaused() }
        }
        updatePaused()
    }

    private func updatePaused() {
        isPaused = !(window?.occlusionState.contains(.visible) ?? false)
    }
}

/// Seconds since the previous frame, capped so a paused view doesn't leap when it resumes.
struct FrameClock {
    private var last: CFTimeInterval?

    mutating func tick() -> Float {
        let now = CACurrentMediaTime()
        defer { last = now }
        return Float(min(now - (last ?? now), 0.1))
    }
}

/// Exponential approach: fast at first, then settles. Independent of frame rate.
func ease(_ value: inout Float, to target: Float, rate: Float, dt: Float) {
    value += (target - value) * (1 - exp(-rate * dt))
}

extension Color {
    /// sRGB components with full opacity, for shader use.
    var simd: SIMD4<Float> {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .gray
        return SIMD4(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent), 1)
    }
}
