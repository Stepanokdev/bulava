import XCTest
@testable import Bulava

/// The thread has to keep following an answer that is still being written.
///
/// The bug this pins down: an answer grows at the bottom, so the reader is momentarily no longer
/// "at the bottom", and the old check read that as "he scrolled up" and stopped following for the
/// rest of the turn. Every one of these cases is a sequence of scroll-geometry readings — the same
/// readings SwiftUI hands the view — so the decision can be tested without a window.
nonisolated final class TailFollowsTheAnswerTests: XCTestCase {

    /// Viewport 500pt tall, pinned to the end of a thread `height` tall.
    private func atEnd(_ height: CGFloat, viewport: CGFloat = 500) -> TailFollow.Frame {
        TailFollow.Frame(offsetY: max(0, height - viewport), contentHeight: height,
                         viewportHeight: viewport)
    }

    func testAGrowingAnswerKeepsFollowing() {
        var follow = TailFollow()
        var frame = atEnd(1000)

        // Twenty chunks of streamed text, 60pt each — more than the slack, which is what broke it.
        for _ in 0..<20 {
            let grown = TailFollow.Frame(offsetY: frame.offsetY,
                                         contentHeight: frame.contentHeight + 60,
                                         viewportHeight: frame.viewportHeight)
            XCTAssertTrue(follow.advance(from: frame, to: grown),
                          "a chunk of the answer must not be read as the reader scrolling away")
            // Following means it caught up, so the next reading is pinned again.
            frame = atEnd(grown.contentHeight)
            XCTAssertTrue(follow.advance(from: grown, to: frame))
        }
        XCTAssertTrue(follow.following)
    }

    func testScrollingUpToReadStopsTheThreadMovingUnderHim() {
        var follow = TailFollow()
        let pinned = atEnd(2000)
        let scrolledBack = TailFollow.Frame(offsetY: pinned.offsetY - 700,
                                            contentHeight: 2000, viewportHeight: 500)
        XCTAssertFalse(follow.advance(from: pinned, to: scrolledBack))
        XCTAssertFalse(follow.following)

        // And it stays put while the answer keeps growing below him.
        let grew = TailFollow.Frame(offsetY: scrolledBack.offsetY, contentHeight: 2600,
                                    viewportHeight: 500)
        XCTAssertFalse(follow.advance(from: scrolledBack, to: grew))
    }

    func testScrollingUpWhileTheAnswerGrowsIsStillTheReader() {
        var follow = TailFollow()
        let pinned = atEnd(2000)
        // One reading that carries both: he dragged up 300pt and 80pt of text arrived.
        let both = TailFollow.Frame(offsetY: pinned.offsetY - 300, contentHeight: 2080,
                                    viewportHeight: 500)
        XCTAssertFalse(follow.advance(from: pinned, to: both))
    }

    func testComingBackToTheEndFollowsAgain() {
        var follow = TailFollow(following: false)
        let away = TailFollow.Frame(offsetY: 800, contentHeight: 2000, viewportHeight: 500)
        XCTAssertTrue(follow.advance(from: away, to: atEnd(2000)))
        XCTAssertTrue(follow.following)
    }

    func testCollapsingSomethingDoesNotCountAsScrollingAway() {
        var follow = TailFollow()
        let pinned = atEnd(3000)
        // A disclosure closes: the thread gets shorter and the offset is clamped down with it.
        let collapsed = TailFollow.Frame(offsetY: 1200, contentHeight: 1700, viewportHeight: 500)
        XCTAssertTrue(follow.advance(from: pinned, to: collapsed),
                      "the layout shrinking is not a hand on the trackpad")
    }

    func testSubPixelJitterIsIgnored() {
        var follow = TailFollow()
        let pinned = TailFollow.Frame(offsetY: 1500.0, contentHeight: 2000, viewportHeight: 500)
        let jittered = TailFollow.Frame(offsetY: 1499.6, contentHeight: 2000, viewportHeight: 500)
        XCTAssertTrue(follow.advance(from: pinned, to: jittered))
    }

    func testHisOwnMessageBringsHimBack() {
        var follow = TailFollow(following: false)
        follow.rejoin()
        XCTAssertTrue(follow.following)
    }

    // MARK: - A find jump holds the thread where it put the reader

    /// The case ordinary "did they scroll away" cannot cover: a result forty points from the end
    /// is INSIDE the slack, so the usual rule reads it as "they are at the bottom" and the next
    /// chunk of the answer drags them straight off it.
    func testAResultNearTheEndIsNotDraggedBackDownByTheNextChunk() {
        var follow = TailFollow()
        follow.pin()

        let atResult = TailFollow.Frame(offsetY: 1490, contentHeight: 2000, viewportHeight: 500)
        XCTAssertFalse(follow.advance(from: atResult, to: atResult),
                       "ten points from the end is still where Find put them")
        let grew = TailFollow.Frame(offsetY: 1490, contentHeight: 2400, viewportHeight: 500)
        XCTAssertFalse(follow.advance(from: atResult, to: grew))
        XCTAssertFalse(follow.following)
    }

    func testAHandOnTheTrackpadTakesTheThreadBack() {
        var follow = TailFollow()
        follow.pin()
        follow.unpin()

        // The ordinary rule is in charge again: back at the end means follow again.
        XCTAssertTrue(follow.advance(from: atEnd(2000), to: atEnd(2000)))
        XCTAssertTrue(follow.following)
    }

    func testHisOwnMessageBeatsAFindJump() {
        var follow = TailFollow()
        follow.pin()
        follow.rejoin()
        XCTAssertFalse(follow.pinned)
        XCTAssertTrue(follow.following)
    }

    func testAThreadShorterThanTheViewportIsAlwaysAtTheEnd() {
        var follow = TailFollow(following: false)
        let short = TailFollow.Frame(offsetY: 0, contentHeight: 200, viewportHeight: 500)
        XCTAssertTrue(follow.advance(from: short, to: short))
    }

    // MARK: - A lazy thread re-measuring itself

    func testALazyThreadSettlingIsNotTheReaderLeaving() {
        var follow = TailFollow()
        // The rows above were estimated; measured, the content is shorter — and one reading later
        // the offset is pulled up to match, with nobody touching anything.
        let estimated = TailFollow.Frame(offsetY: 9_000, contentHeight: 10_000, viewportHeight: 900)
        let remeasured = TailFollow.Frame(offsetY: 9_000, contentHeight: 8_000, viewportHeight: 900)
        let pulledUp = TailFollow.Frame(offsetY: 7_000, contentHeight: 8_000, viewportHeight: 900)
        follow.advance(from: estimated, to: remeasured)
        XCTAssertTrue(follow.advance(from: remeasured, to: pulledUp),
                      "the thread keeps following its answer through the layout settling")
    }

    // MARK: - The window changing width

    /// 5 Oct: a narrower window re-measured every row of a long chat; the height and the offset
    /// jumped together for several readings, that read as a hand, and the thread stopped following
    /// the answer being written — then, gone blank, it was put back in the middle of the history.
    func testANarrowerWindowIsNotTheReaderLeaving() {
        var follow = TailFollow()
        let wide = TailFollow.Frame(offsetY: 15_100, contentHeight: 16_000, viewportHeight: 900,
                                    viewportWidth: 1_200)
        // Narrower: everything is re-measured, height and offset move in the same readings, and
        // again in the readings after.
        let narrow1 = TailFollow.Frame(offsetY: 14_000, contentHeight: 46_000, viewportHeight: 900,
                                       viewportWidth: 700)
        let narrow2 = TailFollow.Frame(offsetY: 12_000, contentHeight: 30_000, viewportHeight: 900,
                                       viewportWidth: 700)
        let narrow3 = TailFollow.Frame(offsetY: 9_000, contentHeight: 18_000, viewportHeight: 900,
                                       viewportWidth: 700)
        follow.advance(from: wide, to: narrow1)
        follow.advance(from: narrow1, to: narrow2)
        follow.advance(from: narrow2, to: narrow3)
        XCTAssertTrue(follow.following, "the window changing width is not a hand on the trackpad")
    }

    func testAHandDuringTheReMeasureIsStillHim() {
        var follow = TailFollow()
        let wide = TailFollow.Frame(offsetY: 15_100, contentHeight: 16_000, viewportHeight: 900,
                                    viewportWidth: 1_200)
        let narrow = TailFollow.Frame(offsetY: 14_000, contentHeight: 20_000, viewportHeight: 900,
                                      viewportWidth: 700)
        let up = TailFollow.Frame(offsetY: 11_000, contentHeight: 20_000, viewportHeight: 900,
                                  viewportWidth: 700)
        follow.advance(from: wide, to: narrow)
        XCTAssertFalse(follow.advance(from: narrow, to: up, byHand: true))
    }

    func testOnceTheWidthHasSettledTheOffsetMovingIsHimAgain() {
        var follow = TailFollow()
        var frame = TailFollow.Frame(offsetY: 9_100, contentHeight: 10_000, viewportHeight: 900,
                                     viewportWidth: 1_200)
        let narrow = TailFollow.Frame(offsetY: 9_100, contentHeight: 10_000, viewportHeight: 900,
                                      viewportWidth: 700)
        follow.advance(from: frame, to: narrow)
        frame = narrow
        for _ in 0..<TailFollow.relayoutWindow { follow.advance(from: frame, to: frame) }
        let up = TailFollow.Frame(offsetY: 8_700, contentHeight: 10_000, viewportHeight: 900,
                                  viewportWidth: 700)
        XCTAssertFalse(follow.advance(from: frame, to: up),
                       "the re-measure is over; an offset moving up with nothing re-measured is him")
    }

    func testAHandScrollingUpIsBelievedBeforeItsPhaseArrives() {
        var follow = TailFollow()
        let end = TailFollow.Frame(offsetY: 9_100, contentHeight: 10_000, viewportHeight: 900)
        let up = TailFollow.Frame(offsetY: 8_700, contentHeight: 10_000, viewportHeight: 900)
        XCTAssertFalse(follow.advance(from: end, to: up, byHand: false),
                       "nothing was being re-measured, so the offset moving is him")
    }

    func testAHandDuringSettlingStillCounts() {
        var follow = TailFollow()
        let a = TailFollow.Frame(offsetY: 9_000, contentHeight: 10_000, viewportHeight: 900)
        let b = TailFollow.Frame(offsetY: 9_000, contentHeight: 9_500, viewportHeight: 900)
        let c = TailFollow.Frame(offsetY: 7_000, contentHeight: 9_500, viewportHeight: 900)
        follow.advance(from: a, to: b)
        XCTAssertFalse(follow.advance(from: b, to: c, byHand: true))
    }

    func testInsetsAreIncludedInLegalScrollBounds() {
        let frame = TailFollow.Frame(offsetY: 1629, contentHeight: 2000, viewportHeight: 500,
                                     topInset: 52, bottomInset: 129)
        XCTAssertEqual(frame.distanceFromBottom, 0)
        XCTAssertEqual(frame.maximumOffset, 1629)
        XCTAssertFalse(frame.beyondEnd)
        let top = TailFollow.Frame(offsetY: -52, contentHeight: 2000, viewportHeight: 500,
                                   topInset: 52, bottomInset: 129)
        XCTAssertEqual(top.distanceFromTop, 0)
    }

    func testAHistoryPageShrinkingDoesNotRejoin() {
        var follow = TailFollow()
        follow.leaveForHistory()
        let before = TailFollow.Frame(offsetY: 900, contentHeight: 3000, viewportHeight: 500)
        let clamped = TailFollow.Frame(offsetY: 900, contentHeight: 1400, viewportHeight: 500)
        XCTAssertFalse(follow.advance(from: before, to: clamped))
        XCTAssertFalse(follow.advance(from: clamped, to: clamped))
        XCTAssertTrue(follow.advance(from: clamped, to: clamped, byHand: true))
    }

    func testAnOffsetPastTheContentIsNotTheEnd() {
        var follow = TailFollow(following: false)
        let before = TailFollow.Frame(offsetY: 900, contentHeight: 3000, viewportHeight: 500)
        let past = TailFollow.Frame(offsetY: 3000, contentHeight: 1400, viewportHeight: 500)
        XCTAssertTrue(past.beyondEnd)
        XCTAssertFalse(follow.advance(from: before, to: past))
    }

    func testNativeHistoryEdgeIncludesComposerInset() {
        let doc = CGRect(x: 0, y: 0, width: 728, height: 15409)
        let visible = CGRect(x: 0, y: 14638, width: 728, height: 900)
        let edges = HistoryViewportEdges(document: doc, visible: visible,
                                        topInset: 52, bottomInset: 129, flipped: true)
        XCTAssertEqual(edges.bottom, 0)
        XCTAssertTrue(edges.scrollable)
        XCTAssertTrue(edges.top > 20)
    }

    func testNativeHistoryEdgeAtTopAndOvershoot() {
        let doc = CGRect(x: 0, y: 0, width: 728, height: 15409)
        let top = CGRect(x: 0, y: -52, width: 728, height: 900)
        let overshot = CGRect(x: 0, y: 14657, width: 728, height: 900)
        XCTAssertEqual(HistoryViewportEdges(document: doc, visible: top,
                                            topInset: 52, bottomInset: 129, flipped: true).top, 0)
        XCTAssertEqual(HistoryViewportEdges(document: doc, visible: overshot,
                                            topInset: 52, bottomInset: 129, flipped: true).bottom, 0)
    }

    func testNativeHistoryEdgeInUnflippedDocument() {
        let doc = CGRect(x: 0, y: 0, width: 728, height: 15409)
        let visible = CGRect(x: 0, y: -129, width: 728, height: 900)
        XCTAssertEqual(HistoryViewportEdges(document: doc, visible: visible,
                                            topInset: 52, bottomInset: 129, flipped: false).bottom, 0)
    }
    func testNativeMotionDistinguishesScrollFromResize() {
        let doc = CGRect(x: 0, y: 0, width: 728, height: 5000)
        func edges(_ rect: CGRect, _ document: CGRect = CGRect(x: 0, y: 0, width: 728, height: 5000)) -> HistoryViewportEdges {
            HistoryViewportEdges(document: document, visible: rect,
                                 topInset: 52, bottomInset: 129, flipped: true)
        }
        let before = edges(CGRect(x: 0, y: 2000, width: 728, height: 900))
        let earlier = edges(CGRect(x: 0, y: -52, width: 728, height: 900))
        let later = edges(CGRect(x: 0, y: 4229, width: 728, height: 900))
        XCTAssertEqual(earlier.motion(from: before), .earlier)
        XCTAssertEqual(later.motion(from: before), .later)
        let widthChanged = edges(CGRect(x: 0, y: 4229, width: 600, height: 900),
                                 CGRect(x: 0, y: 0, width: 600, height: 5000))
        XCTAssertEqual(widthChanged.motion(from: before), .none)
        let heightChanged = edges(CGRect(x: 0, y: 4229, width: 728, height: 1000), doc)
        XCTAssertEqual(heightChanged.motion(from: before), .none)
        let collapsed = edges(CGRect(x: 0, y: 1129, width: 728, height: 900),
                              CGRect(x: 0, y: 0, width: 728, height: 1900))
        XCTAssertEqual(collapsed.motion(from: before), .none)
    }
}

