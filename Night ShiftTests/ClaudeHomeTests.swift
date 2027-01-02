import XCTest
@testable import Bulava

/// One Mac, two Claude accounts: every reader of Claude Code's files looks in the folder the runs use.
nonisolated final class ClaudeHomeTests: XCTestCase {

    private let home = URL(fileURLWithPath: "/Users/someone")
    private let work = ["CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work"]

    func testTheVariableNamesTheFolder() {
        XCTAssertEqual(ClaudeHome.directory(home: home, environment: work).path, "/Users/someone/.claude-work")
        XCTAssertEqual(ClaudeHome.directory(home: home, environment: [:]).path, "/Users/someone/.claude")
        XCTAssertEqual(ClaudeHome.directory(home: home, environment: ["CLAUDE_CONFIG_DIR": ""]).path,
                       "/Users/someone/.claude")
    }

    func testTheConfigFileIsInsideANamedFolderAndBesideTheDefaultOne() {
        XCTAssertEqual(ClaudeHome.configFile(home: home, environment: work).path,
                       "/Users/someone/.claude-work/.claude.json")
        XCTAssertEqual(ClaudeHome.configFile(home: home, environment: [:]).path, "/Users/someone/.claude.json")
    }

    func testAChosenFolderWinsAndAClearedOneGoesBackToTheLaunch() {
        XCTAssertEqual(ClaudeHome.value(chosen: "/w", atLaunch: "/launch", home: home), "/w")
        XCTAssertEqual(ClaudeHome.value(chosen: "  ", atLaunch: "/launch", home: home), "/launch")
        XCTAssertNil(ClaudeHome.value(chosen: nil, atLaunch: nil, home: home))
    }

    func testTheDefaultFolderIsSaidByLeavingTheVariableOut() {
        XCTAssertNil(ClaudeHome.value(chosen: "/Users/someone/.claude/", atLaunch: "/launch", home: home))
    }

    func testAPathIsWrittenTheWayAShellWouldWriteIt() {
        XCTAssertEqual(ClaudeHome.value(chosen: "~/.claude-work/", atLaunch: nil, home: home),
                       NSHomeDirectory() + "/.claude-work")
    }

    func testARunOfTheOtherAccountIsLookedForToo() throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        try "/other\n/Users/someone/.claude-work\n".write(to: state.appendingPathComponent("claude-config-dirs"),
                                                          atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeHome.known(stateDir: state, home: home, environment: work).map(\.path),
                       ["/Users/someone/.claude-work", "/Users/someone/.claude", "/other"])
    }

    func testOnlyClaudeFoldersAreOffered() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: home) }
        for name in [".claude", ".claude-work", "claude", "Documents", "elsewhere", "state"] {
            try fm.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in [".claude-work", "Documents", "elsewhere"] {
            try Data("{}".utf8).write(to: home.appendingPathComponent(name + "/.claude.json"))
        }
        try (home.path + "/elsewhere\n" + home.path + "/gone\n")
            .write(to: home.appendingPathComponent("state/claude-config-dirs"), atomically: true, encoding: .utf8)

        XCTAssertEqual(ClaudeHome.offered(stateDir: home.appendingPathComponent("state"), home: home),
                       [home.path + "/.claude", home.path + "/.claude-work", home.path + "/elsewhere"],
                       "the usual one, one beside ~/.claude, one the engine recorded; not a namesake, not Documents, not a deleted one")
        XCTAssertTrue(ClaudeHome.isClaudeFolder(home.appendingPathComponent(".claude"), home: home))
        XCTAssertFalse(ClaudeHome.isClaudeFolder(home.appendingPathComponent("claude"), home: home))
    }

    func testTheFenceLetsTheForemanReadTheFolderInUse() {
        let text = ForemanFence.profile(root: "/Users/someone/p", home: "/Users/someone", environment: work)
        XCTAssertTrue(text.contains("/Users/someone/.claude-work/settings.json"))
        XCTAssertTrue(text.contains("/Users/someone/.claude-work/.claude.json"))
        XCTAssertTrue(text.contains("/Users/someone/.claude-work/projects/"))
        XCTAssertFalse(text.contains("/Users/someone/.claude/"))
    }

    func testTheSettingSurvivesSavingAndOldSettingsHaveNone() throws {
        var settings = AppSettings.fallback
        settings.claudeFolderPath = "/Users/someone/.claude-work"
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(back.claudeFolderPath, "/Users/someone/.claude-work")
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"stateDirPath":"/tmp","pollSeconds":4}"#.utf8))
        XCTAssertNil(old.claudeFolderPath)
    }
}
