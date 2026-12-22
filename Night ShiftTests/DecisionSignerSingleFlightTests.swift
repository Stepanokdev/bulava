import XCTest
@testable import Bulava

/// The refresh loop publishes the signing key every few seconds, off the main thread. A keychain
/// that does not answer must hold ONE thread, not take a new one each time (21 Dec: every thread of
/// the utility pool parked in the keychain; state stopped refreshing, pictures stopped loading).
nonisolated final class DecisionSignerSingleFlightTests: XCTestCase {

    func testWhileOnePublishWaitsOnTheKeychainTheNextOnesDoNotTakeAThread() {
        let stuck = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        // Its own gate: the test host is the running app, whose refresh loop publishes on the shared
        // one every few seconds (the full suite on 21 Dec met it mid-publish and failed 53 times).
        let gate = DecisionSigner.InFlight()
        var first: Bool?
        let done = expectation(description: "the stuck one finishes once the keychain answers")
        DispatchQueue.global().async {
            first = DecisionSigner.publishPublicKeyIfIdle(stateDir: dir, gate: gate) { _ in
                entered.signal(); stuck.wait(); return true       // a keychain that does not answer
            }
            done.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        var calls = 0
        let start = Date()
        for _ in 0..<50 {
            XCTAssertFalse(DecisionSigner.publishPublicKeyIfIdle(stateDir: dir, gate: gate) { _ in calls += 1; return true },
                           "skipped while one is in flight")
        }
        XCTAssertEqual(calls, 0, "no second keychain read")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "and at once, holding no thread")
        stuck.signal()
        wait(for: [done], timeout: 5)
        XCTAssertEqual(first, true)
        XCTAssertTrue(DecisionSigner.publishPublicKeyIfIdle(stateDir: dir, gate: gate) { _ in true }, "free again afterwards")
    }
}
