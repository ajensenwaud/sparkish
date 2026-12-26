import MetalKit
import SparkishCore
import SwiftUI

/// Telemetry for one Spark on the stage, normalised to 0…1.
struct StageNodeState: Equatable {
    var online: Bool
    var gpu: Float
    var heat: Float
    var memory: Float
    var power: Float
    var highlighted: Bool
}

/// Traffic between two Sparks, by index. Flows are 0…1.
struct StageLinkState: Equatable {
    var a: Int
    var b: Int
    var flowAB: Float
    var flowBA: Float
}

/// Metal view that draws the fleet.
struct StageSurface: NSViewRepresentable {
    var layout: StageLayout
    var nodes: [StageNodeState]
    var links: [StageLinkState]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeCoordinator() -> StageRenderer { StageRenderer() }

    func makeNSView(context: Context) -> SurfaceView {
        let view = SurfaceView(fps: 60)
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: SurfaceView, context: Context) {
        context.coordinator.stage = self
        context.coordinator.dark = colorScheme == .dark
        context.coordinator.reduceMotion = reduceMotion
        view.preferredFramesPerSecond = reduceMotion ? 10 : 60
    }
}

@MainActor
final class StageRenderer: NSObject, MTKViewDelegate {
    // These three mirror the structs in the shader.
    private struct Uniforms {
        var eye = SIMD4<Float>(), forward = SIMD4<Float>(), right = SIMD4<Float>(), up = SIMD4<Float>(), lens = SIMD4<Float>()
    }
    private struct Node {
        var place = SIMD4<Float>(), load = SIMD4<Float>(), state = SIMD4<Float>()
    }
    private struct Link {
        var a = SIMD4<Float>(), b = SIMD4<Float>(), phase = SIMD4<Float>()
    }

    var stage: StageSurface?
    var dark = true
    var reduceMotion = false

    private let scene = GPU.shared?.pipeline(vertex: "stageVertex", fragment: "stageFragment", blend: .over)
    private let trail = GPU.shared?.pipeline(vertex: "trailVertex", fragment: "trailFragment", blend: .over)
    private var clock = FrameClock()
    /// Eased state, carried from frame to frame so readings glide instead of jumping once a second.
    private var nodes: [Node] = []
    private var links: [Link] = []

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let stage, let scene, let trail, !stage.nodes.isEmpty, (view as? SurfaceView)?.isOffscreen == false,
              let device = GPU.shared?.device, let pass = view.currentRenderPassDescriptor,
              let commands = GPU.shared?.queue.makeCommandBuffer() else { return }
        advance(stage, dt: clock.tick())

        let layout = stage.layout
        var u = Uniforms()
        u.eye = SIMD4(layout.eye, Float(nodes.count))
        u.forward = SIMD4(layout.forward, StageLayout.tanHalfFOV)
        u.right = SIMD4(layout.right, layout.aspect)
        u.up = SIMD4(layout.up, dark ? 1 : 0)
        u.lens = SIMD4(layout.shift.x, layout.shift.y, Float(layout.size.width), Float(layout.size.height))

        guard let nodeBuffer = device.makeBuffer(bytes: nodes, length: nodes.count * MemoryLayout<Node>.stride),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setVertexBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBuffer(nodeBuffer, offset: 0, index: 1)
        encoder.setRenderPipelineState(scene)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        if !links.isEmpty, let linkBuffer = device.makeBuffer(bytes: links, length: links.count * MemoryLayout<Link>.stride) {
            encoder.setVertexBuffer(linkBuffer, offset: 0, index: 1)
            encoder.setRenderPipelineState(trail)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 98, instanceCount: links.count)
        }
        encoder.endEncoding()
        if let drawable = view.currentDrawable { commands.present(drawable) }
        commands.commit()
    }

    /// Moves the eased state towards the latest readings.
    private func advance(_ stage: StageSurface, dt: Float) {
        let count = min(stage.nodes.count, stage.layout.positions.count)
        if nodes.count != count { nodes = Array(repeating: Node(), count: count) }
        let rate: Float = reduceMotion ? 1000 : 4
        let motion: Float = reduceMotion ? 0 : 1
        for i in 0..<count {
            let target = stage.nodes[i]
            let position = stage.layout.positions[i]
            // Busier GPUs churn faster. Integrated here so a change of speed never jumps.
            let churn = nodes[i].place.w + dt * (0.6 + 4 * nodes[i].load.x) * motion
            nodes[i].place = SIMD4(position, churn)
            ease(&nodes[i].load.x, to: target.gpu, rate: rate, dt: dt)
            ease(&nodes[i].load.y, to: target.heat, rate: rate, dt: dt)
            ease(&nodes[i].load.z, to: target.memory, rate: rate, dt: dt)
            ease(&nodes[i].load.w, to: target.power, rate: rate, dt: dt)
            ease(&nodes[i].state.x, to: target.online ? 1 : 0, rate: rate, dt: dt)
            ease(&nodes[i].state.y, to: target.highlighted ? 1 : 0, rate: rate * 3, dt: dt)
            nodes[i].state.z = Float(i) * 7.3
        }

        let valid = stage.links.filter { $0.a < count && $0.b < count }
        if links.count != valid.count { links = Array(repeating: Link(), count: valid.count) }
        for (i, link) in valid.enumerated() {
            // Cables leave from the back of the lid.
            let port = SIMD3<Float>(0, StageLayout.boxHalf.y - 0.06, -StageLayout.boxHalf.z)
            let a = stage.layout.positions[link.a] + port, b = stage.layout.positions[link.b] + port
            var flowAB = links[i].a.w, flowBA = links[i].b.w
            ease(&flowAB, to: link.flowAB, rate: rate, dt: dt)
            ease(&flowBA, to: link.flowBA, rate: rate, dt: dt)
            links[i].a = SIMD4(a, flowAB)
            links[i].b = SIMD4(b, flowBA)
            links[i].phase.x += dt * (0.15 + 1.3 * flowAB) * motion
            links[i].phase.y += dt * (0.15 + 1.3 * flowBA) * motion
        }
    }
}
