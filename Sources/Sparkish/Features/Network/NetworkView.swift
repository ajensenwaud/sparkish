import SparkishCore
import SwiftUI

/// QSFP / ConnectX-7 page: topology, per-link inspection, connectivity and speed tests, and link tuning.
struct NetworkView: View {
    @Environment(AppModel.self) private var model
    @State private var controller = NetworkController.shared
    @State private var selection: NetworkSelection?

    var body: some View {
        @Bindable var controller = controller
        Group {
            if model.nodes.isEmpty {
                NoNodesView()
            } else {
                content
            }
        }
        .navigationTitle("QSFP Network")
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .task { controller.attach(store: model.store) }
        .task(id: onlineNodes.map(\.id)) {
            for node in onlineNodes where controller.reports[node.id] == nil { controller.inspect(node) }
        }
        .sheet(item: $controller.netplanProposal) { proposal in
            QSFPNetplanReviewSheet(proposal: proposal, controller: controller)
        }
    }

    // MARK: Derived state

    private var linkEnds: [QSFPLinkEnds] {
        model.qsfpLinks.compactMap { link in
            guard let a = model.node(link.a), let b = model.node(link.b) else { return nil }
            return QSFPLinkEnds(link: link, a: a, b: b)
        }
    }

    private var onlineNodes: [SparkNode] {
        model.orderedMonitors.filter(\.status.isOnline).map(\.node)
    }

    /// The user's choice if it still exists, else the first link, else the first node.
    private var resolvedSelection: NetworkSelection? {
        let links = linkEnds
        switch selection {
        case let .link(id)? where links.contains { $0.link.id == id }: return selection
        case let .node(id)? where model.node(id) != nil: return selection
        default: break
        }
        if let first = links.first { return .link(first.link.id) }
        return model.nodes.first.map { .node($0.id) }
    }

    private var subtitle: String {
        let count = linkEnds.count
        return count == 0 ? "No QSFP links detected" : "\(count) QSFP link\(count == 1 ? "" : "s")"
    }

    // MARK: Content

    private var content: some View {
        let links = linkEnds
        let current = resolvedSelection
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                QSFPTopologyCard(ends: links, selection: Binding(get: { current }, set: { selection = $0 }))
                if let banner = controller.banner {
                    NetworkBanner(text: banner) { controller.banner = nil }
                }
                if let activity = controller.activity {
                    NetworkActivityBar(activity: activity) { controller.cancel() }
                }
                switch current {
                case let .link(id)?:
                    if let ends = links.first(where: { $0.link.id == id }) {
                        QSFPLinkDetailView(ends: ends, controller: controller)
                            .id(id)
                    }
                case let .node(id)?:
                    if let node = model.node(id) {
                        QSFPNodePortsView(node: node, controller: controller, showsPairingHelp: links.isEmpty)
                            .id(id)
                    }
                case nil:
                    EmptyView()
                }
                NetworkLogCard(controller: controller)
            }
            .padding(20)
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
            .help("Password for sudo on the Sparks, used for installs and tuning. Kept in memory only; leave empty for passwordless sudo.")
            if controller.isBusy {
                Button { controller.cancel() } label: { Label("Cancel", systemImage: "stop.circle") }
                    .help("Cancel the running operation")
            }
            Button {
                for node in onlineNodes { controller.inspect(node) }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .help("Re-inspect the ConnectX-7 ports on every online Spark")
            .disabled(onlineNodes.isEmpty)
        }
    }
}
