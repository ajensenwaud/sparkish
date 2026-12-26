import AppKit
import SparkishCore
import SwiftUI

/// Dismissable error banner.
struct NetworkBanner: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Dismiss")
        }
        .padding(12)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.orange.opacity(0.35)))
    }
}

/// Progress of the running operation.
struct NetworkActivityBar: View {
    let activity: NetworkActivity
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            TimelineView(.periodic(from: activity.started, by: 0.25)) { timeline in
                let elapsed = timeline.date.timeIntervalSince(activity.started)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(activity.title)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        Text(Format.duration(elapsed))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if let expected = activity.expected {
                        ProgressView(value: min(elapsed / expected, 1))
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
            }
            Button("Cancel", action: cancel)
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.6)))
    }
}

/// Monospaced, auto-scrolling log of remote commands and their output.
struct NetworkLogCard: View {
    let controller: NetworkController

    var body: some View {
        Card(title: "Activity Log", systemImage: "terminal", tint: .secondary,
             trailing: controller.log.isEmpty ? nil : "\(controller.log.count) lines") {
            NetworkLogView(lines: controller.log)
                .frame(height: 220)
            HStack {
                Text("Commands run on the Sparks and their output. The sudo password is never logged.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(controller.log.map(\.text).joined(separator: "\n"), forType: .string)
                }
                .disabled(controller.log.isEmpty)
                Button("Clear") { controller.clearLog() }
                    .disabled(controller.log.isEmpty || controller.isBusy)
            }
            .controlSize(.small)
        }
    }
}

struct NetworkLogView: View {
    let lines: [NetworkLogLine]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(lines) { line in
                        Text(line.text)
                            .font(.system(size: 11, weight: line.style == .command ? .semibold : .regular, design: .monospaced))
                            .foregroundStyle(color(line.style))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .textSelection(.enabled)
                .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                if lines.isEmpty {
                    Text("No activity yet")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
            }
            .onChange(of: lines.last?.id) { _, id in
                if let id { proxy.scrollTo(id, anchor: .bottom) }
            }
            .onAppear {
                if let id = lines.last?.id { proxy.scrollTo(id, anchor: .bottom) }
            }
        }
    }

    private func color(_ style: NetworkLogLine.Style) -> Color {
        switch style {
        case .command: .accentColor
        case .output: .primary
        case .info: .secondary
        case .success: .green
        case .failure: .red
        }
    }
}

// MARK: - Port details

/// Facts about one CX-7 port from the latest inspection.
struct QSFPPortDetailsView: View {
    let title: String
    let interface: String
    let port: PortDetails?
    let isInspecting: Bool
    let error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(interface)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                if isInspecting { ProgressView().controlSize(.small) }
            }
            if let port {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                    row("State") {
                        HStack(spacing: 5) {
                            Circle().fill(port.isUp ? Color.green : Color.red).frame(width: 7, height: 7)
                            Text(port.isUp ? "Up" : port.operState.capitalized)
                            if let speed = port.speedMbps { Text("· \(Format.linkSpeed(speed))") }
                        }
                    }
                    row("MTU") {
                        Text(port.mtu.map(String.init) ?? "—")
                            + Text(port.maxMTU.map { "  (max \($0))" } ?? "").foregroundStyle(.secondary)
                    }
                    row("IPv4") { Text(port.ipv4.isEmpty ? "—" : port.ipv4.joined(separator: ", ")) }
                    row("MAC") { Text(port.mac.isEmpty ? "—" : port.mac) }
                    if let driver = port.driver {
                        row("Driver") { Text("\(driver.driver) \(driver.version)") }
                        row("Firmware") { Text(driver.firmware.isEmpty ? "—" : driver.firmware) }
                        row("PCI") { Text(driver.busInfo.isEmpty ? "—" : driver.busInfo) }
                    }
                    row("Rings") { Text(ringText(port.rings)) }
                    row("RDMA") { Text(rdmaText(port)) }
                }
                .font(.system(size: 11.5).monospacedDigit())
                .textSelection(.enabled)
            } else if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text(isInspecting ? "Inspecting…" : "Not inspected yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func row<V: View>(_ label: String, @ViewBuilder value: () -> V) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            value()
        }
    }

    private func ringText(_ rings: RingParameters?) -> String {
        guard let rings else { return "—" }
        func pair(_ current: Int?, _ max: Int?) -> String {
            "\(current.map(String.init) ?? "—")/\(max.map(String.init) ?? "—")"
        }
        return "RX \(pair(rings.current.rx, rings.maximum.rx)) · TX \(pair(rings.current.tx, rings.maximum.tx))"
    }

    private func rdmaText(_ port: PortDetails) -> String {
        guard let endpoint = port.rdmaEndpoint(for: port.addresses.first) else { return "—" }
        return endpoint.gidIndex.map { "\(endpoint.device) · GID \($0) (RoCE v2)" } ?? endpoint.device
    }
}

// MARK: - Netplan review

struct QSFPNetplanReviewSheet: View {
    let proposal: QSFPNetplanProposal
    let controller: NetworkController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Persist MTU on \(proposal.node.name)", systemImage: "doc.badge.gearshape")
                .font(.title3.weight(.semibold))
            Text("Sparkish will write this file as root and run `netplan generate` to validate it (the file is removed again if validation fails). It merges into the existing “\(proposal.definitionID)” definition and takes effect at the next boot; the running MTU is unchanged.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LabeledContent("File") {
                Text(proposal.path)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
            }
            ScrollView {
                Text(proposal.contents)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minHeight: 150)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator))
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { controller.netplanProposal = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Write File") { controller.writeNetplan(proposal) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

// MARK: - Node view

/// One Spark's ports, tooling and TCP buffers: shown when a node is selected or no links exist.
struct QSFPNodePortsView: View {
    @Environment(AppModel.self) private var model
    let node: SparkNode
    let controller: NetworkController
    let showsPairingHelp: Bool

    var body: some View {
        let report = controller.reports[node.id]
        VStack(alignment: .leading, spacing: 16) {
            if showsPairingHelp { pairingHelp }
            Card(title: "\(node.name) · ConnectX-7 Ports", systemImage: "cable.connector.horizontal", tint: Palette.qsfp,
                 trailing: report.map { "Inspected \($0.collectedAt.formatted(date: .omitted, time: .shortened))" }) {
                if let report, !report.ports.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 20, alignment: .top)], alignment: .leading, spacing: 18) {
                        ForEach(report.ports) { port in
                            QSFPPortDetailsView(title: peerTitle(port.name), interface: port.name, port: port,
                                            isInspecting: false, error: nil)
                        }
                    }
                } else if let error = controller.inspectionErrors[node.id] {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else if report != nil {
                    Text("No mlx5 (ConnectX-7) network interfaces were found on this node.")
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(model.monitor(node.id)?.status.isOnline == true ? "Inspecting…" : "Waiting for \(node.name) to come online…")
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Spacer()
                    Button("Inspect Again") { controller.inspect(node) }
                        .disabled(controller.inspecting.contains(node.id))
                }
                .controlSize(.small)
            }
            if let report {
                QSFPNodeToolsCard(node: node, report: report, controller: controller)
            }
        }
    }

    private func peerTitle(_ interface: String) -> String {
        let link = model.qsfpLinks.first {
            ($0.a == node.id && $0.aInterface == interface) || ($0.b == node.id && $0.bInterface == interface)
        }
        guard let link, let peer = link.peer(of: node.id).flatMap(model.node) else { return "Unlinked" }
        return "Linked to \(peer.name)"
    }

    private var pairingHelp: some View {
        Card(title: "How QSFP pairing is detected", systemImage: "questionmark.circle", tint: .accentColor) {
            Text("Sparkish links two Sparks when ConnectX-7 ports on each have IPv4 addresses on the same subnet, the way direct-attach QSFP cabling is normally configured. Give each end of the cable an address, for example:")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text("""
            spark-a$ sudo ip addr add 192.168.100.10/24 dev enp1s0f0np0
            spark-b$ sudo ip addr add 192.168.100.11/24 dev enp1s0f0np0
            """)
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text("Use netplan or NetworkManager to make the addresses permanent. The link appears here as soon as both Sparks report them. Until then you can inspect each Spark's ports below.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Test tooling and TCP buffer sysctls on one node.
struct QSFPNodeToolsCard: View {
    let node: SparkNode
    let report: NodeNetworkReport
    let controller: NetworkController

    var body: some View {
        Card(title: "Tools & TCP Buffers", systemImage: "wrench.and.screwdriver", tint: Palette.power) {
            HStack(spacing: 18) {
                toolBadge("iperf3", installed: report.tools.iperf3, detail: report.tools.iperf3Version)
                toolBadge("perftest", installed: report.tools.perftest, detail: nil)
                toolBadge("ethtool", installed: report.tools.ethtool, detail: nil)
                toolBadge("netplan", installed: report.tools.netplan, detail: nil)
                Spacer()
                if !report.tools.missingPackages.isEmpty {
                    Button("Install \(report.tools.missingPackages.joined(separator: " & "))") {
                        controller.installTools(on: [node])
                    }
                    .disabled(controller.isBusy)
                }
            }
            Divider()
            QSFPSysctlTable(reports: [(node.name, report)])
            HStack {
                Spacer()
                Button("Revert") { controller.revertSysctls([node]) }
                    .disabled(controller.isBusy || !(report.tools.sysctlFile || !(controller.originals[node.id]?.sysctls.isEmpty ?? true)))
                Button("Apply Recommended") { controller.applySysctls([node]) }
                    .disabled(controller.isBusy)
            }
            .controlSize(.small)
        }
    }

    private func toolBadge(_ name: String, installed: Bool, detail: String?) -> some View {
        Label {
            Text(name) + Text(detail.map { " \($0)" } ?? "").foregroundStyle(.secondary)
        } icon: {
            Image(systemName: installed ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(installed ? .green : .secondary)
        }
        .font(.callout)
    }
}

/// Current vs recommended TCP buffer sysctls for one or more nodes.
struct QSFPSysctlTable: View {
    let reports: [(name: String, report: NodeNetworkReport)]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
            GridRow {
                Text("Setting")
                ForEach(reports.indices, id: \.self) { Text(reports[$0].name) }
                Text("Recommended")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            ForEach(QSFPTuning.sysctls) { item in
                GridRow {
                    Text(item.key)
                        .help(item.purpose)
                    ForEach(reports.indices, id: \.self) { index in
                        let value = reports[index].report.sysctls[item.key]
                        let ok = QSFPTuning.isSatisfied(item, current: value)
                        HStack(spacing: 4) {
                            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .foregroundStyle(ok ? .green : .orange)
                            Text(value ?? "—")
                        }
                    }
                    Text(item.value).foregroundStyle(.secondary)
                }
            }
        }
        .font(.system(size: 11.5, design: .monospaced))
        .textSelection(.enabled)
    }
}
