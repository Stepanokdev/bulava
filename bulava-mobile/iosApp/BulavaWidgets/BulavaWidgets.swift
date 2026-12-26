import ActivityKit
import SwiftUI
import WidgetKit

@main
struct BulavaWidgets: WidgetBundle {
    var body: some Widget {
        ShiftActivity()
        AutonomyWidget()
        OutcomesWidget()
        ReceiptWidget()
        RhythmWidget()
        VolumeWidget()
        LimitsWidget()
        NowWidget()
        WeekAtAGlanceWidget()
    }
}

/// The card for the place it is shown in: a phone's Lock Screen, or a watch.
private struct ShiftCard: View {
    @Environment(\.activityFamily) private var family
    let face: ShiftFace

    var body: some View {
        if family == .small {
            SmallShift(face: face)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        } else {
            LockScreenShift(face: face)
        }
    }
}

private extension ActivityViewContext where Attributes == ShiftAttributes {
    var face: ShiftFace {
        ShiftFace(names: state.names, working: state.working, waiting: state.waiting,
                  ready: state.ready, stale: isStale, at: state.at)
    }
}

/// What the Mac is working on, on the Lock Screen, in the Dynamic Island, on an Apple Watch and in
/// a Mac's menu bar. Every one of them reads the same `ShiftFace`, so none can say "Working" while
/// another knows better. The faces are kept in files free of ActivityKit, to be measured off a device.
struct ShiftActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ShiftAttributes.self) { context in
            let face = context.face
            ShiftCard(face: face)
                .activityBackgroundTint(Palette.field)
                .activitySystemActionForegroundColor(Palette.lime)
                .widgetURL(face.names?.link)
        } dynamicIsland: { context in
            let face = context.face
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    BrandLabel().padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if !face.isLong { Headline(face: face).padding(.trailing, 4) }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 5) {
                        if face.isLong { Headline(face: face) }
                        ShiftDetails(face: face, rows: 1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                Mark().fill(Palette.lime).frame(width: 10, height: 15)
                    .accessibilityLabel("Bulava")
            } compactTrailing: {
                Compact(face: face)
            } minimal: {
                Compact(face: face, minimal: true)
            }
            .widgetURL(face.names?.link)
            .keylineTint(Palette.lime)
        }
        .supplementalActivityFamilies([.small])
    }
}

private extension ShiftFace {
    /// Said in more words than fit beside the camera: these take a line of their own below it.
    var isLong: Bool { state == .idle || state == .quiet }
}

/// In the island's corner: the one running piece's time or how many run, and a symbol otherwise.
private struct Compact: View {
    let face: ShiftFace
    var minimal = false

    var body: some View {
        Group {
            switch face.state {
            case .working(let count):
                if !minimal, count == 1, !face.ended,
                   let since = face.lines.first(where: { $0.outcome != "paused" })?.since {
                    Text(timerInterval: since...Date.distantFuture, countsDown: false)
                        .frame(maxWidth: 48)
                        .minimumScaleFactor(0.7)
                } else {
                    Text(count, format: .number)
                        .accessibilityLabel(Text(String(format: String(localized: "live.working"), count)))
                }
            case .paused:
                Image(systemName: "pause.fill").foregroundStyle(Palette.secondary)
                    .accessibilityLabel(Text("live.paused"))
            case .idle:
                if face.waiting > 0 {
                    Image(systemName: "questionmark.circle.fill").foregroundStyle(Palette.orange)
                        .accessibilityLabel(Text("live.outcome.attention"))
                } else {
                    Image(systemName: "checkmark").foregroundStyle(Palette.green)
                        .accessibilityLabel(Text("live.idle"))
                }
            case .quiet:
                Image(systemName: "moon.zzz").foregroundStyle(Palette.secondary)
                    .accessibilityLabel(Text("live.quiet"))
            }
        }
        .foregroundStyle(Palette.lime)
        .font(.system(size: 14, weight: .semibold, design: .rounded).monospacedDigit())
        .lineLimit(1)
    }
}

#Preview("Lock Screen", as: .content, using: ShiftAttributes()) {
    ShiftActivity()
} contentStates: {
    ShiftAttributes.ContentState(working: 2, waiting: 1, ready: 0, box: LiveBox(
        running: [.init(title: "Why does the export button stay grey", product: "Narada",
                        sinceMs: Int64(Date().addingTimeInterval(-754).timeIntervalSince1970 * 1000), outcome: nil),
                  .init(title: "Import speed", product: "Narada",
                        sinceMs: Int64(Date().addingTimeInterval(-3_100).timeIntervalSince1970 * 1000), outcome: nil)],
        count: 2, ended: [], over: false, productID: nil, chatID: nil))
    ShiftAttributes.ContentState(working: 0, waiting: 1, ready: 1, box: LiveBox(
        running: [], count: 0,
        ended: [.init(title: "Why does the export button stay grey", product: "Narada", sinceMs: nil, outcome: "done"),
                .init(title: "Import speed", product: "Narada", sinceMs: nil, outcome: "attention")],
        over: true, productID: nil, chatID: nil))
    ShiftAttributes.ContentState(working: 1, waiting: 2, ready: 3).read()
    ShiftAttributes.ContentState(working: 0, waiting: 0, ready: 0, box: LiveBox(
        running: [.init(title: "Import speed", product: "Narada", sinceMs: nil, outcome: "paused")],
        count: 1, ended: [], over: false, productID: nil, chatID: nil))
    ShiftAttributes.ContentState(working: 0, waiting: 0, ready: 0).read()
}
