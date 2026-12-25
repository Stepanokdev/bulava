import XCTest
@testable import Bulava

/// Changes waiting for one file were each wrapped around the one before, so applying a thousand
/// of them took a call a thousand frames deep; ten thousand (a history read at launch) ran out of
/// stack and the app crashed (23 Dec).
nonisolated final class CoalescedUpdatesTests: XCTestCase {
    func testManyWaitingChangesApplyInOrderWithoutRecursion() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("coalesced-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("start".utf8).write(to: url)
        let writes = CoalescedWrites()
        for n in 0..<50_000 {
            writes.scheduleUpdate(url, delay: 60) { data in
                // Each change sees the one before it: the count is carried in the file's text.
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let last = Int(text.split(separator: " ").last ?? "") ?? -1
                return Data((last == n - 1 ? "ok \(n)" : "broken \(n)").utf8)
            }
        }
        writes.flush(url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "ok 49999")
    }
}
