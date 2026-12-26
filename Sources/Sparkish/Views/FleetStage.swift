import SparkishCore
import SwiftUI

/// The fleet as a live 3D scene. Every light means something:
/// - face lit left to right: GPU utilisation; its colour: GPU temperature
/// - violet bar: unified memory in use
/// - glow on the floor: GPU power
/// - arcs: QSFP links, with comets that speed up with traffic
struct FleetStage: View {
    @Environment(AppModel.self) private var model
    @State private var hovered: UUID?

    /// Full-scale GPU power for the floor glow.
    private static let fullPower = 100.0

    var body: some View {
        let monitors = model.orderedMonitors
        GeometryReader { geo in
            let layout = StageLayout(count: monitors.count, size: geo.size, top: 44, bottom: 52, side: 28)
            StageSurface(layout: layout, nodes: monitors.map(state), links: links(monitors))
            ForEach(Array(monitors.enumerated()), id: \.element.id) { index, monitor in
                if index < layout.positions.count {
                    marker(monitor, frame: layout.frame(of: index))
                }
            }
        }
        .frame(height: 270 + 110 * CGFloat(StageLayout.rows(monitors.count) - 1))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.separator.opacity(0.6)))
    }

    /// Invisible button over the Spark, with its label on the floor in front.
    private func marker(_ monitor: NodeMonitor, frame: CGRect) -> some View {
        Button {
            model.selection = .node(monitor.id)
        } label: {
            VStack(spacing: 1) {
                Color.clear.frame(height: frame.height + 6)
                HStack(spacing: 5) {
                    StatusDot(status: monitor.status)
                    Text(monitor.node.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                }
                Text(caption(monitor))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(width: frame.width)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = monitor.id } else if hovered == monitor.id { hovered = nil }
        }
        .help("Open \(monitor.node.name)")
        .offset(x: frame.minX, y: frame.minY)
    }

    private func caption(_ monitor: NodeMonitor) -> String {
        switch monitor.status {
        case .online:
            guard let s = monitor.latest else { return "Waiting for data…" }
            return "\(Format.percent(s.gpu?.utilization)) · \(Format.celsius(s.gpu?.temperature)) · \(Format.watts(s.gpu?.powerWatts))"
        case .connecting: return "Connecting…"
        case .offline: return "Offline"
        case .idle: return "Idle"
        }
    }

    private func state(_ monitor: NodeMonitor) -> StageNodeState {
        let sample = monitor.status.isOnline ? monitor.latest : nil
        func unit(_ value: Double?) -> Float { Float(min(max(value ?? 0, 0), 1)) }
        return StageNodeState(
            online: sample != nil,
            gpu: unit(sample?.gpu?.utilization),
            heat: unit(sample?.gpu?.temperature.map { ($0 - 50) / 40 }),   // 50 °C green … 90 °C red
            memory: unit(sample?.memUsage),
            power: unit(sample?.gpu?.powerWatts.map { $0 / Self.fullPower }),
            highlighted: hovered == monitor.id
        )
    }

    /// One arc per connected pair, summing its interfaces.
    private func links(_ monitors: [NodeMonitor]) -> [StageLinkState] {
        let index = Dictionary(uniqueKeysWithValues: monitors.enumerated().map { ($1.id, $0) })
        var rates: [[Int]: SIMD2<Double>] = [:]
        for link in model.qsfpLinks {
            guard let a = index[link.a], let b = index[link.b] else { continue }
            let forward = Self.transmitted(monitors[a], link.aInterface)
            let back = Self.transmitted(monitors[b], link.bInterface)
            rates[[min(a, b), max(a, b)], default: .zero] += a < b ? SIMD2(forward, back) : SIMD2(back, forward)
        }
        return rates.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map { pair, rate in
            StageLinkState(a: pair[0], b: pair[1], flowAB: Self.flow(rate.x), flowBA: Self.flow(rate.y))
        }
    }

    private static func transmitted(_ monitor: NodeMonitor, _ interface: String) -> Double {
        guard monitor.status.isOnline else { return 0 }
        return monitor.latest?.interfaces.first { $0.name == interface }?.txRate ?? 0
    }

    /// Log scale, 1 Mbit/s … 200 Gbit/s, so both keep-alives and full tilt are readable.
    private static func flow(_ bytesPerSecond: Double) -> Float {
        Float(min(max(log10(max(bytesPerSecond * 8, 1) / 1e6) / log10(2e5), 0), 1))
    }
}
