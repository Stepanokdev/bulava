import Foundation

/// The sidebar's list as plain rows: what each row says and how it is marked, nothing about how it
/// is drawn.
///
/// The SwiftUI sidebar drew every product group as a view that read the model itself, so a chat
/// streaming its answer redrew the groups, each filtering and sorting his chats again, and every
/// working chat carried a SwiftUI animation that never stopped (23 Dec: his window at 56% CPU and
/// 1.1 GB while one chat wrote). The AppKit list (`SidebarList`) is fed these rows instead: it
/// builds them once per change of the model, compares them with what it shows, and touches only
/// the rows that differ — a row whose title and mark stay the same is not drawn again.
struct SidebarRow: Equatable, Identifiable {
    enum Kind: Equatable {
        /// "Products", the fold over every product, and its "+".
        case productsHeader(collapsed: Bool)
        case product(ProductLine)
        case chat(ChatLine)
        /// "Show more" / "Show less" under a product's chats.
        case more(productID: UUID, expanded: Bool, folded: Int)
        case agentHeader(productID: UUID, count: Int, waiting: Bool, unfolded: Bool, forced: Bool)
        case agentChat(ChatLine)
        case moreAgentChats(productID: UUID, all: Bool)
        case runsHeader(productID: UUID, count: Int, waiting: Bool, unfolded: Bool)
        case run(RunLine)
        case moreRuns(productID: UUID, all: Bool, total: Int)
        /// `forced`: held open because the archived chat on screen is in it; it cannot be folded then.
        case archivesHeader(productID: UUID, count: Int, unfolded: Bool, forced: Bool)
        case archived(ArchivedLine)
    }

    let id: String
    let kind: Kind
    /// The last row of a product's group: the list leaves the group's gap under it.
    var endsGroup = false
}

/// What a dot beside a row says. Only what is going on or waits for him; an answered chat has none.
enum SidebarMark: Equatable {
    case none
    case working
    case waiting
    case failed
    case pinned
}

struct ProductLine: Equatable {
    let id: UUID
    let name: String
    /// His conversation in this product is the one on screen.
    let selected: Bool
    /// The row itself is the selection: a product with no chats opens onto its empty conversation.
    let highlighted: Bool
    let pinned: Bool
    /// The mark for the chats folded out of sight and for its automations.
    let mark: SidebarMark
    /// Changes when its icon does, so the icon is drawn again only then.
    let iconKey: String
}

struct ChatLine: Equatable {
    let id: UUID
    let productID: UUID
    let title: String
    let selected: Bool
    let pinned: Bool
    let mark: SidebarMark
    /// Only for the archive question: whether the work in it keeps running.
    let active: Bool
}

struct RunLine: Equatable {
    let chatID: UUID
    let productID: UUID
    let runID: UUID?
    let automationID: UUID?
    let title: String
    let selected: Bool
    let mark: SidebarMark
    /// What the run's state is, in words, for the row's help.
    let help: String
}

struct ArchivedLine: Equatable {
    let id: UUID
    let productID: UUID
    let title: String
    let selected: Bool
}

/// Which folds are open. Kept by the list for as long as the window lives, as the SwiftUI groups
/// kept theirs in `@State`.
struct SidebarFolds: Equatable {
    var expanded: Set<UUID> = []
    var agentOpen: Set<UUID> = []
    var allAgentChats: Set<UUID> = []
    var archivesOpen: Set<UUID> = []
    var runsOpen: Set<UUID> = []
    var allRuns: Set<UUID> = []
}

@MainActor
enum SidebarRows {
    /// Chats shown in a product before "Show more".
    static let visible = 5
    /// Runs shown when their fold is open, before "Show all": an hourly watch makes a hundred a week.
    static let runsVisible = 8

    /// The rows, as the SwiftUI groups laid them out (1.22). Reads the model; touches nothing.
    static func build(_ model: AppModel, folds: SidebarFolds, productsCollapsed: Bool) -> [SidebarRow] {
        var rows = [SidebarRow(id: "products", kind: .productsHeader(collapsed: productsCollapsed))]
        guard !productsCollapsed else { return rows }
        let routed = model.route.productID
        for product in model.products.byRecentWork {
            rows += group(model, product: product, here: routed == product.id, folds: folds)
        }
        return rows
    }

    static func group(_ model: AppModel, product: Product, here: Bool, folds: SidebarFolds) -> [SidebarRow] {
        let pid = product.id
        let chats = model.conversations.chats(for: pid)
        let agents = model.conversations.agentChats(for: pid)
        let agentPhases = agents.map { model.directPhase(for: $0.id) }
        let current = model.conversations.currentChatID(for: pid)
        let open = here ? current : nil
        let reading = here ? model.conversations.viewedArchivedChat(for: pid)?.id : nil
        let agentIndex = reading == nil ? agents.firstIndex { $0.id == open } : nil
        let expanded = folds.expanded.contains(pid)
        let shown = shownChats(chats, current: current, expanded: expanded)
        let shownIDs = Set(shown.map(\.id))
        let folded = chats.filter { !shownIDs.contains($0.id) }

        var rows: [SidebarRow] = []
        rows.append(SidebarRow(id: "p:\(pid)", kind: .product(ProductLine(
            id: pid, name: product.name, selected: here,
            highlighted: here && chats.isEmpty && agentIndex == nil && reading == nil,
            pinned: product.pinned, mark: productMark(model, product: product, folded: folded, agentPhases: agentPhases),
            iconKey: product.iconPath ?? ""))))
        for chat in shown {
            let phase = model.directPhase(for: chat.id)
            rows.append(SidebarRow(id: "c:\(chat.id)", kind: .chat(ChatLine(
                id: chat.id, productID: pid, title: chat.title,
                selected: reading == nil && chat.id == open, pinned: chat.pinned,
                mark: chatMark(phase), active: phase.isActive))))
        }
        if !folded.isEmpty || (expanded && chats.count > visible) {
            rows.append(SidebarRow(id: "m:\(pid)", kind: .more(productID: pid, expanded: expanded, folded: folded.count)))
        }

        if !agents.isEmpty {
            let forced = agentIndex != nil
            let unfolded = folds.agentOpen.contains(pid) || forced
            rows.append(SidebarRow(id: "gh:\(pid)", kind: .agentHeader(
                productID: pid, count: agents.count, waiting: agentPhases.contains(where: \.wantsAttention),
                unfolded: unfolded, forced: forced)))
            if unfolded {
                let all = folds.allAgentChats.contains(pid)
                var indices = Array(agents.indices.prefix(all ? agents.count : runsVisible))
                // Keep the conversation on screen among the eight without changing the full order.
                if !all, let agentIndex, agentIndex >= runsVisible {
                    indices[runsVisible - 1] = agentIndex
                }
                for i in indices {
                    let chat = agents[i]
                    let phase = agentPhases[i]
                    rows.append(SidebarRow(id: "g:\(chat.id)", kind: .agentChat(ChatLine(
                        id: chat.id, productID: pid, title: chat.title, selected: i == agentIndex,
                        pinned: false, mark: chatMark(phase), active: phase.isActive))))
                }
                if agents.count > runsVisible {
                    rows.append(SidebarRow(id: "mg:\(pid)", kind: .moreAgentChats(productID: pid, all: all)))
                }
            }
        }

        let runs = automationRuns(model, productID: pid, open: open, all: folds.allRuns.contains(pid))
        if !runs.isEmpty {
            let unfolded = folds.runsOpen.contains(pid) || runs.contains { $0.chat.id == open }
            rows.append(SidebarRow(id: "rh:\(pid)", kind: .runsHeader(
                productID: pid, count: runs.count, waiting: runs.contains(where: \.waiting), unfolded: unfolded)))
            if unfolded {
                let all = folds.allRuns.contains(pid)
                for run in all ? runs : Array(runs.prefix(runsVisible)) {
                    let phase = model.directPhase(for: run.chat.id)
                    rows.append(SidebarRow(id: "r:\(run.chat.id)", kind: .run(RunLine(
                        chatID: run.chat.id, productID: pid, runID: run.run?.id,
                        automationID: run.run?.automationID, title: run.chat.title,
                        selected: reading == nil && run.chat.id == open,
                        mark: runMark(phase: phase, run: run.run, waiting: run.waiting),
                        help: run.run.map { AutomationPresentation.look($0, phase: phase).word } ?? run.chat.title))))
                }
                if runs.count > runsVisible {
                    rows.append(SidebarRow(id: "mr:\(pid)", kind: .moreRuns(productID: pid, all: all, total: runs.count)))
                }
            }
        }

        let archived = model.conversations.archivedChats(for: pid)
        if !archived.isEmpty {
            let forced = reading != nil
            let unfolded = folds.archivesOpen.contains(pid) || forced
            rows.append(SidebarRow(id: "ah:\(pid)", kind: .archivesHeader(
                productID: pid, count: archived.count, unfolded: unfolded, forced: forced && !folds.archivesOpen.contains(pid))))
            if unfolded {
                for chat in archived {
                    rows.append(SidebarRow(id: "a:\(chat.id)", kind: .archived(ArchivedLine(
                        id: chat.id, productID: pid, title: chat.title, selected: chat.id == reading))))
                }
            }
        }
        rows[rows.count - 1].endsGroup = true
        return rows
    }

    static func shownChats(_ chats: [Chat], current: UUID?, expanded: Bool) -> [Chat] {
        guard !expanded, chats.count > visible else { return chats }
        var shown = Array(chats.prefix(visible))
        if let current, !shown.contains(where: { $0.id == current }),
           let open = chats.first(where: { $0.id == current }) {
            shown[shown.count - 1] = open
        }
        return shown
    }

    /// The runs as the fold lists them: those waiting for him first, then the newest; the one on
    /// screen always among the shown.
    static func automationRuns(_ model: AppModel, productID: UUID, open: UUID?, all: Bool)
        -> [(chat: Chat, run: AutomationRun?, waiting: Bool)] {
        let runs = model.conversations.automationChats(for: productID).map { chat in
            let run = chat.automationRunID.flatMap { model.automations.run(id: $0) }
            let waiting = run.map(model.runWantsHim) ?? model.directPhase(for: chat.id).wantsAttention
            return (chat: chat, run: run, waiting: waiting)
        }
        var ordered = runs.filter(\.waiting) + runs.filter { !$0.waiting }
        if !all, let open, let i = ordered.firstIndex(where: { $0.chat.id == open }), i >= runsVisible {
            ordered.insert(ordered.remove(at: i), at: runsVisible - 1)
        }
        return ordered
    }

    static func chatMark(_ phase: DirectChatPhase) -> SidebarMark {
        if phase.wantsAttention { return phase.isFailure ? .failed : .waiting }
        if phase.isActive { return .working }
        return .none
    }

    static func runMark(phase: DirectChatPhase, run: AutomationRun?, waiting: Bool) -> SidebarMark {
        if phase.isActive { return .working }
        if let run, run.isRealFailure, !run.seen { return .failed }
        if waiting { return .waiting }
        return .none
    }

    /// Hidden personal chats, agent chats and automations contribute to the product's mark.
    static func productMark(_ model: AppModel, product: Product, folded: [Chat],
                            agentPhases: [DirectChatPhase] = []) -> SidebarMark {
        let phases = folded.map { model.directPhase(for: $0.id) } + agentPhases
        let automation = model.automationState(forProductID: product.id)
        if phases.contains(where: \.wantsAttention) || automation == .needsAnswer || automation == .failed
            || automation == .reportReady {
            return phases.contains(where: \.isFailure) || automation == .failed ? .failed : .waiting
        }
        if phases.contains(where: \.isActive) || automation == .running { return .working }
        if product.pinned { return .pinned }
        return .none
    }
}

/// Where the rows differ: what to remove, insert and move, and which kept rows say something new.
struct SidebarDiff: Equatable {
    var removed: IndexSet = []      // in the old rows
    var inserted: IndexSet = []     // in the new rows
    var moved: [(from: Int, to: Int)] = []
    var changed: IndexSet = []      // in the new rows, kept but different

    static func == (a: SidebarDiff, b: SidebarDiff) -> Bool {
        a.removed == b.removed && a.inserted == b.inserted && a.changed == b.changed
            && a.moved.map { [$0.from, $0.to] } == b.moved.map { [$0.from, $0.to] }
    }

    var isEmpty: Bool { removed.isEmpty && inserted.isEmpty && moved.isEmpty && changed.isEmpty }

    /// Moves are found by id, so a product that rose to the top moves as one block of rows rather
    /// than being taken out and put in again.
    static func between(_ old: [SidebarRow], _ new: [SidebarRow]) -> SidebarDiff {
        var diff = SidebarDiff()
        let newIndex = Dictionary(new.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let oldIndex = Dictionary(old.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (i, row) in old.enumerated() where newIndex[row.id] == nil { diff.removed.insert(i) }
        for (i, row) in new.enumerated() where oldIndex[row.id] == nil { diff.inserted.insert(i) }

        // The kept rows in their old order, and where each is now; those out of order move.
        let kept = old.enumerated().compactMap { i, row in newIndex[row.id].map { (from: i, to: $0) } }
        let stay = longestIncreasing(kept.map(\.to))
        for (k, pair) in kept.enumerated() where !stay.contains(k) { diff.moved.append(pair) }
        for pair in kept where old[pair.from] != new[pair.to] { diff.changed.insert(pair.to) }
        return diff
    }

    /// Indexes (into `values`) of one longest strictly increasing run: the rows that can stay put.
    private static func longestIncreasing(_ values: [Int]) -> Set<Int> {
        guard !values.isEmpty else { return [] }
        var tails: [Int] = []          // index into values of the smallest tail of each length
        var previous = [Int](repeating: -1, count: values.count)
        for (i, v) in values.enumerated() {
            var lo = 0, hi = tails.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if values[tails[mid]] < v { lo = mid + 1 } else { hi = mid }
            }
            if lo > 0 { previous[i] = tails[lo - 1] }
            if lo == tails.count { tails.append(i) } else { tails[lo] = i }
        }
        var out = Set<Int>()
        var k = tails.last ?? -1
        while k >= 0 { out.insert(k); k = previous[k] }
        return out
    }
}
