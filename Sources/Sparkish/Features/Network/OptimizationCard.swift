import SparkishCore
import SwiftUI

/// Recommended link tuning with current values, Apply and Revert.
struct QSFPOptimizationCard: View {
    let ends: QSFPLinkEnds
    let controller: NetworkController
    @State private var showsSysctls = false

    private enum Status { case done, todo, unknown }

    var body: some View {
        let link = ends.link
        let reportA = controller.reports[ends.a.id], reportB = controller.reports[ends.b.id]
        let portA = reportA?.port(link.aInterface), portB = reportB?.port(link.bInterface)
        let originalsA = controller.originals[ends.a.id], originalsB = controller.originals[ends.b.id]
        let target = controller.targetMTU(ends)

        let mtuStatus: Status = portA?.mtu == nil || portB?.mtu == nil ? .unknown
            : portA?.mtu == target && portB?.mtu == target ? .done : .todo
        let ringStatus: Status = portA?.rings == nil || portB?.rings == nil ? .unknown
            : portA!.rings!.isAtMaximum && portB!.rings!.isAtMaximum ? .done : .todo
        let sysctlStatus: Status = reportA == nil || reportB == nil ? .unknown
            : sysctlsMet(reportA!) && sysctlsMet(reportB!) ? .done : .todo
        let statuses = [mtuStatus, ringStatus, sysctlStatus]
        let canApplyAll = !controller.isBusy && !statuses.contains(.unknown) && statuses.contains(.todo)

        Card(title: "Optimisation", systemImage: "slider.horizontal.3", tint: Palette.power,
             trailing: statuses.contains(.unknown) ? nil : "\(statuses.filter { $0 == .done }.count) of \(statuses.count) applied") {
            Text("Recommended settings for 200 Gb/s links. Changes run with sudo on both Sparks; Sparkish records the original values first so Revert restores them.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            item(
                title: "Jumbo frames", systemImage: "shippingbox", status: mtuStatus,
                detail: "MTU \(target) on both ends cuts per-packet overhead and lets RoCE use a 4 KB path MTU. Applies immediately (ip link); persist it below.",
                current: "\(ends.a.name) \(portA?.mtu.map(String.init) ?? "—") · \(ends.b.name) \(portB?.mtu.map(String.init) ?? "—")",
                recommended: "\(target)",
                canRevert: originalsA?.mtu[link.aInterface] != nil || originalsB?.mtu[link.bInterface] != nil,
                apply: { controller.applyMTU(ends) }, revert: { controller.revertMTU(ends) })
            Divider()
            item(
                title: "Ring buffers", systemImage: "dial.high", status: ringStatus,
                detail: "Deeper RX/TX descriptor rings absorb bursts at line rate (ethtool -G). The port briefly resets its queues.",
                current: "\(ends.a.name) \(rings(portA?.rings)) · \(ends.b.name) \(rings(portB?.rings))",
                recommended: "hardware max \(maxRings(portA?.rings))",
                canRevert: originalsA?.rings[link.aInterface] != nil || originalsB?.rings[link.bInterface] != nil,
                apply: { controller.applyRings(ends) }, revert: { controller.revertRings(ends) })
            Divider()
            item(
                title: "TCP buffers", systemImage: "memorychip", status: sysctlStatus,
                detail: "Raises socket buffer limits so TCP windows can cover 200 Gb/s, via \(QSFPTuning.sysctlPath) and sysctl --system.",
                current: "\(ends.a.name) \(sysctlCount(reportA)) · \(ends.b.name) \(sysctlCount(reportB)) met",
                recommended: "\(QSFPTuning.sysctls.count) settings",
                canRevert: reportA?.tools.sysctlFile == true || reportB?.tools.sysctlFile == true
                    || !(originalsA?.sysctls.isEmpty ?? true) || !(originalsB?.sysctls.isEmpty ?? true),
                apply: { controller.applySysctls([ends.a, ends.b]) },
                revert: { controller.revertSysctls([ends.a, ends.b]) })
            if let reportA, let reportB {
                DisclosureGroup("Sysctl values", isExpanded: $showsSysctls) {
                    QSFPSysctlTable(reports: [(ends.a.name, reportA), (ends.b.name, reportB)])
                        .padding(.top, 4)
                }
                .font(.callout)
                .padding(.leading, 30)
            }
            Divider()
            persistence(reportA: reportA, reportB: reportB, target: target)
            HStack {
                Spacer()
                Button("Apply All Recommended") { controller.applyAll(ends) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canApplyAll)
                    .help("Jumbo frames, ring buffers and TCP buffers on both ends")
            }
        }
    }

    // MARK: Rows

    private func item(title: String, systemImage: String, status: Status, detail: String, current: String,
                      recommended: String, canRevert: Bool, apply: @escaping () -> Void,
                      revert: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            statusIcon(status)
            VStack(alignment: .leading, spacing: 3) {
                Label(title, systemImage: systemImage)
                    .font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    (Text("Now ").foregroundStyle(.secondary) + Text(current))
                    (Text("Target ").foregroundStyle(.secondary) + Text(recommended))
                }
                .font(.caption.monospacedDigit())
            }
            Spacer(minLength: 12)
            HStack(spacing: 6) {
                Button("Revert", action: revert)
                    .disabled(controller.isBusy || !canRevert)
                    .help(canRevert ? "Restore the values recorded before Sparkish changed them" : "Nothing to revert")
                Button("Apply", action: apply)
                    .disabled(controller.isBusy || status != .todo)
            }
            .controlSize(.small)
        }
        .padding(.vertical, 2)
    }

    private func statusIcon(_ status: Status) -> some View {
        Group {
            switch status {
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .todo: Image(systemName: "circle.dashed").foregroundStyle(.orange)
            case .unknown: Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
            }
        }
        .font(.title3)
        .frame(width: 20)
        .help(status == .done ? "Applied" : status == .todo ? "Not applied" : "Waiting for inspection")
    }

    private func persistence(reportA: NodeNetworkReport?, reportB: NodeNetworkReport?, target: Int) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "externaldrive.badge.checkmark")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 6) {
                Text("Persist MTU across reboots")
                    .font(.callout.weight(.semibold))
                Text("Adds a netplan drop-in that merges mtu: \(target) into the interface's existing definition. You review the exact file before it is written.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                persistenceRow(ends.a, interface: ends.link.aInterface, report: reportA, target: target)
                persistenceRow(ends.b, interface: ends.link.bInterface, report: reportB, target: target)
            }
        }
    }

    private func persistenceRow(_ node: SparkNode, interface: String, report: NodeNetworkReport?, target: Int) -> some View {
        let path = QSFPTuning.netplanDropInPath(interface: interface)
        let persisted = report?.tools.netplanDropIns.contains(path) == true
        let usesNetplan = report?.tools.netplan == true
        return HStack(spacing: 8) {
            Text(node.name).font(.callout)
            Text(interface).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            Spacer()
            if report == nil {
                Text("Not inspected").font(.caption).foregroundStyle(.tertiary)
            } else if persisted {
                Label("Persisted", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .help(path)
                Button("Remove") { controller.removeNetplan(node, interface: interface) }
                    .disabled(controller.isBusy)
            } else if usesNetplan {
                Text("Runtime only").font(.caption).foregroundStyle(.secondary)
                Button("Review…") { controller.proposeNetplan(node, interface: interface, mtu: target) }
                    .disabled(controller.isBusy)
            } else {
                Text("Not managed by netplan").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .controlSize(.small)
    }

    // MARK: Formatting

    private func sysctlsMet(_ report: NodeNetworkReport) -> Bool {
        QSFPTuning.sysctls.allSatisfy { QSFPTuning.isSatisfied($0, current: report.sysctls[$0.key]) }
    }

    private func sysctlCount(_ report: NodeNetworkReport?) -> String {
        guard let report else { return "—" }
        let met = QSFPTuning.sysctls.filter { QSFPTuning.isSatisfied($0, current: report.sysctls[$0.key]) }.count
        return "\(met)/\(QSFPTuning.sysctls.count)"
    }

    private func rings(_ rings: RingParameters?) -> String {
        guard let rings else { return "—" }
        return "\(rings.current.rx.map(String.init) ?? "—")/\(rings.current.tx.map(String.init) ?? "—")"
    }

    private func maxRings(_ rings: RingParameters?) -> String {
        guard let rings else { return "" }
        return "\(rings.maximum.rx.map(String.init) ?? "—")/\(rings.maximum.tx.map(String.init) ?? "—")"
    }
}
