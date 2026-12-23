import XCTest
@testable import Bulava

nonisolated final class DeferredConversationLayoutActionsTests: XCTestCase {
    /// FIFO with the queue being tested; no arbitrary delay and no dependency on a window.
    @MainActor
    private func nextMainQueueTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    func testLayoutCallbackDoesNotMutateTheViewInline() async {
        let work = DeferredConversationLayoutActions()
        var offset = 0
        work.enqueue { offset = 1 }
        XCTAssertEqual(offset, 0, "the layout callback must return before layout is changed")
        await nextMainQueueTurn()
        XCTAssertEqual(offset, 1)
    }

    @MainActor
    func testReadingsStayOrderedAndScrollRequestsCoalesceAfterReadings() async {
        let work = DeferredConversationLayoutActions()
        var events: [String] = []
        work.enqueue { events.append("geometry 1") }
        work.enqueue(key: .bottom) { events.append("stale scroll") }
        work.enqueue { events.append("geometry 2") }
        work.enqueue(key: .earlierPage) { events.append("stale page") }
        work.enqueue(key: .bottom) { events.append("latest scroll") }
        work.enqueue(key: .earlierPage) { events.append("latest page") }
        work.enqueue { events.append("hand on trackpad") }
        await nextMainQueueTurn()
        XCTAssertEqual(events, ["geometry 1", "geometry 2", "hand on trackpad",
                                "latest scroll", "latest page"])
    }

    @MainActor
    func testChangingChatsCancelsPendingWorkWithoutDroppingNewRequests() async {
        let work = DeferredConversationLayoutActions()
        var events: [String] = []
        work.enqueue { events.append("old geometry") }
        work.enqueue(key: .bottom) { events.append("old scroll") }
        work.cancelAll()
        work.enqueue(key: .bottom) { events.append("new scroll") }
        await nextMainQueueTurn()
        XCTAssertEqual(events, ["new scroll"])
    }

    @MainActor
    func testCancellationStopsTheRemainderOfABatch() async {
        let work = DeferredConversationLayoutActions()
        var scrolled = false
        work.enqueue { work.cancelAll() }
        work.enqueue(key: .bottom) { scrolled = true }
        await nextMainQueueTurn()
        XCTAssertFalse(scrolled)
    }

    @MainActor
    func testWorkRequestedWhileDrainingRunsInAnotherBatch() async {
        let work = DeferredConversationLayoutActions()
        var events: [String] = []
        work.enqueue {
            events.append("geometry")
            work.enqueue(key: .bottom) { events.append("scroll") }
            XCTAssertEqual(events, ["geometry"])
        }
        work.enqueue { events.append("phase") }
        await nextMainQueueTurn()
        await nextMainQueueTurn()
        XCTAssertEqual(events, ["geometry", "phase", "scroll"])
    }
}
