import XCTest
@testable import Bulava

/// The palette searched his whole history on the main thread for every letter, several times per
/// redraw (23 Dec, "пошук тормозить"). The index finds the same things, built once and off main.
nonisolated final class SearchIndexTests: XCTestCase {
    private let product = UUID()

    /// Thirty chats, ten thousand messages of about two kilobytes: a history of his size.
    private func source(chats: Int = 30, entries: Int = 10_000) -> (SearchSource, [UUID]) {
        let ids = (0..<chats).map { _ in UUID() }
        let words = String(repeating: "Шматок відповіді, що надходить потоком. ", count: 40)
        var list: [ConversationEntry] = []
        for i in 0..<entries {
            var e = ConversationEntry(productID: product, kind: .user, text: "\(i) " + words)
            e.chatID = ids[i % chats]
            list.append(e)
        }
        list[7_777].text += " Унікальне Слово"
        return (source(of: list, ids: ids), ids)
    }

    private func source(of list: [ConversationEntry], ids: [UUID]) -> SearchSource {
        let said = SearchSource.texts(of: list)
        let parts = ids.enumerated().map { n, id in
            SearchSource.ChatPart(
                id: id,
                result: SearchResult(id: "c-\(id)", kind: .chat, title: "Чат \(n)", subtitle: "",
                                     productID: product, chatID: id),
                head: "Чат \(n) перше повідомлення",
                reports: n == 3 ? [SearchResult(id: "r-\(id)", kind: .report, title: "Чат \(n)", subtitle: "",
                                                productID: product, chatID: id,
                                                reportPath: "artifacts/Plan-Release.md")] : [],
                texts: said[id]?.texts ?? [], last: said[id]?.last)
        }
        let productPart = SearchSource.ProductPart(
            result: SearchResult(id: "p", kind: .product, title: "Bulava", subtitle: "", productID: product),
            text: "Bulava Mac app",
            automations: [(SearchResult(id: "a", kind: .automation, title: "Щотижнева перевірка", subtitle: "",
                                        productID: product), "Щотижнева перевірка SEO")],
            chats: parts)
        return SearchSource(products: [productPart])
    }

    /// The history kept for the palette must not be held while the palette indexes it: a streamed
    /// chunk changing an answer meanwhile would copy all of it. The texts are taken; the array is not.
    @MainActor
    func testTheSourceDoesNotHoldTheHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("search-hold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConversationStore(fileURL: dir.appendingPathComponent("c.json"),
                                      chatsURL: dir.appendingPathComponent("chats.json"))
        let chat = store.newChat(for: product)
        for n in 0..<50 { _ = store.appendUser("повідомлення \(n)", productID: product, chatID: chat.id) }
        let turn = store.beginForemanTurn(productID: product, chatID: chat.id)
        func buffer() -> UnsafeRawPointer? { store.entries.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) } }

        let held = SearchSource.texts(of: store.entries)
        let before = buffer()
        store.updateBlocks(entryID: turn, blocks: [.markdown(id: "m", "шматок")], text: "шматок", persist: false)
        XCTAssertEqual(buffer(), before, "a chunk changed the history in place while the palette held its texts")
        XCTAssertEqual(held[chat.id]?.texts.count, 51)
    }

    func testItFindsWhatTheOldSearchFound() {
        let (src, ids) = source()
        let index = SearchTextCache().index(src)

        // A word said once, in one chat, matched whatever its case.
        XCTAssertEqual(index.results(for: "унікальне слово").map(\.chatID), [ids[7_777 % 30]])
        XCTAssertEqual(index.results(for: "  УНІКАЛЬНЕ ").count, 1, "trimmed and lowercased as before")
        // A product by its name, an automation by what it does, a report by its path.
        XCTAssertEqual(index.results(for: "mac app").map(\.kind), [.product])
        XCTAssertEqual(index.results(for: "seo").map(\.kind), [.automation])
        XCTAssertEqual(index.results(for: "plan-release").map(\.kind), [.report])
        // A chat's report comes with its chat.
        XCTAssertEqual(Set(index.results(for: "чат 3 перше").map(\.kind)), [.chat, .report])
        // Twenty at most, products first.
        let many = index.results(for: "потоком")
        XCTAssertEqual(many.count, 20)
        XCTAssertTrue(index.results(for: "немає такого").isEmpty)
        XCTAssertTrue(index.results(for: "   ").isEmpty)
    }

    /// His chat's title typed into the palette opens that chat, even when a chat with a shorter
    /// title quoted the same words later (real-chats.sh, 25 Dec: Return opened the quoting chat).
    func testAChatNamedByTheWordsComesBeforeOneThatOnlySaysThem() {
        let named = UUID(), quoting = UUID()
        func part(_ id: UUID, _ title: String, _ said: String) -> SearchSource.ChatPart {
            SearchSource.ChatPart(id: id,
                                  result: SearchResult(id: "c-\(id)", kind: .chat, title: title, subtitle: "",
                                                       productID: product, chatID: id),
                                  head: title, reports: [], texts: [said], last: nil)
        }
        let productPart = SearchSource.ProductPart(
            result: SearchResult(id: "p", kind: .product, title: "Bulava", subtitle: "", productID: product),
            text: "Bulava", automations: [],
            chats: [part(quoting, "Глянь попередній чат…", "там було: короче братику така задача"),
                    part(named, "короче братику така задача ми зараз в компанії все…", "привіт")])
        let index = SearchTextCache().index(SearchSource(products: [productPart]))
        XCTAssertEqual(index.results(for: "короче братику така зада").map(\.chatID), [named, quoting])
    }

    func testABytesSearchMatchesStringContains() {
        for (h, n) in [("привіт світ", "віт с"), ("abc", "abcd"), ("", "a"), ("ẞtraße", "aß"), ("日本語", "本")] {
            XCTAssertEqual(SearchIndex.contains(h, n), h.contains(n), "\(h) / \(n)")
        }
    }

    /// A letter typed searches twenty megabytes in milliseconds, off main; a chat that did not
    /// change since the last opening is not lowercased again.
    func testItIsFastOnAHistoryOfHisSize() {
        let (src, ids) = source()
        let cache = SearchTextCache()

        var start = CFAbsoluteTimeGetCurrent()
        var index = cache.index(src)
        let built = CFAbsoluteTimeGetCurrent() - start

        start = CFAbsoluteTimeGetCurrent()
        for q in ["у", "ун", "уні", "унік", "унікальне"] { _ = index.results(for: q) }
        let typed = (CFAbsoluteTimeGetCurrent() - start) / 5

        // One chat gets a new message; opening again reads only that one.
        var changed = src
        changed.products[0].chats[0].texts.append("Нове")
        changed.products[0].chats[0].last = UUID()
        start = CFAbsoluteTimeGetCurrent()
        index = cache.index(changed)
        let rebuilt = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(index.results(for: "нове").map(\.chatID), [ids[0]])

        // As the palette did before, for one letter: join and lowercase every chat's history.
        start = CFAbsoluteTimeGetCurrent()
        for chat in src.products[0].chats {
            let spoken = chat.texts.joined(separator: " ")
            _ = (chat.head + " " + spoken).lowercased().contains("унікальне")
        }
        let old = CFAbsoluteTimeGetCurrent() - start
        print("search, one letter the old way: \(Int(old * 1000)) ms")
        print("search index of 10 000 entries: built \(Int(built * 1000)) ms, rebuilt after one message \(Int(rebuilt * 1000)) ms, a letter \(Int(typed * 1000)) ms")
        XCTAssertLessThan(typed, 0.1, "a letter must not take longer than a frame or two")
        XCTAssertLessThan(rebuilt, built, "unchanged chats are kept")
    }
}
