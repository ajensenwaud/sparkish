import Foundation
import Testing
@testable import SparkishCore

@Suite struct BenchmarkTests {
    // MARK: SSE

    @Test func sseSplitsEventsAcrossArbitraryChunks() {
        let stream = "data: {\"a\":1}\n\n: keep-alive\n\ndata: {\"b\":2}\r\n\r\ndata: [DONE]\n\n"
        let bytes = Array(stream.utf8)
        var parser = SSEParser()
        var events: [String] = []
        // Feed in uneven chunks, splitting inside lines and CRLF pairs.
        var index = 0, size = 1
        while index < bytes.count {
            let end = min(index + size, bytes.count)
            events += parser.feed(bytes[index..<end])
            index = end
            size = size % 7 + 2
        }
        events += parser.finish()
        #expect(events == ["{\"a\":1}", "{\"b\":2}", "[DONE]"])
    }

    @Test func sseJoinsMultilineDataAndFlushesUnterminatedEvent() {
        var parser = SSEParser()
        var events = parser.feed(Array("event: message\ndata: first\ndata:second\nid: 7\n\ndata: tail".utf8))
        events += parser.finish()
        #expect(events == ["first\nsecond", "tail"])
    }

    @Test func chunkDecodingReadsContentReasoningAndUsage() throws {
        let thinking = try #require(try ChatChunk.decode(#"{"choices":[{"index":0,"delta":{"reasoning_content":"Hmm"},"finish_reason":null}]}"#))
        #expect(thinking.reasoning == "Hmm")
        #expect(thinking.content.isEmpty)

        let newVLLM = try #require(try ChatChunk.decode(#"{"choices":[{"delta":{"reasoning":"Let me"}}]}"#))
        #expect(newVLLM.reasoning == "Let me")

        let usage = try #require(try ChatChunk.decode(
            #"{"choices":[],"usage":{"prompt_tokens":2048,"completion_tokens":256,"prompt_tokens_details":{"cached_tokens":1024}}}"#))
        #expect(usage.usage?.promptTokens == 2048)
        #expect(usage.usage?.completionTokens == 256)
        #expect(usage.usage?.promptTokensDetails?.cachedTokens == 1024)

        #expect(try ChatChunk.decode(" [DONE] ") == nil)

        let error = try #require(try ChatChunk.decode(#"{"error":{"message":"context too long","code":400}}"#))
        #expect(error.error?.message == "context too long")
    }

    @Test func meterComputesTTFTDecodeAndPrefillRates() throws {
        let start = Date(timeIntervalSince1970: 1000)
        var meter = GenerationMeter(start: start)
        let role = try #require(try ChatChunk.decode(#"{"choices":[{"delta":{"role":"assistant","content":""}}]}"#))
        meter.apply(role, at: start.addingTimeInterval(0.1))
        let first = try #require(try ChatChunk.decode(#"{"choices":[{"delta":{"content":"Once"}}]}"#))
        meter.apply(first, at: start.addingTimeInterval(0.5))
        let last = try #require(try ChatChunk.decode(#"{"choices":[{"delta":{"content":" upon"},"finish_reason":"length"}]}"#))
        meter.apply(last, at: start.addingTimeInterval(2.5))
        let usage = try #require(try ChatChunk.decode(#"{"choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":101}}"#))
        meter.apply(usage, at: start.addingTimeInterval(2.6))

        let result = try meter.result(end: start.addingTimeInterval(2.6), estimatedPromptTokens: 5)
        #expect(result.ttft == 0.5)                // empty role delta is not the first token
        #expect(result.prefillRate == 2000)        // 1000 tokens / 0.5 s
        #expect(result.decodeRate == 50)           // (101 − 1) / 2 s
        #expect(result.content == "Once upon")
        #expect(result.finishReason == "length")
        #expect(!result.promptTokensEstimated)
    }

    @Test func meterFallsBackToEstimatesWithoutUsage() throws {
        let start = Date()
        var meter = GenerationMeter(start: start)
        for i in 0..<5 {
            meter.apply(try #require(try ChatChunk.decode(#"{"choices":[{"delta":{"content":"x"}}]}"#)),
                        at: start.addingTimeInterval(Double(i + 1)))
        }
        let result = try meter.result(end: start.addingTimeInterval(6), estimatedPromptTokens: 512)
        #expect(result.promptTokens == 512)
        #expect(result.promptTokensEstimated)
        #expect(result.completionTokens == 5)
        #expect(result.decodeRate == 1)
        #expect(throws: BenchmarkError.self) { try GenerationMeter(start: start).result(end: start, estimatedPromptTokens: 1) }
    }

    // MARK: GSM8K

    @Test func gsm8kReferenceAndNormalisation() {
        #expect(AnswerScoring.gsm8kReference("Natalia sold 48/2 = <<48/2=24>>24 clips.\n#### 72") == "72")
        #expect(AnswerScoring.gsm8kReference("… so 1,000 dollars\n#### 1,000") == "1000")
        #expect(AnswerScoring.gsm8kReference("no marker") == nil)
        #expect(AnswerScoring.normalizeNumber("$1,234.50") == "1234.5")
        #expect(AnswerScoring.normalizeNumber("18.0") == "18")
        #expect(AnswerScoring.normalizeNumber("-3.") == "-3")
        #expect(AnswerScoring.normalizeNumber("abc") == nil)
    }

    @Test func gsm8kPredictionPrefersExplicitMarkers() {
        #expect(AnswerScoring.gsm8kPrediction("She has 5 + 3 = 8 apples, then 2 more.\n#### 10") == "10")
        #expect(AnswerScoring.gsm8kPrediction("Total is 12 hours. So the answer is $1,250.00 for 3 weeks.") == "1250")
        #expect(AnswerScoring.gsm8kPrediction(#"Thus the result is \boxed{42}."#) == "42")
        #expect(AnswerScoring.gsm8kPrediction("First 3, then 4, finally 18.") == "18")
        #expect(AnswerScoring.gsm8kPrediction("<think>maybe 7</think>The answer is 9") == "9")
        #expect(AnswerScoring.gsm8kPrediction("I don't know.") == nil)
    }

    @Test func gsm8kScoring() {
        #expect(AnswerScoring.score(reply: "#### 18.00", expected: "18", dataset: .gsm8k) == ("18", true))
        #expect(AnswerScoring.score(reply: "The answer is 17", expected: "18", dataset: .gsm8k) == ("17", false))
        #expect(AnswerScoring.score(reply: "No idea", expected: "18", dataset: .gsm8k).correct == false)
    }

    // MARK: MMLU-Pro

    @Test func mmluProExtraction() {
        #expect(AnswerScoring.mmluProPrediction("Option B is wrong because… The answer is (C).") == "C")
        #expect(AnswerScoring.mmluProPrediction("the answer is J") == "J")
        #expect(AnswerScoring.mmluProPrediction("Reasoning…\nAnswer: **E**") == "E")
        #expect(AnswerScoring.mmluProPrediction(#"\boxed{\text{(H)}}"#) == "H")
        #expect(AnswerScoring.mmluProPrediction("I pick D, final.") == "D")
        #expect(AnswerScoring.mmluProPrediction("<think>The answer is (A)</think>The answer is (B)") == "B")
        #expect(AnswerScoring.mmluProPrediction("no letters here") == nil)
    }

    @Test func mmluProScoringAndCategories() {
        #expect(AnswerScoring.score(reply: "The answer is (G)", expected: "G", dataset: .mmluPro) == ("G", true))
        #expect(AnswerScoring.score(reply: "The answer is (A)", expected: "G", dataset: .mmluPro) == ("A", false))

        var run = QualityRun(nodeID: UUID(), nodeName: "n", model: "m", settings: QualitySettings())
        func item(_ index: Int, _ category: String, _ correct: Bool) -> QualityItem {
            QualityItem(index: index, question: "", category: category, expected: "A", got: correct ? "A" : "B",
                        correct: correct, reply: "")
        }
        run.items = [item(0, "law", true), item(1, "law", false), item(2, "math", true), item(3, "math", true)]
        #expect(run.accuracy == 0.75)
        #expect(run.categories.map(\.category) == ["law", "math"])
        #expect(run.categories.map(\.accuracy) == [0.5, 1])
    }

    @Test func mmluProPromptListsLetteredOptions() {
        let q = QualityQuestion(index: 0, question: "2+2?", options: ["3", "4", "5"], answer: "B", category: "math")
        let prompt = AnswerScoring.prompt(for: q, dataset: .mmluPro)
        #expect(prompt.contains("A. 3\nB. 4\nC. 5"))
        #expect(prompt.contains("The answer is (X)"))
    }

    // MARK: Sampling & prompts

    @Test func samplingIsDeterministicAndPrefixStable() {
        let questions = (0..<500).map { QualityQuestion(index: $0, question: "q\($0)", answer: "1") }
        let small = DatasetLibrary.sample(questions, count: 25)
        let large = DatasetLibrary.sample(questions, count: 100)
        #expect(small == DatasetLibrary.sample(questions, count: 25))
        #expect(Array(large.prefix(25)) == small)
        #expect(Set(large.map(\.index)).count == 100)
        #expect(small.map(\.index) != Array(0..<25))
    }

    @Test func promptsAreUniqueAndSizedByCalibration() {
        let factory = PromptFactory(overheadTokens: 50, tokensPerWord: 1.25)
        #expect(factory.words(forTokens: 1050) == 800)
        let a = factory.prompt(tokens: 512), b = factory.prompt(tokens: 512)
        #expect(a != b)
        #expect(a.prefix(60) != b.prefix(60))  // the nonce is at the very start
        #expect(SpeedBenchmark.tokenLabel(32768) == "32K")
        #expect(SpeedBenchmark.tokenLabel(512) == "512")
    }

    @Test func concurrencyPointAggregatesStreams() {
        let start = Date(timeIntervalSince1970: 0)
        func result(rate: Double, tokens: Int) -> GenerationResult {
            let decode = Double(tokens - 1) / rate
            return GenerationResult(promptTokens: 100, promptTokensEstimated: false, completionTokens: tokens,
                                    cachedTokens: nil, start: start, firstToken: start.addingTimeInterval(1),
                                    lastToken: start.addingTimeInterval(1 + decode), end: start.addingTimeInterval(1 + decode),
                                    content: "", reasoning: "", finishReason: nil)
        }
        let point = ConcurrencyPoint(streams: 2, results: [result(rate: 40, tokens: 81), result(rate: 20, tokens: 81)],
                                     errors: [])
        #expect(point.totalRate == 60)
        #expect(point.perStreamRate == 30)
        #expect(point.minPerStreamRate == 20)
        #expect(point.meanTTFT == 1)
        #expect(point.wallThroughput == 162.0 / 5.0)
    }

    @Test func recordsRoundTrip() throws {
        var run = SpeedRun(nodeID: UUID(), nodeName: "spark-a", model: "qwen", maxContext: 32768, settings: SpeedSettings())
        run.sizes = [SpeedSizePoint(targetTokens: 512, error: "boom")]
        let record = try BenchmarkResult.speed(run).record()
        #expect(record.kind == "bench.speed")
        #expect(record.nodeID == run.nodeID)
        #expect(BenchmarkResult(record: record) == .speed(run))
    }
}
