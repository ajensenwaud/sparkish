import MetalKit
import SparkishCore
import SwiftUI

/// Metal drawing for `LiveChart`. Geometry is uploaded once per sample; each frame only moves the
/// time origin, so scrolling costs next to nothing.
struct ChartSurface: NSViewRepresentable {
    var series: [ChartSeries]
    var window: TimeInterval
    var top: Double
    var lag: TimeInterval
    var gap: TimeInterval
    var lineWidth: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> ChartRenderer { ChartRenderer() }

    func makeNSView(context: Context) -> SurfaceView {
        // Charts creep a few points a second, so 30 fps already looks continuous.
        let view = SurfaceView(fps: 30)
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: SurfaceView, context: Context) {
        context.coordinator.update(self, dark: colorScheme == .dark, reduceMotion: reduceMotion, width: view.bounds.width)
    }
}

@MainActor
final class ChartRenderer: NSObject, MTKViewDelegate {
    /// Points kept clear on the right for the glow of the "now" dot. Matches `chartInset` in the shader.
    static let inset: CGFloat = 8

    private struct Uniforms {
        var view = SIMD4<Float>()
        var time = SIMD4<Float>()
        var color = SIMD4<Float>()
        var head = SIMD4<Float>()
    }

    private struct Line {
        var color: SIMD4<Float>
        var fill: Bool
        var runs: [[SIMD2<Double>]]
        var buffer: MTLBuffer
        var count: Int
    }

    private struct Pipelines {
        var fill, line, head: MTLRenderPipelineState
    }

    /// Shared by every chart.
    private static let pipelines: Pipelines? = {
        guard let gpu = GPU.shared,
              let fill = gpu.pipeline(vertex: "chartFillVertex", fragment: "chartFillFragment", blend: .over),
              let line = gpu.pipeline(vertex: "chartLineVertex", fragment: "chartLineFragment", blend: .max),
              let head = gpu.pipeline(vertex: "chartHeadVertex", fragment: "chartHeadFragment", blend: .over)
        else { return nil }
        return Pipelines(fill: fill, line: line, head: head)
    }()

    private var lines: [Line] = []
    private var epoch = Date()
    private var chart: ChartSurface?
    private var dark = true
    private var reduceMotion = false
    private var clock = FrameClock()
    /// Eased copies of the scale and span, so rescaling and zooming glide.
    private var top: Float = 0
    private var window: Float = 0

    func update(_ chart: ChartSurface, dark: Bool, reduceMotion: Bool, width: CGFloat) {
        self.chart = chart
        self.dark = dark
        self.reduceMotion = reduceMotion
        guard let device = GPU.shared?.device else { return }

        let span = max(chart.window, Double(window)) + chart.lag
        let start = Date().addingTimeInterval(-span)
        epoch = start
        let step = chart.window / Double(max(width, 200)) * 3   // a vertex every 3 points at most
        lines = chart.series.compactMap { s in
            // One extra point on the left so the line reaches the edge.
            let first = max((s.points.firstIndex { $0.time >= start } ?? s.points.count) - 1, 0)
            let points = s.points[first...].map { SIMD2($0.time.timeIntervalSince(start), $0.value) }
            let runs = MonotoneCurve.runs(points, step: step, gap: chart.gap).filter { $0.count > 1 }
            let segments = runs.flatMap { run in
                zip(run, run.dropFirst()).map { SIMD4(Float($0.x), Float($0.y), Float($1.x), Float($1.y)) }
            }
            guard !segments.isEmpty, let buffer = device.makeBuffer(
                bytes: segments, length: segments.count * MemoryLayout<SIMD4<Float>>.stride) else { return nil }
            return Line(color: s.color.simd, fill: s.fill, runs: runs, buffer: buffer, count: segments.count)
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let chart, let pipelines = Self.pipelines, (view as? SurfaceView)?.isOffscreen == false,
              view.bounds.width > Self.inset, let pass = view.currentRenderPassDescriptor,
              let commands = GPU.shared?.queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }

        let dt = clock.tick()
        let targetTop = Float(chart.top), targetWindow = Float(chart.window)
        if top == 0 || reduceMotion {
            (top, window) = (targetTop, targetWindow)
        } else {
            ease(&top, to: targetTop, rate: 7, dt: dt)
            ease(&window, to: targetWindow, rate: 7, dt: dt)
        }

        let now = Date().timeIntervalSince(epoch) - chart.lag
        let width = Float(view.bounds.width - Self.inset), height = Float(view.bounds.height)
        var u = Uniforms()
        u.view = SIMD4(width, height, Float(chart.lineWidth) / 2, dark ? 0.42 : 0.2)
        u.time = SIMD4(Float(now) - window, window, max(top, .leastNormalMagnitude), dark ? 0.42 : 0.3)

        // Every area goes under every line.
        for line in lines where line.fill {
            u.color = line.color
            encoder.setRenderPipelineState(pipelines.fill)
            draw(line, &u, encoder)
        }
        for line in lines {
            u.color = line.color
            encoder.setRenderPipelineState(pipelines.line)
            draw(line, &u, encoder)
        }
        let pulse = reduceMotion ? 0 : Float(CACurrentMediaTime().truncatingRemainder(dividingBy: 2) / 2)
        for line in lines {
            guard let point = Self.value(of: line.runs, at: now) else { continue }
            let x = (Float(point.x) - u.time.x) / window * width
            let v = min(max(Float(point.y) / u.time.z, 0), 1)
            u.color = line.color
            u.head = SIMD4(x, height - 1.5 - v * (height - 5), pulse, 1)
            encoder.setRenderPipelineState(pipelines.head)
            encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        if let drawable = view.currentDrawable { commands.present(drawable) }
        commands.commit()
    }

    private func draw(_ line: Line, _ u: inout Uniforms, _ encoder: MTLRenderCommandEncoder) {
        encoder.setVertexBuffer(line.buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: line.count)
    }

    /// The point on the curve at `time`, or its last point if the data stops earlier.
    private static func value(of runs: [[SIMD2<Double>]], at time: Double) -> SIMD2<Double>? {
        guard let run = runs.last(where: { $0[0].x <= time }) else { return nil }
        guard let after = run.lastIndex(where: { $0.x <= time }), after + 1 < run.count else { return run.last }
        let a = run[after], b = run[after + 1]
        return SIMD2(time, a.y + (b.y - a.y) * (time - a.x) / max(b.x - a.x, 1e-9))
    }
}
