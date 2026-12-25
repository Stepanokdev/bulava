import XCTest
@testable import Bulava

/// The thread's column of heights (`ThreadLayout`): where every row stands, which row is at a
/// height, what a measured height moves. The place he reads is a row and a distance into it, so
/// this arithmetic is what keeps him there.
nonisolated final class ThreadLayoutTests: XCTestCase {

    private func layout(_ heights: [CGFloat]) -> ThreadLayout {
        var layout = ThreadLayout()
        let ids = heights.indices.map { "r\($0)" }
        layout.replace(ids: ids, estimate: { heights[Int($0.dropFirst())!] })
        return layout
    }

    func testRowsStandOneUnderAnotherBelowTheTopPadding() {
        let l = layout([100, 50, 200])
        XCTAssertEqual(l.top(0), 26)
        XCTAssertEqual(l.top(1), 126)
        XCTAssertEqual(l.top(2), 176)
        XCTAssertEqual(l.bottom(2), 376)
        XCTAssertEqual(l.contentHeight, 26 + 350 + 24)
    }

    func testTheRowAtAHeight() {
        let l = layout([100, 50, 200])
        XCTAssertEqual(l.row(atY: 0), 0, "above the first row: the first")
        XCTAssertEqual(l.row(atY: 125.9), 0)
        XCTAssertEqual(l.row(atY: 126), 1)
        XCTAssertEqual(l.row(atY: 200), 2)
        XCTAssertEqual(l.row(atY: 10_000), 2, "past the end: the last")
    }

    func testAMeasuredHeightMovesOnlyWhatIsBelowIt() {
        var l = layout([100, 50, 200])
        let delta = l.setHeight(80, at: 1)
        XCTAssertEqual(delta, 30)
        XCTAssertEqual(l.top(1), 126, "the row itself stays")
        XCTAssertEqual(l.top(2), 206, "the one below moves by the difference")
        XCTAssertTrue(l.isMeasured(1))
        XCTAssertFalse(l.isMeasured(0))
    }

    func testRowsStillThereKeepTheirMeasuredHeightWhenTheListChanges() {
        var l = layout([100, 50, 200])
        l.setHeight(333, at: 1)
        l.replace(ids: ["new", "r1", "r2"], estimate: { _ in 10 })
        XCTAssertEqual(l.row("r1"), 1)
        XCTAssertEqual(l.bottom(1) - l.top(1), 333, "measured before, kept")
        XCTAssertTrue(l.isMeasured(1))
        XCTAssertEqual(l.bottom(0) - l.top(0), 10, "new: its estimate")
        XCTAssertFalse(l.isMeasured(0))
        XCTAssertNil(l.row("r0"))
    }

    func testAnotherWidthForgetsWhatWasMeasuredButKeepsTheHeightsAsEstimates() {
        var l = layout([100, 50])
        l.setHeight(70, at: 0)
        l.forgetMeasurements()
        XCTAssertFalse(l.isMeasured(0))
        XCTAssertEqual(l.bottom(0) - l.top(0), 70)
    }

    func testAPlaceIsTheSameRowAndDistanceAfterRowsAboveItAreMeasured() {
        // He reads 40 pt into row 2. Row 0 above him turns out 300 pt taller than its estimate:
        // the place, as a row and a distance, still names the same line.
        var l = layout([100, 50, 200])
        let place = ThreadPlace(rowID: "r2", offset: 40)
        let before = l.top(l.row(place.rowID)!) + place.offset
        l.setHeight(400, at: 0)
        let after = l.top(l.row(place.rowID)!) + place.offset
        XCTAssertEqual(after - before, 300, "the clip moves by what moved above him, so his line stays put")
    }

    func testAnEmptyThreadHasNoRows() {
        let l = ThreadLayout()
        XCTAssertNil(l.row(atY: 50))
        XCTAssertEqual(l.contentHeight, 50)
    }
}
