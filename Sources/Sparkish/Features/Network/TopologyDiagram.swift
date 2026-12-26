import SparkishCore
import SwiftUI

/// Port and node frames published by the diagram's boxes, keyed `port|<node>|<if>` and `node|<node>`.
private struct QSFPTopologyAnchorKey: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Visual state of a link, from live samples where available.
struct QSFPLinkAppearance {
    var color: Color
    var isDown: Bool
    var label: String

    /// `up`/`speed` per end: `nil` means unknown.
    init(upA: Bool?, upB: Bool?, speedMbps: Int?) {
        if upA == false || upB == false {
            color = Color(red: 0.95, green: 0.27, blue: 0.23); isDown = true; label = "Down"
        } else if upA == nil || upB == nil {
            color = .secondary; isDown = false; label = "No data"
        } else if let speedMbps, speedMbps >= 200_000 {
            color = Palette.gpu; isDown = false; label = Format.linkSpeed(speedMbps)
        } else {
            color = Palette.power; isDown = false; label = Format.linkSpeed(speedMbps)
        }
    }
}

/// Live link state of one end: from the monitor's CX-7 readings, falling back to the last inspection.
@MainActor
func qsfpPortState(_ monitor: NodeMonitor?, report: NodeNetworkReport?, interface: String) -> (up: Bool?, speed: Int?, rate: InterfaceRate?) {
    if let rate = monitor?.latest?.interfaces.first(where: { $0.name == interface }), rate.operUp != nil {
        return (rate.operUp, rate.speedMbps, rate)
    }
    if let port = report?.port(interface) { return (port.isUp, port.speedMbps, nil) }
    return (nil, nil, nil)
}

/// Topology of every Spark's ConnectX-7 ports with the inferred QSFP links between them.
struct QSFPTopologyCard: View {
    @Environment(AppModel.self) private var model
    let ends: [QSFPLinkEnds]
    @Binding var selection: NetworkSelection?

    var body: some View {
        let linked = linkedNodes
        let unpaired = model.nodes.filter { node in !linked.contains { $0.id == node.id } }
        Card(title: "Topology", systemImage: "point.3.connected.trianglepath.dotted", tint: Palette.qsfp,
             trailing: ends.isEmpty ? "No links" : "\(ends.count) link\(ends.count == 1 ? "" : "s")") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 28) {
                    if !linked.isEmpty {
                        diagram(linked)
                    }
                    if !unpaired.isEmpty {
                        if !linked.isEmpty { Divider() }
                        VStack(alignment: .leading, spacing: 10) {
                            Text(linked.isEmpty ? "Sparks" : "Not paired")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            HStack(alignment: .top, spacing: 14) {
                                ForEach(unpaired) { node in box(node, linkedInterfaces: [:]) }
                            }
                        }
                        .padding(.vertical, linked.isEmpty ? 0 : 24)
                    }
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity)
            }
            legend
        }
    }

    // MARK: Layout

    /// Nodes with at least one link, the busiest in the middle so hub-and-spoke cabling draws without crossings.
    private var linkedNodes: [SparkNode] {
        var nodes = model.nodes.filter { node in ends.contains { $0.a.id == node.id || $0.b.id == node.id } }
        guard nodes.count > 2 else { return nodes }
        let degree = { (node: SparkNode) in Set(ends.compactMap { $0.link.peer(of: node.id) }).count }
        if let hub = nodes.indices.max(by: { degree(nodes[$0]) < degree(nodes[$1]) }) {
            let node = nodes.remove(at: hub)
            nodes.insert(node, at: nodes.count / 2)
        }
        return nodes
    }

    private func diagram(_ nodes: [SparkNode]) -> some View {
        let order = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1.id, $0) })
        return HStack(alignment: .center, spacing: 150) {
            ForEach(nodes) { node in
                box(node, linkedInterfaces: linkedInterfaces(of: node.id))
            }
        }
        .padding(.vertical, 24)
        .backgroundPreferenceValue(QSFPTopologyAnchorKey.self) { anchors in
            GeometryReader { proxy in
                QSFPTopologyLinksLayer(segments: segments(anchors: anchors, proxy: proxy, order: order))
            }
        }
        .overlayPreferenceValue(QSFPTopologyAnchorKey.self) { anchors in
            GeometryReader { proxy in
                ForEach(segments(anchors: anchors, proxy: proxy, order: order)) { segment in
                    linkLabel(segment)
                        .position(segment.midpoint)
                }
            }
        }
    }

    /// Interface → link ID for one node.
    private func linkedInterfaces(of node: UUID) -> [String: String] {
        var result: [String: String] = [:]
        for end in ends {
            if end.a.id == node { result[end.link.aInterface] = end.link.id }
            if end.b.id == node { result[end.link.bInterface] = end.link.id }
        }
        return result
    }

    private func box(_ node: SparkNode, linkedInterfaces: [String: String]) -> some View {
        let selectedLink: String? = if case let .link(id)? = selection { id } else { nil }
        return QSFPTopologyNodeBox(
            node: node,
            monitor: model.monitor(node.id),
            report: NetworkController.shared.reports[node.id],
            linkedInterfaces: linkedInterfaces,
            isSelected: selection == .node(node.id),
            selectedLink: selectedLink,
            select: { selection = $0 }
        )
    }

    // MARK: Links

    fileprivate struct Segment: Identifiable {
        var id: String
        var start: CGPoint
        var end: CGPoint
        var control1: CGPoint
        var control2: CGPoint
        var appearance: QSFPLinkAppearance
        var isSelected: Bool
        /// Traffic as a fraction of line rate (0…1) and its direction (+1: start → end); `nil` when idle.
        var flow: (intensity: Double, direction: Double)?
        var subnet: String

        var midpoint: CGPoint {
            CGPoint(x: (start.x + 3 * control1.x + 3 * control2.x + end.x) / 8,
                    y: (start.y + 3 * control1.y + 3 * control2.y + end.y) / 8)
        }
    }

    private func segments(anchors: [String: Anchor<CGRect>], proxy: GeometryProxy, order: [UUID: Int]) -> [Segment] {
        ends.compactMap { end in
            let link = end.link
            guard let portA = anchors["port|\(link.a)|\(link.aInterface)"].map({ proxy[$0] }),
                  let portB = anchors["port|\(link.b)|\(link.bInterface)"].map({ proxy[$0] }),
                  let boxA = anchors["node|\(link.a)"].map({ proxy[$0] }),
                  let boxB = anchors["node|\(link.b)"].map({ proxy[$0] })
            else { return nil }
            let aIsLeft = boxA.midX <= boxB.midX
            let start = CGPoint(x: aIsLeft ? boxA.maxX : boxA.minX, y: portA.midY)
            let finish = CGPoint(x: aIsLeft ? boxB.minX : boxB.maxX, y: portB.midY)
            let dx = finish.x - start.x
            // Links that skip over a box arc below the row.
            let skips = abs((order[link.a] ?? 0) - (order[link.b] ?? 0)) > 1
            let bulge: CGFloat = skips ? max(boxA.height, boxB.height) * 0.75 : 0
            let control1 = CGPoint(x: start.x + dx * 0.45, y: start.y + bulge)
            let control2 = CGPoint(x: finish.x - dx * 0.45, y: finish.y + bulge)

            let stateA = qsfpPortState(model.monitor(link.a), report: NetworkController.shared.reports[link.a], interface: link.aInterface)
            let stateB = qsfpPortState(model.monitor(link.b), report: NetworkController.shared.reports[link.b], interface: link.bInterface)
            let speeds = [stateA.speed, stateB.speed].compactMap { $0 }
            let appearance = QSFPLinkAppearance(upA: stateA.up, upB: stateB.up, speedMbps: speeds.min())

            var flow: (Double, Double)?
            let txA = stateA.rate?.txRate ?? 0, txB = stateB.rate?.txRate ?? 0
            if txA + txB > 1_000_000 {
                let capacity = Double(speeds.min() ?? 200_000) * 1e6 / 8
                flow = (min((txA + txB) / capacity, 1), txA >= txB ? 1 : -1)
            }
            let selected: Bool = if case let .link(id)? = selection { id == link.id } else { false }
            return Segment(id: link.id, start: start, end: finish, control1: control1, control2: control2,
                           appearance: appearance, isSelected: selected, flow: flow, subnet: link.subnet)
        }
    }

    private func linkLabel(_ segment: Segment) -> some View {
        Button {
            selection = .link(segment.id)
        } label: {
            VStack(spacing: 0) {
                Text(segment.appearance.label)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                Text(segment.subnet)
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(segment.appearance.color.opacity(segment.isSelected ? 0.9 : 0.4),
                                            lineWidth: segment.isSelected ? 1.5 : 1))
        }
        .buttonStyle(.plain)
        .help("Show this link")
    }

    private var legend: some View {
        HStack(spacing: 14) {
            legendItem(Palette.gpu, "200 Gb/s")
            legendItem(Palette.power, "Below line rate")
            legendItem(Color(red: 0.95, green: 0.27, blue: 0.23), "Down", dashed: true)
            legendItem(.secondary, "No data")
            Spacer()
            Text("Links are CX-7 ports with IPv4 addresses on a shared subnet.")
                .foregroundStyle(.tertiary)
        }
        .font(.caption)
    }

    private func legendItem(_ color: Color, _ title: String, dashed: Bool = false) -> some View {
        HStack(spacing: 5) {
            Path { path in
                path.move(to: CGPoint(x: 0, y: 4))
                path.addLine(to: CGPoint(x: 18, y: 4))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: dashed ? [3, 3] : []))
            .frame(width: 18, height: 8)
            Text(title).foregroundStyle(.secondary)
        }
    }
}

/// Bezier links with a flowing dash overlay proportional to live traffic.
private struct QSFPTopologyLinksLayer: View {
    let segments: [QSFPTopologyCard.Segment]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !segments.contains { $0.flow != nil })) { timeline in
            Canvas { context, _ in
                let time = timeline.date.timeIntervalSinceReferenceDate
                for segment in segments {
                    var path = Path()
                    path.move(to: segment.start)
                    path.addCurve(to: segment.end, control1: segment.control1, control2: segment.control2)
                    let color = segment.appearance.color
                    if segment.isSelected {
                        context.stroke(path, with: .color(color.opacity(0.22)),
                                       style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    }
                    context.stroke(path, with: .color(color),
                                   style: StrokeStyle(lineWidth: segment.isSelected ? 3 : 2, lineCap: .round,
                                                      dash: segment.appearance.isDown ? [6, 5] : []))
                    if let flow = segment.flow {
                        let speed = 25 + 90 * flow.intensity
                        let phase = CGFloat((time * speed).truncatingRemainder(dividingBy: 14)) * CGFloat(flow.direction)
                        context.stroke(path, with: .color(.white.opacity(0.85)),
                                       style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [3, 11], dashPhase: -phase))
                    }
                    for point in [segment.start, segment.end] {
                        context.fill(Path(ellipseIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)),
                                     with: .color(color))
                    }
                }
            }
        }
    }
}

/// A Spark drawn as a rounded box listing its CX-7 ports.
private struct QSFPTopologyNodeBox: View {
    let node: SparkNode
    let monitor: NodeMonitor?
    let report: NodeNetworkReport?
    /// Interface → link ID.
    let linkedInterfaces: [String: String]
    let isSelected: Bool
    let selectedLink: String?
    let select: (NetworkSelection) -> Void

    private struct PortRow: Identifiable {
        var name: String
        var address: String?
        var up: Bool?
        var speed: Int?
        var id: String { name }
    }

    private var ports: [PortRow] {
        if let interfaces = monitor?.info?.cx7Interfaces, !interfaces.isEmpty {
            return interfaces.map { iface in
                let state = qsfpPortState(monitor, report: report, interface: iface.name)
                return PortRow(name: iface.name, address: iface.ipv4.first, up: state.up, speed: state.speed)
            }
        }
        return (report?.ports ?? []).map {
            PortRow(name: $0.name, address: $0.ipv4.first, up: $0.isUp, speed: $0.speedMbps)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                StatusDot(status: monitor?.status ?? .idle)
                Text(node.name)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            Text(monitor?.info?.hostname ?? node.ssh.destination)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            let rows = ports
            if rows.isEmpty {
                Text(monitor?.status.isOnline == true ? "No ConnectX-7 ports found" : "Waiting for connection…")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 6)
            }
            ForEach(rows) { port in portRow(port) }
        }
        .padding(12)
        .frame(width: 236, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: isSelected ? 2 : 1)
        )
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture { select(.node(node.id)) }
        // Transform, not set: setting would discard the anchors of the ports inside.
        .transformAnchorPreference(key: QSFPTopologyAnchorKey.self, value: .bounds) { $0["node|\(node.id)"] = $1 }
        .help("Inspect \(node.name)'s ConnectX-7 ports")
    }

    private func portRow(_ port: PortRow) -> some View {
        let linkID = linkedInterfaces[port.name]
        let highlighted = linkID != nil && linkID == selectedLink
        let dotColor: Color = port.up == true ? (port.speed ?? 0 >= 200_000 ? Palette.gpu : Palette.power)
            : port.up == false ? Color(red: 0.95, green: 0.27, blue: 0.23) : .secondary
        return HStack(spacing: 7) {
            Circle().fill(dotColor).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(port.name)
                    .font(.system(size: 11, weight: linkID != nil ? .semibold : .regular, design: .monospaced))
                    .lineLimit(1)
                Text(port.address ?? "no IPv4")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(port.address == nil ? .tertiary : .secondary)
            }
            Spacer(minLength: 0)
            if port.up == true, let speed = port.speed {
                Text(Format.linkSpeed(speed))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if port.up == false {
                Text("down")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(highlighted ? Palette.qsfp.opacity(0.16) : linkID != nil ? Palette.qsfp.opacity(0.07) : Color.secondary.opacity(0.06))
        )
        .contentShape(Rectangle())
        .onTapGesture { select(linkID.map(NetworkSelection.link) ?? .node(node.id)) }
        .anchorPreference(key: QSFPTopologyAnchorKey.self, value: .bounds) { ["port|\(node.id)|\(port.name)": $0] }
    }
}
