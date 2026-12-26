import Foundation

/// What the Live Activity is allowed to say, worked out once for every place that shows it: the
/// Lock Screen, the Dynamic Island, the small card on an Apple Watch and a Mac's menu bar.
///
/// Each of them used to decide for itself, and they said "Working" for a Mac that had gone quiet
/// and for one where nothing ran.
struct ShiftFace {
    enum State: Equatable {
        /// This many pieces of work are being done.
        case working(Int)
        /// Work is open, and all of it waits for a limit or for the network.
        case paused
        /// Nothing runs.
        case idle
        /// The Mac has not been heard from for a while: whatever the card knew may no longer hold.
        case quiet
    }

    let names: LiveBox?
    let working: Int
    let waiting: Int
    let ready: Int
    let state: State
    /// When the Mac was last heard from, if the card knows.
    let heard: Date?

    init(names: LiveBox?, working: Int, waiting: Int = 0, ready: Int = 0, stale: Bool, at: Int64? = nil) {
        self.names = names
        self.waiting = max(0, waiting)
        self.ready = max(0, ready)
        heard = at.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        // The Mac counts what is being worked on. At most three pieces are named, so the names can
        // only add to that count — from an older Mac, which left a chat being answered out of it.
        let open = names?.running ?? []
        let going = max(0, working, open.filter { $0.outcome != "paused" }.count)
        self.working = going
        if names?.over == true {
            // A stretch that is known to have ended does not go out of date.
            state = .idle
        } else if stale {
            state = .quiet
        } else if going > 0 {
            state = .working(going)
        } else {
            state = open.isEmpty ? .idle : .paused
        }
    }

    /// The pieces worth naming: what runs, or how the last of it ended.
    var lines: [LiveBox.Line] { names.map { $0.running.isEmpty ? $0.ended : $0.running } ?? [] }
    var ended: Bool { names?.running.isEmpty ?? true }
    /// How many of them there are in all, named or not.
    var total: Int { names.map { $0.running.isEmpty ? $0.ended.count : max($0.count, $0.running.count) } ?? 0 }
}
