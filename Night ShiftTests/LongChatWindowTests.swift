import XCTest
@testable import Bulava

/// A long chat's thread holds its end and pages back (ConversationView, 7 Dec): opening his
/// four-hundred-answer chats stood the window still for seconds while the lazy stack measured all
/// of it. What the window must never do is take an entry out from under somebody reading it.
nonisolated final class LongChatWindowTests: XCTestCase {

    private let product = UUID()
    private let chat = UUID()

    private func entries(_ n: Int) -> [ConversationEntry] {
        (0..<n).map { ConversationEntry(productID: product, kind: .foreman, text: "answer \($0)") }
    }

    @MainActor
    func testAChatOpensOnItsLastPage() {
        let all = entries(100)
        let window = TailWindow(chatID: chat, firstID: nil, pageSize: 30)
        let shown = window.shown(of: all, in: chat)
        XCTAssertEqual(shown.count, 30)
        XCTAssertEqual(shown.last?.id, all.last?.id)
    }

    @MainActor
    func testANewAnswerWhileReadingDoesNotPushTheOldestShownEntryOut() {
        var all = entries(100)
        let opened = TailWindow(chatID: chat, firstID: all.suffix(30).first?.id, pageSize: 30)
        let reading = opened.shown(of: all, in: chat).first!.id   // the one at the top, being read
        all.append(ConversationEntry(productID: product, kind: .foreman, text: "a new answer"))
        all.append(ConversationEntry(productID: product, kind: .foreman, text: "and another"))
        let shown = opened.shown(of: all, in: chat)
        XCTAssertEqual(shown.first?.id, reading, "the entry being read left the thread")
        XCTAssertEqual(shown.count, 32, "the new answers are added, nothing is taken away")
    }

    @MainActor
    func testEachEarlierPageReachesFurtherBackUntilTheBeginning() {
        let all = entries(70)
        var window = TailWindow(chatID: chat, firstID: all.suffix(30).first?.id, pageSize: 30)
        window = window.earlier(of: all, in: chat)!
        XCTAssertEqual(window.shown(of: all, in: chat).count, 60)
        window = window.earlier(of: all, in: chat)!
        XCTAssertEqual(window.shown(of: all, in: chat).count, 70)
        XCTAssertNil(window.earlier(of: all, in: chat), "nothing is above the first entry")
    }

    @MainActor
    func testFindReachesAnEntryAboveThePage() {
        let all = entries(200)
        let window = TailWindow(chatID: chat, firstID: all.suffix(30).first?.id, pageSize: 30)
        let target = all[20].id
        let reached = window.reaching(target, of: all, in: chat)
        XCTAssertTrue(reached.shown(of: all, in: chat).contains { $0.id == target })
        let inside = all[190].id
        XCTAssertEqual(window.reaching(inside, of: all, in: chat), window, "already shown: unchanged")
    }

    @MainActor
    func testAnotherChatsWindowIsNotApplied() {
        let all = entries(100)
        let other = TailWindow(chatID: UUID(), firstID: all[3].id, pageSize: 30)
        XCTAssertEqual(other.shown(of: all, in: chat).count, 30)
    }
}
