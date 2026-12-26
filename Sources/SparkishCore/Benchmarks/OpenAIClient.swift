import Foundation

public enum BenchmarkError: LocalizedError, Sendable {
    case tunnelFailed(node: String, message: String)
    case serverUnreachable(node: String, port: Int)
    case http(status: Int, message: String)
    case noModels(node: String)
    case emptyResponse
    case dataset(String)

    /// True for errors meaning the model server can't be reached at all (as opposed to a failed request).
    public static func isUnreachable(_ error: Error) -> Bool {
        switch error as? BenchmarkError {
        case .serverUnreachable, .tunnelFailed: true
        default: false
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .tunnelFailed(node, message):
            return "Couldn't open an SSH port forward to \(node): \(message)"
        case let .serverUnreachable(node, port):
            return "No OpenAI-compatible server answered on port \(port) of \(node). Start a model server there, "
                + "or edit the Spark and set its API port to the one your server listens on."
        case let .http(status, message):
            return message.isEmpty ? "The server returned HTTP \(status)." : "Server error (HTTP \(status)): \(message)"
        case let .noModels(node):
            return "The server on \(node) lists no models."
        case .emptyResponse:
            return "The server closed the stream without generating any tokens."
        case let .dataset(message):
            return message
        }
    }
}

/// A model served by an OpenAI-compatible endpoint.
public struct ServedModel: Sendable, Hashable, Identifiable, Codable {
    public var id: String
    /// Maximum context length when the server reports it (vLLM `max_model_len`, llama.cpp `meta.n_ctx_train`).
    public var maxContext: Int?

    public init(id: String, maxContext: Int? = nil) {
        self.id = id
        self.maxContext = maxContext
    }
}

/// `chat_template_kwargs.enable_thinking` control.
public enum ThinkingMode: String, Sendable, Codable, CaseIterable, Identifiable {
    case serverDefault, on, off
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .serverDefault: "Server default"
        case .on: "Thinking on"
        case .off: "Thinking off"
        }
    }

    var enableThinking: Bool? {
        switch self {
        case .serverDefault: nil
        case .on: true
        case .off: false
        }
    }
}

public struct ChatMessage: Sendable, Codable, Hashable {
    public var role: String
    public var content: String

    public init(role: String = "user", content: String) {
        self.role = role
        self.content = content
    }
}

public struct GenerationRequest: Sendable {
    public var model: String
    public var messages: [ChatMessage]
    public var maxTokens: Int
    public var temperature: Double
    public var thinking: ThinkingMode
    /// Asks the server to keep generating past EOS (vLLM / SGLang / llama.cpp extension) for fixed-length decode tests.
    public var ignoreEOS: Bool
    /// Prompt size to report when the server returns no usage.
    public var estimatedPromptTokens: Int?

    public init(model: String, prompt: String, maxTokens: Int, temperature: Double, thinking: ThinkingMode,
                ignoreEOS: Bool = false, estimatedPromptTokens: Int? = nil) {
        self.model = model
        self.messages = [ChatMessage(content: prompt)]
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.thinking = thinking
        self.ignoreEOS = ignoreEOS
        self.estimatedPromptTokens = estimatedPromptTokens
    }

    struct Body: Encodable {
        struct StreamOptions: Encodable {
            var include_usage = true
        }

        struct TemplateKwargs: Encodable {
            var enable_thinking: Bool
        }

        var model: String
        var messages: [ChatMessage]
        var max_tokens: Int
        var temperature: Double
        var stream = true
        var stream_options = StreamOptions()
        var chat_template_kwargs: TemplateKwargs?
        var ignore_eos: Bool?
    }

    func body() throws -> Data {
        try JSONEncoder().encode(Body(
            model: model, messages: messages, max_tokens: maxTokens, temperature: temperature,
            chat_template_kwargs: thinking.enableThinking.map { Body.TemplateKwargs(enable_thinking: $0) },
            ignore_eos: ignoreEOS ? true : nil
        ))
    }
}

/// Timing and token accounting of one streamed completion.
public struct GenerationResult: Sendable, Codable, Hashable {
    public var promptTokens: Int
    /// True when the server sent no usage and `promptTokens` is an estimate.
    public var promptTokensEstimated: Bool
    public var completionTokens: Int
    public var cachedTokens: Int?
    public var start: Date
    public var firstToken: Date
    public var lastToken: Date
    public var end: Date
    public var content: String
    public var reasoning: String
    public var finishReason: String?

    /// Seconds from sending the request to the first content or reasoning delta.
    public var ttft: Double { firstToken.timeIntervalSince(start) }
    public var decodeTime: Double { lastToken.timeIntervalSince(firstToken) }
    public var totalTime: Double { end.timeIntervalSince(start) }

    /// (completion_tokens − 1) / (t_last − t_first): the first token belongs to prefill.
    public var decodeRate: Double? {
        guard completionTokens > 1, decodeTime > 0 else { return nil }
        return Double(completionTokens - 1) / decodeTime
    }

    /// prompt_tokens / TTFT.
    public var prefillRate: Double? {
        guard promptTokens > 0, ttft > 0 else { return nil }
        return Double(promptTokens) / ttft
    }

    /// The answer text: content, or the reasoning when the model never left its thinking block.
    public var answer: String { content.isEmpty ? reasoning : content }
}

/// Accumulates stream chunks into a `GenerationResult`; separated from networking for testing.
public struct GenerationMeter: Sendable {
    public let start: Date
    public private(set) var firstToken: Date?
    public private(set) var lastToken: Date?
    public private(set) var content = ""
    public private(set) var reasoning = ""
    public private(set) var deltaCount = 0
    public private(set) var usage: ChatChunk.Usage?
    public private(set) var finishReason: String?

    public init(start: Date) { self.start = start }

    /// Applies a chunk received at `time`; returns the new text (reasoning then content) for previews.
    @discardableResult
    public mutating func apply(_ chunk: ChatChunk, at time: Date) -> String {
        if let usage = chunk.usage { self.usage = usage }
        if let reason = chunk.finishReason { finishReason = reason }
        let thought = chunk.reasoning, text = chunk.content
        guard !thought.isEmpty || !text.isEmpty else { return "" }
        if firstToken == nil { firstToken = time }
        lastToken = time
        deltaCount += 1
        reasoning += thought
        content += text
        return thought + text
    }

    public func result(end: Date, estimatedPromptTokens: Int) throws -> GenerationResult {
        guard let firstToken, let lastToken else { throw BenchmarkError.emptyResponse }
        let prompt = usage?.promptTokens
        return GenerationResult(
            promptTokens: prompt ?? estimatedPromptTokens,
            promptTokensEstimated: prompt == nil,
            completionTokens: usage?.completionTokens ?? deltaCount,
            cachedTokens: usage?.promptTokensDetails?.cachedTokens,
            start: start, firstToken: firstToken, lastToken: lastToken, end: end,
            content: content, reasoning: reasoning, finishReason: finishReason
        )
    }
}

/// Minimal OpenAI-compatible client (`/v1/models`, streaming `/v1/chat/completions`) over an `LLMTunnel`.
public final class OpenAIClient: Sendable {
    public let baseURL: URL
    public let nodeName: String
    public let remotePort: Int
    private let session: URLSession
    private let tunnel: LLMTunnel?

    public init(tunnel: LLMTunnel) {
        self.tunnel = tunnel
        baseURL = tunnel.baseURL
        nodeName = tunnel.nodeName
        remotePort = tunnel.remotePort
        session = Self.makeSession()
    }

    public init(baseURL: URL, nodeName: String, remotePort: Int) {
        tunnel = nil
        self.baseURL = baseURL
        self.nodeName = nodeName
        self.remotePort = remotePort
        session = Self.makeSession()
    }

    deinit { session.finishTasksAndInvalidate() }

    /// Cancels outstanding requests and tears down the tunnel.
    public func close() {
        session.invalidateAndCancel()
        tunnel?.close()
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 900
        config.timeoutIntervalForResource = 3600
        config.httpMaximumConnectionsPerHost = 128
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }

    // MARK: Models

    private struct ModelList: Decodable {
        struct Entry: Decodable {
            struct Meta: Decodable {
                var n_ctx_train: Int?
                var n_ctx: Int?
            }

            var id: String
            var max_model_len: Int?
            var context_length: Int?
            var meta: Meta?
        }

        var data: [Entry]
    }

    public func models() async throws -> [ServedModel] {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/models"))
        request.timeoutInterval = 20
        let (data, response) = try await mapErrors { try await self.session.data(for: request) }
        try check(response, body: data)
        guard let list = try? JSONDecoder().decode(ModelList.self, from: data) else {
            throw BenchmarkError.serverUnreachable(node: nodeName, port: remotePort)
        }
        let models = list.data.map {
            ServedModel(id: $0.id, maxContext: $0.max_model_len ?? $0.context_length ?? $0.meta?.n_ctx ?? $0.meta?.n_ctx_train)
        }
        guard !models.isEmpty else { throw BenchmarkError.noModels(node: nodeName) }
        return models
    }

    // MARK: Chat

    /// Streams a chat completion, calling `onText` with each new reasoning/content fragment.
    public func generate(
        _ generation: GenerationRequest,
        onText: @Sendable (String) -> Void = { _ in }
    ) async throws -> GenerationResult {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try generation.body()

        let start = Date()
        let (bytes, response) = try await mapErrors { try await self.session.bytes(for: request) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count > 65536 { break }
            }
            try check(response, body: body)
        }

        var meter = GenerationMeter(start: start)
        var parser = SSEParser()
        var events: [String] = []
        func handle(_ payloads: [String]) throws -> Bool {
            let now = Date()
            for payload in payloads {
                guard let chunk = try decodeChunk(payload) else { return true }
                if let error = chunk.error {
                    throw BenchmarkError.http(status: 200, message: error.message ?? "Stream error")
                }
                let text = meter.apply(chunk, at: now)
                if !text.isEmpty { onText(text) }
            }
            return false
        }
        do {
            streaming: for try await byte in bytes {
                parser.feed(byte, into: &events)
                if !events.isEmpty {
                    let done = try handle(events)
                    events.removeAll(keepingCapacity: true)
                    if done { break streaming }
                }
            }
            _ = try handle(parser.finish())
        } catch let error as URLError where error.code != .cancelled {
            throw mapped(error)
        }
        try Task.checkCancellation()
        let estimate = generation.estimatedPromptTokens
            ?? generation.messages.reduce(0) { $0 + $1.content.utf8.count } / 4
        return try meter.result(end: Date(), estimatedPromptTokens: estimate)
    }

    private func decodeChunk(_ payload: String) throws -> ChatChunk? {
        do {
            return try ChatChunk.decode(payload)
        } catch {
            throw BenchmarkError.http(status: 200, message: "Unreadable stream event: \(payload.prefix(200))")
        }
    }

    // MARK: Errors

    private func check(_ response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        if http.statusCode == 404 && body.isEmpty {
            throw BenchmarkError.serverUnreachable(node: nodeName, port: remotePort)
        }
        throw BenchmarkError.http(status: http.statusCode, message: Self.errorMessage(in: body))
    }

    /// Extracts `error.message` / `message` / `detail` from an error body, else its text.
    static func errorMessage(in body: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let error = object["error"] as? [String: Any], let message = error["message"] as? String { return message }
            if let message = object["error"] as? String { return message }
            if let message = object["message"] as? String { return message }
            if let detail = object["detail"] as? String { return detail }
        }
        return String(decoding: body.prefix(500), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func mapErrors<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as URLError {
            throw mapped(error)
        }
    }

    private func mapped(_ error: URLError) -> Error {
        switch error.code {
        case .cancelled:
            return CancellationError()
        case .cannotConnectToHost, .networkConnectionLost, .badServerResponse, .cannotParseResponse,
             .zeroByteResource, .notConnectedToInternet, .cannotFindHost:
            return BenchmarkError.serverUnreachable(node: nodeName, port: remotePort)
        default:
            return error
        }
    }
}
