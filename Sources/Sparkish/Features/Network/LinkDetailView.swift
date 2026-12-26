import SparkishCore
import SwiftUI

/// Everything about one QSFP link: both ports, live traffic, connectivity, speed tests, tuning and history.
struct QSFPLinkDetailView: View {
    @Environment(AppModel.self) private var model
    let ends: QSFPLinkEnds
    let controller: NetworkController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            portsCard
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 16, alignment: .top)], spacing: 16) {
                QSFPThroughputCard(ends: ends)
                QSFPConnectivityCard(ends: ends, controller: controller)
            }
            QSFPSpeedTestCard(ends: ends, controller: controller)
            QSFPOptimizationCard(ends: ends, controller: controller)
            QSFPSpeedHistoryCard(ends: ends, controller: controller)
        }
    }

    private var portsCard: some View {
        let link = ends.link
        return Card(title: "\(ends.a.name) ↔ \(ends.b.name)", systemImage: "cable.connector.horizontal",
                    tint: Palette.qsfp, trailing: link.subnet) {
            HStack(alignment: .top, spacing: 18) {
                QSFPPortDetailsView(title: ends.a.name, interface: link.aInterface,
                                port: controller.reports[ends.a.id]?.port(link.aInterface),
                                isInspecting: controller.inspecting.contains(ends.a.id),
                                error: controller.inspectionErrors[ends.a.id])
                Image(systemName: "arrow.left.and.right")
                    .font(.title3)
                    .foregroundStyle(Palette.qsfp)
                    .padding(.top, 40)
                QSFPPortDetailsView(title: ends.b.name, interface: link.bInterface,
                                port: controller.reports[ends.b.id]?.port(link.bInterface),
                                isInspecting: controller.inspecting.contains(ends.b.id),
                                error: controller.inspectionErrors[ends.b.id])
            }
            HStack {
                Spacer()
                Button("Inspect Again") {
                    controller.inspect(ends.a)
                    controller.inspect(ends.b)
                }
                .disabled(controller.inspecting.contains(ends.a.id) || controller.inspecting.contains(ends.b.id))
            }
            .controlSize(.small)
        }
    }
}

// MARK: - Live throughput

/// Live traffic on each end's link port, from the node monitors' 1 s samples.
private struct QSFPThroughputCard: View {
    @Environment(AppModel.self) private var model
    @AppStorage("chartWindow") private var chartWindow: Double = 120
    let ends: QSFPLinkEnds

    var body: some View {
        Card(title: "Live Throughput", systemImage: "waveform.path.ecg", tint: Palette.qsfp,
             trailing: Format.duration(chartWindow) + " window") {
            end(ends.a, interface: ends.link.aInterface)
            Divider()
            end(ends.b, interface: ends.link.bInterface)
        }
    }

    private func end(_ node: SparkNode, interface: String) -> some View {
        let monitor = model.monitor(node.id)
        let samples = monitor?.samples ?? []
        let rate = monitor?.latest?.interfaces.first { $0.name == interface }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.name).font(.subheadline.weight(.semibold))
                    Text(interface).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
                Spacer()
                StatValue(label: "Receive", value: rate.map { Format.bitRate($0.rxRate) } ?? "—", tint: Palette.networkRx)
                StatValue(label: "Transmit", value: rate.map { Format.bitRate($0.txRate) } ?? "—", tint: Palette.networkTx)
                StatValue(label: "All QSFP ports",
                          value: monitor?.latest.map { Format.bitRate($0.qsfpRxRate + $0.qsfpTxRate) } ?? "—")
            }
            LiveChart(
                series: [
                    samples.series(id: "rx", color: Palette.networkRx) { s in s.interfaces.first { $0.name == interface }?.rxRate },
                    samples.series(id: "tx", color: Palette.networkTx) { s in s.interfaces.first { $0.name == interface }?.txRate },
                ],
                window: chartWindow, label: { Format.bitRate($0) }
            )
            .frame(height: 70)
            .overlay {
                if monitor?.status.isOnline != true {
                    Text("\(node.name) is offline").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Connectivity

private struct QSFPConnectivityCard: View {
    let ends: QSFPLinkEnds
    let controller: NetworkController

    var body: some View {
        let result = controller.connectivity[ends.link.id]
        Card(title: "Connectivity", systemImage: "dot.radiowaves.left.and.right", tint: Palette.cpu,
             trailing: result.map { "Checked \($0.date.formatted(date: .omitted, time: .shortened))" }) {
            Text("Pings \(ends.b.name) at \(ends.link.bAddress) out of \(ends.a.name)'s \(ends.link.aInterface), then sends don't-fragment frames at the larger MTU to verify the jumbo path.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let result {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                    GridRow {
                        StatValue(label: "Latency (avg)", value: ms(result.latency.avgMs),
                                  tint: result.latency.received > 0 ? .primary : .red)
                        StatValue(label: "Min / max", value: "\(ms(result.latency.minMs)) / \(ms(result.latency.maxMs))")
                        StatValue(label: "Loss", value: Format.percent(result.latency.loss),
                                  tint: result.latency.loss == 0 ? .green : .red)
                    }
                }
                jumboRow(result)
                mtuRow(result)
            } else {
                Text("Not checked yet.")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
            HStack {
                Spacer()
                Button("Run Check") { controller.checkConnectivity(ends) }
                    .disabled(controller.isBusy)
            }
        }
    }

    private func ms(_ value: Double?) -> String {
        value.map { String(format: $0 < 10 ? "%.3f ms" : "%.1f ms", $0) } ?? "—"
    }

    @ViewBuilder
    private func jumboRow(_ result: ConnectivityResult) -> some View {
        if let jumbo = result.jumbo {
            Label {
                Text(jumbo.passed
                     ? "\(jumbo.frameBytes)-byte frames pass unfragmented"
                     : "\(jumbo.frameBytes)-byte frames don't pass" + (jumbo.message.map { ": \($0)" } ?? ""))
            } icon: {
                Image(systemName: jumbo.passed ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(jumbo.passed ? .green : .red)
            }
            .font(.callout)
        }
    }

    @ViewBuilder
    private func mtuRow(_ result: ConnectivityResult) -> some View {
        if let mtuA = result.mtuA, let mtuB = result.mtuB {
            Label {
                Text("MTU \(ends.a.name) \(mtuA) · \(ends.b.name) \(mtuB)")
                    + Text(result.mtuMismatch ? " — mismatch, set both ends alike" : mtuA >= 9000 ? " — jumbo" : " — standard frames")
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: result.mtuMismatch ? "exclamationmark.triangle.fill" : "ruler")
                    .foregroundStyle(result.mtuMismatch ? .orange : .secondary)
            }
            .font(.callout)
        }
    }
}
