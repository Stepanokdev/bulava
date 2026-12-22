import XCTest
@testable import Bulava

/// The chat history as one file per chat (ChatHistoryFiles), and the move from the single
/// conversations.json it used to be (20 Dec).
nonisolated final class ChatHistoryFilesTests: XCTestCase {

    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        CoalescedWrites.shared.flushAll()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private var legacy: URL { dir.appendingPathComponent("conversations.json") }
    private var chatsURL: URL { dir.appendingPathComponent("chats.json") }
    private var folder: URL { dir.appendingPathComponent("conversations") }

    /// A history the way the old app wrote it: several chats, entries with no chat, interleaved.
    private func oldHistory(chats: Int = 3, each: Int = 4) -> ([ConversationEntry], [Chat]) {
        let product = UUID()
        let list = (0..<chats).map { i in Chat(productID: product, title: "Чат \(i)") }
        var entries: [ConversationEntry] = []
        for n in 0..<each {
            for chat in list {
                entries.append(ConversationEntry(productID: product, chatID: chat.id, kind: n % 2 == 0 ? .user : .foreman,
                                                 at: Date(timeIntervalSince1970: 1_800_000_000 + Double(entries.count)),
                                                 text: "\(chat.title) — повідомлення \(n)"))
            }
        }
        entries.insert(ConversationEntry(productID: product, kind: .foreman,
                                         at: Date(timeIntervalSince1970: 1_800_000_000), text: "без чату"), at: 0)
        return (entries, list)
    }

    private func writeOld(_ entries: [ConversationEntry], _ chats: [Chat]) throws {
        try JSONEncoder.iso.encode(entries).write(to: legacy)
        try JSONEncoder.iso.encode(chats).write(to: chatsURL)
    }

    private func files() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".json") })
    }

    @MainActor
    func testTheOldFileMovesOverWithEveryEntryAndIsKeptAside() throws {
        let (entries, chats) = oldHistory()
        try writeOld(entries, chats)
        let store = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        XCTAssertEqual(Set(store.entries.map(\.id)), Set(entries.map(\.id)), "every entry is there")
        XCTAssertEqual(store.entries.count, entries.count)
        for chat in chats {
            XCTAssertEqual(store.entries(inChat: chat.id).map(\.text),
                           entries.filter { $0.chatID == chat.id }.map(\.text), "each chat in its order")
        }
        XCTAssertTrue(ChatHistoryFiles.isComplete(folder), "the folder is marked complete")
        XCTAssertEqual(files(), Set(chats.map { "\($0.id.uuidString).json" } + ["loose.json"]), "one file per chat, and the loose ones")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path), "nobody reads the old file as the history")
        XCTAssertEqual(Set(ChatHistoryFiles.readableFiles(legacy: legacy).map(\.lastPathComponent)), files(),
                       "readers outside the store (the week's numbers) are given the chats' files")
        let kept = URL(fileURLWithPath: legacy.path + ChatHistoryFiles.keptSuffix)
        XCTAssertEqual(try JSONDecoder.iso.decode([ConversationEntry].self, from: Data(contentsOf: kept)).count,
                       entries.count, "it is kept whole beside the folder")

        // And the next launch reads the folder, the same history.
        let again = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        XCTAssertEqual(Set(again.entries.map(\.id)), Set(entries.map(\.id)))
    }

    @MainActor
    func testAMoveStoppedHalfWayLeavesTheOldHistoryInUse() throws {
        let (entries, chats) = oldHistory()
        try writeOld(entries, chats)
        // What a move stopped before its rename leaves: a staging folder, and a folder with no marker.
        let staging = dir.appendingPathComponent(".conversations.moving-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: staging.appendingPathComponent("loose.json"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: folder.appendingPathComponent("\(chats[0].id.uuidString).json"))

        XCTAssertEqual(ChatHistoryFiles.readableFiles(legacy: legacy), [legacy],
                       "an unfinished folder is never read as the history")
        let store = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        XCTAssertEqual(store.entries.count, entries.count, "the old file is still the history")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path), "the leftover staging folder is gone")
        XCTAssertTrue(ChatHistoryFiles.isComplete(folder))
        XCTAssertEqual(store.entries(inChat: chats[0].id).count, 4, "the empty unfinished file did not win")
    }

    @MainActor
    func testAHistoryThatDoesNotReadIsNeverWrittenOver() throws {
        try Data("{ not json".utf8).write(to: legacy)
        let store = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        XCTAssertTrue(store.entries.isEmpty)
        // He goes on working: a message, its write, a restart.
        store.appendUser("нове після збою", productID: UUID())
        CoalescedWrites.shared.flushAll()
        let aside = try XCTUnwrap(((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .first { $0.hasPrefix("conversations.json.unreadable-") })
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(aside), encoding: .utf8), "{ not json",
                       "his file is kept byte for byte, under a name nothing writes to")
        let relaunched = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        XCTAssertEqual(relaunched.entries.map(\.text), ["нове після збою"], "the new message is saved")
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent(aside), encoding: .utf8), "{ not json",
                       "and the kept file is still untouched after the restart")
    }

    @MainActor
    func testRemovingAnEntryWritesOnlyItsChat() throws {
        let (entries, chats) = oldHistory()
        try writeOld(entries, chats)
        let store = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        CoalescedWrites.shared.flushAll()
        func stamp(_ chat: Chat) -> Date? {
            try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("\(chat.id.uuidString).json").path)[.modificationDate] as? Date
        }
        let before = chats.map(stamp)
        Thread.sleep(forTimeInterval: 1.1)
        // An entry from the first chat — near the start of the history, so everything after it shifts.
        let victim = try XCTUnwrap(store.entries(inChat: chats[0].id).first)
        store.remove(entryID: victim.id)
        CoalescedWrites.shared.flushAll()
        let after = chats.map(stamp)
        XCTAssertNotEqual(after[0], before[0], "the first chat's file is written")
        XCTAssertEqual(after[1], before[1], "the second's is not, though its entries moved")
        XCTAssertEqual(after[2], before[2], "nor the third's")
        let relaunched = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        XCTAssertNil(relaunched.entry(id: victim.id))
        XCTAssertEqual(relaunched.entries.count, entries.count - 1)
    }

    @MainActor
    func testAChangeWritesOnlyTheFileOfItsChat() throws {
        let (entries, chats) = oldHistory()
        try writeOld(entries, chats)
        let store = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        CoalescedWrites.shared.flushAll()
        func stamp(_ chat: Chat) -> Date? {
            try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("\(chat.id.uuidString).json").path)[.modificationDate] as? Date
        }
        let before = chats.map(stamp)
        Thread.sleep(forTimeInterval: 1.1)            // file dates are kept to the second
        store.open(chats[1].id, for: chats[1].productID)
        store.appendUser("нове в другому чаті", productID: chats[1].productID)
        CoalescedWrites.shared.flushAll()
        let after = chats.map(stamp)
        XCTAssertEqual(after[0], before[0], "the first chat's file is not written")
        XCTAssertEqual(after[2], before[2], "nor the third's")
        XCTAssertNotEqual(after[1], before[1], "only the chat that changed is")
        let written = try JSONDecoder.iso.decode([ConversationEntry].self,
                                                 from: Data(contentsOf: folder.appendingPathComponent("\(chats[1].id.uuidString).json")))
        XCTAssertEqual(written.last?.text, "нове в другому чаті")

        let relaunched = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        XCTAssertEqual(relaunched.entries.count, entries.count + 1, "and it is there after a restart")
    }

    @MainActor
    func testAnEntryThatMovesChatLeavesItsOldFile() throws {
        let (entries, chats) = oldHistory()
        try writeOld(entries, chats)
        let store = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        let moved = try XCTUnwrap(store.entries(inChat: chats[0].id).first)
        store.removeAll(for: chats[0].productID)     // every chat of the product goes, files emptied
        CoalescedWrites.shared.flushAll()
        let relaunched = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        XCTAssertNil(relaunched.entry(id: moved.id), "a removed history does not come back from its old file")
        XCTAssertTrue(relaunched.chats.filter { $0.productID == chats[0].productID }.isEmpty,
                      "nor its chats from the list written in the background")
    }

    @MainActor
    func testWhatWaitsIsWrittenWhenTheAppQuits() throws {
        let store = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        let product = UUID()
        store.appendUser("перед виходом", productID: product)
        // What the app does on quit (Night_ShiftApp): every pending write, now.
        CoalescedWrites.shared.flushAll()
        let relaunched = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        XCTAssertTrue(relaunched.entries.contains { $0.text == "перед виходом" })
        XCTAssertFalse(relaunched.chats.isEmpty, "the chat list written in the background is there too")
    }

    @MainActor
    func testLookingUpAnEntryThatIsNotThereDoesNotRebuildTheIndex() throws {
        let (entries, chats) = oldHistory(chats: 40, each: 250)   // ten thousand entries
        try writeOld(entries, chats)
        let store = ConversationStore(fileURL: legacy, chatsURL: chatsURL)
        _ = store.entry(id: entries[5].id)                         // the index is built once
        let started = Date()
        for _ in 0..<3000 { XCTAssertNil(store.entry(id: UUID())) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5,
                          "three thousand misses over ten thousand entries, no rebuild each time")
        XCTAssertEqual(store.entry(id: entries.last!.id)?.id, entries.last!.id, "and a hit still finds its entry")
    }
}
