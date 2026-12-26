import simd

/// Smooths a sampled line without inventing data: the curve passes through every sample and never
/// rises above or dips below its neighbours (Fritsch–Carlson monotone cubic).
public enum MonotoneCurve {
    /// Resamples `points` (x ascending, y value) into runs of vertices no more than `step` apart in x.
    /// A new run starts wherever two samples are more than `gap` apart, so outages show as breaks.
    public static func runs(_ points: [SIMD2<Double>], step: Double, gap: Double = .infinity) -> [[SIMD2<Double>]] {
        var runs: [[SIMD2<Double>]] = []
        var start = 0
        for i in points.indices where i > 0 && points[i].x - points[i - 1].x > gap {
            runs.append(smooth(Array(points[start..<i]), step: step))
            start = i
        }
        if start < points.count { runs.append(smooth(Array(points[start...]), step: step)) }
        return runs
    }

    private static func smooth(_ p: [SIMD2<Double>], step: Double) -> [SIMD2<Double>] {
        guard p.count > 2, step > 0 else { return p }
        let slopes = zip(p, p.dropFirst()).map { a, b in b.x > a.x ? (b.y - a.y) / (b.x - a.x) : 0 }

        // Harmonic mean of neighbouring slopes; flat at every local peak or trough.
        var tangents = [slopes[0]]
        for (l, r) in zip(slopes, slopes.dropFirst()) {
            tangents.append(l * r > 0 ? 2 * l * r / (l + r) : 0)
        }
        tangents.append(slopes[slopes.count - 1])

        var out = [p[0]]
        for i in slopes.indices {
            let a = p[i], b = p[i + 1], h = b.x - a.x
            let count = min(max(Int((h / step).rounded(.up)), 1), 32)
            for k in 1..<max(count, 1) {
                let t = Double(k) / Double(count), t2 = t * t, t3 = t2 * t
                let y = (2 * t3 - 3 * t2 + 1) * a.y + (t3 - 2 * t2 + t) * h * tangents[i]
                    + (3 * t2 - 2 * t3) * b.y + (t3 - t2) * h * tangents[i + 1]
                out.append(SIMD2(a.x + h * t, y))
            }
            out.append(b)
        }
        return out
    }
}
