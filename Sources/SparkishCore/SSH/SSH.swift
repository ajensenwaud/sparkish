import Foundation

/// Where and how to reach a Spark over SSH. Uses the system OpenSSH client, so `~/.ssh/config`,
/// keys, the agent and Tailscale SSH all work unchanged. Authentication is key-based (BatchMode).
public struct SSHTarget: Sendable, Hashable, Codable {
    public var host: String
    public var port: Int
    public var user: String
    /// Optional private key path; `~` is expanded.
    public var identityFile: String?

    public init(host: String, port: Int = 22, user: String = "", identityFile: String? = nil) {
        self.host = host
        self.port = port
        self.user = user
        self.identityFile = identityFile
    }

    /// `user@host`, or just `host` when no user is set (ssh config decides).
    public var destination: String { user.isEmpty ? host : "\(user)@\(host)" }
}

public enum SSH {
    public static let executable = "/usr/bin/ssh"

    /// Directory for ControlMaster sockets; short enough for the 104-byte socket path limit.
    static let controlDirectory: String = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sparkish/cm", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return base.path
    }()

    /// Common ssh options: non-interactive, multiplexed, with keepalives.
    public static func baseArguments(for target: SSHTarget, multiplex: Bool = true) -> [String] {
        var args = [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=3",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "LogLevel=ERROR",
        ]
        if multiplex {
            args += [
                "-o", "ControlMaster=auto",
                "-o", "ControlPath=\(controlDirectory)/%C",
                "-o", "ControlPersist=120",
            ]
        }
        if target.port != 22 { args += ["-p", String(target.port)] }
        if let identity = target.identityFile, !identity.isEmpty {
            args += ["-i", (identity as NSString).expandingTildeInPath, "-o", "IdentitiesOnly=yes"]
        }
        return args
    }

    static func arguments(for target: SSHTarget, command: String, tty: Bool = false) -> [String] {
        baseArguments(for: target) + (tty ? ["-tt"] : ["-T"]) + [target.destination, command]
    }

    /// Runs `command` through the remote login shell and waits for it.
    public static func run(
        _ target: SSHTarget,
        _ command: String,
        input: Data? = nil,
        timeout: TimeInterval? = 60
    ) async throws -> CommandResult {
        try await ProcessRunner.run(executable, arguments: arguments(for: target, command: command),
                                    input: input, timeout: timeout)
    }

    /// Runs a bash script fed over stdin (`bash -s`), avoiding any quoting of the script body.
    public static func runScript(
        _ target: SSHTarget,
        _ script: String,
        arguments scriptArguments: [String] = [],
        timeout: TimeInterval? = 60
    ) async throws -> CommandResult {
        let command = (["bash", "-s", "--"] + scriptArguments.map(shellQuote)).joined(separator: " ")
        return try await run(target, command, input: Data(script.utf8), timeout: timeout)
    }

    /// Streams the output lines of `command`. Cancel the consuming task to stop the remote command.
    public static func lines(
        _ target: SSHTarget,
        _ command: String,
        input: Data? = nil,
        mergeStderr: Bool = false
    ) -> AsyncThrowingStream<String, Error> {
        ProcessRunner.lines(executable, arguments: arguments(for: target, command: command),
                            input: input, mergeStderr: mergeStderr)
    }

    /// Streams the output lines of a bash script fed over stdin.
    public static func scriptLines(
        _ target: SSHTarget,
        _ script: String,
        arguments scriptArguments: [String] = [],
        mergeStderr: Bool = false
    ) -> AsyncThrowingStream<String, Error> {
        let command = (["bash", "-s", "--"] + scriptArguments.map(shellQuote)).joined(separator: " ")
        return lines(target, command, input: Data(script.utf8), mergeStderr: mergeStderr)
    }

    /// Wraps `command` for sudo. With a password it is fed on stdin (`sudo -S`); without one sudo must be passwordless.
    /// The remote command itself must not read stdin.
    public static func sudoCommand(_ command: String, password: String?) -> (command: String, input: Data?) {
        let wrapped = "bash -c \(shellQuote(command))"
        if let password, !password.isEmpty {
            return ("sudo -S -p '' \(wrapped)", Data((password + "\n").utf8))
        }
        return ("sudo -n \(wrapped)", nil)
    }

    /// Runs `command` as root. See `sudoCommand`.
    public static func runSudo(
        _ target: SSHTarget,
        _ command: String,
        password: String?,
        timeout: TimeInterval? = 120
    ) async throws -> CommandResult {
        let sudo = sudoCommand(command, password: password)
        return try await run(target, sudo.command, input: sudo.input, timeout: timeout)
    }

    /// Streams a root command's output (stderr merged). See `sudoCommand`.
    public static func sudoLines(
        _ target: SSHTarget,
        _ command: String,
        password: String?
    ) -> AsyncThrowingStream<String, Error> {
        let sudo = sudoCommand(command, password: password)
        return lines(target, sudo.command, input: sudo.input, mergeStderr: true)
    }

    /// Copies `data` to `remotePath` (parent directories created), setting `mode`.
    public static func upload(_ target: SSHTarget, data: Data, to remotePath: String, mode: String = "644") async throws {
        let path = shellQuote(remotePath)
        let command = "mkdir -p \"$(dirname \(path))\" && cat > \(path) && chmod \(mode) \(path)"
        try await run(target, command, input: data, timeout: 120).check()
    }

    /// Quick reachability probe: returns the round-trip time of a trivial command.
    public static func ping(_ target: SSHTarget) async throws -> TimeInterval {
        let start = Date()
        try await run(target, "true", timeout: 15).check()
        return Date().timeIntervalSince(start)
    }
}

/// Single-quotes `value` for a POSIX shell.
public func shellQuote(_ value: String) -> String {
    if !value.isEmpty, value.allSatisfy({ $0.isLetter || $0.isNumber || "-_./=:@,+".contains($0) }) {
        return value
    }
    return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
