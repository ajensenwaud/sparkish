import SparkishCore
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            Section("Fleet") {
                Label("Overview", systemImage: "square.grid.2x2")
                    .tag(SidebarItem.overview)
            }

            Section("Sparks") {
                ForEach(model.nodes) { node in
                    if let monitor = model.monitor(node.id) {
                        NodeRow(monitor: monitor, paired: !model.peers(of: node.id).isEmpty)
                            .tag(SidebarItem.node(node.id))
                            .contextMenu {
                                Button("Edit…") { model.editingNode = node }
                                Button("Reconnect") { monitor.restart() }
                                Divider()
                                Button("Remove", role: .destructive) { model.remove(node.id) }
                            }
                    }
                }
                .onMove { model.move(from: $0, to: $1) }

                if model.nodes.isEmpty {
                    Button {
                        model.isAddingNode = true
                    } label: {
                        Label("Add a Spark…", systemImage: "plus.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }

            Section("Tools") {
                Label("Processes", systemImage: "list.bullet.indent").tag(SidebarItem.processes)
                Label("Benchmarks", systemImage: "speedometer").tag(SidebarItem.benchmarks)
                Label("System Management", systemImage: "slider.horizontal.3").tag(SidebarItem.management)
                Label("QSFP / CX-7", systemImage: "cable.connector").tag(SidebarItem.network)
                Label("History", systemImage: "clock.arrow.circlepath").tag(SidebarItem.history)
            }
        }
        .listStyle(.sidebar)
        .toolbar {
            ToolbarItem {
                Button {
                    model.isAddingNode = true
                } label: {
                    Label("Add Spark", systemImage: "plus")
                }
                .help("Add a Spark")
            }
        }
    }
}

private struct NodeRow: View {
    let monitor: NodeMonitor
    let paired: Bool

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(status: monitor.status)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(monitor.node.name).lineLimit(1)
                    if paired {
                        Image(systemName: "link")
                            .font(.caption2)
                            .foregroundStyle(Palette.qsfp)
                            .help("Paired over QSFP")
                    }
                }
                if monitor.node.ssh.destination != monitor.node.name {
                    Text(monitor.node.ssh.destination)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if let sample = monitor.latest, monitor.status.isOnline {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(Format.percent(sample.gpu?.utilization))
                        .foregroundStyle(Palette.gpu)
                    Text(Format.percent(sample.cpuUsage))
                        .foregroundStyle(Palette.cpu)
                }
                .font(.system(size: 10, weight: .medium).monospacedDigit())
            }
        }
        .padding(.vertical, 2)
    }
}
