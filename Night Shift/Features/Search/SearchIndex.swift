import Foundation

/// What the palette searches: every product, automation and chat with its text already lowercased,
/// built off the main thread when the palette opens. The palette used to join and lowercase all of
/// his history — tens of megabytes — for every letter typed, several times per redraw, and again
/// for every chunk a streaming answer brought, all on the main thread (23 Dec).
nonisolated struct SearchIndex: Sendable {
    struct Item: Sendable {
        var result: SearchResult
        /// Lowercased UTF-8 of everything this item is found by.
        var haystack: String
        /// A chat's reports: found with the chat, or by their own path.
        var reports: [Report] = []
    }

    struct Report: Sendable {
        var lowered: String
        var result: SearchResult
    }

    var items: [Item]

    /// Runs `work` off the main thread; cancelling the caller cancels it.
    static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    func results(for raw: String) -> [SearchResult] {
        let query = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return [] }
        var out: [SearchResult] = []
        for item in items {
            if Task.isCancelled { return [] }
            let matches = Self.contains(item.haystack, query)
            if matches { out.append(item.result) }
            for report in item.reports where matches || Self.contains(report.lowered, query) {
                out.append(report.result)
            }
        }
        // A chat whose name holds the words comes before one that only mentions them: typed, a
        // chat's own title opened another chat that had quoted it under a shorter title (24 Dec).
        let named = Set(out.lazy.filter { Self.contains($0.title.lowercased(), query) }.map(\.id))
        return Array(out.sorted { a, b in
            if (a.kind == .product) != (b.kind == .product) { return a.kind == .product }
            if named.contains(a.id) != named.contains(b.id) { return named.contains(a.id) }
            return a.title.count < b.title.count
        }.prefix(20))
    }

    /// A byte search over UTF-8 (memmem). Both sides are lowercased, and UTF-8 never matches in
    /// the middle of a character, so this finds what `String.contains` finds, far faster on a
    /// chat of megabytes.
    static func contains(_ haystack: String, _ needle: String) -> Bool {
        var haystack = haystack, needle = needle
        return haystack.withUTF8 { h in
            needle.withUTF8 { n in
                guard !n.isEmpty else { return true }
                guard h.count >= n.count, let hb = h.baseAddress, let nb = n.baseAddress else { return false }
                return memmem(hb, h.count, nb, n.count) != nil
            }
        }
    }
}

/// What the index is made of, read on the main thread: plain values. A chat's history is its
/// messages' texts (each a reference to the string already there), never the history array itself:
/// held by the index while a streaming answer changed it, the array would be copied whole.
nonisolated struct SearchSource: Sendable {
    struct ProductPart: Sendable {
        var result: SearchResult
        var text: String
        var automations: [(result: SearchResult, text: String)]
        var chats: [ChatPart]
    }

    struct ChatPart: Sendable {
        var id: UUID
        var result: SearchResult
        var head: String
        var reports: [SearchResult]
        /// What its messages say, in order, and the last one's id.
        var texts: [String] = []
        var last: UUID? = nil
    }

    var products: [ProductPart]

    /// Each chat's message texts, in history order, read in one pass over the history.
    static func texts(of entries: [ConversationEntry]) -> [UUID: (texts: [String], last: UUID?)] {
        var out: [UUID: (texts: [String], last: UUID?)] = [:]
        for entry in entries {
            guard let chat = entry.chatID else { continue }
            out[chat, default: ([], nil)].texts.append(entry.text)
            out[chat]?.last = entry.id
        }
        return out
    }
}

/// A chat's history lowercased, kept between openings of the palette while the chat is unchanged,
/// so only the chat that is being written in is read again.
nonisolated final class SearchTextCache: @unchecked Sendable {
    private struct Key: Equatable {
        var head: String
        var count: Int
        var bytes: Int
        var last: UUID?
    }

    private let lock = NSLock()
    private var kept: [UUID: (key: Key, lowered: String)] = [:]

    func index(_ source: SearchSource) -> SearchIndex {
        lock.lock()
        let before = kept
        lock.unlock()
        var now: [UUID: (key: Key, lowered: String)] = [:]

        var items: [SearchIndex.Item] = []
        for product in source.products {
            if Task.isCancelled { return SearchIndex(items: []) }
            items.append(.init(result: product.result, haystack: product.text.lowercased()))
            for automation in product.automations {
                items.append(.init(result: automation.result, haystack: automation.text.lowercased()))
            }
            for chat in product.chats {
                let key = Key(head: chat.head, count: chat.texts.count,
                              bytes: chat.texts.reduce(0) { $0 + $1.utf8.count }, last: chat.last)
                let lowered: String
                if let old = before[chat.id], old.key == key {
                    lowered = old.lowered
                } else {
                    lowered = (chat.head + " " + chat.texts.joined(separator: " ")).lowercased()
                }
                now[chat.id] = (key, lowered)
                let reports = chat.reports.map {
                    SearchIndex.Report(lowered: ($0.reportPath ?? "").lowercased(), result: $0)
                }
                items.append(.init(result: chat.result, haystack: lowered, reports: reports))
            }
        }

        lock.lock()
        kept = now
        lock.unlock()
        return SearchIndex(items: items)
    }
}

extension AppModel {
    /// What the palette shows before anything is typed: the products he worked in last.
    func searchStart() -> [SearchResult] {
        products.byRecentWork.prefix(8).map { product in
            SearchResult(id: "p-\(product.id)", kind: .product,
                         title: product.name,
                         subtitle: product.summary.isEmpty
                            ? String(format: String(localized: "%lld resources"), product.resources.count)
                            : product.summary,
                         productID: product.id,
                         initials: product.initials)
        }
    }

    /// Everything the palette finds, read now; the index itself is built off the main thread.
    func searchSource() -> SearchSource {
        let said = SearchSource.texts(of: conversations.entries)
        let products = products.sorted.map { product in
            let automations = automations.automations(for: product.id).map { automation in
                // By its name or what it does, and by what its runs said about themselves — the
                // run summaries, not the transcripts of a year of runs.
                let said = automations.runs(for: automation.id).compactMap(\.summary).joined(separator: " ")
                return (result: SearchResult(id: "a-\(automation.id)", kind: .automation, title: automation.name,
                                             subtitle: "\(product.name) · \(AutomationPresentation.triggerLine(automation.trigger))",
                                             productID: product.id, automationID: automation.id),
                        text: automation.name + " " + automation.brief + " " + said)
            }
            let chats = conversations.chats.filter { $0.productID == product.id && !$0.isAutomationRun }.map { chat in
                let archived = chat.archived ? " · \(String(localized: "Archived"))" : ""
                let reports = (chat.session?.reportPaths ?? []).map { path in
                    SearchResult(id: "r-\(chat.id)-\(path)", kind: .report,
                                 title: chat.title,
                                 subtitle: "\(product.name) · \(String(localized: "Report"))",
                                 productID: product.id, taskID: nil, chatID: chat.id, reportPath: path)
                }
                return SearchSource.ChatPart(
                    id: chat.id,
                    result: SearchResult(id: "c-\(chat.id)", kind: .chat,
                                         title: chat.title,
                                         subtitle: "\(product.name) · \(Fmt.dayLabel(chat.updatedAt))\(archived)",
                                         productID: product.id, taskID: nil, chatID: chat.id),
                    head: chat.title + " " + chat.firstMessage,
                    reports: reports,
                    texts: said[chat.id]?.texts ?? [],
                    last: said[chat.id]?.last)
            }
            return SearchSource.ProductPart(
                result: SearchResult(id: "p-\(product.id)", kind: .product,
                                     title: product.name, subtitle: product.summary,
                                     productID: product.id, initials: product.initials),
                text: product.name + " " + product.summary + " " + product.brief,
                automations: automations,
                chats: chats)
        }
        return SearchSource(products: products)
    }

    /// The index the palette searches, built off the main thread from what is there now.
    func searchIndex() async -> SearchIndex {
        let source = searchSource()
        let cache = searchTextCache
        return await SearchIndex.offMain { cache.index(source) }
    }
}
