import Foundation

/// A package `apt list --upgradable` reports.
public struct UpgradablePackage: Sendable, Hashable, Codable, Identifiable {
    public var name: String
    public var suites: [String]
    public var newVersion: String
    public var architecture: String
    public var currentVersion: String?

    public var id: String { "\(name):\(architecture)" }
    public var isSecurity: Bool { suites.contains { $0.hasSuffix("-security") } }
}

public enum AptParser {
    /// Read-only: lists upgradable packages from the local apt cache (no `apt update`).
    public static let upgradableCommand = "LC_ALL=C apt list --upgradable 2>/dev/null"

    /// Parses lines like `libfoo/noble-updates,noble-security 1.2-1 arm64 [upgradable from: 1.1-1]`.
    public static func upgradable(_ text: String) -> [UpgradablePackage] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces)
            guard let slash = line.firstIndex(of: "/"), !line.hasPrefix("Listing"), !line.hasPrefix("WARNING") else { return nil }
            let name = String(line[..<slash])
            let rest = line[line.index(after: slash)...]
            var current: String?
            var head = Substring(rest)
            if let bracket = rest.range(of: " [") {
                head = rest[..<bracket.lowerBound]
                let tag = rest[bracket.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "] "))
                if let from = tag.range(of: "upgradable from: ") {
                    current = String(tag[from.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "] "))
                }
            }
            let fields = head.split(separator: " ").map(String.init)
            guard !name.isEmpty, fields.count >= 3 else { return nil }
            return UpgradablePackage(name: name, suites: fields[0].split(separator: ",").map(String.init),
                                     newVersion: fields[1], architecture: fields[2], currentVersion: current)
        }
    }
}

/// Node power actions.
public enum PowerAction: String, Codable, Sendable {
    case reboot, shutdown

    public var command: String {
        switch self {
        case .reboot: "systemctl reboot"
        case .shutdown: "systemctl poweroff"
        }
    }

    public var title: String {
        switch self {
        case .reboot: "Reboot"
        case .shutdown: "Shut Down"
        }
    }

    /// Whether `result` means the node accepted the request. The SSH session may be cut as the node goes down,
    /// which ssh reports as exit status 255 with a closed-connection message.
    public static func accepted(_ result: CommandResult) -> Bool {
        if result.succeeded { return true }
        let stderr = result.stderr.lowercased()
        return result.status == 255 && (stderr.contains("closed by remote host") || stderr.contains("connection reset")
            || stderr.contains("broken pipe"))
    }
}

/// One saved management run (apply, reset, clean, firmware, reboot, shutdown) on one node.
public struct ManagementRun: Codable, Sendable, Hashable, Identifiable {
    public static let recordKind = "management.run"
    /// Lines of output kept with the record.
    public static let tailLimit = 400

    public enum Action: String, Codable, Sendable, CaseIterable {
        case setup, apply, reset, clean, firmware, reboot, shutdown

        public var title: String {
            switch self {
            case .setup: "Recommended setup"
            case .apply: "Apply"
            case .reset: "Reset"
            case .clean: "Clean memory"
            case .firmware: "Firmware update"
            case .reboot: "Reboot"
            case .shutdown: "Shut down"
            }
        }
    }

    public var id = UUID()
    public var nodeID: UUID
    public var nodeName: String
    public var action: Action
    public var tweaks: [Tweak]
    /// What ran: the plan summary or the command.
    public var commandLine: String
    /// The exact script, for script-based actions.
    public var script: String?
    public var dryRun: Bool
    /// Exit status; nil when cancelled or the run couldn't start.
    public var exitStatus: Int32?
    public var cancelled = false
    public var started: Date
    public var duration: TimeInterval
    public var outputTail: [String]
    public var error: String?

    public init(nodeID: UUID, nodeName: String, action: Action, tweaks: [Tweak], commandLine: String, script: String?,
                dryRun: Bool, started: Date = Date()) {
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.action = action
        self.tweaks = tweaks
        self.commandLine = commandLine
        self.script = script
        self.dryRun = dryRun
        self.started = started
        duration = 0
        outputTail = []
    }

    public var succeeded: Bool { exitStatus == 0 && !cancelled && error == nil }

    public var title: String {
        "\(action.title)\(dryRun ? " (dry run)" : "") on \(nodeName)"
    }
}
