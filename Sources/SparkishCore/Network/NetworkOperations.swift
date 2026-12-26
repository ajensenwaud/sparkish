import Foundation

/// Remote building blocks for inspecting and testing QSFP links.
public enum NetworkOperations {
    /// Inspects a node's ConnectX-7 ports, tooling and sysctls (no root needed).
    public static func inspect(_ target: SSHTarget) async throws -> NodeNetworkReport {
        let result = try await SSH.runScript(target, NetworkScripts.inspect, timeout: 45).check()
        return NetworkReportParser.parse(result.stdout)
    }

    /// Pings `address` out of `interface`. Packet loss is a result, not an error; failing to run ping is.
    public static func ping(_ target: SSHTarget, interface: String, address: String, count: Int,
                            payload: Int? = nil) async throws -> PingResult {
        let command = NetworkScripts.ping(interface: interface, address: address, count: count, payload: payload)
        let result = try await SSH.run(target, command, timeout: Double(count) * 3 + 20)
        let parsed = PingParser.parse(result.stdout + "\n" + result.stderr, payloadBytes: payload ?? 56)
        if parsed.transmitted == 0 {
            let output = (result.stdout + result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CommandError.failed(status: result.status, stderr: output.isEmpty ? "ping produced no output" : output)
        }
        return parsed
    }

    /// Starts a detached test server that listens on `port` and dies after `lifetime` seconds at the latest.
    /// Returns its process group for `stopServer`.
    public static func startServer(_ target: SSHTarget, port: Int, lifetime: Int, command: [String]) async throws -> Int {
        let result = try await SSH.runScript(target, NetworkScripts.startServer,
                                             arguments: [String(port), String(lifetime)] + command,
                                             timeout: 30).check()
        guard let line = result.stdout.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("ready ") }),
              let group = Int(line.dropFirst(6).trimmingCharacters(in: .whitespaces))
        else { throw CommandError.failed(status: result.status, stderr: "The test server didn't report readiness.") }
        return group
    }

    /// Stops a server from `startServer`. Best effort: the server's own lifetime bounds it anyway.
    public static func stopServer(_ target: SSHTarget, group: Int, port: Int) async {
        _ = try? await SSH.runScript(target, NetworkScripts.stopServer, arguments: [String(group), String(port)],
                                     timeout: 20)
    }

    /// Kills a test client (`iperf3`/`ib_write_bw`) using `port` that outlived a cancelled session.
    public static func stopClient(_ target: SSHTarget, tool: String, port: Int) async {
        _ = try? await SSH.runScript(target, NetworkScripts.stopClient, arguments: [tool, String(port)], timeout: 20)
    }

    /// Reads the netplan `ethernets` definitions (root-only files on Ubuntu 24.04).
    public static func netplanEthernets(_ target: SSHTarget, password: String?) async throws -> String {
        try await SSH.runSudo(target, "netplan get ethernets", password: password, timeout: 30).check().stdout
    }

    /// A port in the dynamic test range, so concurrent runs and stale servers don't collide.
    public static func randomPort(base: Int) -> Int { base + Int.random(in: 0..<80) }
}
