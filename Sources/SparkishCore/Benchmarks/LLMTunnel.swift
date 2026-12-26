import Darwin
import Foundation

/// Thread-safe mutable box.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: Value) { lock.lock(); value = newValue; lock.unlock() }

    @discardableResult
    func update<T>(_ body: (inout Value) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}

/// A dedicated `ssh -N -L` local port forward to a node's LLM server port. Works with ssh-config aliases and
/// when only SSH is reachable. Close it (or let it deinit) to tear the forward down.
public final class LLMTunnel: Sendable {
    public let localPort: Int
    public let remotePort: Int
    public let nodeName: String
    private let task: Task<Void, Never>

    /// `http://127.0.0.1:<localPort>` — the server root (append `/v1/...`).
    public var baseURL: URL { URL(string: "http://127.0.0.1:\(localPort)")! }

    private init(localPort: Int, remotePort: Int, nodeName: String, task: Task<Void, Never>) {
        self.localPort = localPort
        self.remotePort = remotePort
        self.nodeName = nodeName
        self.task = task
    }

    deinit { task.cancel() }

    /// Terminates the ssh process.
    public func close() { task.cancel() }

    /// Starts the forward and waits until the local end accepts connections.
    public static func open(to node: SparkNode, timeout: TimeInterval = 20) async throws -> LLMTunnel {
        let port = try freeLocalPort()
        // A dedicated connection (no ControlMaster) so terminating the process really removes the forward.
        let arguments = SSH.baseArguments(for: node.ssh, multiplex: false) + [
            "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-o", "ExitOnForwardFailure=yes",
            "-N", "-L", "127.0.0.1:\(port):127.0.0.1:\(node.llmPort)",
            node.ssh.destination,
        ]
        let exit = Locked<String?>(nil)
        let task = Task.detached {
            var stderr: [String] = []
            do {
                for try await line in ProcessRunner.lines(SSH.executable, arguments: arguments, mergeStderr: true) {
                    stderr.append(line)
                }
                exit.set(stderr.isEmpty ? "ssh exited" : stderr.joined(separator: "\n"))
            } catch {
                exit.set(error.localizedDescription)
            }
        }
        let tunnel = LLMTunnel(localPort: port, remotePort: node.llmPort, nodeName: node.name, task: task)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            if let message = exit.get() {
                throw BenchmarkError.tunnelFailed(node: node.name, message: message)
            }
            if canConnect(port: port) { return tunnel }
            try await Task.sleep(for: .milliseconds(100))
        }
        tunnel.close()
        throw BenchmarkError.tunnelFailed(node: node.name, message: "Timed out after \(Int(timeout)) s opening the SSH port forward.")
    }

    /// Asks the kernel for an unused loopback TCP port.
    static func freeLocalPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BenchmarkError.tunnelFailed(node: "localhost", message: "socket() failed") }
        defer { Darwin.close(fd) }
        var address = loopback(port: 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw BenchmarkError.tunnelFailed(node: "localhost", message: "bind() failed") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else { throw BenchmarkError.tunnelFailed(node: "localhost", message: "getsockname() failed") }
        return Int(UInt16(bigEndian: address.sin_port))
    }

    static func canConnect(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var address = loopback(port: port)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return result == 0
    }

    private static func loopback(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return address
    }
}

/// Lists the models served on `node` through a short-lived tunnel.
public func fetchModels(on node: SparkNode) async throws -> [ServedModel] {
    try await withLLMClient(node) { try await $0.models() }
}

/// Opens a tunnel, runs `body` with a client for it, and always closes the tunnel.
public func withLLMClient<T: Sendable>(
    _ node: SparkNode,
    _ body: (OpenAIClient) async throws -> T
) async throws -> T {
    let client = OpenAIClient(tunnel: try await LLMTunnel.open(to: node))
    defer { client.close() }
    return try await body(client)
}
