import CoreGraphics
import simd
import Testing
@testable import SparkishCore

@Suite struct GraphicsTests {
    private let spiky: [SIMD2<Double>] = [0, 0, 1, 0.2, 0.9, 0.9, 0].enumerated().map { SIMD2(Double($0), $1) }

    @Test func curvePassesThroughEverySample() {
        let curve = MonotoneCurve.runs(spiky, step: 0.1)[0]
        for p in spiky { #expect(curve.contains(p)) }
    }

    @Test func curveNeverOvershootsNeighbours() {
        let curve = MonotoneCurve.runs(spiky, step: 0.05)[0]
        for v in curve {
            let i = min(Int(v.x), spiky.count - 2)
            let lo = min(spiky[i].y, spiky[i + 1].y), hi = max(spiky[i].y, spiky[i + 1].y)
            #expect(v.y >= lo - 1e-9 && v.y <= hi + 1e-9)
        }
    }

    @Test func curveBreaksAtOutages() {
        let points: [SIMD2<Double>] = [[0, 1], [1, 1], [2, 1], [30, 1], [31, 1]]
        #expect(MonotoneCurve.runs(points, step: 1, gap: 5).map(\.count) == [3, 2])
    }

    @Test func curveHandlesTinyInputs() {
        #expect(MonotoneCurve.runs([], step: 1).isEmpty)
        #expect(MonotoneCurve.runs([[0, 1]], step: 1) == [[[0, 1]]])
        #expect(MonotoneCurve.runs([[0, 1], [0, 2], [0, 3]], step: 1)[0].allSatisfy { $0.y.isFinite })
    }

    @Test(arguments: [1, 2, 4, 6, 7, 12], [CGSize(width: 720, height: 300), CGSize(width: 1800, height: 300)])
    func stageKeepsEverySparkInsideTheInsets(count: Int, size: CGSize) {
        let layout = StageLayout(count: count, size: size, top: 40, bottom: 50, side: 20)
        #expect(layout.positions.count == count)
        for i in 0..<count {
            let f = layout.frame(of: i)
            #expect(f.minX >= 19 && f.maxX <= size.width - 19)
            #expect(f.minY >= 39 && f.maxY <= size.height - 49)
        }
    }

    @Test func emptyStageIsHarmless() {
        let layout = StageLayout(count: 0, size: .zero)
        #expect(layout.positions.isEmpty)
        #expect(layout.shift == .zero)
    }
}
