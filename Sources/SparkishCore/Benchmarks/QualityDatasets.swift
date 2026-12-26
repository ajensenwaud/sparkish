import Foundation

public enum QualityDataset: String, Codable, Sendable, CaseIterable, Identifiable {
    case gsm8k
    case mmluPro

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .gsm8k: "GSM8K"
        case .mmluPro: "MMLU-Pro"
        }
    }

    public var summary: String {
        switch self {
        case .gsm8k: "Grade-school maths word problems, scored on the final number."
        case .mmluPro: "Ten-option multiple choice across 14 disciplines, scored on the letter."
        }
    }

    var hubName: String {
        switch self {
        case .gsm8k: "openai/gsm8k"
        case .mmluPro: "TIGER-Lab/MMLU-Pro"
        }
    }

    var config: String {
        switch self {
        case .gsm8k: "main"
        case .mmluPro: "default"
        }
    }

    var split: String { "test" }
}

/// One evaluation item, reduced to what prompting and scoring need.
public struct QualityQuestion: Codable, Sendable, Hashable {
    public var index: Int
    public var question: String
    /// MMLU-Pro options, in letter order.
    public var options: [String]
    /// Normalised number (GSM8K) or letter (MMLU-Pro).
    public var answer: String
    public var category: String?

    public init(index: Int, question: String, options: [String] = [], answer: String, category: String? = nil) {
        self.index = index
        self.question = question
        self.options = options
        self.answer = answer
        self.category = category
    }
}

// MARK: - Download & cache

/// Fetches evaluation sets from the Hugging Face datasets-server rows API and caches them as compact JSON in
/// `~/Library/Application Support/Sparkish/datasets/`.
public enum DatasetLibrary {
    static let pageSize = 100

    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sparkish/datasets", isDirectory: true)
    }

    static func cacheURL(_ dataset: QualityDataset) -> URL {
        directory.appendingPathComponent("\(dataset.rawValue)-\(dataset.config)-\(dataset.split).json")
    }

    public static func isCached(_ dataset: QualityDataset) -> Bool {
        FileManager.default.fileExists(atPath: cacheURL(dataset).path)
    }

    /// The whole split, from cache or downloaded. `progress(done, total)` reports pages.
    public static func load(
        _ dataset: QualityDataset,
        progress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> [QualityQuestion] {
        let url = cacheURL(dataset)
        if let data = try? Data(contentsOf: url),
           let cached = try? JSONDecoder().decode([QualityQuestion].self, from: data), !cached.isEmpty {
            return cached
        }
        let questions = try await download(dataset, progress: progress)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(questions).write(to: url, options: .atomic)
        return questions
    }

    private struct RowsPage<Row: Decodable & Sendable>: Decodable, Sendable {
        struct Entry: Decodable, Sendable {
            var row_idx: Int
            var row: Row
        }

        var rows: [Entry]
        var num_rows_total: Int?
    }

    private struct GSM8KRow: Decodable, Sendable {
        var question: String
        var answer: String
    }

    private struct MMLUProRow: Decodable, Sendable {
        var question: String
        var options: [String]
        var answer: String
        var category: String
    }

    private static func download(
        _ dataset: QualityDataset,
        progress: @Sendable (Int, Int) -> Void
    ) async throws -> [QualityQuestion] {
        switch dataset {
        case .gsm8k:
            return try await downloadRows(dataset, row: GSM8KRow.self, progress: progress).compactMap { index, row in
                guard let answer = AnswerScoring.gsm8kReference(row.answer) else { return nil }
                return QualityQuestion(index: index, question: row.question, answer: answer)
            }
        case .mmluPro:
            return try await downloadRows(dataset, row: MMLUProRow.self, progress: progress).compactMap { index, row in
                let letter = row.answer.trimmingCharacters(in: .whitespaces).uppercased()
                guard letter.count == 1, AnswerScoring.letters.contains(letter), !row.options.isEmpty else { return nil }
                return QualityQuestion(index: index, question: row.question, options: row.options,
                                       answer: letter, category: row.category)
            }
        }
    }

    private static func downloadRows<Row: Decodable & Sendable>(
        _ dataset: QualityDataset,
        row: Row.Type,
        progress: @Sendable (Int, Int) -> Void
    ) async throws -> [(Int, Row)] {
        let first = try await fetchPage(dataset, offset: 0, row: Row.self)
        guard let total = first.num_rows_total, total > 0 else {
            throw BenchmarkError.dataset("The datasets server returned no rows for \(dataset.hubName).")
        }
        let offsets = Array(stride(from: pageSize, to: total, by: pageSize))
        let pageCount = offsets.count + 1
        var rows = first.rows.map { ($0.row_idx, $0.row) }
        var done = 1
        progress(done, pageCount)
        // A few pages in flight at once: fast, but polite to the public API.
        var pending = offsets[...]
        try await withThrowingTaskGroup(of: RowsPage<Row>.self) { group in
            for _ in 0..<4 {
                guard let offset = pending.popFirst() else { break }
                group.addTask { try await fetchPage(dataset, offset: offset, row: Row.self) }
            }
            while let page = try await group.next() {
                rows += page.rows.map { ($0.row_idx, $0.row) }
                done += 1
                progress(done, pageCount)
                if let offset = pending.popFirst() {
                    group.addTask { try await fetchPage(dataset, offset: offset, row: Row.self) }
                }
            }
        }
        return rows.sorted { $0.0 < $1.0 }
    }

    private static func fetchPage<Row: Decodable & Sendable>(
        _ dataset: QualityDataset,
        offset: Int,
        row: Row.Type
    ) async throws -> RowsPage<Row> {
        var components = URLComponents(string: "https://datasets-server.huggingface.co/rows")!
        components.queryItems = [
            URLQueryItem(name: "dataset", value: dataset.hubName),
            URLQueryItem(name: "config", value: dataset.config),
            URLQueryItem(name: "split", value: dataset.split),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "length", value: String(pageSize)),
        ]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 60
        var attempt = 0
        while true {
            attempt += 1
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 {
                do {
                    return try JSONDecoder().decode(RowsPage<Row>.self, from: data)
                } catch {
                    throw BenchmarkError.dataset("Unexpected response from the datasets server for \(dataset.hubName).")
                }
            }
            // Rate limiting and transient server errors: back off and retry.
            if (status == 429 || status >= 500), attempt < 5 {
                try await Task.sleep(for: .seconds(Double(attempt) * 2))
                continue
            }
            throw BenchmarkError.dataset("Downloading \(dataset.title) failed (HTTP \(status)): "
                + OpenAIClient.errorMessage(in: data))
        }
    }

    // MARK: Sampling

    /// A deterministic sample: a fixed-seed shuffle of the whole split, so a smaller sample is a prefix of a larger one.
    public static func sample(_ questions: [QualityQuestion], count: Int, seed: UInt64 = 0x5EED_2025) -> [QualityQuestion] {
        var generator = SplitMix64(seed: seed)
        var shuffled = questions
        shuffled.shuffle(using: &generator)
        return Array(shuffled.prefix(count))
    }
}

/// Small, stable PRNG (`shuffle` must give the same order on every run and OS version).
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Prompts & scoring

public enum AnswerScoring {
    static let letters = (0..<10).map { String(UnicodeScalar(UInt8(65 + $0))) }

    public static func prompt(for question: QualityQuestion, dataset: QualityDataset) -> String {
        switch dataset {
        case .gsm8k:
            return """
            Solve the following math word problem. Reason step by step, then write the final answer as a plain \
            number on the last line in the form "#### <number>".

            Question: \(question.question)
            """
        case .mmluPro:
            let options = question.options.enumerated()
                .map { "\(letters[$0.offset]). \($0.element)" }
                .joined(separator: "\n")
            let subject = question.category.map { " about \($0)" } ?? ""
            return """
            The following is a multiple choice question\(subject). Think step by step and then finish your answer \
            with "The answer is (X)" where X is the correct letter choice.

            Question: \(question.question)
            Options:
            \(options)
            """
        }
    }

    /// Extracts the reply's answer and compares it with the reference.
    public static func score(reply: String, expected: String, dataset: QualityDataset) -> (got: String?, correct: Bool) {
        switch dataset {
        case .gsm8k:
            let got = gsm8kPrediction(reply)
            return (got, got != nil && got == normalizeNumber(expected))
        case .mmluPro:
            let got = mmluProPrediction(reply)
            return (got, got != nil && got == expected.uppercased())
        }
    }

    /// The number after `####` in a GSM8K reference solution, normalised.
    public static func gsm8kReference(_ answer: String) -> String? {
        guard let range = answer.range(of: "####", options: .backwards) else { return nil }
        return firstNumber(in: answer[range.upperBound...])
    }

    /// The final number of a reply: after the last `####`, else in the last `\boxed{}`, else after the last
    /// "answer is"/"Answer:", else the last number in the text.
    public static func gsm8kPrediction(_ reply: String) -> String? {
        let text = stripThinking(reply)
        if let range = text.range(of: "####", options: .backwards), let number = firstNumber(in: text[range.upperBound...]) {
            return number
        }
        if let boxed = text.matches(of: #/\\boxed\{([^{}]*)\}/#).last, let number = firstNumber(in: boxed.output.1) {
            return number
        }
        if let marker = text.matches(of: #/(?i)answer(?:\s+is|:)/#).last,
           let number = firstNumber(in: text[marker.range.upperBound...]) {
            return number
        }
        return text.matches(of: numberPattern).last.flatMap { normalizeNumber(String($0.output)) }
    }

    /// MMLU-Pro letter, following the reference harness: "answer is (X)", then "Answer: X", then `\boxed{X}`,
    /// then the last standalone capital A–J.
    public static func mmluProPrediction(_ reply: String) -> String? {
        let text = stripThinking(reply)
        if let match = text.matches(of: #/(?i:answer\s+is)\s*:?\s*\**\(?([A-J])\)?(?![A-Za-z])/#).last {
            return String(match.output.1)
        }
        if let match = text.matches(of: #/(?i:answer)\s*:\s*\**\(?([A-J])\)?(?![A-Za-z])/#).last {
            return String(match.output.1)
        }
        if let match = text.matches(of: #/\\boxed\{\s*(?:\\text\{)?\(?([A-J])\)?/#).last {
            return String(match.output.1)
        }
        if let match = text.matches(of: #/\b([A-J])\b/#).last {
            return String(match.output.1)
        }
        return nil
    }

    /// Canonical number text: no thousands separators, currency or trailing zeros (`1,000.50` → `1000.5`).
    public static func normalizeNumber(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: "\u{2212}", with: "-")
            .replacingOccurrences(of: " ", with: "")
        while text.hasSuffix(".") { text.removeLast() }
        if text.hasPrefix("+") { text.removeFirst() }
        guard !text.isEmpty, let decimal = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
              text.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }) else { return nil }
        return NSDecimalNumber(decimal: decimal).stringValue
    }

    static var numberPattern: Regex<Substring> { #/[-\u{2212}]?\$?\d[\d,]*(?:\.\d+)?/# }

    static func firstNumber(in text: Substring) -> String? {
        text.firstMatch(of: numberPattern).flatMap { normalizeNumber(String($0.output)) }
    }

    /// Drops an inline `<think>…</think>` block some servers leave in the content.
    static func stripThinking(_ reply: String) -> String {
        if let end = reply.range(of: "</think>", options: .backwards) {
            return String(reply[end.upperBound...])
        }
        return reply
    }
}
