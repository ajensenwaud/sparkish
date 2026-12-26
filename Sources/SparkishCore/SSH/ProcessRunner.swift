import Foundation

/// Result of a finished command.
public struct CommandResult: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String

    public var succeeded: Bool { status == 0 }

    /// Throws `CommandError.failed` unless the command exited 0.
    @discardableResult
    public func check() throws -> CommandResult {
        guard succeeded else { throw CommandError.failed(status: status, stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return self
    }
}

public enum CommandError: LocalizedError, Sendable {
    case failed(status: Int32, stderr: String)
    case timedOut(seconds: TimeInterval)
    case launch(String)

    public var errorDescription: String? {
        switch self {
        case let .failed(status, stderr):
            return stderr.isEmpty ? "Command exited with status \(status)" : stderr
        case let .timedOut(seconds):
            return "Command timed out after \(Int(seconds)) s"
        case let .launch(message):
            return "Could not start command: \(message)"
        }
    }
}

/// Thread-safe byte accumulator used by pipe handlers.
final class LockedBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock(); data.append(chunk); lock.unlock()
    }

    func take() -> Data {
        lock.lock(); defer { lock.unlock() }
        return data
    }
}

/// Launches local processes (chiefly `/usr/bin/ssh`) with async completion or line streaming.
public enum ProcessRunner {
    /// Runs `executable` to completion, optionally feeding `input` to stdin.
    public static func run(
        _ executable: String,
        arguments: [String],
        input: Data? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = inPipe

        let out = LockedBuffer(), err = LockedBuffer()
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { out.append(chunk) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { err.append(chunk) }
        }

        let timedOut = TimeoutFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CommandResult, Error>) in
                process.terminationHandler = { proc in
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    // Drain whatever remained after the last readability callback.
                    out.append(outPipe.fileHandleForReading.readDataToEndOfFile())
                    err.append(errPipe.fileHandleForReading.readDataToEndOfFile())
                    if timedOut.isSet, let timeout {
                        continuation.resume(throwing: CommandError.timedOut(seconds: timeout))
                        return
                    }
                    continuation.resume(returning: CommandResult(
                        status: proc.terminationStatus,
                        stdout: String(decoding: out.take(), as: UTF8.self),
                        stderr: String(decoding: err.take(), as: UTF8.self)
                    ))
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: CommandError.launch(error.localizedDescription))
                    return
                }
                let writer = inPipe.fileHandleForWriting
                if let input {
                    DispatchQueue.global(qos: .userInitiated).async {
                        try? writer.write(contentsOf: input)
                        try? writer.close()
                    }
                } else {
                    try? writer.close()
                }
                if let timeout {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                        if process.isRunning {
                            timedOut.set()
                            process.terminate()
                        }
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    /// Runs `executable` and yields stdout lines (and stderr lines, prefixed when `mergeStderr`) as they arrive.
    /// Cancelling the consuming task terminates the process. The stream throws if the process exits non-zero.
    public static func lines(
        _ executable: String,
        arguments: [String],
        input: Data? = nil,
        mergeStderr: Bool = false
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            process.standardInput = inPipe

            let splitter = LineSplitter { continuation.yield($0) }
            let errSplitter = LineSplitter { line in if mergeStderr { continuation.yield(line) } }
            let errTail = LockedBuffer()
            outPipe.fileHandleForReading.readabilityHandler = { handle in
                splitter.feed(handle.availableData)
            }
            errPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                errTail.append(chunk)
                errSplitter.feed(chunk)
            }
            process.terminationHandler = { proc in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                splitter.feed(outPipe.fileHandleForReading.readDataToEndOfFile())
                splitter.flush()
                let rest = errPipe.fileHandleForReading.readDataToEndOfFile()
                errTail.append(rest)
                errSplitter.feed(rest)
                errSplitter.flush()
                if proc.terminationReason == .uncaughtSignal || proc.terminationStatus == 0 {
                    continuation.finish()
                } else {
                    let message = String(decoding: errTail.take().suffix(2048), as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.finish(throwing: CommandError.failed(status: proc.terminationStatus, stderr: message))
                }
            }
            continuation.onTermination = { _ in
                if process.isRunning { process.terminate() }
            }
            do {
                try process.run()
            } catch {
                continuation.finish(throwing: CommandError.launch(error.localizedDescription))
                return
            }
            let writer = inPipe.fileHandleForWriting
            if let input {
                DispatchQueue.global(qos: .userInitiated).async {
                    try? writer.write(contentsOf: input)
                    try? writer.close()
                }
            } else {
                try? writer.close()
            }
        }
    }
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

/// Splits a byte stream into UTF-8 lines; carries partial lines across chunks.
final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private let emit: @Sendable (String) -> Void

    init(emit: @escaping @Sendable (String) -> Void) { self.emit = emit }

    func feed(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        pending.append(chunk)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            var lineData = pending[pending.startIndex..<newline]
            if lineData.last == 0x0D { lineData = lineData.dropLast() }
            lines.append(String(decoding: lineData, as: UTF8.self))
            pending.removeSubrange(pending.startIndex...newline)
        }
        lock.unlock()
        lines.forEach(emit)
    }

    func flush() {
        lock.lock()
        let rest = pending
        pending.removeAll()
        lock.unlock()
        if !rest.isEmpty { emit(String(decoding: rest, as: UTF8.self)) }
    }
}
