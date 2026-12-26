import Foundation

/// Compact, consistent number formatting for metrics.
public enum Format {
    public static func bytes(_ value: Double, decimals: Int = 1) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var v = value, i = 0
        while abs(v) >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
        return i == 0 ? "\(Int(v)) B" : String(format: "%.\(decimals)f %@", v, units[i])
    }

    public static func bytes(_ value: UInt64, decimals: Int = 1) -> String { bytes(Double(value), decimals: decimals) }

    /// Bytes per second as bits per second (network convention).
    public static func bitRate(_ bytesPerSecond: Double) -> String {
        let bits = bytesPerSecond * 8
        let units = ["bit/s", "Kbit/s", "Mbit/s", "Gbit/s", "Tbit/s"]
        var v = bits, i = 0
        while v >= 1000, i < units.count - 1 { v /= 1000; i += 1 }
        return String(format: i == 0 ? "%.0f %@" : "%.1f %@", v, units[i])
    }

    public static func byteRate(_ bytesPerSecond: Double) -> String { bytes(bytesPerSecond) + "/s" }

    public static func percent(_ fraction: Double?, decimals: Int = 0) -> String {
        guard let fraction else { return "—" }
        return String(format: "%.\(decimals)f%%", fraction * 100)
    }

    public static func celsius(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: "%.0f °C", value)
    }

    public static func watts(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: "%.1f W", value)
    }

    public static func mhz(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value >= 1000 ? String(format: "%.2f GHz", value / 1000) : String(format: "%.0f MHz", value)
    }

    public static func linkSpeed(_ mbps: Int?) -> String {
        guard let mbps else { return "—" }
        return mbps >= 1000 ? "\(mbps / 1000) Gb/s" : "\(mbps) Mb/s"
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return m > 0 ? "\(m)m \(s % 60)s" : "\(s)s"
    }

    public static func milliseconds(_ seconds: Double?) -> String {
        guard let seconds else { return "—" }
        return seconds < 1 ? String(format: "%.0f ms", seconds * 1000) : String(format: "%.2f s", seconds)
    }

    public static func tokensPerSecond(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: value >= 100 ? "%.0f tok/s" : "%.1f tok/s", value)
    }
}
