import Foundation
import Observation
import SparkishCore

enum SettingsKey {
    static let pollInterval = "pollInterval"
    static let retentionDays = "retentionDays"
    static let historyEnabled = "historyEnabled"
    static let lastSelection = "lastSelection"
}

/// Sidebar destinations.
enum SidebarItem: Hashable {
    case overview
    case node(UUID)
    case processes
    case benchmarks
    case management
    case network
    case history

    /// Stable string form, used to restore the last page on launch.
    var key: String {
        switch self {
        case .overview: "overview"
        case let .node(id): "node:\(id.uuidString)"
        case .processes: "processes"
        case .benchmarks: "benchmarks"
        case .management: "management"
        case .network: "network"
        case .history: "history"
        }
    }

    init?(key: String) {
        switch key {
        case "overview": self = .overview
        case "processes": self = .processes
        case "benchmarks": self = .benchmarks
        case "management": self = .management
        case "network": self = .network
        case "history": self = .history
        default:
            guard key.hasPrefix("node:"), let id = UUID(uuidString: String(key.dropFirst(5))) else { return nil }
            self = .node(id)
        }
    }
}

/// App-wide state: the node list, one live monitor per node, and the shared database.
@MainActor
@Observable
final class AppModel {
    let store: HistoryStore
    private(set) var nodes: [SparkNode] = []
    private(set) var monitors: [UUID: NodeMonitor] = [:]
    var selection: SidebarItem? = .overview {
        didSet { UserDefaults.standard.set(selection?.key, forKey: SettingsKey.lastSelection) }
    }
    var errorMessage: String?

    /// Node being added (`nil` id inside) or edited; drives the editor sheet.
    var editingNode: SparkNode?
    var isAddingNode = false

    @ObservationIgnored private var maintenanceTask: Task<Void, Never>?

    init(store: HistoryStore) {
        self.store = store
    }

    func load() async {
        do {
            #if DEBUG
            for spark in DemoMode.fleet { try await store.save(spark.node) }
            #endif
            nodes = try await store.loadNodes()
        } catch {
            errorMessage = error.localizedDescription
        }
        for node in nodes { startMonitor(for: node) }
        if let key = UserDefaults.standard.string(forKey: SettingsKey.lastSelection),
           let restored = SidebarItem(key: key) {
            if case let .node(id) = restored, node(id) == nil {
                selection = .overview
            } else {
                selection = restored
            }
        }
        startMaintenance()
    }

    func node(_ id: UUID) -> SparkNode? { nodes.first { $0.id == id } }
    func monitor(_ id: UUID) -> NodeMonitor? { monitors[id] }

    /// Monitors in sidebar order.
    var orderedMonitors: [NodeMonitor] { nodes.compactMap { monitors[$0.id] } }

    /// QSFP links inferred from every connected node's CX-7 addresses.
    var qsfpLinks: [QSFPLink] {
        var infos: [UUID: SystemInfo] = [:]
        for (id, monitor) in monitors { if let info = monitor.info { infos[id] = info } }
        return QSFPTopology.links(infos)
    }

    func peers(of id: UUID) -> [UUID] {
        Array(Set(qsfpLinks.compactMap { $0.peer(of: id) }))
    }

    func save(_ node: SparkNode) {
        var node = node
        if let index = nodes.firstIndex(where: { $0.id == node.id }) {
            nodes[index] = node
            monitors[node.id]?.update(node)
        } else {
            node.sortOrder = (nodes.map(\.sortOrder).max() ?? -1) + 1
            nodes.append(node)
            startMonitor(for: node)
            selection = .node(node.id)
        }
        persist(node)
    }

    func remove(_ id: UUID) {
        monitors[id]?.stop()
        monitors[id] = nil
        nodes.removeAll { $0.id == id }
        if selection == .node(id) { selection = .overview }
        let store = store
        Task {
            do { try await store.deleteNode(id) } catch { errorMessage = error.localizedDescription }
        }
    }

    func move(from source: IndexSet, to destination: Int) {
        nodes.move(fromOffsets: source, toOffset: destination)
        for index in nodes.indices {
            nodes[index].sortOrder = index
            persist(nodes[index])
        }
    }

    /// Reconnects every monitor, e.g. after the poll interval changed.
    func restartMonitors() {
        for monitor in monitors.values { monitor.restart() }
    }

    private func persist(_ node: SparkNode) {
        let store = store
        Task {
            do { try await store.save(node) } catch { errorMessage = error.localizedDescription }
        }
    }

    private func startMonitor(for node: SparkNode) {
        let monitor = NodeMonitor(node: node, store: store)
        monitors[node.id] = monitor
        monitor.start()
    }

    /// Hourly retention pruning.
    private func startMaintenance() {
        maintenanceTask?.cancel()
        let store = store
        maintenanceTask = Task.detached(priority: .background) {
            while !Task.isCancelled {
                let stored = UserDefaults.standard.integer(forKey: SettingsKey.retentionDays)
                let days = stored > 0 ? stored : 7
                _ = try? await store.prune(olderThan: Date().addingTimeInterval(-Double(days) * 86400))
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }
}
