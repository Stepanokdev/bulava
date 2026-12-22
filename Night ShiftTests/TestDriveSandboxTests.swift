import XCTest
@testable import Bulava

/// TestDrive's `trust` / `forget-trust` write his real Claude config, so they act only inside the
/// test drive's own folder. Checked here on the decision alone — nothing is written.
nonisolated final class TestDriveSandboxTests: XCTestCase {

    @MainActor
    func testOnlyAFolderInsideTheTestDrivesOwnFolderMayBeTrusted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drive-\(UUID())")
        let project = root.appendingPathComponent("work/site")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sandbox = root.path

        XCTAssertTrue(TestDrive.inside(project.path, sandbox))
        XCTAssertTrue(TestDrive.inside(ClaudeFolderTrust.realPath(project.path), sandbox), "the kernel's spelling (/private/var…) too")
        XCTAssertFalse(TestDrive.inside(NSHomeDirectory() + "/Developer", sandbox), "his own folders: never")
        XCTAssertFalse(TestDrive.inside(root.path + "/work/../../elsewhere", sandbox), "no climbing out with ..")
        XCTAssertFalse(TestDrive.inside(sandbox, sandbox), "not the sandbox itself")
        XCTAssertFalse(TestDrive.inside(root.path + "-sibling/site", sandbox), "a sibling sharing the prefix is outside")

        let link = root.appendingPathComponent("work/out")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: NSHomeDirectory())
        XCTAssertFalse(TestDrive.inside(link.path, sandbox), "a link that leads out is outside")
        XCTAssertFalse(TestDrive.inside("/", "/"), "an empty or root sandbox allows nothing")
        let gone = root.appendingPathComponent("work/gone").path
        XCTAssertTrue(TestDrive.inside(gone, sandbox), "a folder already removed is still inside, to be forgotten")
        if let short = ClaudeFolderTrust.spellings(of: ClaudeFolderTrust.realPath(root.path)).first {
            XCTAssertTrue(TestDrive.inside(short + "/work/gone", sandbox), "and in its other spelling (/var… for /private/var…)")
        }
    }

    /// Forgetting a folder that is gone takes both of its spellings out of the config and leaves
    /// every other entry as it was. On a config file of the test's own, never his.
    func testForgettingAGoneFolderTakesBothSpellingsAndNothingElse() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("claude.json")
        let gone = "/private/tmp/never-was-\(UUID().uuidString)/site"
        let shortGone = String(gone.dropFirst("/private".count))
        let body: [String: Any] = ["projects": [gone: ["hasTrustDialogAccepted": true],
                                                shortGone: ["hasTrustDialogAccepted": true],
                                                "/Users/someone/real": ["hasTrustDialogAccepted": true]],
                                   "other": 1]
        try JSONSerialization.data(withJSONObject: body).write(to: config)
        XCTAssertTrue(ClaudeFolderTrust.forget(forProjectPath: gone, configURL: config))
        let after = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any])
        XCTAssertEqual((after["projects"] as? [String: Any])?.keys.sorted(), ["/Users/someone/real"])
        XCTAssertEqual(after["other"] as? Int, 1, "the rest of the config untouched")
        XCTAssertEqual(ClaudeFolderTrust.spellings(of: "/tmp/a"), ["/private/tmp/a"])
        XCTAssertEqual(ClaudeFolderTrust.spellings(of: "/private/var/a"), ["/var/a"])
        XCTAssertEqual(ClaudeFolderTrust.spellings(of: "/Users/a"), [])
    }
}
