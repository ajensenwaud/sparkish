import Foundation

/// A DGX Spark the user has added.
public struct SparkNode: Identifiable, Sendable, Hashable, Codable {
    public var id: UUID
    public var name: String
    public var ssh: SSHTarget
    /// Port of the OpenAI-compatible LLM server on the node (vLLM, SGLang, llama.cpp, TensorFold, …).
    public var llmPort: Int
    public var sortOrder: Int
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        ssh: SSHTarget,
        llmPort: Int = 8000,
        sortOrder: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.ssh = ssh
        self.llmPort = llmPort
        self.sortOrder = sortOrder
        self.createdAt = createdAt
    }
}

/// Static facts about a node, gathered once per connection.
public struct SystemInfo: Sendable, Hashable, Codable {
    public var hostname: String = ""
    public var kernel: String = ""
    public var os: String = ""
    public var cpuModel: String = ""
    public var cpuCores: Int = 0
    public var gpuName: String = ""
    public var driverVersion: String = ""
    public var cudaVersion: String = ""
    public var memTotalBytes: UInt64 = 0
    /// ConnectX-7 (mlx5) network interfaces with their IPv4 addresses.
    public var cx7Interfaces: [CX7Interface] = []

    public init() {}
}

public struct CX7Interface: Sendable, Hashable, Codable, Identifiable {
    public var name: String
    /// IPv4 addresses in CIDR form, e.g. `192.168.100.10/24`.
    public var ipv4: [String]
    public var mac: String
    public var id: String { name }

    public init(name: String, ipv4: [String], mac: String) {
        self.name = name
        self.ipv4 = ipv4
        self.mac = mac
    }
}
