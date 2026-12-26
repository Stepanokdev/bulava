import SwiftUI

/// The Live Activity in two lines: an Apple Watch's Smart Stack, CarPlay, and the short strip a
/// Mac's menu bar gives the Lock Screen face. The state, then the one thing most worth knowing.
struct SmallShift: View {
    let face: ShiftFace
    var details = true

    private var hasCounts: Bool {
        face.state != .quiet && (face.waiting > 0 || face.ready > 0)
    }

    private var singleStart: Date? {
        guard face.state == .working(1), !face.ended,
              let first = face.lines.first, first.outcome != "paused" else { return nil }
        return first.since
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Mark().fill(Palette.lime).frame(width: 9, height: 14)
                    .accessibilityLabel("Bulava")
                Headline(face: face).fontDesign(.rounded).layoutPriority(1)
                Spacer(minLength: 0)
                if hasCounts && !face.lines.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { ShiftCounts(face: face, icons: true) }
                        if face.waiting > 0 && face.ready > 0 {
                            HStack(spacing: 3) {
                                Image(systemName: "questionmark.circle.fill")
                                Text(face.waiting, format: .number).fontDesign(.rounded).monospacedDigit().bold()
                            }
                            .foregroundStyle(Palette.orange)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text("\(Text("live.waiting")), \(face.waiting)"))
                        }
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
                if let since = singleStart {
                    Text(timerInterval: since...Date.distantFuture, countsDown: false)
                        .font(.system(.caption, design: .rounded).monospacedDigit())
                        .minimumScaleFactor(0.75)
                        .frame(width: 44, alignment: .trailing)
                        .multilineTextAlignment(.trailing)
                }
            }
            if details {
                if face.state != .quiet, let first = face.lines.first {
                    Row(line: first, ended: face.ended, small: true)
                } else if hasCounts {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { ShiftCounts(face: face) }
                        HStack(spacing: 8) { ShiftCounts(face: face, icons: true) }
                    }
                } else {
                    LastUpdate(face: face)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(Palette.secondary)
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview("Small · Watch and Mac") {
    let now = Int64(Date().timeIntervalSince1970)
    VStack(spacing: 12) {
        SmallShift(face: ShiftFace(names: nil, working: 2, waiting: 1, ready: 3,
                                   stale: false, at: now))
            .frame(width: 152, height: 60)
        SmallShift(face: ShiftFace(names: nil, working: 2, stale: true, at: now - 1800))
            .frame(width: 152, height: 60)
        SmallShift(face: ShiftFace(names: nil, working: 1, stale: false, at: now))
            .frame(width: 408, height: 60)
    }
    .background(Palette.field)
}
