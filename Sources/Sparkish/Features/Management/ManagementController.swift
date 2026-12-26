import Foundation
import Observation
import SparkishCore

struct ManagementFailure: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// Upgradable packages reported by one node.
struct UpdateCheck {
    var packages: [UpgradablePackage]
    var date: Date
}

/// State and remote operations behind the System Management page. Shared so the plan, status, console and a running
/// operation survive navigation. Nothing here contacts a node except in response to a user action; the sudo password
/// lives only in memory and is never logged.
@MainActor
@Observable
final class ManagementController {
    static let shared = ManagementController()
    private static let planKey = "management.plan"
    private static let logCapacity = 6000

    var plan: TuningPlan = .baseline {
        didSet { if plan != oldValue { persistPlan() } }
    }
    /// Nodes that actions run on, in sidebar order when executed.
    var targets: Set<UUID> = []
    /// Node whose status the status card shows.
    var focusedNode: UUID?
    var sudoPassword = ""
    var continueOnFailure = false
    var banner: String?

    private(set) var snapshots: [UUID: TuningSnapshot] = [:]
    private(set) var statusErrors: [UUID: String] = [:]
    private(set) var refreshing: Set<UUID> = []
    private(set) var updates: [UUID: UpdateCheck] = [:]
    private(set) var updateErrors: [UUID: String] = [:]
    private(set) var checkingUpdates: Set<UUID> = []
    private(set) var log: [NetworkLogLine] = []
    private(set) var activity: NetworkActivity?
    private(set) var stopRequested = false
    private(set) var history: [ManagementRun] = []

    @ObservationIgnored private var store: HistoryStore?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var nextLogID = 0
    /// Node running a root tuning script that understands stop requests.
    @ObservationIgnored private var stoppableNode: SparkNode?
    @ObservationIgnored private var planLoaded = false

    var isBusy: Bool { activity != nil }
    private var password: String? { sudoPassword.isEmpty ? nil : sudoPassword }

    func attach(store: HistoryStore) {
        guard self.store == nil else { return }
        self.store = store
        Task {
            if let saved = try? await store.value(TuningPlan.self, forKey: Self.planKey) { plan = saved }
            planLoaded = true
            await loadHistory()
        }
    }

    private func persistPlan() {
        guard planLoaded, let store else { return }
        let plan = plan
        Task { try? await store.setValue(plan, forKey: Self.planKey) }
    }

    // MARK: Log

    func clearLog() { log.removeAll() }

    private func append(_ text: String, _ style: NetworkLogLine.Style) {
        nextLogID += 1
        log.append(NetworkLogLine(id: nextLogID, text: text, style: style))
        if log.count > Self.logCapacity { log.removeFirst(log.count - Self.logCapacity) }
    }

    private func logOutput(_ line: String) {
        let style: NetworkLogLine.Style
        if line.hasPrefix("==>") { style = .command }
        else if line.hasPrefix("error:") || line.hasPrefix("!!") || line.hasPrefix("sudo:") { style = .failure }
        else if line.hasPrefix("warning:") || line.hasPrefix("note:") { style = .info }
        else { style = .output }
        append(line, style)
    }

    // MARK: Read-only checks

    func refreshStatus(_ nodes: [SparkNode]) {
        for node in nodes where !refreshing.contains(node.id) {
            refreshing.insert(node.id)
            let password = password
            Task {
                defer { refreshing.remove(node.id) }
                do {
                    let result = password == nil
                        ? try await SSH.run(node.ssh, TuningScripts.unprivileged(TuningScripts.status), timeout: 90)
                        : try await SSH.runSudo(node.ssh, TuningScripts.status, password: password, timeout: 90)
                    if let failure = sudoFailure(result.stderr, node: node) { throw failure }
                    snapshots[node.id] = try TuningStatusParser.parse(result.stdout)
                    statusErrors[node.id] = nil
                } catch {
                    statusErrors[node.id] = error.localizedDescription
                }
            }
        }
    }

    func checkUpdates(_ nodes: [SparkNode]) {
        for node in nodes where !checkingUpdates.contains(node.id) {
            checkingUpdates.insert(node.id)
            Task {
                defer { checkingUpdates.remove(node.id) }
                do {
                    let result = try await SSH.run(node.ssh, AptParser.upgradableCommand, timeout: 60)
                    if !result.succeeded && result.stdout.isEmpty { try result.check() }
                    updates[node.id] = UpdateCheck(packages: AptParser.upgradable(result.stdout), date: Date())
                    updateErrors[node.id] = nil
                } catch {
                    updateErrors[node.id] = error.localizedDescription
                }
            }
        }
    }

    // MARK: Operation runner

    /// First press asks a root tuning script to stop after its current step (it then rolls back); a second press,
    /// or any other operation, disconnects.
    func stop() {
        guard isBusy else { return }
        if let node = stoppableNode, !stopRequested {
            stopRequested = true
            activity?.title += " · stopping"
            append("■ Asking \(node.name) to stop after the current step…", .info)
            let password = password
            Task {
                do {
                    let result = try await SSH.runSudo(node.ssh, TuningScripts.stop, password: password, timeout: 30)
                    let text = (result.stdout + result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                    append("\(node.name): \(text.isEmpty ? "exit \(result.status)" : text)", result.succeeded ? .info : .failure)
                } catch {
                    append("\(node.name): stop request failed: \(error.localizedDescription)", .failure)
                }
            }
            return
        }
        if stoppableNode != nil {
            append("■ Disconnecting. The node finishes its current run on its own; check it with Refresh.", .failure)
        }
        task?.cancel()
    }

    private func perform(_ title: String, _ body: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        banner = nil
        stopRequested = false
        activity = NetworkActivity(title: title)
        append("▶ \(title)", .info)
        task = Task { [weak self] in
            do {
                try await body()
                try Task.checkCancellation()
                self?.append("✓ \(title)", .success)
            } catch {
                if Task.isCancelled || error is CancellationError {
                    self?.append("✕ \(title) cancelled", .failure)
                } else {
                    self?.append("✕ \(error.localizedDescription)", .failure)
                    self?.banner = "\(title) failed: \(error.localizedDescription)"
                }
            }
            self?.activity = nil
            self?.task = nil
            self?.stoppableNode = nil
            self?.stopRequested = false
        }
    }

    /// Runs `body` on each node in turn, stopping at the first failure unless Continue on failure is on.
    private func fleet(_ title: String, _ nodes: [SparkNode], _ body: @escaping @MainActor (SparkNode) async -> Bool) {
        let continueOnFailure = continueOnFailure
        perform(title) { [self] in
            var failed: [String] = []
            for (index, node) in nodes.enumerated() {
                try Task.checkCancellation()
                if stopRequested {
                    append("Skipping \(nodes[index...].map(\.name).joined(separator: ", ")): stop requested", .info)
                    break
                }
                if await body(node) { continue }
                failed.append(node.name)
                let remaining = nodes[(index + 1)...].map(\.name)
                if !continueOnFailure && !remaining.isEmpty {
                    append("Not continuing to \(remaining.joined(separator: ", ")) after the failure on \(node.name)", .failure)
                    break
                }
            }
            try Task.checkCancellation()
            if !failed.isEmpty {
                throw ManagementFailure(message: "failed on \(failed.joined(separator: ", ")); see the console")
            }
        }
    }

    private func sudoFailure(_ stderr: String, node: SparkNode) -> ManagementFailure? {
        if stderr.contains("a password is required") || stderr.contains("no password was provided") {
            return ManagementFailure(message: "sudo on \(node.name) needs a password. Enter it in the toolbar's sudo field.")
        }
        if stderr.contains("incorrect password") {
            return ManagementFailure(message: "sudo on \(node.name) rejected the password.")
        }
        return nil
    }

    /// Streams one script on one node, recording the run.
    private func runScript(_ action: ManagementRun.Action, node: SparkNode, script: String, dryRun: Bool,
                           tweaks: [Tweak], summary: String) async -> Bool {
        var run = ManagementRun(nodeID: node.id, nodeName: node.name, action: action, tweaks: tweaks,
                                commandLine: summary, script: script, dryRun: dryRun)
        var tail: [String] = []
        let lineCount = script.split(separator: "\n", omittingEmptySubsequences: false).count
        append("\(node.name)$ \(dryRun ? "" : "sudo ")bash -c <\(action.rawValue) script, \(lineCount) lines>  # \(summary)", .command)
        stoppableNode = dryRun ? nil : node
        defer { stoppableNode = nil }
        do {
            let stream = dryRun
                ? SSH.lines(node.ssh, TuningScripts.unprivileged(script), mergeStderr: true)
                : SSH.sudoLines(node.ssh, script, password: password)
            for try await line in stream {
                logOutput(line)
                tail.append(line)
                if tail.count > ManagementRun.tailLimit { tail.removeFirst(tail.count - ManagementRun.tailLimit) }
            }
            if Task.isCancelled { run.cancelled = true } else { run.exitStatus = 0 }
        } catch let CommandError.failed(status, stderr) {
            run.exitStatus = status
            if let failure = sudoFailure(stderr, node: node) {
                run.error = failure.message
                append(failure.message, .failure)
            }
        } catch {
            if Task.isCancelled { run.cancelled = true } else { run.error = error.localizedDescription }
        }
        run.duration = Date().timeIntervalSince(run.started)
        run.outputTail = tail
        if run.succeeded {
            append("\(node.name): \(action.title.lowercased()) finished in \(Format.duration(run.duration))", .success)
        } else if !run.cancelled {
            let reason = run.error ?? run.exitStatus.map { $0 == 130 ? "stopped and rolled back" : "exit status \($0)" } ?? "failed"
            append("\(node.name): \(action.title.lowercased()) \(reason)", .failure)
        }
        await save(run)
        return run.succeeded
    }

    // MARK: Actions

    func runPlan(on nodes: [SparkNode], dryRun: Bool) {
        let plan = plan
        let script: String
        do {
            script = try TuningScripts.apply(plan, dryRun: dryRun)
        } catch {
            banner = error.localizedDescription
            return
        }
        let action: ManagementRun.Action = plan.orderedTweaks == TuningPlan.recommended.orderedTweaks ? .setup : .apply
        let title = "\(dryRun ? "Dry run" : action.title) on \(Self.names(nodes))"
        fleet(title, nodes) { [self] node in
            let ok = await runScript(action, node: node, script: script, dryRun: dryRun, tweaks: plan.orderedTweaks,
                                     summary: "apply \(plan.summary)")
            if !dryRun { refreshStatus([node]) }
            return ok
        }
    }

    func reset(_ tweaks: [Tweak], on nodes: [SparkNode], dryRun: Bool = false) {
        let script: String
        do {
            script = try TuningScripts.reset(tweaks, dryRun: dryRun)
        } catch {
            banner = error.localizedDescription
            return
        }
        let ordered = Tweak.allCases.filter(tweaks.contains)
        fleet("Reset \(ordered.map(\.title).joined(separator: ", ")) on \(Self.names(nodes))", nodes) { [self] node in
            let ok = await runScript(.reset, node: node, script: script, dryRun: dryRun, tweaks: ordered,
                                     summary: "reset \(ordered.map(\.rawValue).joined(separator: " "))")
            if !dryRun { refreshStatus([node]) }
            return ok
        }
    }

    func clean(on nodes: [SparkNode]) {
        let script = TuningScripts.clean(dryRun: false)
        fleet("Clean memory on \(Self.names(nodes))", nodes) { [self] node in
            await runScript(.clean, node: node, script: script, dryRun: false, tweaks: [],
                            summary: "sync; drop caches; compact memory")
        }
    }

    func firmware(on nodes: [SparkNode]) {
        let script = TuningScripts.firmware(dryRun: false)
        fleet("Firmware update on \(Self.names(nodes))", nodes) { [self] node in
            await runScript(.firmware, node: node, script: script, dryRun: false, tweaks: [],
                            summary: "fwupdmgr refresh --force; fwupdmgr upgrade --assume-yes --no-reboot-check")
        }
    }

    func power(_ action: PowerAction, nodes: [SparkNode]) {
        let password = password
        fleet("\(action.title) \(Self.names(nodes))", nodes) { [self] node in
            var run = ManagementRun(nodeID: node.id, nodeName: node.name, action: action == .reboot ? .reboot : .shutdown,
                                    tweaks: [], commandLine: "sudo \(action.command)", script: nil, dryRun: false)
            append("\(node.name)$ sudo \(action.command)", .command)
            do {
                let result = try await SSH.runSudo(node.ssh, action.command, password: password, timeout: 30)
                let output = (result.stdout + result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                run.outputTail = output.split(separator: "\n").map(String.init)
                run.outputTail.forEach(logOutput)
                if PowerAction.accepted(result) {
                    run.exitStatus = 0
                    append("\(node.name): \(action == .reboot ? "rebooting" : "shutting down")", .success)
                } else {
                    run.exitStatus = result.status
                    run.error = sudoFailure(result.stderr, node: node)?.message
                        ?? (output.isEmpty ? "exit status \(result.status)" : output)
                    append("\(node.name): \(run.error ?? "failed")", .failure)
                }
            } catch {
                if Task.isCancelled { run.cancelled = true } else { run.error = error.localizedDescription }
                if let message = run.error { append("\(node.name): \(message)", .failure) }
            }
            run.duration = Date().timeIntervalSince(run.started)
            await save(run)
            if run.succeeded { snapshots[node.id] = nil }
            return run.succeeded
        }
    }

    nonisolated static func names(_ nodes: [SparkNode]) -> String {
        ListFormatter.localizedString(byJoining: nodes.map(\.name))
    }

    // MARK: History

    func loadHistory() async {
        guard let store else { return }
        do {
            let decoder = JSONDecoder()
            history = try await store.records(kind: ManagementRun.recordKind, limit: 300)
                .compactMap { try? decoder.decode(ManagementRun.self, from: $0.payload) }
                .sorted { $0.started > $1.started }
        } catch {
            banner = "Couldn't load the run history: \(error.localizedDescription)"
        }
    }

    func deleteHistory(_ id: UUID) {
        guard let store else { return }
        history.removeAll { $0.id == id }
        Task {
            do { try await store.deleteRecord(id) } catch { banner = error.localizedDescription }
        }
    }

    private func save(_ run: ManagementRun) async {
        history.insert(run, at: 0)
        guard let store else { return }
        do {
            let record = StoredRecord(id: run.id, nodeID: run.nodeID, date: run.started, kind: ManagementRun.recordKind,
                                      title: run.title, payload: try JSONEncoder().encode(run))
            try await store.save(record)
        } catch {
            banner = "Couldn't save the run: \(error.localizedDescription)"
        }
    }
}
