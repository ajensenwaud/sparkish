import Foundation

/// Metrics kept in the history database, one column each.
public enum HistoryMetric: String, CaseIterable, Sendable, Identifiable {
    case cpu, memUsed, gpuUtil, gpuTemp, cpuTemp, gpuPower, gpuClock
    case netRx, netTx, qsfpRx, qsfpTx, diskRead, diskWrite

    public var id: String { rawValue }

    var column: String {
        switch self {
        case .cpu: "cpu"
        case .memUsed: "mem_used"
        case .gpuUtil: "gpu_util"
        case .gpuTemp: "gpu_temp"
        case .cpuTemp: "cpu_temp"
        case .gpuPower: "gpu_power"
        case .gpuClock: "gpu_clock"
        case .netRx: "net_rx"
        case .netTx: "net_tx"
        case .qsfpRx: "qsfp_rx"
        case .qsfpTx: "qsfp_tx"
        case .diskRead: "disk_read"
        case .diskWrite: "disk_write"
        }
    }

    public var title: String {
        switch self {
        case .cpu: "CPU Usage"
        case .memUsed: "Unified Memory Used"
        case .gpuUtil: "GPU Utilisation"
        case .gpuTemp: "GPU Temperature"
        case .cpuTemp: "CPU Temperature"
        case .gpuPower: "GPU Power"
        case .gpuClock: "GPU Clock"
        case .netRx: "Network Receive"
        case .netTx: "Network Transmit"
        case .qsfpRx: "QSFP Receive"
        case .qsfpTx: "QSFP Transmit"
        case .diskRead: "Disk Read"
        case .diskWrite: "Disk Write"
        }
    }

    /// The value of this metric in a live sample, in the unit stored in the database.
    public func value(in sample: MetricSample) -> Double? {
        switch self {
        case .cpu: sample.cpuUsage
        case .memUsed: Double(sample.memUsed)
        case .gpuUtil: sample.gpu?.utilization
        case .gpuTemp: sample.gpu?.temperature
        case .cpuTemp: sample.cpuTemperature
        case .gpuPower: sample.gpu?.powerWatts
        case .gpuClock: sample.gpu?.smClockMHz
        case .netRx: sample.netRxRate
        case .netTx: sample.netTxRate
        case .qsfpRx: sample.qsfpRxRate
        case .qsfpTx: sample.qsfpTxRate
        case .diskRead: sample.diskReadRate
        case .diskWrite: sample.diskWriteRate
        }
    }
}

/// An aggregated history bucket.
public struct HistoryPoint: Sendable, Hashable, Identifiable {
    public var time: Date
    public var average: Double
    public var minimum: Double
    public var maximum: Double
    public var id: Date { time }
}

/// A saved result of any kind (benchmark run, speed test, …). `payload` is the feature's own JSON.
public struct StoredRecord: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var nodeID: UUID?
    public var date: Date
    /// Feature-defined kind, e.g. "speed", "quality", "qsfp".
    public var kind: String
    public var title: String
    public var payload: Data

    public init(id: UUID = UUID(), nodeID: UUID?, date: Date = Date(), kind: String, title: String, payload: Data) {
        self.id = id
        self.nodeID = nodeID
        self.date = date
        self.kind = kind
        self.title = title
        self.payload = payload
    }
}

public struct StoreStatistics: Sendable {
    public var sampleCount: Int
    public var oldestSample: Date?
    public var fileSizeBytes: Int64
}

/// The SQLite database behind Sparkish: nodes, metric history, saved records and small key/value settings.
public actor HistoryStore {
    private let db: SQLiteDatabase
    public nonisolated let url: URL

    public static func defaultURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sparkish", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return support.appendingPathComponent("sparkish.sqlite")
    }

    public init(url: URL = HistoryStore.defaultURL()) throws {
        self.url = url
        db = try SQLiteDatabase(path: url.path)
        try db.execute("""
        CREATE TABLE IF NOT EXISTS nodes (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, host TEXT NOT NULL, port INTEGER NOT NULL,
            user TEXT NOT NULL, identity_file TEXT, llm_port INTEGER NOT NULL,
            sort_order INTEGER NOT NULL, created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS samples (
            node_id TEXT NOT NULL, ts REAL NOT NULL,
            cpu REAL, mem_used REAL, mem_total REAL, gpu_util REAL, gpu_temp REAL, cpu_temp REAL,
            gpu_power REAL, gpu_clock REAL, net_rx REAL, net_tx REAL, qsfp_rx REAL, qsfp_tx REAL,
            disk_read REAL, disk_write REAL
        );
        CREATE INDEX IF NOT EXISTS samples_node_ts ON samples(node_id, ts);
        CREATE TABLE IF NOT EXISTS records (
            id TEXT PRIMARY KEY, node_id TEXT, ts REAL NOT NULL, kind TEXT NOT NULL,
            title TEXT NOT NULL, payload BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS records_kind_ts ON records(kind, ts);
        CREATE TABLE IF NOT EXISTS kv (key TEXT PRIMARY KEY, value BLOB NOT NULL);
        """)
    }

    // MARK: Nodes

    public func loadNodes() throws -> [SparkNode] {
        try db.query("SELECT id, name, host, port, user, identity_file, llm_port, sort_order, created_at FROM nodes ORDER BY sort_order, created_at")
            .compactMap { row in
                guard let id = row[0].text.flatMap(UUID.init(uuidString:)) else { return nil }
                return SparkNode(
                    id: id,
                    name: row[1].text ?? "",
                    ssh: SSHTarget(host: row[2].text ?? "", port: Int(row[3].int ?? 22),
                                   user: row[4].text ?? "", identityFile: row[5].text),
                    llmPort: Int(row[6].int ?? 8000),
                    sortOrder: Int(row[7].int ?? 0),
                    createdAt: Date(timeIntervalSince1970: row[8].double ?? 0)
                )
            }
    }

    public func save(_ node: SparkNode) throws {
        try db.query("""
        INSERT INTO nodes (id, name, host, port, user, identity_file, llm_port, sort_order, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET name=excluded.name, host=excluded.host, port=excluded.port,
            user=excluded.user, identity_file=excluded.identity_file, llm_port=excluded.llm_port,
            sort_order=excluded.sort_order
        """, [
            .text(node.id.uuidString), .text(node.name), .text(node.ssh.host), .int(Int64(node.ssh.port)),
            .text(node.ssh.user), node.ssh.identityFile.map(SQLValue.text) ?? .null,
            .int(Int64(node.llmPort)), .int(Int64(node.sortOrder)), .double(node.createdAt.timeIntervalSince1970),
        ])
    }

    /// Deletes the node and its history and records.
    public func deleteNode(_ id: UUID) throws {
        try db.transaction {
            try db.query("DELETE FROM nodes WHERE id = ?", [.text(id.uuidString)])
            try db.query("DELETE FROM samples WHERE node_id = ?", [.text(id.uuidString)])
            try db.query("DELETE FROM records WHERE node_id = ?", [.text(id.uuidString)])
        }
    }

    // MARK: Samples

    public func record(_ sample: MetricSample, node: UUID) throws {
        let values: [SQLValue] = [.text(node.uuidString), .double(sample.timestamp.timeIntervalSince1970)]
            + HistoryMetric.allCases.map { metric in metric.value(in: sample).map(SQLValue.double) ?? .null }
            + [.double(Double(sample.memTotal))]
        let columns = HistoryMetric.allCases.map(\.column).joined(separator: ", ")
        let placeholders = Array(repeating: "?", count: values.count).joined(separator: ", ")
        try db.query("INSERT INTO samples (node_id, ts, \(columns), mem_total) VALUES (\(placeholders))", values)
    }

    /// Aggregates `metric` for `node` over `[from, to]` into at most `buckets` points.
    public func history(node: UUID, metric: HistoryMetric, from: Date, to: Date, buckets: Int = 300) throws -> [HistoryPoint] {
        let start = from.timeIntervalSince1970, end = to.timeIntervalSince1970
        let width = max((end - start) / Double(max(buckets, 1)), 1)
        let column = metric.column
        return try db.query("""
        SELECT CAST((ts - ?) / ? AS INTEGER) AS bucket, AVG(\(column)), MIN(\(column)), MAX(\(column))
        FROM samples WHERE node_id = ? AND ts BETWEEN ? AND ? AND \(column) IS NOT NULL
        GROUP BY bucket ORDER BY bucket
        """, [.double(start), .double(width), .text(node.uuidString), .double(start), .double(end)])
            .compactMap { row in
                guard let bucket = row[0].int, let avg = row[1].double else { return nil }
                return HistoryPoint(
                    time: Date(timeIntervalSince1970: start + (Double(bucket) + 0.5) * width),
                    average: avg, minimum: row[2].double ?? avg, maximum: row[3].double ?? avg
                )
            }
    }

    /// Deletes samples older than `date`; returns the number removed.
    @discardableResult
    public func prune(olderThan date: Date) throws -> Int {
        try db.query("DELETE FROM samples WHERE ts < ?", [.double(date.timeIntervalSince1970)])
        return Int(try db.query("SELECT changes()").first?.first?.int ?? 0)
    }

    /// Deletes all metric history (for one node, or every node), then compacts the file.
    public func clearHistory(node: UUID? = nil) throws {
        if let node {
            try db.query("DELETE FROM samples WHERE node_id = ?", [.text(node.uuidString)])
        } else {
            try db.query("DELETE FROM samples")
        }
        try db.execute("VACUUM")
    }

    public func statistics() throws -> StoreStatistics {
        let row = try db.query("SELECT COUNT(*), MIN(ts) FROM samples").first
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        let wal = (try? FileManager.default.attributesOfItem(atPath: url.path + "-wal")[.size] as? Int64) ?? 0
        return StoreStatistics(
            sampleCount: Int(row?[0].int ?? 0),
            oldestSample: row?[1].double.map(Date.init(timeIntervalSince1970:)),
            fileSizeBytes: size + wal
        )
    }

    // MARK: Records

    public func save(_ record: StoredRecord) throws {
        try db.query("INSERT OR REPLACE INTO records (id, node_id, ts, kind, title, payload) VALUES (?, ?, ?, ?, ?, ?)", [
            .text(record.id.uuidString), record.nodeID.map { .text($0.uuidString) } ?? .null,
            .double(record.date.timeIntervalSince1970), .text(record.kind), .text(record.title), .blob(record.payload),
        ])
    }

    /// Records of `kind`, newest first, optionally for one node.
    public func records(kind: String, node: UUID? = nil, limit: Int = 500) throws -> [StoredRecord] {
        var sql = "SELECT id, node_id, ts, kind, title, payload FROM records WHERE kind = ?"
        var values: [SQLValue] = [.text(kind)]
        if let node { sql += " AND node_id = ?"; values.append(.text(node.uuidString)) }
        sql += " ORDER BY ts DESC LIMIT ?"
        values.append(.int(Int64(limit)))
        return try db.query(sql, values).compactMap { row in
            guard let id = row[0].text.flatMap(UUID.init(uuidString:)) else { return nil }
            return StoredRecord(
                id: id, nodeID: row[1].text.flatMap(UUID.init(uuidString:)),
                date: Date(timeIntervalSince1970: row[2].double ?? 0),
                kind: row[3].text ?? "", title: row[4].text ?? "", payload: row[5].blob ?? Data()
            )
        }
    }

    public func deleteRecord(_ id: UUID) throws {
        try db.query("DELETE FROM records WHERE id = ?", [.text(id.uuidString)])
    }

    // MARK: Key/value

    public func data(forKey key: String) throws -> Data? {
        try db.query("SELECT value FROM kv WHERE key = ?", [.text(key)]).first?.first?.blob
    }

    public func setData(_ data: Data?, forKey key: String) throws {
        if let data {
            try db.query("INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)", [.text(key), .blob(data)])
        } else {
            try db.query("DELETE FROM kv WHERE key = ?", [.text(key)])
        }
    }

    /// Decodes a Codable value stored under `key`.
    public func value<T: Decodable & Sendable>(_ type: T.Type, forKey key: String) throws -> T? {
        guard let data = try data(forKey: key) else { return nil }
        return try JSONDecoder().decode(type, from: data)
    }

    public func setValue<T: Encodable & Sendable>(_ value: T, forKey key: String) throws {
        try setData(JSONEncoder().encode(value), forKey: key)
    }
}
