import AppKit
import SwiftUI

// MARK: - Where every row stands

/// The thread's rows as a column of heights: where each starts, which one is at a given height,
/// how tall the whole is. Measured heights where a row has been drawn, estimates elsewhere.
///
/// The SwiftUI thread before it (ScrollView + LazyVStack) could not put him back where he was
/// reading: rows it had never built stood at estimates it replaced with real heights whenever it
/// liked, moving what he read, and its positions were not counted from the origin its own
/// geometry reported (23 Dec, two attempts dropped). Here the positions are ours, so a place is a
/// row and a distance into it, and stays exactly that.
nonisolated struct ThreadLayout: Equatable {
    /// Room above the first row and below the last.
    var topPadding: CGFloat = 26
    var bottomPadding: CGFloat = 24

    private(set) var ids: [String] = []
    private(set) var heights: [CGFloat] = []
    private(set) var measured: [Bool] = []
    /// `starts[i]` is where row i starts, counted from the first row; one more than there are rows.
    private var starts: [CGFloat] = [0]
    private var index: [String: Int] = [:]

    var count: Int { ids.count }

    /// The rows, in order, each with its height: kept from before for a row still there, given by
    /// `estimate` for one that is new.
    mutating func replace(ids newIDs: [String], estimate: (String) -> CGFloat) {
        var known: [String: (CGFloat, Bool)] = [:]
        for (i, id) in ids.enumerated() { known[id] = (heights[i], measured[i]) }
        ids = newIDs
        heights = newIDs.map { known[$0]?.0 ?? estimate($0) }
        measured = newIDs.map { known[$0]?.1 ?? false }
        index = Dictionary(newIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        rebuildStarts(from: 0)
    }

    /// Rows added at `at` (new messages above the lines under the last one), each at its estimate;
    /// the rows above them are not looked at.
    mutating func insert(_ newIDs: [String], at at: Int, estimate: (String) -> CGFloat) {
        guard !newIDs.isEmpty else { return }
        ids.insert(contentsOf: newIDs, at: at)
        heights.insert(contentsOf: newIDs.map(estimate), at: at)
        measured.insert(contentsOf: Array(repeating: false, count: newIDs.count), at: at)
        starts.insert(contentsOf: Array(repeating: 0, count: newIDs.count), at: at + 1)
        for k in at..<ids.count { index[ids[k]] = k }
        rebuildStarts(from: at)
    }

    /// The rows in `range` replaced by `newIDs` (a long answer's parts, one more of them): a row
    /// still there keeps its height, a new one stands at its estimate; the rows above are not
    /// looked at.
    mutating func splice(_ range: Range<Int>, with newIDs: [String], estimate: (String) -> CGFloat) {
        var known: [String: (CGFloat, Bool)] = [:]
        for i in range { known[ids[i]] = (heights[i], measured[i]) }
        for id in ids[range] { index[id] = nil }
        ids.replaceSubrange(range, with: newIDs)
        heights.replaceSubrange(range, with: newIDs.map { known[$0]?.0 ?? estimate($0) })
        measured.replaceSubrange(range, with: newIDs.map { known[$0]?.1 ?? false })
        starts.replaceSubrange((range.lowerBound + 1)..<(range.upperBound + 1),
                               with: Array(repeating: 0, count: newIDs.count))
        for k in range.lowerBound..<ids.count { index[ids[k]] = k }
        rebuildStarts(from: range.lowerBound)
    }

    func row(_ id: String) -> Int? { index[id] }

    /// Where row `i` starts in the document.
    func top(_ i: Int) -> CGFloat { topPadding + starts[i] }
    func bottom(_ i: Int) -> CGFloat { topPadding + starts[i + 1] }

    var contentHeight: CGFloat { topPadding + (starts.last ?? 0) + bottomPadding }

    /// The row at document height `y` (the first or the last one past the ends).
    func row(atY y: CGFloat) -> Int? {
        guard !ids.isEmpty else { return nil }
        let local = y - topPadding
        var low = 0, high = ids.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= local { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// A row's height as drawn. Returns how much everything below it moved.
    @discardableResult
    mutating func setHeight(_ height: CGFloat, at i: Int) -> CGFloat {
        let delta = height - heights[i]
        measured[i] = true
        guard abs(delta) > 0.25 else { return 0 }
        heights[i] = height
        rebuildStarts(from: i)
        return delta
    }

    /// Every row back to its estimate's standing: measured at another width, its height says nothing.
    mutating func forgetMeasurements() {
        measured = Array(repeating: false, count: ids.count)
    }

    func isMeasured(_ i: Int) -> Bool { measured[i] }

    private mutating func rebuildStarts(from i: Int) {
        if starts.count != ids.count + 1 {
            starts = Array(repeating: 0, count: ids.count + 1)
            for k in 0..<ids.count { starts[k + 1] = starts[k] + heights[k] }
            return
        }
        for k in i..<ids.count { starts[k + 1] = starts[k] + heights[k] }
    }
}

/// Where he is reading: a row, and how far below its top the visible part of the thread starts.
nonisolated struct ThreadPlace: Equatable, Sendable {
    var rowID: String
    var offset: CGFloat
}

// MARK: - A long answer, several rows

/// Which part of a long answer a row draws, and its blocks.
///
/// An answer that grows while Claude writes was one row, drawn again whole each time a line came
/// in: SwiftUI laid out and rendered every block of it, from the first, once a second — 40-55 ms
/// a second on the main thread for a long turn of his, and growing with the turn (a trace, 24 Dec).
/// Cut into parts, the parts above the last stay as they were drawn, and a new line draws the last
/// part only. The cuts fall between the groups `BlockStack` draws, so the answer looks the same.
nonisolated struct ThreadEntryPart: Equatable, Sendable {
    enum Role: Equatable, Sendable {
        /// The header and the first blocks.
        case head
        /// Blocks only.
        case middle
        /// The last blocks and what stands under the answer.
        case tail
    }
    var role: Role
    var blocks: [ConversationBlock]
}

nonisolated enum ThreadEntryParts {
    /// A part is closed once its blocks hold this many bytes of text (a step counts as
    /// `stepBytes`), or this many groups.
    static let partBytes = 2400
    static let partGroups = 8
    static let stepBytes = 160

    /// The blocks of each part, in order; nil for an entry drawn as one row. Cut greedily from the
    /// first block, so a part, once closed, keeps its blocks while the answer grows below it.
    static func split(_ entry: ConversationEntry) -> [[ConversationBlock]]? {
        guard entry.kind == .foreman else { return nil }
        let blocks = entry.blocks.renderable
        guard blocks.count > 1, !blocks.contains(where: { $0.id == AppModel.trailHeadBlockID }) else { return nil }
        var parts: [[ConversationBlock]] = []
        var current: [ConversationBlock] = []
        var bytes = 0, groups = 0
        var i = 0
        while i < blocks.count {
            // A run of steps stays in one part: `BlockStack` folds three or more into one trace.
            var j = i + 1
            if isStep(blocks[i]) { while j < blocks.count, isStep(blocks[j]) { j += 1 } }
            for block in blocks[i..<j] { bytes += isStep(block) ? stepBytes : block.text.utf8.count + 40 }
            current.append(contentsOf: blocks[i..<j])
            groups += 1
            if bytes >= partBytes || groups >= partGroups {
                parts.append(current)
                current = []
                bytes = 0
                groups = 0
            }
            i = j
        }
        if !current.isEmpty { parts.append(current) }
        return parts.count > 1 ? parts : nil
    }

    private static func isStep(_ block: ConversationBlock) -> Bool {
        block.kind == .activity && block.activity != nil
    }

    /// The row of part `index` of an entry: the first keeps the entry's own id, so a place kept in
    /// it and a jump to the entry land where they did.
    /// The message as a part's row is handed it: without what that part does not draw, so a line
    /// written below leaves the row as it was. The head keeps when the turn ended and whether it
    /// did: its header says how long the answer worked ("Worked for 21m 40s").
    static func shown(_ entry: ConversationEntry, as role: ThreadEntryPart.Role) -> ConversationEntry {
        guard role != .tail else { return entry }
        var shown = entry
        shown.text = ""
        shown.blocks = []
        shown.attachments = []
        shown.proposalID = nil
        if role == .middle {
            shown.turnFinished = nil
            shown.turnEndedAt = nil
        }
        return shown
    }

    static func rowID(_ entry: UUID, part index: Int) -> String {
        index == 0 ? entry.uuidString : entry.uuidString + "#\(index)"
    }

    /// The entry and part a row draws; nil for a row that is no entry's (the lines under the last).
    static func parse(_ rowID: String) -> (entry: UUID, part: Int)? {
        guard let hash = rowID.firstIndex(of: "#") else { return UUID(uuidString: rowID).map { ($0, 0) } }
        guard let uuid = UUID(uuidString: String(rowID[..<hash])),
              let index = Int(rowID[rowID.index(after: hash)...]) else { return nil }
        return (uuid, index)
    }
}

// MARK: - What the conversation hands the list

/// Where he stood in each chat he left reading back in it; none for a chat he left at the end.
/// Kept by the app model, not by the list: a list goes away with its conversation — an empty chat
/// opened in between, another product — and its places went with it.
@MainActor final class ThreadPlaces {
    var byChat: [UUID: ThreadPlace] = [:]
}

/// The lines under the last message: what they show, and a revision that changes when that
/// changes — so a height measured before is known to still hold.
struct ThreadFooter {
    static let id = "footer"
    let revision: Int
    let content: () -> AnyView
}

/// The conversation's way to move the thread: the list is AppKit's, the commands come from
/// SwiftUI (a find jump, his own message, the end).
@MainActor final class ThreadListHandle {
    fileprivate weak var controller: ThreadController?

    /// To the end, and following it from now on.
    func scrollToEnd() { controller?.scrollToEnd() }

    /// A row's top under the top of the visible part, plus `offset`; no longer following the end.
    func scroll(toRow id: String, offset: CGFloat = 0) { controller?.scroll(to: ThreadPlace(rowID: id, offset: offset)) }

    var isFollowing: Bool { controller?.following ?? true }

    /// Whether a row is mounted and measured now.
    func isPlaced(_ id: String) -> Bool { controller?.isPlaced(id) ?? false }

    /// The row that draws a block of an entry: a long answer is drawn as several (see
    /// `ThreadEntryPart`).
    func row(entry: UUID, block: String?) -> String {
        controller?.row(entry: entry, block: block) ?? entry.uuidString
    }
}

struct ThreadList: NSViewRepresentable {
    let chatID: UUID?
    /// The chat's messages, kept by the store; the list asks it what changed since it last looked.
    let thread: ChatThread?
    /// The thread's revision as the conversation read it: a new one hands the list over again.
    let revision: Int
    /// A message as a row draws it (a part of it, for a long answer), and a height to place it
    /// at before it is drawn.
    let message: (ConversationEntry, ThreadEntryPart?) -> AnyView
    let estimate: (ConversationEntry) -> CGFloat
    let footer: ThreadFooter
    /// The bars over the top and bottom of the thread (find, the composer): the thread runs under
    /// them and its ends stop clear of them.
    let insets: EdgeInsets
    /// What every row is drawn with besides its message (Find's marks, read-only, shown): when it
    /// changes, every drawn row is handed its content again.
    var environment: String = ""
    let handle: ThreadListHandle
    /// Where he stood in every chat — see `ThreadPlaces`.
    let places: ThreadPlaces
    /// His hand moved the thread (true when it starts, false when it ends).
    var onHandScroll: (Bool) -> Void = { _ in }

    func makeCoordinator() -> ThreadController { ThreadController() }

    func makeNSView(context: Context) -> NSScrollView {
        let controller = context.coordinator
        handle.controller = controller
        return controller.scrollView
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let controller = context.coordinator
        handle.controller = controller
        controller.onHandScroll = onHandScroll
        controller.places = places
        controller.update(chatID: chatID, thread: thread, message: message, estimate: estimate,
                          footer: footer, insets: insets, environment: environment)
    }

    /// The thread takes the room it is offered, and says so without asking AppKit: asked, SwiftUI
    /// walked the scroll view's whole subtree — every drawn row — for its constraints each time the
    /// conversation was drawn again, once a second while Claude wrote (a sample, 24 Dec).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 600, height: 600))
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: ThreadController) {
        coordinator.tearDown()
    }
}

// MARK: - The AppKit side

/// A document laid out top down.
final class ThreadDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Tells its controller when his hand is on the thread.
final class ThreadScrollView: NSScrollView {
    var onHand: (Bool) -> Void = { _ in }

    override func scrollWheel(with event: NSEvent) {
        // A trackpad says when the fingers land and lift, and when the fling after them ends; a
        // mouse wheel says nothing, and each notch is a gesture of its own.
        let starts = event.phase.contains(.began) || event.phase.contains(.mayBegin)
            || (event.phase.isEmpty && event.momentumPhase.isEmpty)
        if starts { onHand(true) }
        super.scrollWheel(with: event)
        let ends = event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled)
            || ((event.phase.contains(.ended) || event.phase.contains(.cancelled)) && event.momentumPhase.isEmpty)
            || (event.phase.isEmpty && event.momentumPhase.isEmpty)
        if ends { onHand(false) }
    }
}

/// One row: SwiftUI inside, measured at the column's width, reporting when what it draws changes
/// size (a card opening, steps folding).
@MainActor final class ThreadRowHost {
    let controller = NSHostingController(rootView: AnyView(EmptyView()))
    var rowID = ""
    var onResize: (ThreadRowHost) -> Void = { _ in }
    private var watch: NSKeyValueObservation?

    var view: NSView { controller.view }

    var rootView: AnyView {
        get { controller.rootView }
        set { controller.rootView = newValue }
    }

    init() {
        controller.sizingOptions = [.preferredContentSize]
        controller.view.translatesAutoresizingMaskIntoConstraints = true
        watch = controller.observe(\.preferredContentSize, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onResize(self)
            }
        }
    }

    func height(forWidth width: CGFloat) -> CGFloat {
        ceil(controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }
}

/// Owns the thread's scrolling: which rows are drawn, where every row stands, where he is reading.
@MainActor final class ThreadController: NSObject {
    let scrollView = ThreadScrollView()
    private let document = ThreadDocumentView()
    var onHandScroll: (Bool) -> Void = { _ in }

    private var layout = ThreadLayout()
    private var thread: ChatThread?
    /// The thread's revision the rows were last brought up to.
    private var seen = -1
    private var message: (ConversationEntry, ThreadEntryPart?) -> AnyView = { _, _ in AnyView(EmptyView()) }
    private var estimate: (ConversationEntry) -> CGFloat = { _ in 120 }
    private var footer = ThreadFooter(revision: 0, content: { AnyView(EmptyView()) })
    private var footerRevision: Int?
    /// What each row was last measured with, and what each drawn row was last handed.
    private var measuredWith: [String: RowSource] = [:]
    private var shownWith: [String: RowSource] = [:]
    /// The parts of each long answer as its rows stand now; an entry not here is one row.
    private var parts: [UUID: [[ConversationBlock]]] = [:]
    private var footerShown: Int?
    private var environment = ""
    private var mounted: [String: ThreadRowHost] = [:]
    private var pool: [ThreadRowHost] = []
    private var chatID: UUID?
    private var insets = NSEdgeInsets()
    private var width: CGFloat = 0

    /// Following the end: every change of the thread ends with its end in view.
    private(set) var following = true
    /// Where he stood in each chat he left reading back in it — see `ThreadPlaces`.
    var places = ThreadPlaces()
    private var handOnThread = false
    /// Our own moves of the clip view, which are not his.
    private var moving = false
    private var relayoutBooked = false
    private var resized: Set<String> = []

    /// Rows drawn beyond the visible part, above and below, so a short scroll finds them ready.
    private static let overscan: CGFloat = 250
    /// Rows within this of the visible part are drawn ahead, one at a time while nothing else is
    /// happening (`prefetch`), and kept: a heavy answer drawn the moment it scrolled into view
    /// held the frame (two hitches in one pass of his biggest chat, 23 Dec), and a chat opened
    /// drew a screen and a half of them before its first frame (454 ms once, cold).
    private static let keep: CGFloat = 7200
    /// Within this of the end, the thread follows it.
    private static let slack: CGFloat = 40

    override init() {
        super.init()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.verticalScrollElasticity = .allowed
        scrollView.documentView = document
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        scrollView.onHand = { [weak self] on in self?.hand(on) }
        NotificationCenter.default.addObserver(self, selector: #selector(clipMoved),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(clipResized),
                                               name: NSView.frameDidChangeNotification,
                                               object: scrollView.contentView)
    }

    func tearDown() {
        NotificationCenter.default.removeObserver(self)
        // The list goes away with its chat still open (an empty chat opened next, another product):
        // where he stood in it is kept for when he comes back.
        if let chat = chatID {
            if following { places.byChat[chat] = nil } else if let place = currentPlace() { places.byChat[chat] = place }
        }
    }

    // MARK: The rows

    /// What SwiftUI handed over last, applied on the next turn of the main loop — never inside
    /// SwiftUI's own update. Drawing and measuring the rows' SwiftUI inside it sometimes lost the
    /// update of the window around it: back from a section, the route said the chat and the
    /// section stayed on screen (23 Dec, two runs in five on his copy). Chunks streamed in one turn
    /// are applied once.
    private var incoming: (chat: UUID?, thread: ChatThread?, message: (ConversationEntry, ThreadEntryPart?) -> AnyView,
                           estimate: (ConversationEntry) -> CGFloat, footer: ThreadFooter,
                           insets: EdgeInsets, environment: String)?
    private var applyBooked = false

    func update(chatID newChat: UUID?, thread newThread: ChatThread?,
                message newMessage: @escaping (ConversationEntry, ThreadEntryPart?) -> AnyView,
                estimate newEstimate: @escaping (ConversationEntry) -> CGFloat,
                footer newFooter: ThreadFooter, insets newInsets: EdgeInsets, environment newEnvironment: String = "") {
        incoming = (newChat, newThread, newMessage, newEstimate, newFooter, newInsets, newEnvironment)
        guard !applyBooked else { return }
        applyBooked = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let next = self.incoming else { return }
            self.applyBooked = false
            self.incoming = nil
            self.apply(chatID: next.chat, thread: next.thread, message: next.message, estimate: next.estimate,
                       footer: next.footer, insets: next.insets, environment: next.environment)
        }
    }

    /// What a row draws: its message, or a part of a long one. A part above the last is handed
    /// its message without what it does not draw (the words of the whole answer, what stands under
    /// it), so a line written below leaves it as it was.
    struct RowSource: Equatable {
        var entry: ConversationEntry
        var part: ThreadEntryPart?
    }

    /// What a row draws; nil for the lines under the last message.
    private func entry(_ id: String) -> RowSource? {
        guard id != ThreadFooter.id, let (uuid, index) = ThreadEntryParts.parse(id),
              let entry = thread?.entry(uuid) else { return nil }
        guard let split = parts[uuid] else { return index == 0 ? RowSource(entry: entry) : nil }
        guard index < split.count else { return nil }
        let role: ThreadEntryPart.Role = index == 0 ? .head : index == split.count - 1 ? .tail : .middle
        return RowSource(entry: ThreadEntryParts.shown(entry, as: role),
                         part: ThreadEntryPart(role: role, blocks: split[index]))
    }

    /// An entry's rows, its parts written down.
    private func rows(of entry: ConversationEntry) -> [String] {
        guard let split = ThreadEntryParts.split(entry) else {
            parts[entry.id] = nil
            return [entry.id.uuidString]
        }
        parts[entry.id] = split
        return split.indices.map { ThreadEntryParts.rowID(entry.id, part: $0) }
    }

    /// The rows an entry stands in now.
    private func currentRows(of id: UUID) -> [String] {
        (0..<(parts[id]?.count ?? 1)).map { ThreadEntryParts.rowID(id, part: $0) }
    }

    /// The row that draws `block` of an entry; a block no part holds (the explanation under the
    /// answer) is in the last.
    func row(entry: UUID, block: String?) -> String {
        guard let block, let split = parts[entry] else { return entry.uuidString }
        let index = split.firstIndex(where: { $0.contains { $0.id == block } }) ?? split.count - 1
        return ThreadEntryParts.rowID(entry, part: index)
    }

    private func content(_ id: String) -> AnyView {
        if id == ThreadFooter.id { return footer.content() }
        return entry(id).map { message($0.entry, $0.part) } ?? AnyView(EmptyView())
    }

    private func placeEstimate(_ id: String) -> CGFloat {
        if id == ThreadFooter.id { return 60 }
        guard let source = entry(id) else { return 120 }
        guard let part = source.part else { return estimate(source.entry) }
        var shown = source.entry
        shown.text = ""
        shown.blocks = part.blocks
        return estimate(shown) - (part.role == .head ? 0 : 50)
    }

    private func apply(chatID newChat: UUID?, thread newThread: ChatThread?,
                       message newMessage: @escaping (ConversationEntry, ThreadEntryPart?) -> AnyView,
                       estimate newEstimate: @escaping (ConversationEntry) -> CGFloat,
                       footer newFooter: ThreadFooter, insets newInsets: EdgeInsets, environment newEnvironment: String) {
        let edge = NSEdgeInsets(top: newInsets.top, left: 0, bottom: newInsets.bottom, right: 0)
        if edge.top != insets.top || edge.bottom != insets.bottom {
            insets = edge
            scrollView.contentInsets = edge
            scrollView.scrollerInsets = edge
        }
        let anchor = (newChat == chatID) ? currentPlace() : nil
        if newChat != chatID {
            // Leaving a chat: where he stood in it, for when he comes back.
            if let old = chatID {
                if following { places.byChat[old] = nil } else if let place = currentPlace() { places.byChat[old] = place }
            }
            chatID = newChat
            for host in mounted.values { unmount(host) }
            mounted = [:]
            layout = ThreadLayout()
            measuredWith = [:]
            shownWith = [:]
            parts = [:]
            footerRevision = nil
            footerShown = nil
            seen = -1
            if let place = newChat.flatMap({ places.byChat[$0] }) {
                following = false
                pendingPlace = place
            } else {
                following = true
                pendingPlace = nil
            }
        }
        if newThread !== thread { seen = -1 }
        thread = newThread
        message = newMessage
        estimate = newEstimate
        footer = newFooter

        // What changed since the rows were last brought up to date. Each chunk of a streaming
        // answer is one message changed in its place: only its row is looked at. The whole list is
        // read only when it was built anew (a chat opened, a message taken out or moved).
        var changed: [String] = []
        var whole = false
        if let newThread, let changes = newThread.changes(since: seen) {
            var added: [String] = []
            for change in changes {
                switch change {
                case .changed(let id):
                    // A long answer may have grown another part: its rows are put right first.
                    let old = currentRows(of: id)
                    changed += old
                    guard let now = newThread.entry(id), let i = layout.row(old[0]) else { continue }
                    let new = rows(of: now)
                    if new != old {
                        layout.splice(i..<(i + old.count), with: new, estimate: placeEstimate)
                        changed += new.filter { !old.contains($0) }
                    }
                case .appended(let id):
                    if let now = newThread.entry(id) { added += rows(of: now) } else { added.append(id.uuidString) }
                }
            }
            if !added.isEmpty {
                let at = layout.ids.last == ThreadFooter.id ? layout.count - 1 : layout.count
                layout.insert(added, at: at, estimate: placeEstimate)
            }
        } else {
            whole = true
            parts = [:]
            var ids = (newThread?.entries ?? []).flatMap { rows(of: $0) }
            ids.append(ThreadFooter.id)
            if ids != layout.ids { layout.replace(ids: ids, estimate: placeEstimate) }
        }
        seen = newThread?.revision ?? -1

        // A row whose content changed is measured again; the others keep their height.
        for id in changed {
            if let now = entry(id), let old = measuredWith[id], old != now { resized.insert(id) }
        }
        if footerRevision != newFooter.revision {
            if footerRevision != nil { resized.insert(ThreadFooter.id) }
            footerRevision = newFooter.revision
        }
        // A drawn row whose message changed is handed its content again — and every drawn row when
        // the conversation's state they are drawn with (Find's marks, read-only) changed. The
        // others are left alone: handing all of them over on every streamed chunk cost the frame.
        let everything = newEnvironment != environment
        environment = newEnvironment
        let look: [String] = (everything || whole) ? Array(mounted.keys) : changed + [ThreadFooter.id]
        for id in look {
            guard let host = mounted[id] else { continue }
            guard layout.row(id) != nil else { unmount(host); mounted[id] = nil; continue }
            let now = entry(id)
            if whole, let now, let old = measuredWith[id], old != now { resized.insert(id) }
            let stale = everything
                || (id == ThreadFooter.id ? footerShown != newFooter.revision : shownWith[id] != now)
            if stale {
                host.rootView = content(id)
                shownWith[id] = now
                if id == ThreadFooter.id { footerShown = newFooter.revision }
            }
        }
        relayout(keeping: pendingPlace ?? anchor)
        if pendingPlace != nil, isPlaced(pendingPlace!.rowID) { pendingPlace = nil }
    }

    private var pendingPlace: ThreadPlace?

    func isPlaced(_ id: String) -> Bool {
        guard let i = layout.row(id) else { return false }
        return mounted[id] != nil && layout.isMeasured(i)
    }

    // MARK: Commands

    func scrollToEnd() {
        following = true
        pendingPlace = nil
        relayout(keeping: nil)
    }

    func scroll(to place: ThreadPlace) {
        following = false
        pendingPlace = place
        relayout(keeping: place)
        // The rows around it are measured as they come in; the place is held through that.
        bookRelayout()
    }

    // MARK: Where he is

    private var visibleTop: CGFloat { scrollView.contentView.bounds.minY + insets.top }
    private var visibleHeight: CGFloat {
        max(0, scrollView.contentView.bounds.height - insets.top - insets.bottom)
    }

    /// The row the top of the visible part stands in, and how far into it.
    func currentPlace() -> ThreadPlace? {
        let top = visibleTop
        guard let i = layout.row(atY: top) else { return nil }
        return ThreadPlace(rowID: layout.ids[i], offset: top - layout.top(i))
    }

    private var distanceFromEnd: CGFloat {
        max(0, document.frame.height + insets.bottom - scrollView.contentView.bounds.maxY)
    }

    // MARK: Layout

    /// Everything placed again: rows drawn where they are visible, measured, the document sized,
    /// and the clip put back on `place` (the end, while following).
    private func relayout(keeping place: ThreadPlace?) {
        let newWidth = scrollView.contentView.bounds.width
        guard newWidth > 0 else { bookRelayout(); return }
        if abs(newWidth - width) > 0.5 {
            width = newWidth
            layout.forgetMeasurements()
            resized.formUnion(mounted.keys)
        }
        // Measuring rows moves the ones below them; two or three passes settle it.
        for _ in 0..<4 {
            let changed = mountAndMeasure(around: place)
            sizeDocument()
            moveClip(to: place)
            if !changed { break }
        }
        positionMounted()
    }

    /// Draws the rows the visible part (around `place`, or where the clip is) needs, measures the
    /// new ones and those that changed, and lets go of the rest. True when a height changed.
    private func mountAndMeasure(around place: ThreadPlace?) -> Bool {
        guard layout.count > 0 else { return false }
        let top: CGFloat
        if following {
            top = max(0, layout.contentHeight - visibleHeight)
        } else if let place, let i = layout.row(place.rowID) {
            top = layout.top(i) + place.offset
        } else {
            top = visibleTop
        }
        let low = top - Self.overscan
        let high = top + visibleHeight + Self.overscan
        let first = layout.row(atY: low) ?? 0
        let last = layout.row(atY: high) ?? layout.count - 1
        // Drawn rows far from the visible part are let go; those near it are kept, drawn ahead.
        let keepFirst = layout.row(atY: top - Self.keep) ?? 0
        let keepLast = layout.row(atY: top + visibleHeight + Self.keep) ?? layout.count - 1
        let kept = Set(layout.ids[keepFirst...keepLast])
        for (id, host) in mounted where !kept.contains(id) {
            unmount(host)
            mounted[id] = nil
        }
        bookPrefetch()
        var changed = false
        for i in first...last {
            let id = layout.ids[i]
            let host = mounted[id] ?? mount(id)
            if !layout.isMeasured(i) || resized.contains(id) {
                resized.remove(id)
                if layout.setHeight(host.height(forWidth: width), at: i) != 0 { changed = true }
                measuredWith[id] = entry(id)
            }
        }
        return changed
    }

    // MARK: Drawing ahead

    private var prefetchBooked = false

    /// One more row near the visible part drawn and measured, on a later turn of the main loop —
    /// and then the next, until every row within `keep` of it is ready. Not while his hand is on
    /// the thread: then the frame is his.
    private func bookPrefetch() {
        guard !prefetchBooked else { return }
        prefetchBooked = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self else { return }
            self.prefetchBooked = false
            self.prefetchOne()
        }
    }

    private func prefetchOne() {
        // Nor while the thread is still moving — a fling goes on after the fingers lift.
        let still = CACurrentMediaTime() - lastClipMove > 0.15
        guard layout.count > 0, width > 0, !handOnThread, !relayoutBooked, still else {
            if layout.count > 0 { bookPrefetch() }
            return
        }
        let top = visibleTop
        guard let firstVisible = layout.row(atY: top),
              let lastVisible = layout.row(atY: top + visibleHeight) else { return }
        // The nearest row not drawn yet, below first (where an answer goes on) and then above.
        var pick: Int?
        var below = lastVisible + 1, above = firstVisible - 1
        while pick == nil && (below < layout.count || above >= 0) {
            if below < layout.count {
                if layout.top(below) > top + visibleHeight + Self.keep { below = layout.count }
                else if mounted[layout.ids[below]] == nil || !layout.isMeasured(below) { pick = below } else { below += 1 }
            }
            if pick == nil, above >= 0 {
                if layout.bottom(above) < top - Self.keep { above = -1 }
                else if mounted[layout.ids[above]] == nil || !layout.isMeasured(above) { pick = above } else { above -= 1 }
            }
        }
        guard let i = pick else { return }
        let place = following ? nil : currentPlace()
        let id = layout.ids[i]
        let host = mounted[id] ?? mount(id)
        if !layout.isMeasured(i) || resized.contains(id) {
            resized.remove(id)
            layout.setHeight(host.height(forWidth: width), at: i)
            measuredWith[id] = entry(id)
        }
        sizeDocument()
        moveClip(to: place)
        positionMounted()
        bookPrefetch()
    }

    private func mount(_ id: String) -> ThreadRowHost {
        let host = pool.popLast() ?? ThreadRowHost()
        host.rowID = id
        host.rootView = content(id)
        let now = entry(id)
        shownWith[id] = now
        if id == ThreadFooter.id { footerShown = footer.revision }
        // Changed while it was not drawn: its old height no longer holds.
        if let now, let old = measuredWith[id], old != now { resized.insert(id) }
        host.onResize = { [weak self] host in self?.rowResized(host) }
        document.addSubview(host.view)
        mounted[id] = host
        return host
    }

    private func unmount(_ host: ThreadRowHost) {
        shownWith[host.rowID] = nil
        if host.rowID == ThreadFooter.id { footerShown = nil }
        host.onResize = { _ in }
        host.view.removeFromSuperview()
        host.rootView = AnyView(EmptyView())
        if pool.count < 12 { pool.append(host) }
    }

    private func sizeDocument() {
        let height = max(layout.contentHeight, visibleHeight)
        if abs(document.frame.height - height) > 0.5 || abs(document.frame.width - width) > 0.5 {
            document.frame = NSRect(x: 0, y: 0, width: width, height: height)
        }
    }

    private func positionMounted() {
        for (id, host) in mounted {
            guard let i = layout.row(id) else { continue }
            let frame = NSRect(x: 0, y: layout.top(i), width: width, height: layout.bottom(i) - layout.top(i))
            if host.view.frame != frame { host.view.frame = frame }
        }
    }

    /// The clip on `place`, or on the end while following; within the thread's ends.
    private func moveClip(to place: ThreadPlace?) {
        let clip = scrollView.contentView
        let lowest = -insets.top
        let highest = max(lowest, document.frame.height + insets.bottom - clip.bounds.height)
        var y = clip.bounds.minY
        if following {
            y = highest
        } else if let place, let i = layout.row(place.rowID) {
            y = layout.top(i) + place.offset - insets.top
        }
        y = min(highest, max(lowest, y))
        guard abs(y - clip.bounds.minY) > 0.25 else { return }
        moving = true
        clip.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(clip)
        moving = false
    }

    // MARK: Changes from the rows and the clip

    /// A drawn row changed size (an answer growing, a card opening). Handled on the next turn of
    /// the main loop, never inside the layout pass that reported it: moving the clip from inside
    /// one made AppKit stop the app for a layout that never ended.
    private func rowResized(_ host: ThreadRowHost) {
        resized.insert(host.rowID)
        bookRelayout()
    }

    private func bookRelayout() {
        guard !relayoutBooked else { return }
        relayoutBooked = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.relayoutBooked = false
            self.relayout(keeping: self.pendingPlace ?? (self.following ? nil : self.currentPlace()))
            if let place = self.pendingPlace, self.isPlaced(place.rowID) { self.pendingPlace = nil }
        }
    }

    private var lastClipMove: CFTimeInterval = 0

    @objc private func clipMoved() {
        guard !moving else { return }
        lastClipMove = CACurrentMediaTime()
        if handOnThread {
            pendingPlace = nil
            if distanceFromEnd <= Self.slack { following = true } else { following = false }
        }
        // Rows for what came into view; the place is where the clip now is.
        let place = following ? nil : currentPlace()
        if mountAndMeasure(around: place) {
            sizeDocument()
            moveClip(to: place)
        }
        positionMounted()
    }

    @objc private func clipResized() {
        bookRelayout()
    }

    private func hand(_ on: Bool) {
        handOnThread = on
        if on { pendingPlace = nil }
        onHandScroll(on)
    }
}
