import Foundation

// MARK: - Prompts

/// Builds prompts of a requested token length from fresh random filler. Every prompt starts with a unique nonce so
/// a prefix cache can never serve it.
public struct PromptFactory: Sendable {
    /// Prompt tokens the chat template and instruction add around the filler.
    public var overheadTokens: Double
    /// Tokens per filler word, measured on the served model's tokenizer.
    public var tokensPerWord: Double

    public init(overheadTokens: Double = 40, tokensPerWord: Double = 1.3) {
        self.overheadTokens = overheadTokens
        self.tokensPerWord = tokensPerWord
    }

    static let vocabulary = """
    river mountain silver garden window morning library engine harbor lantern quiet ancient bright distant \
    village forest market signal copper winter summer orchard compass canvas thunder meadow glacier pilot \
    teacher painter doctor farmer sailor baker writer student captain merchant traveler engineer gardener \
    walks carries builds opens closes follows watches gathers repairs measures paints listens remembers \
    under over beside across through around between toward behind beyond along inside during after before \
    green golden narrow heavy gentle careful sudden patient curious honest steady hidden wooden marble \
    stone bridge tower valley island desert canyon station factory kitchen theater museum stadium bakery \
    letter journal ticket basket ladder mirror candle blanket bottle pocket button feather pebble shell \
    slowly quickly softly loudly rarely often always never nearly almost perhaps certainly together alone \
    seven twelve hundred thousand several many few every each another other second third final early late \
    clock wheel rope sail anchor cloud storm rain snow wind fire smoke light shadow color music story dream
    """.split(separator: " ").map(String.init)

    public static let decodeInstruction = """
    The notes above are random words. Ignore them and write a long, detailed, imaginative story about a \
    lighthouse keeper who discovers a hidden map. Keep writing for at least two thousand words.
    """

    /// `words` random filler words in sentence-like groups.
    public static func filler(words: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        var text = ""
        text.reserveCapacity(words * 8)
        var inSentence = 0
        for index in 0..<words {
            let word = vocabulary.randomElement(using: &generator)!
            if inSentence == 0 {
                text += word.prefix(1).uppercased() + word.dropFirst()
            } else {
                text += word
            }
            inSentence += 1
            if inSentence >= Int.random(in: 8...16, using: &generator) || index == words - 1 {
                text += ". "
                inSentence = 0
            } else {
                text += " "
            }
        }
        return text
    }

    /// A unique prompt made of `words` filler words followed by `instruction`.
    public static func prompt(words: Int, instruction: String = decodeInstruction) -> String {
        "Session \(UUID().uuidString) notes: " + filler(words: max(words, 1)) + "\n\n" + instruction
    }

    /// Filler words needed for a prompt of about `tokens` tokens.
    public func words(forTokens tokens: Int) -> Int {
        max(Int(((Double(tokens) - overheadTokens) / tokensPerWord).rounded()), 1)
    }

    public func prompt(tokens: Int) -> String { Self.prompt(words: words(forTokens: tokens)) }

    /// Measures the template overhead and tokens-per-word of `model` with two tiny requests (doubling as warm-up).
    public static func calibrate(client: OpenAIClient, model: String, thinking: ThinkingMode) async throws -> PromptFactory {
        let sampleWords = 1500
        let short = try await client.generate(GenerationRequest(
            model: model, prompt: prompt(words: 1), maxTokens: 1, temperature: 0, thinking: thinking))
        let long = try await client.generate(GenerationRequest(
            model: model, prompt: prompt(words: sampleWords + 1), maxTokens: 1, temperature: 0, thinking: thinking))
        guard !short.promptTokensEstimated, !long.promptTokensEstimated, long.promptTokens > short.promptTokens else {
            return PromptFactory()
        }
        let perWord = Double(long.promptTokens - short.promptTokens) / Double(sampleWords)
        return PromptFactory(overheadTokens: Double(short.promptTokens) - perWord, tokensPerWord: perWord)
    }
}

// MARK: - Speed

public enum SpeedBenchmark {
    /// Prompt size of the concurrency (decode) tests.
    static let decodePromptTokens = 256

    public static func run(
        client: OpenAIClient,
        node: SparkNode,
        model: ServedModel,
        settings: SpeedSettings,
        report: @escaping BenchmarkReporter
    ) async throws -> SpeedRun {
        let began = Date()
        var run = SpeedRun(nodeID: node.id, nodeName: node.name, model: model.id,
                           maxContext: model.maxContext, settings: settings)
        let sizes = settings.promptSizes.sorted()
        let levels = settings.concurrency.sorted()
        let totalSteps = Double(1 + sizes.count + levels.count)
        var step = 0.0
        func advance() { step += 1; report(.progress(step / totalSteps)) }

        report(.step("Warming up and calibrating prompt length"))
        report(.progress(0))
        let factory = try await PromptFactory.calibrate(client: client, model: model.id, thinking: settings.thinking)
        report(.log(String(format: "Tokenizer: %.2f tokens/word, %.0f tokens template overhead",
                           factory.tokensPerWord, factory.overheadTokens)))
        advance()

        for size in sizes {
            try Task.checkCancellation()
            let label = tokenLabel(size)
            if let limit = model.maxContext, size + settings.maxTokens > limit {
                let point = SpeedSizePoint(targetTokens: size, error: "Exceeds the model's \(tokenLabel(limit)) context")
                report(.log("\(label): skipped — \(point.error!)"))
                run.sizes.append(point)
                report(.speedSize(point))
                advance()
                continue
            }
            report(.step("Prefill and decode at \(label) context"))
            report(.streamsStarted(1))
            let request = GenerationRequest(
                model: model.id, prompt: factory.prompt(tokens: size), maxTokens: settings.maxTokens,
                temperature: settings.temperature, thinking: settings.thinking, ignoreEOS: settings.ignoreEOS,
                estimatedPromptTokens: size)
            let point: SpeedSizePoint
            do {
                let result = try await client.generate(request) { report(.text(stream: 0, $0)) }
                point = SpeedSizePoint(targetTokens: size, result: result)
                report(.log("\(label): \(result.promptTokens) prompt tokens"
                    + (result.cachedTokens.map { $0 > 0 ? " (\($0) cached)" : "" } ?? "")
                    + ", TTFT \(Format.milliseconds(result.ttft)), prefill \(Format.tokensPerSecond(result.prefillRate))"
                    + ", decode \(Format.tokensPerSecond(result.decodeRate)) over \(result.completionTokens) tokens"))
            } catch let error as BenchmarkError {
                if case .serverUnreachable = error { throw error }
                point = SpeedSizePoint(targetTokens: size, error: error.localizedDescription)
                report(.log("\(label): failed — \(error.localizedDescription)"))
            }
            run.sizes.append(point)
            report(.speedSize(point))
            advance()
        }

        for streams in levels {
            try Task.checkCancellation()
            report(.step("Decode with \(streams) concurrent stream\(streams == 1 ? "" : "s")"))
            let point = try await decode(client: client, model: model.id, streams: streams,
                                         promptTokens: decodePromptTokens, factory: factory,
                                         maxTokens: settings.maxTokens, temperature: settings.temperature,
                                         thinking: settings.thinking, ignoreEOS: settings.ignoreEOS, report: report)
            report(.log("\(streams)×: total \(Format.tokensPerSecond(point.totalRate)), "
                + "per stream \(Format.tokensPerSecond(point.perStreamRate))"
                + (point.failedStreams > 0 ? ", \(point.failedStreams) failed: \(point.error ?? "")" : "")))
            run.concurrency.append(point)
            report(.speedConcurrency(point))
            advance()
        }
        run.duration = Date().timeIntervalSince(began)
        return run
    }

    /// Runs `streams` simultaneous generations with fresh prompts.
    static func decode(
        client: OpenAIClient,
        model: String,
        streams: Int,
        promptTokens: Int,
        factory: PromptFactory,
        maxTokens: Int,
        temperature: Double,
        thinking: ThinkingMode,
        ignoreEOS: Bool,
        report: @escaping BenchmarkReporter
    ) async throws -> ConcurrencyPoint {
        report(.streamsStarted(streams))
        let requests = (0..<streams).map { _ in
            GenerationRequest(model: model, prompt: factory.prompt(tokens: promptTokens), maxTokens: maxTokens,
                              temperature: temperature, thinking: thinking, ignoreEOS: ignoreEOS,
                              estimatedPromptTokens: promptTokens)
        }
        var results: [GenerationResult] = []
        var errors: [Error] = []
        try await withThrowingTaskGroup(of: Result<GenerationResult, Error>.self) { group in
            for (index, request) in requests.enumerated() {
                group.addTask {
                    do {
                        return .success(try await client.generate(request) { report(.text(stream: index, $0)) })
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        return .failure(error)
                    }
                }
            }
            for try await outcome in group {
                switch outcome {
                case let .success(result): results.append(result)
                case let .failure(error): errors.append(error)
                }
            }
        }
        try Task.checkCancellation()
        if results.isEmpty, let unreachable = errors.first(where: BenchmarkError.isUnreachable) {
            throw unreachable
        }
        return ConcurrencyPoint(streams: streams, results: results, errors: errors.map(\.localizedDescription))
    }

    /// Single prefill measurement at `tokens` (used by the fleet run).
    static func prefill(
        client: OpenAIClient,
        model: String,
        tokens: Int,
        factory: PromptFactory,
        temperature: Double,
        thinking: ThinkingMode
    ) async throws -> SpeedSizePoint {
        let result = try await client.generate(GenerationRequest(
            model: model, prompt: factory.prompt(tokens: tokens), maxTokens: 16, temperature: temperature,
            thinking: thinking, estimatedPromptTokens: tokens))
        return SpeedSizePoint(targetTokens: tokens, result: result)
    }

    /// "512", "2K", "32K", "128K".
    public static func tokenLabel(_ tokens: Int) -> String {
        tokens >= 1024 && tokens % 1024 == 0 ? "\(tokens / 1024)K" : "\(tokens)"
    }
}

// MARK: - Quality

public enum QualityBenchmark {
    /// Longest reply text kept per item in saved records.
    static let replyLimit = 6000

    public static func run(
        client: OpenAIClient,
        node: SparkNode,
        model: String,
        questions: [QualityQuestion],
        settings: QualitySettings,
        report: @escaping BenchmarkReporter
    ) async throws -> QualityRun {
        let began = Date()
        var run = QualityRun(nodeID: node.id, nodeName: node.name, model: model, settings: settings)
        let total = questions.count
        let dataset = settings.dataset
        let width = max(1, min(settings.concurrency, total))
        report(.step("Evaluating \(total) \(dataset.title) questions, \(width) at a time"))
        report(.streamsStarted(width))
        report(.progress(0))

        var items: [QualityItem] = []
        var queue = questions.enumerated().makeIterator()
        var unreachable = 0
        try await withThrowingTaskGroup(of: (QualityItem, Bool).self) { group in
            func enqueue() {
                guard let (position, question) = queue.next() else { return }
                let slot = position % width
                group.addTask {
                    try await evaluate(question, slot: slot, client: client, model: model,
                                       settings: settings, report: report)
                }
            }
            for _ in 0..<width { enqueue() }
            while let (item, lostServer) = try await group.next() {
                items.append(item)
                report(.qualityItem(item))
                report(.progress(Double(items.count) / Double(total)))
                // Stop once every lane lost the server in a row instead of failing the rest one by one.
                if lostServer {
                    unreachable += 1
                    if unreachable >= width {
                        throw BenchmarkError.serverUnreachable(node: client.nodeName, port: client.remotePort)
                    }
                } else {
                    unreachable = 0
                }
                enqueue()
            }
        }
        run.items = items.sorted { $0.index < $1.index }
        run.duration = Date().timeIntervalSince(began)
        report(.log("Accuracy \(Format.percent(run.accuracy, decimals: 1)) (\(run.correctCount)/\(run.items.count))"))
        return run
    }

    static func evaluate(
        _ question: QualityQuestion,
        slot: Int,
        client: OpenAIClient,
        model: String,
        settings: QualitySettings,
        report: @escaping BenchmarkReporter
    ) async throws -> (QualityItem, unreachable: Bool) {
        let dataset = settings.dataset
        var item = QualityItem(index: question.index, question: question.question, category: question.category,
                               expected: question.answer, got: nil, correct: false, reply: "")
        let request = GenerationRequest(
            model: model, prompt: AnswerScoring.prompt(for: question, dataset: dataset),
            maxTokens: settings.maxTokens, temperature: settings.temperature, thinking: settings.thinking)
        do {
            report(.text(stream: slot, "\n\n▸ Q\(question.index): "))
            let result = try await client.generate(request) { report(.text(stream: slot, $0)) }
            let score = AnswerScoring.score(reply: result.answer, expected: question.answer, dataset: dataset)
            item.got = score.got
            item.correct = score.correct
            item.reply = String(result.answer.suffix(replyLimit))
            item.completionTokens = result.completionTokens
            item.finishReason = result.finishReason
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            item.error = error.localizedDescription
            return (item, BenchmarkError.isUnreachable(error))
        }
        return (item, false)
    }
}

// MARK: - Fleet

public enum FleetBenchmark {
    /// Prompt size of the fleet decode test.
    static let decodePromptTokens = 256

    /// Runs the same decode (and optional prefill) test on every node at once.
    public static func run(
        nodes: [SparkNode],
        settings: FleetSettings,
        report: @escaping BenchmarkReporter
    ) async throws -> FleetRun {
        let began = Date()
        var run = FleetRun(settings: settings)
        var results: [UUID: FleetNodeResult] = [:]
        for node in nodes { results[node.id] = FleetNodeResult(nodeID: node.id, nodeName: node.name) }

        struct Ready: Sendable {
            var node: SparkNode
            var client: OpenAIClient
            var model: String
            var factory: PromptFactory
        }

        // Phase 1: tunnels, model discovery and calibration on every node in parallel.
        report(.step("Connecting to \(nodes.count) Spark\(nodes.count == 1 ? "" : "s")"))
        report(.progress(0))
        var ready: [Ready] = []
        await withTaskGroup(of: (UUID, Result<Ready, Error>).self) { group in
            for node in nodes {
                group.addTask {
                    do {
                        let client = OpenAIClient(tunnel: try await LLMTunnel.open(to: node))
                        do {
                            guard let model = try await client.models().first else { throw BenchmarkError.noModels(node: node.name) }
                            let factory = try await PromptFactory.calibrate(client: client, model: model.id,
                                                                            thinking: settings.thinking)
                            return (node.id, .success(Ready(node: node, client: client, model: model.id, factory: factory)))
                        } catch {
                            client.close()
                            throw error
                        }
                    } catch {
                        return (node.id, .failure(error))
                    }
                }
            }
            for await (id, outcome) in group {
                switch outcome {
                case let .success(entry):
                    ready.append(entry)
                    results[id]?.model = entry.model
                    report(.log("\(entry.node.name): serving \(entry.model)"))
                case let .failure(error):
                    results[id]?.error = error.localizedDescription
                    report(.log("\(results[id]?.nodeName ?? "?"): \(error.localizedDescription)"))
                    if let result = results[id] { report(.fleetNode(result)) }
                }
            }
        }
        defer { for entry in ready { entry.client.close() } }
        try Task.checkCancellation()
        guard !ready.isEmpty else {
            throw BenchmarkError.dataset("No selected Spark has a reachable model server.")
        }
        report(.progress(0.2))

        // Phase 2: prefill on every node simultaneously.
        if let size = settings.prefillSize {
            report(.step("Prefill at \(SpeedBenchmark.tokenLabel(size)) on \(ready.count) Spark\(ready.count == 1 ? "" : "s") at once"))
            await withTaskGroup(of: (UUID, Result<SpeedSizePoint, Error>).self) { group in
                for entry in ready {
                    group.addTask {
                        do {
                            return (entry.node.id, .success(try await SpeedBenchmark.prefill(
                                client: entry.client, model: entry.model, tokens: size, factory: entry.factory,
                                temperature: settings.temperature, thinking: settings.thinking)))
                        } catch {
                            return (entry.node.id, .failure(error))
                        }
                    }
                }
                for await (id, outcome) in group {
                    switch outcome {
                    case let .success(point): results[id]?.prefill = point
                    case let .failure(error): results[id]?.prefill = SpeedSizePoint(targetTokens: size, error: error.localizedDescription)
                    }
                }
            }
            try Task.checkCancellation()
            report(.progress(0.4))
        }

        // Phase 3: decode on every node simultaneously; the preview shows one stream per node.
        let streams = max(1, settings.streamsPerNode)
        report(.step("Decoding \(streams) stream\(streams == 1 ? "" : "s") on each of \(ready.count) Spark\(ready.count == 1 ? "" : "s") at once"))
        report(.streamsStarted(ready.count))
        try await withThrowingTaskGroup(of: (UUID, ConcurrencyPoint).self) { group in
            for (index, entry) in ready.enumerated() {
                group.addTask {
                    let point = try await SpeedBenchmark.decode(
                        client: entry.client, model: entry.model, streams: streams,
                        promptTokens: decodePromptTokens, factory: entry.factory, maxTokens: settings.maxTokens,
                        temperature: settings.temperature, thinking: settings.thinking, ignoreEOS: settings.ignoreEOS,
                        report: { event in
                            // Re-map per-node stream 0 to the node's preview lane; drop the rest.
                            switch event {
                            case let .text(stream, text) where stream == 0: report(.text(stream: index, text))
                            case .text, .streamsStarted: break
                            default: report(event)
                            }
                        })
                    return (entry.node.id, point)
                }
            }
            for try await (id, point) in group {
                results[id]?.decode = point
                if let result = results[id] {
                    report(.fleetNode(result))
                    report(.log("\(result.nodeName): \(Format.tokensPerSecond(point.totalRate)) total"))
                }
            }
        }
        report(.progress(1))
        run.nodes = nodes.compactMap { results[$0.id] }
        run.duration = Date().timeIntervalSince(began)
        return run
    }
}
