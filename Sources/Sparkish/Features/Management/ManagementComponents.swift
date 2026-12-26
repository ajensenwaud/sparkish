import AppKit
import SparkishCore
import SwiftUI

extension Tweak {
    var systemImage: String {
        switch self {
        case .time: "clock.arrow.2.circlepath"
        case .cpu: "cpu"
        case .gpu: "square.stack.3d.up"
        case .memory: "memorychip"
        case .oom: "exclamationmark.shield"
        case .storage: "internaldrive"
        case .display: "display"
        case .headless: "terminal"
        case .services: "switch.2"
        }
    }
}

/// Small capsule label.
struct ManagementTag: View {
    let text: String
    var systemImage: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage { Image(systemName: systemImage) }
            Text(text)
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(0.12), in: Capsule())
    }
}

/// Applied / default / differs badge for a tweak's current state.
struct TweakStateBadge: View {
    let state: TweakStatus.State

    var body: some View {
        switch state {
        case .applied: ManagementTag(text: "Applied", systemImage: "checkmark", tint: .green)
        case .stock: ManagementTag(text: "Default", tint: .secondary)
        case .differs: ManagementTag(text: "Differs", systemImage: "arrow.triangle.branch", tint: .orange)
        case .unknown: ManagementTag(text: "Unknown", systemImage: "questionmark", tint: .secondary)
        }
    }
}

// MARK: - Targets

/// Multi-select of the Sparks actions run on.
struct ManagementTargetsCard: View {
    @Environment(AppModel.self) private var model
    let controller: ManagementController

    var body: some View {
        @Bindable var controller = controller
        Card(title: "Sparks", systemImage: "server.rack", tint: Palette.cpu,
             trailing: "\(controller.targets.count) of \(model.nodes.count) selected") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(model.nodes) { node in
                    chip(node)
                }
            }
            HStack {
                Button("Select All") { controller.targets = Set(model.nodes.map(\.id)) }
                Button("Select None") { controller.targets = [] }
                Spacer()
                Toggle("Continue on failure", isOn: $controller.continueOnFailure)
                    .toggleStyle(.checkbox)
                    .help("With several Sparks selected, keep going after a Spark fails instead of stopping there")
                    .disabled(controller.targets.count < 2)
            }
            .controlSize(.small)
            .disabled(controller.isBusy)
        }
    }

    private func chip(_ node: SparkNode) -> some View {
        let selected = controller.targets.contains(node.id)
        return Button {
            if selected { controller.targets.remove(node.id) } else { controller.targets.insert(node.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                if let status = model.monitor(node.id)?.status { StatusDot(status: status) }
                VStack(alignment: .leading, spacing: 1) {
                    Text(node.name)
                        .font(.callout.weight(.medium))
                    Text(node.ssh.destination)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.12) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.accentColor.opacity(0.6) : Color(nsColor: .separatorColor)))
        }
        .buttonStyle(.plain)
        .disabled(controller.isBusy)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Console

struct ManagementConsoleCard: View {
    let controller: ManagementController

    var body: some View {
        Card(title: "Console", systemImage: "terminal", tint: .secondary,
             trailing: controller.log.isEmpty ? nil : "\(controller.log.count) lines") {
            NetworkLogView(lines: controller.log)
                .frame(height: 280)
            HStack {
                Text("Live output from the Sparks. The sudo password is never shown or stored.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                if controller.isBusy {
                    Button(controller.stopRequested ? "Disconnect" : "Stop") { controller.stop() }
                }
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

// MARK: - History

struct ManagementHistoryCard: View {
    let controller: ManagementController
    let open: (ManagementRun) -> Void
    @State private var showsAll = false

    var body: some View {
        let runs = showsAll ? controller.history : Array(controller.history.prefix(8))
        Card(title: "Run History", systemImage: "clock.arrow.circlepath", tint: .secondary,
             trailing: controller.history.isEmpty ? nil : "\(controller.history.count) runs") {
            if runs.isEmpty {
                Text("Applies, resets, clean-ups, firmware updates and power actions are recorded here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(runs) { run in
                        Button { open(run) } label: { row(run) }
                            .buttonStyle(.plain)
                        if run.id != runs.last?.id { Divider() }
                    }
                }
                if controller.history.count > 8 {
                    Button(showsAll ? "Show Fewer" : "Show All \(controller.history.count)") { showsAll.toggle() }
                        .buttonStyle(.link)
                        .controlSize(.small)
                }
            }
        }
    }

    private func row(_ run: ManagementRun) -> some View {
        HStack(spacing: 10) {
            ManagementRunIcon(run: run)
            VStack(alignment: .leading, spacing: 2) {
                Text(run.title)
                    .font(.callout.weight(.medium))
                Text(run.commandLine)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(run.started, format: .relative(presentation: .named))
                    .font(.caption)
                Text(Format.duration(run.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

struct ManagementRunIcon: View {
    let run: ManagementRun

    var body: some View {
        Image(systemName: run.cancelled ? "stop.circle.fill"
            : run.succeeded ? (run.dryRun ? "doc.text.magnifyingglass" : "checkmark.circle.fill") : "xmark.octagon.fill")
            .foregroundStyle(run.cancelled ? Color.secondary : run.succeeded ? (run.dryRun ? Color.accentColor : .green) : .red)
            .font(.title3)
            .frame(width: 24)
    }
}

/// Details of a saved run: outcome, what ran, its output and script.
struct ManagementRunDetail: View {
    let run: ManagementRun
    let delete: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                ManagementRunIcon(run: run)
                VStack(alignment: .leading, spacing: 3) {
                    Text(run.title)
                        .font(.title3.weight(.semibold))
                    Text("\(run.started.formatted(date: .abbreviated, time: .standard)) · \(Format.duration(run.duration)) · \(outcome)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Ran").foregroundStyle(.secondary)
                    Text(run.commandLine).font(.callout.monospaced()).textSelection(.enabled)
                }
                if !run.tweaks.isEmpty {
                    GridRow {
                        Text("Tweaks").foregroundStyle(.secondary)
                        Text(run.tweaks.map(\.title).joined(separator: ", "))
                    }
                }
                if let error = run.error {
                    GridRow {
                        Text("Error").foregroundStyle(.secondary)
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
            }
            .font(.callout)
            Text("Output (last \(run.outputTail.count) lines)")
                .font(.headline)
            ScrollView {
                Text(run.outputTail.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(minHeight: 200)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            if let script = run.script {
                DisclosureGroup("Script (\(script.split(separator: "\n", omittingEmptySubsequences: false).count) lines)") {
                    ScrollView {
                        Text(script)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 220)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            HStack {
                Button("Delete", role: .destructive, action: delete)
                Spacer()
                Button("Copy Output") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(run.outputTail.joined(separator: "\n"), forType: .string)
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 640, idealWidth: 720, minHeight: 520, idealHeight: 620)
    }

    private var outcome: String {
        if run.cancelled { return "disconnected" }
        if run.succeeded { return run.dryRun ? "dry run, nothing changed" : "succeeded" }
        if let status = run.exitStatus { return status == 130 ? "stopped, rolled back" : "failed (exit \(status))" }
        return "failed"
    }
}

// MARK: - Confirmation and script sheets

/// Confirmation for irreversible actions: the user types the node name (or the node count) to enable the button.
struct ManagementStrongConfirmation: View {
    let action: ManagementPendingAction
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var typed = ""

    private var phrase: String {
        action.nodes.count == 1 ? action.nodes[0].name : "\(action.nodes.count) Sparks"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: action.systemImage)
                    .font(.system(size: 28))
                    .foregroundStyle(.red)
                Text(action.title)
                    .font(.title3.weight(.semibold))
            }
            Text(action.message)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(action.nodes) { node in
                    Label("\(node.name)  (\(node.ssh.destination))", systemImage: "server.rack")
                        .font(.callout)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text("Type **\(phrase)** to confirm.")
            TextField(phrase, text: $typed)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if typed == phrase { run() } }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(action.confirmTitle, role: .destructive, action: run)
                    .disabled(typed != phrase)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func run() {
        dismiss()
        confirm()
    }
}

struct ManagementScriptSheet: View {
    let title: String
    let script: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3.weight(.semibold))
            Text("The exact script Sparkish runs over SSH with bash -c. Dynamic values are validated and quoted.")
                .font(.callout)
                .foregroundStyle(.secondary)
            ScrollView([.vertical, .horizontal]) {
                Text(script)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            HStack {
                Text("\(script.split(separator: "\n", omittingEmptySubsequences: false).count) lines")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(script, forType: .string)
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 720, idealWidth: 860, minHeight: 560, idealHeight: 680)
    }
}

// MARK: - Credit

struct ManagementCredit: View {
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "heart.text.square")
                .foregroundStyle(.secondary)
            Text("Tuning recommendations come from the community research collected in [DGX-Spark-GB10-SystemOptimiser](https://github.com/0xWhiteMage/DGX-Spark-GB10-SystemOptimiser) by 0xWhiteMage.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .tint(.accentColor)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }
}
