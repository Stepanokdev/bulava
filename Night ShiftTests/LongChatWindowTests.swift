import XCTest
@testable import Bulava

/// The measured thread stays bounded while a reader traverses history. Each page retains the
/// boundary anchor of the last one, and incoming messages cannot displace the page being read.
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

    @MainActor
    func testVeryLongChatPagesInBothDirectionsWithoutDroppingBoundary() {
        let all = entries(200)
        var window = TailWindow.latest(of: all, in: chat)
        while let previous = window.earlier(of: all, in: chat) {
            let keep = window.shown(of: all, in: chat).first!.id
            let shown = previous.shown(of: all, in: chat)
            XCTAssertLessThanOrEqual(shown.count, 90)
            XCTAssertTrue(shown.contains { $0.id == keep })
            window = previous
        }
        XCTAssertEqual(window.shown(of: all, in: chat).first?.id, all.first?.id)
        while let next = window.later(of: all, in: chat) {
            let keep = window.shown(of: all, in: chat).last!.id
            let shown = next.shown(of: all, in: chat)
            XCTAssertLessThanOrEqual(shown.count, 90)
            XCTAssertTrue(shown.contains { $0.id == keep })
            window = next
        }
        XCTAssertEqual(window.shown(of: all, in: chat).last?.id, all.last?.id)
    }

    @MainActor
    func testNewMessagesDoNotDisplaceABoundedHistoryPage() {
        var all = entries(180)
        var window = TailWindow.latest(of: all, in: chat)
        for _ in 0..<4 { window = window.earlier(of: all, in: chat)! }
        let before = window.shown(of: all, in: chat).map(\.id)
        all.append(contentsOf: entries(120))
        XCTAssertEqual(window.shown(of: all, in: chat).map(\.id), before)
        XCTAssertEqual(TailWindow.latest(of: all, in: chat).shown(of: all, in: chat).last?.id, all.last?.id)
    }

    @MainActor
    func testLiveGrowthIsBoundedAndCanReturnToTheTail() {
        var all = entries(30)
        let window = TailWindow.latest(of: all, in: chat)
        all.append(contentsOf: entries(100))
        XCTAssertEqual(window.shown(of: all, in: chat).count, 90)
        XCTAssertEqual(window.shown(of: all, in: chat).first?.id, all.first?.id)
        XCTAssertEqual(TailWindow.latest(of: all, in: chat).shown(of: all, in: chat).last?.id, all.last?.id)
    }

    @MainActor
    func testFindCanJumpFromOlderPageToNewerPageAndBack() {
        let all = entries(200)
        let original = TailWindow.latest(of: all, in: chat)
        let old = original.reaching(all[10].id, of: all, in: chat)
        XCTAssertTrue(old.shown(of: all, in: chat).contains { $0.id == all[10].id })
        let newer = old.reaching(all[190].id, of: all, in: chat)
        XCTAssertTrue(newer.shown(of: all, in: chat).contains { $0.id == all[190].id })
        XCTAssertLessThanOrEqual(newer.shown(of: all, in: chat).count, 90)
    }
}
