import Foundation
import Testing
@testable import SparkishCore

@Suite struct ProcessRunnerTests {
    @Test func feedsStdinAndCapturesOutput() async throws {
        let result = try await ProcessRunner.run("/bin/sh", arguments: ["-c", "cat; echo err >&2; exit 3"],
                                                 input: Data("hello\n".utf8))
        #expect(result.stdout == "hello\n")
        #expect(result.stderr == "err\n")
        #expect(result.status == 3)
        #expect(throws: CommandError.self) { try result.check() }
    }

    @Test func timesOut() async {
        await #expect(throws: CommandError.self) {
            try await ProcessRunner.run("/bin/sh", arguments: ["-c", "sleep 5"], timeout: 0.3)
        }
    }

    @Test func streamsLinesAcrossChunks() async throws {
        var lines: [String] = []
        let script = "printf 'a\\nb'; sleep 0.1; printf 'c\\r\\nd'"
        for try await line in ProcessRunner.lines("/bin/sh", arguments: ["-c", script]) {
            lines.append(line)
        }
        #expect(lines == ["a", "bc", "d"])
    }

    /// Output written just before exit used to be lost when the exit was handled first.
    @Test func keepsOutputWrittenJustBeforeExit() async throws {
        let script = "printf 'a\\nb\\n'; printf 'c\\nd'"
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    for _ in 0..<25 {
                        var lines: [String] = []
                        for try await line in ProcessRunner.lines("/bin/sh", arguments: ["-c", script]) { lines.append(line) }
                        #expect(lines == ["a", "b", "c", "d"])
                        let result = try await ProcessRunner.run("/bin/sh", arguments: ["-c", script])
                        #expect(result.stdout == "a\nb\nc\nd")
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    @Test func streamFailsWithStderrOnNonZeroExit() async {
        await #expect(throws: CommandError.self) {
            for try await _ in ProcessRunner.lines("/bin/sh", arguments: ["-c", "echo out; echo boom >&2; exit 2"]) {}
        }
    }

    @Test func cancellingStopsTheProcess() async throws {
        let task = Task {
            var count = 0
            for try await _ in ProcessRunner.lines("/bin/sh", arguments: ["-c", "while :; do echo tick; sleep 0.05; done"]) {
                count += 1
                if count == 3 { break }
            }
            return count
        }
        #expect(try await task.value == 3)
    }

    @Test func quotesForShell() async throws {
        let tricky = "it's a \"test\" $HOME"
        let result = try await ProcessRunner.run("/bin/sh", arguments: ["-c", "printf %s \(shellQuote(tricky))"])
        #expect(result.stdout == tricky)
        #expect(shellQuote("plain-value_1.2") == "plain-value_1.2")
    }
}
