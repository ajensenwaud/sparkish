import CoreGraphics
import simd

/// Places Sparks on the 3D fleet stage and frames them with a camera.
/// The renderer and the SwiftUI labels share this, so they always line up.
public struct StageLayout: Sendable, Equatable {
    /// Half extents of a Spark: 150 × 50 × 150 mm, at 1 unit = 100 mm.
    public static let boxHalf = SIMD3<Float>(0.75, 0.25, 0.75)
    /// Tangent of half the vertical field of view. Narrow, for a product-shot look.
    public static let tanHalfFOV: Float = 0.23
    static let maxPerRow = 6

    /// Rows needed for `count` Sparks.
    public static func rows(_ count: Int) -> Int { max((count + maxPerRow - 1) / maxPerRow, 1) }

    public let size: CGSize
    /// Centre of each Spark; the floor is y = 0.
    public let positions: [SIMD3<Float>]
    public private(set) var eye = SIMD3<Float>()
    public let forward: SIMD3<Float>
    public let right = SIMD3<Float>(1, 0, 0)
    public let up: SIMD3<Float>
    /// Lens shift in normalised device coordinates; centres the fleet between the insets.
    public private(set) var shift = SIMD2<Float>()

    public var aspect: Float { Float(size.width / max(size.height, 1)) }

    public init(count: Int, size: CGSize, top: CGFloat = 0, bottom: CGFloat = 0, side: CGFloat = 0) {
        self.size = size
        let rows = Self.rows(count), perRow = max((count + rows - 1) / rows, 1)
        positions = (0..<count).map { i in
            let row = i / perRow
            let inRow = min(count - row * perRow, perRow)
            let x = (Float(i % perRow) - Float(inRow - 1) / 2) * 2.3
            return SIMD3(x, Self.boxHalf.y + 0.02, (Float(rows - 1) / 2 - Float(row)) * 4)
        }
        let pitch: Float = rows > 1 ? 0.6 : 0.36
        forward = SIMD3(0, -sin(pitch), -cos(pitch))
        up = SIMD3(0, cos(pitch), -sin(pitch))

        // Pull back until every Spark fits, then shift the lens to centre them.
        let area = CGRect(x: side, y: top, width: max(size.width - 2 * side, 1), height: max(size.height - top - bottom, 1))
        var distance: Float = 3.5
        var bounds = CGRect.null
        repeat {
            eye = SIMD3(0, Self.boxHalf.y, 0) - forward * distance
            bounds = positions.indices.reduce(CGRect.null) { $0.union(frame(of: $1)) }
            distance += 0.1
        } while (bounds.width > area.width || bounds.height > area.height) && distance < 80
        guard !bounds.isNull, size.width > 0, size.height > 0 else { return }
        shift = SIMD2(Float((area.midX - bounds.midX) / size.width * 2), Float((bounds.midY - area.midY) / size.height * 2))
    }

    /// Projects a world position to view coordinates (origin top left).
    public func project(_ p: SIMD3<Float>) -> CGPoint {
        let rel = p - eye
        let depth = max(simd_dot(rel, forward), 0.01) * Self.tanHalfFOV
        let x = simd_dot(rel, right) / (depth * aspect) + shift.x
        let y = simd_dot(rel, up) / depth + shift.y
        return CGPoint(x: CGFloat(x + 1) / 2 * size.width, y: CGFloat(1 - y) / 2 * size.height)
    }

    /// Bounding rectangle of a Spark in view coordinates.
    public func frame(of index: Int) -> CGRect {
        let h = Self.boxHalf
        var rect = CGRect.null
        for corner in 0..<8 {
            let sign = SIMD3<Float>(corner & 1 == 0 ? -1 : 1, corner & 2 == 0 ? -1 : 1, corner & 4 == 0 ? -1 : 1)
            rect = rect.union(CGRect(origin: project(positions[index] + h * sign), size: .zero))
        }
        return rect
    }
}
