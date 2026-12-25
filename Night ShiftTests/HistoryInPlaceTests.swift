import XCTest
@testable import Bulava

/// One message changing — a chunk of a streaming answer, a turn the feed marks finished — must not
/// copy his whole history. The store kept `entries` with `didSet(oldValue)`, and Swift held the old
/// array for it, so every such change copied ten thousand entries on the main thread (23 Dec).
nonisolated final class HistoryInPlaceTests: XCTestCase {
    private var scratch: URL!

    override func setUp() {
        super.setUp()
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("history-in-place-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: scratch)
        super.tearDown()
    }

    /// Ten thousand entries in one chat, read from a file as at launch (appending them one by one
    /// would test the appends instead).
    @MainActor
    private func bigStore() throws -> (ConversationStore, UUID, UUID) {
        let conversations = scratch.appendingPathComponent("conversations.json")
        let chats = scratch.appendingPathComponent("chats.json")
        let seed = ConversationStore(fileURL: scratch.appendingPathComponent("seed-c.json"),
                                     chatsURL: scratch.appendingPathComponent("seed-chats.json"))
        // As his: thirty chats of about three hundred and fifty messages each.
        let product = UUID()
        let list = (0..<30).map { _ in seed.newChat(for: product) }
        let chat = list[list.count - 1]
        let words = String(repeating: "Шматок відповіді, що надходить потоком. ", count: 40)
        var entries: [ConversationEntry] = []
        for i in 0..<10_000 {
            var e = ConversationEntry(productID: product, kind: i % 2 == 0 ? .user : .foreman, text: "\(i) " + words)
            e.chatID = list[min(list.count - 1, i / 334)].id
            entries.append(e)
        }
        try JSONEncoder().encode(entries).write(to: conversations)
        try JSONEncoder().encode(list).write(to: chats)
        // At launch every answer of five thousand that recorded no end is settled as finished, one
        // entry at a time: each of those copied the whole history before, and opening this store
        // took twenty seconds in a Debug build.
        let opening = CFAbsoluteTimeGetCurrent()
        let s = ConversationStore(fileURL: conversations, chatsURL: chats)
        let opened = CFAbsoluteTimeGetCurrent() - opening
        print("opening a history of 10 000 entries, 5 000 answers settled: \(Int(opened * 1000)) ms")
        XCTAssertLessThan(opened, 3, "settling the answers at launch must not copy the history each time")
        let turn = s.beginForemanTurn(productID: product, chatID: chat.id)
        return (s, chat.id, turn)
    }

    @MainActor
    func testOneMessageChangingDoesNotCopyTheHistory() throws {
        let (s, chat, turn) = try bigStore()
        XCTAssertGreaterThan(s.entries.count, 10_000)

        let start = CFAbsoluteTimeGetCurrent()
        var text = ""
        for n in 0..<500 {
            text += "слово \(n) "
            s.updateBlocks(entryID: turn, blocks: [.markdown(id: "m", text)], text: text, persist: false)
            s.setTurnFinished(entryID: turn, n % 2 == 0)
        }
        let seconds = CFAbsoluteTimeGetCurrent() - start
        print("1000 changes of one message in a history of \(s.entries.count): \(Int(seconds * 1000)) ms")
        // Copying 10 000 entries a thousand times took seconds; changed in place it is a few
        // milliseconds per hundred changes even in a Debug build.
        XCTAssertLessThan(seconds, 0.5, "one message changing must not copy the history")

        XCTAssertEqual(s.entry(id: turn)?.text, text, "the change is there")
        XCTAssertEqual(s.entries(inChat: chat).last?.id, turn, "and the chat sees it")
    }

    /// The thread of the open chat is handed one message's change, not the chat: its list changes
    /// in its own slot (no copy of the chat's messages, no new list per chunk), and what changed is
    /// named by id, so the thread touches that row only.
    @MainActor
    func testTheOpenThreadIsToldWhichMessageChanged() throws {
        let (s, chat, turn) = try bigStore()
        let thread = s.thread(inChat: chat)
        XCTAssertGreaterThan(thread.entries.count, 300)
        XCTAssertEqual(thread.entries.last?.id, turn)
        func buffer() -> UnsafeRawPointer? { thread.entries.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) } }
        let before = buffer()
        let seen = thread.revision

        let start = CFAbsoluteTimeGetCurrent()
        var text = ""
        for n in 0..<500 {
            text += "слово \(n) "
            s.updateBlocks(entryID: turn, blocks: [.markdown(id: "m", text)], text: text, persist: false)
            XCTAssertTrue(s.thread(inChat: chat) === thread, "the same thread, kept")
        }
        let seconds = CFAbsoluteTimeGetCurrent() - start
        print("500 chunks into the open thread of \(thread.entries.count) messages: \(Int(seconds * 1000)) ms")
        XCTAssertLessThan(seconds, 0.5)
        XCTAssertEqual(buffer(), before, "the chat's messages change in place, never copied")
        XCTAssertEqual(thread.entry(turn)?.text, text)
        let changes = try XCTUnwrap(thread.changes(since: seen), "a change in place is told, not a rebuild")
        XCTAssertEqual(Set(changes), [.changed(turn)], "only the message that changed is named")
        XCTAssertEqual(thread.changes(since: thread.revision), [])

        // A new message at the end is named as added.
        let mark = thread.revision
        var said = ConversationEntry(productID: s.entries[0].productID, kind: .user, text: "далі")
        said.chatID = chat
        s.append(said)
        XCTAssertEqual(s.thread(inChat: chat).changes(since: mark), [.appended(said.id)])
        XCTAssertEqual(thread.entries.last?.id, said.id)

        // One taken out: the thread is read whole again, and says so.
        let rebuildMark = thread.revision
        s.remove(entryID: said.id)
        XCTAssertNil(s.thread(inChat: chat).changes(since: rebuildMark))
        XCTAssertFalse(thread.entries.contains { $0.id == said.id })
    }

    /// What the views read still follows every change: observation fires for an in-place change.
    @MainActor
    func testAnInPlaceChangeIsStillObserved() throws {
        let (s, _, turn) = try bigStore()
        final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking { _ = s.entries.count } onChange: { flag.fired = true }
        s.setTurnFinished(entryID: turn, true)
        XCTAssertTrue(flag.fired, "a view reading the history is told it changed")
    }

    /// The poll that keeps a chat's pending question in step ran `removeAll` through the observed
    /// history on every pass, and that copied all of it even when there was nothing to remove (23 Dec,
    /// a sample of his history while an answer streamed). Nothing to change: the history stays put.
    @MainActor
    func testThePendingQuestionPollDoesNotCopyTheHistory() throws {
        let (s, chat, _) = try bigStore()
        func buffer() -> UnsafeRawPointer? { s.entries.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) } }
        var question = ConversationEntry(productID: s.entries[0].productID, kind: .question, text: "Беремо?")
        question.chatID = chat
        s.syncDirectQuestion(question, in: chat)
        let before = buffer()
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<200 { s.syncDirectQuestion(question, in: chat) }
        let seconds = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(buffer(), before, "the same question again must not touch the history")
        print("200 polls of an unchanged question over \(s.entries.count) entries: \(Int(seconds * 1000)) ms")
        XCTAssertLessThan(seconds, 0.5)

        // And when it is answered and gone, it goes.
        s.syncDirectQuestion(nil, in: chat)
        XCTAssertFalse(s.entries.contains { $0.id == question.id })
    }
}
