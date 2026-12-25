import AppKit
import SwiftUI

/// Motion that goes on while something works — a dot breathing, a ring going out from a dot, an
/// arc turning — animated by Core Animation, so the app does nothing for it frame by frame.
///
/// Drawn with SwiftUI's `repeatForever`, each one had the view that held it drawn again sixty
/// times a second on the main thread: under a running step, the whole row of a long answer; at the
/// foot of the sidebar, for as long as anything worked (a trace, 24 Dec). The look and the timing
/// are those of the SwiftUI animations they replace (`Motion.breathe`, the step's spinner).
struct LayerMotion: NSViewRepresentable {
    enum Kind: Equatable {
        /// A filled dot whose opacity goes from 1 to `low` and back, once a second each way.
        case breathe(low: Float)
        /// A ring on the dot's edge growing to `scale` times its size as it fades out from
        /// `opacity`, once a second. Still, it stays where it starts.
        case ring(scale: CGFloat, opacity: Float, lineWidth: CGFloat)
        /// The first `length` of a circle, turning once every `period` seconds.
        case spin(length: CGFloat, lineWidth: CGFloat, period: CFTimeInterval)
    }

    let kind: Kind
    let color: Color
    /// The dot's or the circle's diameter, centred in the view.
    let size: CGFloat

    func makeNSView(context: Context) -> LayerMotionView { LayerMotionView() }

    func updateNSView(_ view: LayerMotionView, context: Context) {
        view.configure(kind: kind, color: color, size: size, moving: context.environment.motionEnabled)
    }
}

final class LayerMotionView: NSView {
    private let shape = CAShapeLayer()
    private var kind = LayerMotion.Kind.breathe(low: 1)
    private var color = Color.clear
    private var size: CGFloat = 0
    private var moving = true
    private static let key = "layer.motion"

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        layer?.addSublayer(shape)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { false }

    func configure(kind: LayerMotion.Kind, color: Color, size: CGFloat, moving: Bool) {
        let changed = kind != self.kind || size != self.size || moving != self.moving
        self.kind = kind
        self.color = color
        self.size = size
        self.moving = moving
        if changed { shape.removeAnimation(forKey: Self.key) }
        draw()
    }

    override func layout() {
        super.layout()
        draw()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        draw()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        draw()
    }

    private func draw() {
        let side = size
        let box = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = box
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let ink = NSColor(color).cgColor
            let circle = CGRect(origin: .zero, size: box.size)
            switch kind {
            case .breathe:
                shape.path = CGPath(ellipseIn: circle, transform: nil)
                shape.fillColor = ink
                shape.strokeColor = nil
                shape.opacity = 1
            case .ring(_, let opacity, let lineWidth):
                shape.path = CGPath(ellipseIn: circle, transform: nil)
                shape.fillColor = nil
                shape.strokeColor = ink
                shape.lineWidth = lineWidth
                shape.opacity = opacity
            case .spin(let length, let lineWidth, _):
                // From three o'clock, clockwise, as SwiftUI's `trim` of a circle draws it.
                let path = CGMutablePath()
                path.addArc(center: CGPoint(x: circle.midX, y: circle.midY), radius: side / 2,
                            startAngle: 0, endAngle: -length * 2 * .pi, clockwise: true)
                shape.path = path
                shape.fillColor = nil
                shape.strokeColor = ink
                shape.lineWidth = lineWidth
                shape.lineCap = .round
                shape.opacity = 1
            }
        }
        CATransaction.commit()
        animate()
    }

    private func animate() {
        guard moving, window != nil, size > 0 else {
            shape.removeAnimation(forKey: Self.key)
            return
        }
        guard shape.animation(forKey: Self.key) == nil else { return }
        let breathe = CAMediaTimingFunction(controlPoints: 0.45, 0, 0.55, 1)
        let animation: CAAnimation
        switch kind {
        case .breathe(let low):
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = low
            fade.duration = 1
            fade.autoreverses = true
            fade.timingFunction = breathe
            animation = fade
        case .ring(let scale, let opacity, _):
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 1
            grow.toValue = scale
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = opacity
            fade.toValue = 0
            let group = CAAnimationGroup()
            group.animations = [grow, fade]
            group.duration = 1
            group.timingFunction = breathe
            animation = group
        case .spin(_, _, let period):
            // Clockwise on screen: the layer's angles turn the other way.
            let turn = CABasicAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = -2 * Double.pi
            turn.duration = period
            turn.timingFunction = CAMediaTimingFunction(name: .linear)
            animation = turn
        }
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        shape.add(animation, forKey: Self.key)
    }
}
