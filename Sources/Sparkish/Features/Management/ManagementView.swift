import SparkishCore
import SwiftUI

/// An action waiting for the user's confirmation.
struct ManagementPendingAction: Identifiable {
    enum Kind { case apply, reset, clean, firmware, reboot, shutdown }

    let kind: Kind
    let nodes: [SparkNode]
    /// Tweaks involved (apply and reset).
    let tweaks: [Tweak]
    let id = UUID()

    var names: String { ManagementController.names(nodes) }

    /// Firmware and power actions need the node name typed in.
    var isStrong: Bool { [.firmware, .reboot, .shutdown].contains(kind) }

    var title: String {
        switch kind {
        case .apply: "Apply \(tweaks.count) tweak\(tweaks.count == 1 ? "" : "s") to \(names)?"
        case .reset: "Reset \(tweaks.count) tweak\(tweaks.count == 1 ? "" : "s") on \(names)?"
        case .clean: "Clean memory on \(names)?"
        case .firmware: "Update firmware on \(names)?"
        case .reboot: "Reboot \(names)?"
        case .shutdown: "Shut down \(names)?"
        }
    }

    var confirmTitle: String {
        switch kind {
        case .apply: "Apply"
        case .reset: "Reset"
        case .clean: "Clean Memory"
        case .firmware: "Update Firmware"
        case .reboot: "Reboot"
        case .shutdown: "Shut Down"
        }
    }

    var systemImage: String {
        switch kind {
        case .apply: "checkmark.seal"
        case .reset: "arrow.uturn.backward"
        case .clean: "sparkles"
        case .firmware: "cpu.fill"
        case .reboot: "restart"
        case .shutdown: "power"
        }
    }

    var message: String {
        let list = tweaks.map(\.title).joined(separator: ", ")
        switch kind {
        case .apply:
            let reboot = tweaks.filter(\.requiresReboot)
            return "Changes \(list) with sudo on each Spark in turn. Original values are recorded on the node first, "
                + "and a failing or stopped step is rolled back."
                + (reboot.isEmpty ? "" : " \(reboot.map(\.title).joined(separator: " and ")) take effect after a reboot.")
        case .reset:
            return "Restores \(list) from the originals recorded on each node and removes Sparkish's units and files. "
                + "Installed packages are kept."
        case .clean:
            return "Drops the page cache and compacts memory once. The node can stall for several seconds, and running "
                + "workloads lose their cached file data."
        case .firmware:
            return "Refreshes LVFS metadata and installs every available firmware update with fwupdmgr. Firmware can't be "
                + "rolled back, and interrupting a flash can leave a device unusable. Running workloads should be stopped; "
                + "a reboot is usually needed to finish."
        case .reboot:
            return "Restarts the node now. Running workloads, model servers and SSH sessions on it are terminated."
        case .shutdown:
            return "Powers the node off now. Running workloads are terminated, and it stays off until someone presses "
                + "its power button or restores power remotely."
        }
    }
}

/// System Management page: per-node tuning status, a plan editor, fleet apply/reset, maintenance and power actions.
struct ManagementView: View {
    @Environment(AppModel.self) private var model
    @State private var controller = ManagementController.shared
    @State private var pending: ManagementPendingAction?
    @State private var strongPending: ManagementPendingAction?
    @State private var selectedRun: ManagementRun?

    var body: some View {
        Group {
            if model.nodes.isEmpty {
                NoNodesView()
            } else {
                content
            }
        }
        .navigationTitle("System Management")
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .task { controller.attach(store: model.store) }
        .onAppear(perform: normaliseTargets)
        .onChange(of: model.nodes.map(\.id)) { normaliseTargets() }
        .confirmationDialog(pending?.title ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { action in
            Button(action.confirmTitle, role: action.kind == .apply ? nil : .destructive) { execute(action) }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message)
        }
        .sheet(item: $strongPending) { action in
            ManagementStrongConfirmation(action: action) { execute(action) }
        }
        .sheet(item: $selectedRun) { run in
            ManagementRunDetail(run: run) {
                controller.deleteHistory(run.id)
                selectedRun = nil
            }
        }
    }

    // MARK: Derived state

    /// Selected nodes in sidebar order.
    private var targetNodes: [SparkNode] {
        model.nodes.filter { controller.targets.contains($0.id) }
    }

    private var subtitle: String {
        let count = targetNodes.count
        return count == 0 ? "No Sparks selected" : "\(count) Spark\(count == 1 ? "" : "s") selected"
    }

    /// Drops removed nodes from the selection and picks the first Spark when nothing is selected. Local only.
    private func normaliseTargets() {
        let ids = Set(model.nodes.map(\.id))
        controller.targets.formIntersection(ids)
        if controller.targets.isEmpty, let first = model.nodes.first { controller.targets.insert(first.id) }
        if let focused = controller.focusedNode, !controller.targets.contains(focused) { controller.focusedNode = nil }
    }

    // MARK: Content

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ManagementTargetsCard(controller: controller)
                if let banner = controller.banner {
                    NetworkBanner(text: banner) { controller.banner = nil }
                }
                if let activity = controller.activity {
                    NetworkActivityBar(activity: activity) { controller.stop() }
                }
                ManagementStatusCard(controller: controller, nodes: targetNodes)
                ManagementPlanCard(controller: controller)
                actionsCard
                ManagementConsoleCard(controller: controller)
                ManagementHistoryCard(controller: controller) { selectedRun = $0 }
                ManagementCredit()
            }
            .padding(20)
        }
    }

    private var actionsCard: some View {
        let nodes = targetNodes
        let tweaks = controller.plan.orderedTweaks
        let idle = !controller.isBusy && !nodes.isEmpty
        return Card(title: "Actions", systemImage: "bolt.fill", tint: Palette.power,
                    trailing: nodes.isEmpty ? nil : ManagementController.names(nodes)) {
            HStack(spacing: 10) {
                Button {
                    controller.runPlan(on: nodes, dryRun: true)
                } label: {
                    Label("Dry Run", systemImage: "doc.text.magnifyingglass")
                }
                .help("Print every command the plan would run, without sudo and without changing anything")
                .disabled(!idle || !controller.plan.isValid)

                Button {
                    request(.apply, nodes, tweaks)
                } label: {
                    Label("Apply…", systemImage: "checkmark.seal")
                }
                .buttonStyle(.borderedProminent)
                .help("Apply the plan with sudo, one Spark after another")
                .disabled(!idle || !controller.plan.isValid)

                Button {
                    request(.reset, nodes, tweaks)
                } label: {
                    Label("Reset Selected…", systemImage: "arrow.uturn.backward")
                }
                .help("Restore the selected tweaks from the originals recorded on each node")
                .disabled(!idle || tweaks.isEmpty)

                Spacer()
            }
            Text("Apply and Reset run with sudo. If a step fails, or you press Stop, the node finishes the current step "
                + "and rolls back what this run changed; the console shows every command.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: 10) {
                Button {
                    request(.clean, nodes, [])
                } label: {
                    Label("Clean Memory…", systemImage: "sparkles")
                }
                .help("Drop caches and compact memory once (can stall the node briefly)")

                Button {
                    request(.firmware, nodes, [])
                } label: {
                    Label("Firmware Update…", systemImage: "cpu.fill")
                }
                .help("Install LVFS firmware updates with fwupdmgr; manual only, no rollback")

                Spacer()

                Button {
                    request(.reboot, nodes, [])
                } label: {
                    Label("Reboot…", systemImage: "restart")
                }
                Button(role: .destructive) {
                    request(.shutdown, nodes, [])
                } label: {
                    Label("Shut Down…", systemImage: "power")
                }
            }
            .disabled(!idle)
        }
    }

    private func request(_ kind: ManagementPendingAction.Kind, _ nodes: [SparkNode], _ tweaks: [Tweak]) {
        let action = ManagementPendingAction(kind: kind, nodes: nodes, tweaks: tweaks)
        if action.isStrong { strongPending = action } else { pending = action }
    }

    private func execute(_ action: ManagementPendingAction) {
        switch action.kind {
        case .apply: controller.runPlan(on: action.nodes, dryRun: false)
        case .reset: controller.reset(action.tweaks, on: action.nodes)
        case .clean: controller.clean(on: action.nodes)
        case .firmware: controller.firmware(on: action.nodes)
        case .reboot: controller.power(.reboot, nodes: action.nodes)
        case .shutdown: controller.power(.shutdown, nodes: action.nodes)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            HStack(spacing: 4) {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.secondary)
                SecureField("sudo password", text: Bindable(controller).sudoPassword)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 150)
            }
            .help("Password for sudo on the Sparks. Kept in memory only and never logged; leave empty for passwordless sudo.")
            if controller.isBusy {
                Button { controller.stop() } label: {
                    Label(controller.stopRequested ? "Disconnect" : "Stop", systemImage: "stop.circle")
                }
                .help(controller.stopRequested
                    ? "Disconnect now; the node finishes its run on its own"
                    : "Stop after the current step and roll back this run")
            }
            Button {
                controller.refreshStatus(targetNodes)
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .help("Read the current tuning state of the selected Sparks (read-only)")
            .disabled(targetNodes.isEmpty)
        }
    }
}
