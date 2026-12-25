import AppKit
import SwiftUI
import XCTest
@testable import Bulava

/// A long answer drawn as several rows (`ThreadEntryParts`): where it is cut, that a part once
/// closed keeps its blocks while the answer grows below it, and that the parts stand exactly where
/// the whole answer stood.
nonisolated final class ThreadEntryPartsTests: XCTestCase {

    /// Words, then a step, then words, then a run of three steps — Claude's way of answering.
    private static func blocks(_ count: Int) -> [ConversationBlock] {
        (0..<count).map { i in
            switch i % 6 {
            case 1, 3, 4, 5:
                .activity(BlockActivity(toolCallID: "t\(i)", verbKey: "Ran %@", object: "ls \(i)",
                                        status: i == count - 1 ? .running : .done))
            default:
                .markdown(id: "m\(i)", "Paragraph \(i) of the answer. " + String(repeating: "Words written here. ", count: 12))
            }
        }
    }

    private static func answer(_ count: Int, kind: ConversationEntry.Kind = .foreman) -> ConversationEntry {
        ConversationEntry(id: UUID(uuidString: "00000000-0000-0000-0000-00000000A115")!, productID: UUID(),
                          kind: kind, at: Date(timeIntervalSince1970: 1_798_000_000), text: "words",
                          blocks: blocks(count))
    }

    private static func isStep(_ b: ConversationBlock) -> Bool { b.kind == .activity }

    func testALongAnswerIsCutBetweenGroupsAndARunOfStepsStaysWhole() throws {
        let entry = Self.answer(120)
        let parts = try XCTUnwrap(ThreadEntryParts.split(entry))
        XCTAssertGreaterThan(parts.count, 3)
        // Every block, once, in order.
        XCTAssertEqual(parts.flatMap { $0 }.map(\.id), entry.blocks.renderable.map(\.id))
        // No cut falls inside a run of steps: `BlockStack` folds a run of three into one trace.
        for (a, b) in zip(parts, parts.dropFirst()) {
            XCTAssertFalse(Self.isStep(a.last!) && Self.isStep(b.first!), "a run of steps cut between two parts")
        }
    }

    func testAPartOnceClosedKeepsItsBlocksAsTheAnswerGrows() throws {
        var before = try XCTUnwrap(ThreadEntryParts.split(Self.answer(20)))
        for count in 21...240 {
            let now = try XCTUnwrap(ThreadEntryParts.split(Self.answer(count)))
            XCTAssertGreaterThanOrEqual(now.count, before.count)
            // Every part but the last two is left exactly as it was: a line written below draws the
            // last part only (the one before it may take a step that continues its run).
            for i in 0..<max(0, before.count - 2) {
                XCTAssertEqual(now[i].map(\.id), before[i].map(\.id), "part \(i) changed at \(count) blocks")
            }
            before = now
        }
    }

    func testAShortAnswerAndEveryOtherMessageIsOneRow() {
        XCTAssertNil(ThreadEntryParts.split(Self.answer(3)))
        XCTAssertNil(ThreadEntryParts.split(Self.answer(120, kind: .user)))
        XCTAssertNil(ThreadEntryParts.split(Self.answer(120, kind: .codex)))
        var trail = Self.answer(120)
        trail.blocks.insert(.markdown(id: AppModel.trailHeadBlockID, "Trail"), at: 0)
        XCTAssertNil(ThreadEntryParts.split(trail), "a worker's trail opens its traces by its first block")
    }

    /// A long finished answer still says how long it worked: the header stands in its first part
    /// (review, 25 Dec: the head was handed the answer with its finish taken away).
    func testTheFirstPartOfAFinishedAnswerSaysHowLongItWorked() {
        var done = Self.answer(120)
        done.turnFinished = true
        done.turnEndedAt = done.at.addingTimeInterval(21 * 60 + 40)
        XCTAssertEqual(ThreadEntryParts.shown(done, as: .head).workedFor, 21 * 60 + 40)
        XCTAssertEqual(ThreadEntryParts.shown(done, as: .tail).workedFor, 21 * 60 + 40)
        XCTAssertNil(ThreadEntryParts.shown(done, as: .middle).workedFor, "a middle part draws no header")
        XCTAssertTrue(ThreadEntryParts.shown(done, as: .head).blocks.isEmpty, "the head draws its own blocks")
        var running = Self.answer(120)
        running.turnFinished = false
        XCTAssertNil(ThreadEntryParts.shown(running, as: .head).workedFor)
    }

    func testARowNamesItsEntryAndPart() throws {
        let id = UUID()
        XCTAssertEqual(ThreadEntryParts.rowID(id, part: 0), id.uuidString, "the first part keeps the entry's row")
        let (entry, part) = try XCTUnwrap(ThreadEntryParts.parse(ThreadEntryParts.rowID(id, part: 7)))
        XCTAssertEqual(entry, id)
        XCTAssertEqual(part, 7)
        XCTAssertNil(ThreadEntryParts.parse("footer"), "the lines under the last message are no entry's")
    }

    func testSplicingAnEntrysRowsKeepsTheRowsAroundIt() {
        var layout = ThreadLayout()
        layout.replace(ids: ["a", "b", "c", "footer"]) { _ in 100 }
        layout.setHeight(40, at: 0)
        layout.setHeight(70, at: 1)
        layout.splice(1..<2, with: ["b", "b#1", "b#2"]) { _ in 30 }
        XCTAssertEqual(layout.ids, ["a", "b", "b#1", "b#2", "c", "footer"])
        XCTAssertEqual(layout.heights, [40, 70, 30, 30, 100, 100])
        XCTAssertTrue(layout.isMeasured(1), "the row still there keeps what it measured")
        XCTAssertFalse(layout.isMeasured(2))
        XCTAssertEqual(layout.row("c"), 4)
        XCTAssertEqual(layout.bottom(5) - layout.top(0), 370)
    }

    /// The parts, drawn one under the other, are as tall as the answer drawn whole: the cuts take
    /// the spacing that stood between the groups, and nothing else moves.
    @MainActor
    func testThePartsStandExactlyWhereTheWholeAnswerStood() throws {
        let model = AppModel()
        var entry = Self.answer(60)
        entry.turnFinished = true
        entry.turnEndedAt = entry.at.addingTimeInterval(95)
        let parts = try XCTUnwrap(ThreadEntryParts.split(entry))
        let width: CGFloat = 720

        func height(_ part: ThreadEntryPart?) -> CGFloat {
            let view = EntryView(entry: entry, productID: entry.productID, part: part)
                .padding(.bottom, part.map { $0.role == .tail ? 22 : 0 } ?? 22)
                .environment(model)
            let host = NSHostingController(rootView: AnyView(view))
            return host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        }

        let whole = height(nil)
        let pieces = parts.indices.map { i -> CGFloat in
            let role: ThreadEntryPart.Role = i == 0 ? .head : i == parts.count - 1 ? .tail : .middle
            return height(ThreadEntryPart(role: role, blocks: parts[i]))
        }
        XCTAssertGreaterThan(whole, 300)
        XCTAssertEqual(pieces.reduce(0, +), whole, accuracy: 0.5,
                       "parts \(pieces.map { Int($0) }) against the whole \(Int(whole))")
    }
}
