import SwiftUI

/// Mount on invocation. Supply a normalized microphone or playback level (0...1).
struct BulavaVoiceMark: View {
    enum Phase { case listening, thinking, speaking }
    var phase: Phase
    var level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date.now

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { timeline in
            VoiceFrame(time: reduceMotion ? 1.5 : max(0, timeline.date.timeIntervalSince(start)),
                       level: reduceMotion ? 0 : min(1, max(0, level)),
                       thinking: phase == .thinking ? 1 : 0,
                       speaking: phase == .speaking ? 1 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: level)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.4), value: phase)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

struct VoiceFrame: View, Animatable {
    var time, level, thinking, speaking: Double
    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { .init(level, .init(thinking, speaking)) }
        set { (level, thinking, speaking) = (newValue.first, newValue.second.first, newValue.second.second) }
    }

    private static let mark = Path(BulavaGlyph.cgPath(in: CGRect(x: -72, y: -88, width: 144, height: 176)))
    private let lime = Color(red: 0.82, green: 0.99, blue: 0.46)
    private let mint = Color(red: 0.24, green: 1, blue: 0.72)
    private let teal = Color(red: 0.08, green: 0.8, blue: 0.82)

    private func reveal(_ delay: Double, _ duration: Double) -> Double {
        let x = min(1, max(0, (time - delay) / duration))
        return 1 - pow(1 - x, 3)
    }

    var body: some View {
        Canvas { ctx, size in
            let scale = min(size.width, size.height) / 600
            ctx.translateBy(x: size.width / 2, y: size.height / 2)
            ctx.scaleBy(x: scale, y: scale)
            let open = reveal(0.12, 0.78)
            let energy = level * (1 - thinking)
            let radius = 159 + 4 * sin(time * 2.6) + 19 * energy - 13 * thinking
            let palette = Gradient(colors: [mint, lime, .white, lime, mint, teal, mint])
            let light = GraphicsContext.Shading.conicGradient(palette, center: .zero, angle: .radians(time * 0.88))
            func glow(_ point: CGPoint, _ r: Double, _ color: Color, _ alpha: Double) {
                ctx.fill(Path(ellipseIn: CGRect(x: point.x - r, y: point.y - r, width: 2*r, height: 2*r)),
                         with: .radialGradient(Gradient(colors: [color.opacity(alpha), color.opacity(alpha * 0.32), color.opacity(0)]),
                                               center: point, startRadius: 0, endRadius: r))
            }
            glow(.zero, 293, mint, open * (0.23 + energy * 0.13))
            let pulse = reveal(0.12, 1.15)
            if pulse < 1 {
                let r = 56 + 225 * pulse
                ctx.stroke(Path(ellipseIn: CGRect(x: -r, y: -r, width: 2*r, height: 2*r)),
                           with: .color(lime.opacity(0.65 * (1 - pulse))), lineWidth: 1.6)
            }
            var waves = ctx
            waves.opacity = open
            waves.scaleBy(x: 0.3 + open * 0.7, y: 0.3 + open * 0.7)
            let depth = (1 - 0.88 * thinking) * (14 + 23 * energy + 5 * speaking)
            let count = scale < 0.4 ? 12 : 32
            for i in 0...count {
                let u = Double(i) / Double(count) - 0.5
                var line = Path()
                for j in 0..<180 {
                    let a = Double(j) * .pi / 90
                    let swell = sin(3*a - 2*time + u * 3.5) + 0.54 * cos(2*a + 1.7*time - u * 3)
                    let ripple = sin(5*a - 2.6*time + u * 4) * (0.23 + 0.3 * speaking)
                    let r = radius + u * 12 + depth * (swell + ripple)
                    let p = CGPoint(x: r * cos(a), y: r * sin(a))
                    if j == 0 { line.move(to: p) } else { line.addLine(to: p) }
                }
                line.closeSubpath()
                if i.isMultiple(of: count / 4) {
                    var halo = waves
                    halo.opacity = open * 0.19
                    halo.addFilter(.blur(radius: 14 * scale))
                    halo.stroke(line, with: light, lineWidth: 16)
                }
                var thread = waves
                thread.opacity = open * (abs(u) == 0.5 ? 0.87 : 0.13 * 32 / Double(count))
                thread.stroke(line, with: light, lineWidth: abs(u) == 0.5 ? 1.45 : 0.85)
            }
            if thinking > 0 {
                for i in 0..<3 {
                    let a = time * 3.7 + Double(i) * 2 * .pi / 3
                    let p = CGPoint(x: radius * cos(a), y: radius * sin(a))
                    glow(p, 31, lime, thinking)
                    glow(p, 7, .white, thinking)
                }
            }
            let appear = reveal(0.07, 0.48)
            let zoom = 0.64 + 0.36 * appear + 0.05 * energy + 0.012 * sin(time * 2.6)
            ctx.scaleBy(x: zoom, y: zoom)
            let dot = CGPoint(x: 10, y: -66)
            glow(dot, 95, lime, reveal(0, 0.12) * (0.23 + 0.7 * (1 - open)))
            var logo = ctx
            logo.opacity = appear
            let y = 32 * sin(time * 2) + 160 * (1 - appear)
            logo.fill(Self.mark, with: .linearGradient(Gradient(colors: [.white, lime, mint]),
                                                       startPoint: CGPoint(x: -48, y: y - 100),
                                                       endPoint: CGPoint(x: 65, y: y + 122)))
            logo.stroke(Self.mark, with: .color(.white.opacity(0.48)), lineWidth: 1)
            glow(dot, 24, .white, reveal(0, 0.1) * (1 - appear + 0.42 * energy))
        }
    }
}

#Preview {
    BulavaVoiceMark(phase: .listening, level: 0.25)
        .frame(width: 360, height: 360)
        .background(Color(red: 0.025, green: 0.075, blue: 0.06))
}
