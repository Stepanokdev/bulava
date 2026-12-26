import SwiftUI

/// The Lock Screen face of the Live Activity: what the Mac is working on, by name, or that nothing
/// runs, or that the Mac has gone quiet (`ShiftFace` decides which).
///
/// Kept free of ActivityKit so the exact layout can be rendered and measured on any platform. The
/// system clips whatever runs past the height it gives, so each piece of work is one line and
/// `ViewThatFits` takes as many as there is room for, down to the small card and then to a single
/// line. A Mac's menu bar gives about 60 points: the header with nothing under it was all it showed.
struct LockScreenShift: View {
    let face: ShiftFace

    var body: some View {
        ViewThatFits(in: .vertical) {
            content(maxRows: 3)
            content(maxRows: 2)
            content(maxRows: 1)
            content(maxRows: 0)
            content(maxRows: 0, extras: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // Not private: the layout check measures each variant's natural height.
    @ViewBuilder func content(maxRows: Int, extras: Bool = true) -> some View {
        if maxRows == 0 {
            SmallShift(face: face, details: extras)
        } else if face.state != .quiet && face.lines.isEmpty && face.total == 0
                    && face.waiting == 0 && face.ready == 0 && face.heard == nil {
            HStack(spacing: 8) {
                Mark().fill(Palette.lime).frame(width: 11, height: 16)
                    .accessibilityLabel("Bulava")
                Headline(face: face)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 8)
        } else {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    BrandLabel().lineLimit(1).minimumScaleFactor(0.7)
                    Spacer(minLength: 4)
                    Headline(face: face).layoutPriority(1)
                }
                ShiftDetails(face: face, rows: maxRows)
            }
            .padding(.vertical, 6)
        }
    }
}

// MARK: - Pieces (shared with the small card and the Dynamic Island)

/// What the card is about, in a word: how many work, a pause, nothing, or no word from the Mac.
struct Headline: View {
    let face: ShiftFace

    var body: some View {
        HStack(spacing: 5) {
            switch face.state {
            case .working(let count):
                Circle().fill(Palette.lime).frame(width: 6, height: 6)
                Text(String(format: String(localized: "live.working"), count))
                    .monospacedDigit()
            case .paused:
                Image(systemName: "pause.fill").foregroundStyle(Palette.secondary)
                Text("live.paused")
            case .idle:
                Text("live.idle")
            case .quiet:
                Image(systemName: "moon.zzz").foregroundStyle(Palette.secondary)
                Text("live.quiet")
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Palette.text)
        .lineLimit(1)
        .minimumScaleFactor(0.65)
        .accessibilityElement(children: .combine)
    }
}

struct ShiftDetails: View {
    let face: ShiftFace
    let rows: Int

    var body: some View {
        let shown = face.state == .quiet ? [] : Array(face.lines.prefix(rows))
        VStack(alignment: .leading, spacing: 5) {
            ForEach(shown.indices, id: \.self) { index in
                Row(line: shown[index], ended: face.ended)
            }
            if face.state != .quiet {
                HStack(spacing: 10) {
                    if face.total > shown.count {
                        Text(String(format: String(localized: "live.more"), face.total - shown.count))
                    }
                    ShiftCounts(face: face)
                }
            }
            if shown.isEmpty {
                LastUpdate(face: face)
            }
        }
        .font(.caption)
        .foregroundStyle(Palette.secondary)
        .lineLimit(1)
    }
}

struct LastUpdate: View {
    let face: ShiftFace

    var body: some View {
        if let heard = face.heard {
            HStack(spacing: 4) {
                Text("live.updated")
                Text(heard, style: .time).monospacedDigit().layoutPriority(1)
            }
            .accessibilityElement(children: .combine)
        } else if face.state == .quiet {
            Text("live.unknown")
        }
    }
}

/// What waits for the director and what is ready to read. Not said once the Mac has gone quiet.
struct ShiftCounts: View {
    let face: ShiftFace
    var icons = false

    var body: some View {
        if face.state != .quiet {
            if face.waiting > 0 {
                count(String(localized: "live.waiting"), face.waiting, "questionmark.circle.fill", Palette.orange)
            }
            if face.ready > 0 {
                count(String(localized: "live.ready"), face.ready, "doc.text", Palette.green)
            }
        }
    }

    private func count(_ label: String, _ value: Int, _ symbol: String, _ tint: Color) -> some View {
        HStack(spacing: 3) {
            if icons {
                Image(systemName: symbol)
            } else {
                Text(verbatim: label + " ·")
            }
            Text(value, format: .number).fontDesign(.rounded).monospacedDigit().bold()
        }
        .foregroundStyle(tint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(label), \(value)"))
    }
}

/// One piece of work on one line: its project's mark, its name, and the time it has been going —
/// counted up by the system, no push needed — or how it ended.
struct Row: View {
    let line: LiveBox.Line
    let ended: Bool
    var small = false

    var body: some View {
        if small && ended {
            ViewThatFits(in: .horizontal) {
                row(symbolOnly: false)
                row(symbolOnly: true)
            }
        } else {
            row(symbolOnly: false)
        }
    }

    private func row(symbolOnly: Bool) -> some View {
        HStack(spacing: small ? 4 : 8) {
            ProjectChip(product: line.product, ended: ended, outcome: line.outcome)
                .accessibilityLabel(Text(verbatim: line.product))
            Text(verbatim: line.title)
                .font(small ? .caption.weight(.medium) : .subheadline.weight(.medium))
                .foregroundStyle(Palette.text)
                .frame(maxWidth: .infinity, alignment: .leading)
            if ended {
                let outcome = Outcome(line.outcome)
                Group {
                    if symbolOnly {
                        Image(systemName: outcome.symbol).accessibilityLabel(Text(verbatim: outcome.word))
                    } else {
                        Text(verbatim: outcome.word).fixedSize()
                    }
                }
                .foregroundStyle(outcome.tint)
                .layoutPriority(1)
            } else if line.outcome == "paused" {
                Text("live.waits").layoutPriority(1)
            } else if !small, let since = line.since {
                Text(timerInterval: since...Date.distantFuture, countsDown: false)
                    .font(.system(.subheadline, design: .rounded).monospacedDigit())
                    .minimumScaleFactor(0.75)
                    .frame(width: 66, alignment: .trailing)
                    .multilineTextAlignment(.trailing)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(Palette.secondary)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

/// A project's mark, the way a Reminders list or a Shortcut carries its own: a rounded tile with
/// the product's initials, so two chats of the same product read as one project at a glance and the
/// row stays a single line. A lime tile marks the one still working; an ended one wears its
/// outcome's colour.
struct ProjectChip: View {
    let product: String
    let ended: Bool
    var outcome: String? = nil

    private var initials: String {
        let words = product.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "_" })
        let letters = words.prefix(2).compactMap { $0.first }
        if letters.isEmpty { return "•" }
        return String(letters).uppercased()
    }

    private var tint: Color {
        if ended { return Outcome(outcome).tint }
        return outcome == "paused" ? Palette.secondary : Palette.lime
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(tint.opacity(0.18))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(tint.opacity(0.5), lineWidth: 1))
            .overlay(
                Text(verbatim: initials)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(ended ? Outcome(outcome).tint : Palette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 1)
            )
            .frame(width: 22, height: 22)
    }
}

struct Outcome {
    let code: String?
    init(_ code: String?) { self.code = code }

    var symbol: String {
        switch code {
        case "done": "checkmark.circle.fill"
        case "attention": "questionmark.circle.fill"
        case "failed": "exclamationmark.triangle.fill"
        default: "stop.circle"
        }
    }

    var tint: Color {
        switch code {
        case "done": Palette.green
        case "attention": Palette.orange
        case "failed": Palette.red
        default: Palette.secondary
        }
    }

    var word: String {
        switch code {
        case "done": String(localized: "live.outcome.done")
        case "attention": String(localized: "live.outcome.attention")
        case "failed": String(localized: "live.outcome.failed")
        default: String(localized: "live.outcome.stopped")
        }
    }
}

struct BrandLabel: View {
    var body: some View {
        HStack(spacing: 6) {
            Mark().fill(Palette.lime).frame(width: 11, height: 16)
            Text(verbatim: "Bulava")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.text)
        }
    }
}

/// The desktop's palette on the app icon's deep green — the same values as the phone's dark theme.
enum Palette {
    static let field = Color(red: 0x16 / 255, green: 0x29 / 255, blue: 0x1C / 255)
    static let lime = Color(red: 0xC7 / 255, green: 0xF1 / 255, blue: 0x83 / 255)
    static let text = Color(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF3 / 255)
    static let secondary = Color(red: 0xB5 / 255, green: 0xB5 / 255, blue: 0xBB / 255)
    static let faint = Color(red: 0x7C / 255, green: 0x7C / 255, blue: 0x83 / 255)
    static let orange = Color(red: 0xE8 / 255, green: 0xA4 / 255, blue: 0x5D / 255)
    static let green = Color(red: 0x69 / 255, green: 0xC5 / 255, blue: 0x8C / 255)
    static let red = Color(red: 0xEF / 255, green: 0x77 / 255, blue: 0x70 / 255)
}

/// The Bulava mark, from the same outline as the Mac's `BulavaGlyph`.
struct Mark: Shape {
    private static let bounds = CGRect(x: 324, y: 216, width: 401.5, height: 591)
    private static let outline =
        "M550.1 216 L567.9 216 L576.9 217.6 L586.7 220.9 L596.3 225.7 L603.7 230.6 L613.4 239.5 L622.2"
        + " 251.6 L627.1 261.3 L632 279.2 L632 300.3 L628.7 313.4 L621.5 328.7 L619.2 330.6 L615 337.6"
        + " L602.8 349 L588.6 357.2 L580.4 366.2 L577.2 375.2 L577.2 407.6 L581.3 416.6 L588.6 423.1 L610"
        + " 430.5 L626.2 438.6 L652 455.5 L673 474.1 L673.2 475.5 L680.3 482.2 L691.6 496.7 L700.5 510.5"
        + " L710.2 529.8 L719.1 554.9 L723.1 572.6 L725.5 592.1 L725.5 621.2 L722.3 645.5 L715.8 669.7"
        + " L709.4 686.7 L700.5 704.4 L683.5 730.3 L674.8 739.4 L674.7 740.8 L652.8 761.8 L642.4 769.8"
        + " L622.1 782.8 L603.6 791.6 L588.2 797.3 L570.5 802.1 L543 806.2 L529.1 806.2 L528.4 807 L505"
        + " 806.2 L479.1 802.1 L447.5 792.4 L424.2 781.2 L408.8 771.4 L395.1 761 L373.3 740 L353.9 714.2"
        + " L341.8 691.5 L331.3 663.2 L326.4 642.3 L324 621.2 L324 234.9 L327.3 226.6 L332.2 221.7 L341.3"
        + " 218.4 L436.5 218.4 L444.8 221.7 L449.7 226.6 L452.2 231.5 L453 235.7 L453 620.4 L453.8 626.1"
        + " L457.9 639.9 L465.2 653.7 L470 660.1 L481.3 670.7 L496.7 679.6 L506.5 682.8 L514.6 684.4 L534.9"
        + " 684.4 L553.6 679.6 L563.3 674.7 L574.6 666.6 L581.1 660.1 L590 648 L594.9 638.3 L598.9 625.3"
        + " L600.6 614.8 L599.7 594.4 L594.9 577.4 L584.4 559.6 L570.6 545.8 L559.2 538.5 L557.2 538.5 L552"
        + " 535.3 L536.5 531.3 L521.1 530.4 L508.1 532.1 L498.7 535.3 L491.2 535.3 L483.7 530.3 L481.2 525.3"
        + " L481.2 436.5 L482.9 431.5 L489.4 424.1 L495.2 421.6 L500.3 421.6 L516.2 418.4 L525.2 418.4 L531"
        + " 416.7 L536.8 411.8 L540.1 404.3 L540.1 375.2 L536.8 366.2 L528.7 357.2 L516.8 350.6 L504.7 340"
        + " L496.6 329.6 L490.1 316.6 L485.3 296.3 L485.3 284.1 L486.9 273.5 L490.1 263 L495.8 251.7 L508"
        + " 236.2 L521.7 225.8 L529.8 221.7 Z"

    /// The outline's corners, in the order drawn.
    private static let points: [CGPoint] = {
        let numbers = outline.split(whereSeparator: { " MLZ".contains($0) }).compactMap { Double($0) }
        return stride(from: 0, to: numbers.count - 1, by: 2).map { CGPoint(x: numbers[$0], y: numbers[$0 + 1]) }
    }()

    func path(in rect: CGRect) -> Path {
        let b = Self.bounds
        let scale = min(rect.width / b.width, rect.height / b.height)
        let dx = rect.midX - (b.minX + b.width / 2) * scale
        let dy = rect.midY - (b.minY + b.height / 2) * scale
        var path = Path()
        path.addLines(Self.points.map { CGPoint(x: $0.x * scale + dx, y: $0.y * scale + dy) })
        path.closeSubpath()
        return path
    }
}
