import AppKit
import SwiftUI

// Gauges move on every sample, on every Spark. Animating them in SwiftUI lays out the whole page at the
// display's refresh rate (about 45% of a core); Core Animation does it in the window server for free.

/// Animates one layer property from wherever it is on screen now.
@MainActor
private func glide<Value: Equatable>(_ layer: CALayer, _ key: String, to value: Value, animated: Bool) {
    guard let current = layer.value(forKeyPath: key) as? Value, current != value else { return }
    if animated {
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = (layer.presentation() ?? layer).value(forKeyPath: key)
        animation.duration = 0.6
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: key)
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.setValue(value, forKeyPath: key)
    CATransaction.commit()
}

/// Glowing arc for `RingGauge`.
struct RingArc: NSViewRepresentable {
    var fraction: Double
    var color: Color
    var lineWidth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> RingArcView { RingArcView() }

    func updateNSView(_ view: RingArcView, context: Context) {
        view.apply(fraction: fraction, color: NSColor(color), lineWidth: lineWidth, animated: !reduceMotion)
    }
}

final class RingArcView: NSView {
    private let glow = CALayer()
    private let gradient = CAGradientLayer()
    private let arc = CAShapeLayer()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        gradient.type = .conic
        // The seam sits a little before twelve o'clock, clear of the arc's rounded start.
        gradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        gradient.endPoint = CGPoint(x: 0.36, y: 0)
        arc.fillColor = nil
        arc.strokeColor = .black
        arc.lineCap = .round
        arc.strokeEnd = 0
        gradient.mask = arc
        glow.addSublayer(gradient)
        glow.shadowOffset = .zero
        glow.shadowOpacity = 0.55
        layer?.addSublayer(glow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Top-left origin, so the arc runs clockwise from twelve o'clock.
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(fraction: Double, color: NSColor, lineWidth: CGFloat, animated: Bool) {
        arc.lineWidth = lineWidth
        gradient.colors = [color.withAlphaComponent(0.55).cgColor, color.cgColor]
        glow.shadowColor = color.cgColor
        glow.isHidden = fraction <= 0   // a zero-length arc would still draw its round cap as a dot
        glide(arc, "strokeEnd", to: CGFloat(fraction), animated: animated && window != nil)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [glow, gradient, arc] { layer.frame = bounds }
        glow.shadowRadius = bounds.width * 0.05
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: max((bounds.width - arc.lineWidth) / 2, 0),
                    startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: false)
        arc.path = path
        CATransaction.commit()
    }
}

/// One or more bars on tracks, filling along `axis`.
struct LayerBars: NSViewRepresentable {
    struct Bar: Equatable {
        var fraction: Double
        var color: Color
    }

    var bars: [Bar]
    var axis: Axis
    var track: Color
    var spacing: CGFloat = 0
    var cornerRadius: CGFloat = 2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> LayerBarsView { LayerBarsView() }

    func updateNSView(_ view: LayerBarsView, context: Context) {
        view.apply(self, animated: !reduceMotion)
    }
}

final class LayerBarsView: NSView {
    private var content: LayerBars?
    private var tracks: [CALayer] = []
    private var fills: [CAGradientLayer] = []

    init() {
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(_ content: LayerBars, animated: Bool) {
        self.content = content
        if tracks.count != content.bars.count {
            tracks.forEach { $0.removeFromSuperlayer() }
            tracks = content.bars.map { _ in CALayer() }
            fills = content.bars.map { _ in CAGradientLayer() }
            for (track, fill) in zip(tracks, fills) {
                fill.anchorPoint = .zero
                track.addSublayer(fill)
                layer?.addSublayer(track)
            }
        }
        place(animated: animated && window != nil)
    }

    override func layout() {
        super.layout()
        place(animated: false)
    }

    private func place(animated: Bool) {
        guard let content, !tracks.isEmpty, bounds.width > 0 else { return }
        let count = CGFloat(tracks.count)
        let vertical = content.axis == .vertical
        // Bars sit side by side across the axis they fill along.
        let across = ((vertical ? bounds.width : bounds.height) - content.spacing * (count - 1)) / count
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in content.bars.enumerated() {
            let offset = CGFloat(i) * (across + content.spacing)
            let size = vertical ? CGSize(width: across, height: bounds.height) : CGSize(width: bounds.width, height: across)
            tracks[i].frame = CGRect(origin: vertical ? CGPoint(x: offset, y: 0) : CGPoint(x: 0, y: offset), size: size)
            tracks[i].backgroundColor = NSColor(content.track).cgColor
            tracks[i].cornerRadius = content.cornerRadius
            tracks[i].masksToBounds = true

            let color = NSColor(bar.color)
            fills[i].colors = [color.withAlphaComponent(0.6).cgColor, color.cgColor]
            fills[i].startPoint = vertical ? CGPoint(x: 0.5, y: 1) : CGPoint(x: 0, y: 0.5)
            fills[i].endPoint = vertical ? CGPoint(x: 0.5, y: 0) : CGPoint(x: 1, y: 0.5)
            fills[i].cornerRadius = content.cornerRadius
            // Full-size fill slid into the track, so only its position animates.
            fills[i].bounds.size = size
            let fraction = CGFloat(min(max(bar.fraction, 0), 1))
            let position = vertical ? CGPoint(x: 0, y: size.height * (1 - fraction)) : CGPoint(x: -size.width * (1 - fraction), y: 0)
            glide(fills[i], vertical ? "position.y" : "position.x", to: vertical ? position.y : position.x, animated: animated)
        }
        CATransaction.commit()
    }
}
