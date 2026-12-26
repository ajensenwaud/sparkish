import Foundation

/// Incremental Server-Sent Events parser (WHATWG event-stream rules, `data` field only).
///
/// Feed it raw bytes as they arrive; it yields one payload per dispatched event. Multi-line `data:` fields are
/// joined with `\n`, comments (`:`) and other fields are ignored, CRLF and LF line endings are both accepted.
public struct SSEParser: Sendable {
    private var line: [UInt8] = []
    private var data: [String] = []
    private var lastWasCR = false

    public init() {}

    /// Consumes `bytes` and returns the payloads of every event completed by them.
    public mutating func feed<S: Sequence>(_ bytes: S) -> [String] where S.Element == UInt8 {
        var events: [String] = []
        for byte in bytes { feed(byte, into: &events) }
        return events
    }

    /// Consumes one byte, appending a payload to `events` when it completes an event.
    public mutating func feed(_ byte: UInt8, into events: inout [String]) {
        switch byte {
        case 0x0A: // LF
            if lastWasCR { lastWasCR = false; return }
            endLine(into: &events)
        case 0x0D: // CR
            lastWasCR = true
            endLine(into: &events)
        default:
            lastWasCR = false
            line.append(byte)
        }
    }

    /// Flushes a trailing event that was not followed by a blank line (stream closed early).
    public mutating func finish() -> [String] {
        var events: [String] = []
        if !line.isEmpty { endLine(into: &events) }
        if !data.isEmpty {
            events.append(data.joined(separator: "\n"))
            data.removeAll()
        }
        return events
    }

    private mutating func endLine(into events: inout [String]) {
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty {
            if !data.isEmpty {
                events.append(data.joined(separator: "\n"))
                data.removeAll(keepingCapacity: true)
            }
            return
        }
        if line.first == 0x3A { return } // ":" comment / keep-alive
        let text = String(decoding: line, as: UTF8.self)
        let field: Substring, value: Substring
        if let colon = text.firstIndex(of: ":") {
            field = text[..<colon]
            var rest = text[text.index(after: colon)...]
            if rest.first == " " { rest = rest.dropFirst() }
            value = rest
        } else {
            field = Substring(text)
            value = ""
        }
        if field == "data" { data.append(String(value)) }
    }
}

/// One decoded `chat.completion.chunk` of an OpenAI-compatible stream.
public struct ChatChunk: Decodable, Sendable {
    public struct Choice: Decodable, Sendable {
        public var delta: Delta?
        public var finishReason: String?

        enum CodingKeys: String, CodingKey {
            case delta
            case finishReason = "finish_reason"
        }
    }

    public struct Delta: Decodable, Sendable {
        public var content: String?
        /// `reasoning_content` (vLLM ≤ 0.10, SGLang, llama.cpp) or `reasoning` (newer vLLM).
        public var reasoning: String?

        enum CodingKeys: String, CodingKey {
            case content
            case reasoningContent = "reasoning_content"
            case reasoning
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            content = try c.decodeIfPresent(String.self, forKey: .content)
            reasoning = try c.decodeIfPresent(String.self, forKey: .reasoningContent)
                ?? c.decodeIfPresent(String.self, forKey: .reasoning)
        }
    }

    public struct Usage: Decodable, Sendable, Hashable {
        public struct PromptDetails: Decodable, Sendable, Hashable {
            public var cachedTokens: Int?
            enum CodingKeys: String, CodingKey { case cachedTokens = "cached_tokens" }
        }

        public var promptTokens: Int?
        public var completionTokens: Int?
        public var promptTokensDetails: PromptDetails?

        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens"
            case completionTokens = "completion_tokens"
            case promptTokensDetails = "prompt_tokens_details"
        }
    }

    public struct APIError: Decodable, Sendable {
        public var message: String?
        public init(message: String?) { self.message = message }
    }

    public var choices: [Choice]?
    public var usage: Usage?
    public var error: APIError?

    enum CodingKeys: String, CodingKey { case choices, usage, error }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        choices = try c.decodeIfPresent([Choice].self, forKey: .choices)
        usage = try? c.decodeIfPresent(Usage.self, forKey: .usage)
        if let structured = try? c.decodeIfPresent(APIError.self, forKey: .error) {
            error = structured
        } else if let message = try? c.decodeIfPresent(String.self, forKey: .error) {
            error = APIError(message: message)
        }
    }

    /// Decodes an SSE `data:` payload; `nil` for `[DONE]`.
    public static func decode(_ payload: String) throws -> ChatChunk? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "[DONE]" { return nil }
        return try JSONDecoder().decode(ChatChunk.self, from: Data(trimmed.utf8))
    }

    /// Concatenated content of all choices.
    public var content: String { (choices ?? []).compactMap { $0.delta?.content }.joined() }
    /// Concatenated reasoning of all choices.
    public var reasoning: String { (choices ?? []).compactMap { $0.delta?.reasoning }.joined() }
    public var finishReason: String? { choices?.lazy.compactMap(\.finishReason).first }
}
