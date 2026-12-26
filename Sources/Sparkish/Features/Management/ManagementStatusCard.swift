import SparkishCore
import SwiftUI

/// Current tuning state of one selected Spark, compared with the plan, plus its pending apt updates.
struct ManagementStatusCard: View {
    let controller: ManagementController
    /// Selected Sparks.
    let nodes: [SparkNode]
    @State private var showsRaw = false

    private var node: SparkNode? {
        nodes.first { $0.id == controller.focusedNode } ?? nodes.first
    }

    var body: some View {
        let snapshot = node.flatMap { controller.snapshots[$0.id] }
        Card(title: "Current State", systemImage: "gauge.with.dots.needle.50percent", tint: Palette.gpu,
             trailing: snapshot.map { "Read \($0.date.formatted(date: .omitted, time: .shortened))" }) {
            header
            if let node {
                if let error = controller.statusErrors[node.id] {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
                if let snapshot {
                    details(snapshot)
                } else if !controller.refreshing.contains(node.id) {
                    Text("Click Refresh to read \(node.name)'s current settings. Reading is read-only; with a sudo password "
                        + "Sparkish can also see which tweaks it manages there.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                ManagementUpdatesSection(controller: controller, node: node)
            } else {
                Text("Select a Spark above.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if nodes.count > 1 {
                Picker("Spark", selection: Binding(
                    get: { node?.id },
                    set: { controller.focusedNode = $0 }
                )) {
                    ForEach(nodes) { Text($0.name).tag(UUID?.some($0.id)) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            } else if let node {
                Text(node.name)
                    .font(.headline)
            }
            Spacer()
            if let node, controller.refreshing.contains(node.id) {
                ProgressView().controlSize(.small)
            }
            Button {
                controller.refreshStatus(nodes)
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .help("Read the current state of every selected Spark (read-only)")
            .disabled(nodes.isEmpty)
        }
    }

    @ViewBuilder
    private func details(_ snapshot: TuningSnapshot) -> some View {
        HStack(spacing: 16) {
            if let platform = snapshot.platform {
                Label(platform, systemImage: snapshot.isGB10 == true ? "checkmark.seal" : "exclamationmark.triangle")
                    .foregroundStyle(snapshot.isGB10 == true ? Color.secondary : .orange)
            }
            if let kernel = snapshot.kernel { Text("Linux \(kernel)").foregroundStyle(.secondary) }
            if snapshot.managed == nil {
                Label("Managed tweaks need sudo to read", systemImage: "lock")
                    .foregroundStyle(.secondary)
                    .help("Sparkish's record of original values is readable by root only. Enter the sudo password and refresh to see it.")
            }
        }
        .font(.caption)
        .lineLimit(1)

        let rows = snapshot.statuses(for: controller.plan)
        VStack(spacing: 0) {
            ForEach(rows) { row in
                statusRow(row)
                if row.tweak != rows.last?.tweak { Divider() }
            }
        }
        DisclosureGroup("Raw status output", isExpanded: $showsRaw) {
            ScrollView {
                Text(snapshot.raw)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: 200)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .font(.callout)
    }

    private func statusRow(_ row: TweakStatus) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: row.tweak.systemImage)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.tweak.title)
                    .font(.callout.weight(.medium))
                Text(row.current)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                ForEach(row.notes, id: \.self) { note in
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(note.hasPrefix("sparktuner") ? Color.orange : Color.secondary)
                }
            }
            Spacer()
            if row.managed == true {
                ManagementTag(text: "Sparkish", systemImage: "wrench.and.screwdriver", tint: .accentColor)
                    .help("Sparkish recorded this tweak's original values on the node; Reset restores them")
            }
            if row.matchesPlan == true {
                Image(systemName: "equal.circle")
                    .foregroundStyle(.green)
                    .help("Matches the plan")
            }
            TweakStateBadge(state: row.state)
        }
        .padding(.vertical, 6)
    }
}

/// `apt list --upgradable` for one node.
struct ManagementUpdatesSection: View {
    let controller: ManagementController
    let node: SparkNode
    @State private var expanded = false

    var body: some View {
        let check = controller.updates[node.id]
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Package Updates", systemImage: "shippingbox")
                    .font(.callout.weight(.medium))
                if let check {
                    let security = check.packages.filter(\.isSecurity).count
                    Text(check.packages.isEmpty ? "Up to date" : "\(check.packages.count) upgradable")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if security > 0 { ManagementTag(text: "\(security) security", tint: .orange) }
                }
                Spacer()
                if controller.checkingUpdates.contains(node.id) { ProgressView().controlSize(.small) }
                Button("Check for Updates") { controller.checkUpdates([node]) }
                    .help("Read-only: lists upgradable packages from \(node.name)'s apt cache (apt list --upgradable)")
            }
            if let error = controller.updateErrors[node.id] {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let check, !check.packages.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                        GridRow {
                            Text("Package")
                            Text("Installed")
                            Text("Available")
                            Text("Source")
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        ForEach(check.packages) { package in
                            GridRow {
                                Text(package.name)
                                Text(package.currentVersion ?? "—").foregroundStyle(.secondary)
                                Text(package.newVersion)
                                HStack(spacing: 4) {
                                    Text(package.suites.joined(separator: ", ")).foregroundStyle(.secondary)
                                    if package.isSecurity { ManagementTag(text: "security", tint: .orange) }
                                }
                            }
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("Checked \(check.date.formatted(date: .omitted, time: .shortened)) from the node's apt cache; "
                        + "run apt update on the node for fresher results.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
