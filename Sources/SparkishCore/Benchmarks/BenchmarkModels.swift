import Foundation

// MARK: - Settings

public struct SpeedSettings: Codable, Sendable, Hashable {
    /// Every prompt size the UI offers.
    public static let availablePromptSizes = [512, 1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072]
    public static let availableConcurrency = [1, 2, 4, 8, 16, 32]

    public var promptSizes: [Int] = [512, 2048, 8192, 16384, 32768]
    public var maxTokens = 256
    public var temperature = 0.7
    public var thinking: ThinkingMode = .off
    public var concurrency: [Int] = [1, 2, 4]
    /// Keep decoding past EOS so every stream produces exactly `maxTokens`.
    public var ignoreEOS = true

    public init() {}
}

public struct QualitySettings: Codable, Sendable, Hashable {
    public static let availableSampleCounts = [25, 50, 100, 250, 500]

    public var dataset: QualityDataset = .gsm8k
    public var sampleCount = 50
    public var concurrency = 4
    public var maxTokens = 2048
    public var temperature = 0.0
    public var thinking: ThinkingMode = .off

    public init() {}
}

public struct FleetSettings: Codable, Sendable, Hashable {
    public var maxTokens = 256
    public var temperature = 0.7
    public var thinking: ThinkingMode = .off
    public var streamsPerNode = 1
    public var ignoreEOS = true
    /// Also measure prefill at this prompt size; `nil` skips it.
    public var prefillSize: Int? = 8192

    public init() {}
}

// MARK: - Speed results

public struct SpeedSizePoint: Codable, Sendable, Hashable, Identifiable {
    public var targetTokens: Int
    public var promptTokens: Int?
    public var promptTokensEstimated = false
    public var cachedTokens: Int?
    public var ttft: Double?
    public var prefillRate: Double?
    public var decodeRate: Double?
    public var completionTokens: Int?
    public var error: String?
    public var id: Int { targetTokens }

    public init(targetTokens: Int, error: String) {
        self.targetTokens = targetTokens
        self.error = error
    }

    public init(targetTokens: Int, result: GenerationResult) {
        self.targetTokens = targetTokens
        promptTokens = result.promptTokens
        promptTokensEstimated = result.promptTokensEstimated
        cachedTokens = result.cachedTokens
        ttft = result.ttft
        prefillRate = result.prefillRate
        decodeRate = result.decodeRate
        completionTokens = result.completionTokens
    }
}

public struct ConcurrencyPoint: Codable, Sendable, Hashable, Identifiable {
    public var streams: Int
    /// Sum of the per-stream decode rates.
    public var totalRate: Double?
    /// Mean per-stream decode rate.
    public var perStreamRate: Double?
    public var minPerStreamRate: Double?
    /// All completion tokens over the wall time from the first request to the last token.
    public var wallThroughput: Double?
    public var meanTTFT: Double?
    public var completionTokens: Int
    public var failedStreams: Int
    public var error: String?
    public var id: Int { streams }

    public init(streams: Int, results: [GenerationResult], errors: [String]) {
        self.streams = streams
        let rates = results.compactMap(\.decodeRate)
        totalRate = rates.isEmpty ? nil : rates.reduce(0, +)
        perStreamRate = rates.isEmpty ? nil : rates.reduce(0, +) / Double(rates.count)
        minPerStreamRate = rates.min()
        completionTokens = results.reduce(0) { $0 + $1.completionTokens }
        if let start = results.map(\.start).min(), let end = results.map(\.lastToken).max(), end > start {
            wallThroughput = Double(completionTokens) / end.timeIntervalSince(start)
        }
        meanTTFT = results.isEmpty ? nil : results.reduce(0) { $0 + $1.ttft } / Double(results.count)
        failedStreams = errors.count
        error = errors.first
    }
}

public struct SpeedRun: Codable, Sendable, Hashable, Identifiable {
    public var id = UUID()
    public var date = Date()
    public var nodeID: UUID
    public var nodeName: String
    public var model: String
    public var maxContext: Int?
    public var settings: SpeedSettings
    public var sizes: [SpeedSizePoint] = []
    public var concurrency: [ConcurrencyPoint] = []
    public var duration: Double = 0

    public init(nodeID: UUID, nodeName: String, model: String, maxContext: Int?, settings: SpeedSettings) {
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.model = model
        self.maxContext = maxContext
        self.settings = settings
    }

    /// Decode rate of the single-stream run, else of the smallest context.
    public var headlineDecodeRate: Double? {
        concurrency.first { $0.streams == 1 }?.perStreamRate ?? sizes.lazy.compactMap(\.decodeRate).first
    }

    public var peakPrefillRate: Double? { sizes.compactMap(\.prefillRate).max() }
}

// MARK: - Quality results

public struct QualityItem: Codable, Sendable, Hashable, Identifiable {
    public var index: Int
    public var question: String
    public var category: String?
    public var expected: String
    public var got: String?
    public var correct: Bool
    /// The model's answer text (trimmed to keep records small).
    public var reply: String
    public var completionTokens: Int?
    public var finishReason: String?
    public var error: String?
    public var id: Int { index }
}

public struct CategoryScore: Codable, Sendable, Hashable, Identifiable {
    public var category: String
    public var correct: Int
    public var total: Int
    public var id: String { category }
    public var accuracy: Double { total == 0 ? 0 : Double(correct) / Double(total) }
}

public struct QualityRun: Codable, Sendable, Hashable, Identifiable {
    public var id = UUID()
    public var date = Date()
    public var nodeID: UUID
    public var nodeName: String
    public var model: String
    public var settings: QualitySettings
    public var items: [QualityItem] = []
    public var duration: Double = 0

    public init(nodeID: UUID, nodeName: String, model: String, settings: QualitySettings) {
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.model = model
        self.settings = settings
    }

    public var correctCount: Int { items.lazy.filter(\.correct).count }
    public var accuracy: Double { items.isEmpty ? 0 : Double(correctCount) / Double(items.count) }
    public var completionTokens: Int { items.reduce(0) { $0 + ($1.completionTokens ?? 0) } }

    public var categories: [CategoryScore] {
        var scores: [String: CategoryScore] = [:]
        for item in items {
            guard let category = item.category else { continue }
            scores[category, default: CategoryScore(category: category, correct: 0, total: 0)].total += 1
            if item.correct { scores[category]!.correct += 1 }
        }
        return scores.values.sorted { $0.category < $1.category }
    }
}

// MARK: - Fleet results

public struct FleetNodeResult: Codable, Sendable, Hashable, Identifiable {
    public var nodeID: UUID
    public var nodeName: String
    public var model: String?
    public var decode: ConcurrencyPoint?
    public var prefill: SpeedSizePoint?
    public var error: String?
    public var id: UUID { nodeID }

    public init(nodeID: UUID, nodeName: String) {
        self.nodeID = nodeID
        self.nodeName = nodeName
    }
}

public struct FleetRun: Codable, Sendable, Hashable, Identifiable {
    public var id = UUID()
    public var date = Date()
    public var settings: FleetSettings
    public var nodes: [FleetNodeResult] = []
    public var duration: Double = 0

    public init(settings: FleetSettings) { self.settings = settings }

    public var aggregateDecodeRate: Double {
        nodes.reduce(0) { $0 + ($1.decode?.totalRate ?? 0) }
    }

    public var aggregatePrefillRate: Double? {
        let rates = nodes.compactMap { $0.prefill?.prefillRate }
        return rates.isEmpty ? nil : rates.reduce(0, +)
    }
}

// MARK: - Records

public enum BenchmarkKind: String, Sendable, CaseIterable, Identifiable, Codable {
    case speed = "bench.speed"
    case quality = "bench.quality"
    case fleet = "bench.fleet"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .speed: "Speed"
        case .quality: "Quality"
        case .fleet: "Fleet"
        }
    }
}

/// A decoded saved benchmark.
public enum BenchmarkResult: Sendable, Hashable {
    case speed(SpeedRun)
    case quality(QualityRun)
    case fleet(FleetRun)

    public var kind: BenchmarkKind {
        switch self {
        case .speed: .speed
        case .quality: .quality
        case .fleet: .fleet
        }
    }

    public var id: UUID {
        switch self {
        case let .speed(run): run.id
        case let .quality(run): run.id
        case let .fleet(run): run.id
        }
    }

    public var date: Date {
        switch self {
        case let .speed(run): run.date
        case let .quality(run): run.date
        case let .fleet(run): run.date
        }
    }

    public var nodeID: UUID? {
        switch self {
        case let .speed(run): run.nodeID
        case let .quality(run): run.nodeID
        case .fleet: nil
        }
    }

    public var title: String {
        switch self {
        case let .speed(run): "\(run.model) on \(run.nodeName)"
        case let .quality(run): "\(run.settings.dataset.title) · \(run.model) on \(run.nodeName)"
        case let .fleet(run): "Fleet · \(run.nodes.count) Spark\(run.nodes.count == 1 ? "" : "s")"
        }
    }

    public func record() throws -> StoredRecord {
        let encoder = JSONEncoder()
        let payload: Data
        switch self {
        case let .speed(run): payload = try encoder.encode(run)
        case let .quality(run): payload = try encoder.encode(run)
        case let .fleet(run): payload = try encoder.encode(run)
        }
        return StoredRecord(id: id, nodeID: nodeID, date: date, kind: kind.rawValue, title: title, payload: payload)
    }

    public init?(record: StoredRecord) {
        let decoder = JSONDecoder()
        switch BenchmarkKind(rawValue: record.kind) {
        case .speed: guard let run = try? decoder.decode(SpeedRun.self, from: record.payload) else { return nil }; self = .speed(run)
        case .quality: guard let run = try? decoder.decode(QualityRun.self, from: record.payload) else { return nil }; self = .quality(run)
        case .fleet: guard let run = try? decoder.decode(FleetRun.self, from: record.payload) else { return nil }; self = .fleet(run)
        case nil: return nil
        }
    }
}

// MARK: - Progress

/// Progress events streamed from a running suite to the UI.
public enum BenchmarkEvent: Sendable {
    /// Human-readable description of the current step; also logged.
    case step(String)
    case log(String)
    /// Overall completion fraction 0…1.
    case progress(Double)
    /// New requests are starting on `streams` streams; clear the live preview.
    case streamsStarted(Int)
    /// A fragment of generated text on stream `stream`.
    case text(stream: Int, String)
    case speedSize(SpeedSizePoint)
    case speedConcurrency(ConcurrencyPoint)
    case qualityItem(QualityItem)
    case fleetNode(FleetNodeResult)
}

public typealias BenchmarkReporter = @Sendable (BenchmarkEvent) -> Void
