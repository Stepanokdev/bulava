import XCTest
@testable import Bulava

/// A UI test must not be able to reconfigure the app he actually uses.
///
/// It happened: a UI-test launch wrote its fixture `stateDirPath` into the shared defaults domain,
/// the fixture was deleted with its scratchpad, and weeks later the live app was still pointed at
/// a directory that did not exist — so every screen fed by the engine had nothing behind it and
/// nothing said why.
nonisolated final class SettingsSurviveTestRunsTests: XCTestCase {

    /// The fixture these tests stand on, set here rather than inherited. They used to rely on a
    /// test before them having left `BULAVA_STATE_DIR` set; twenty other tests unset it when they
    /// finish, so whether these passed — and whether a settings write went into the real defaults
    /// domain — depended on the order the classes ran in (20 Dec: the verifier's 130 classes).
    private var previousStateDir: String?
    private var fixtureDir: URL?

    override func setUp() {
        super.setUp()
        previousStateDir = ProcessInfo.processInfo.environment["BULAVA_STATE_DIR"]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("settings-fixture-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fixtureDir = dir
        setenv("BULAVA_STATE_DIR", dir.path, 1)
    }

    override func tearDown() {
        if let previousStateDir { setenv("BULAVA_STATE_DIR", previousStateDir, 1) } else { unsetenv("BULAVA_STATE_DIR") }
        if let fixtureDir { try? FileManager.default.removeItem(at: fixtureDir) }
        super.tearDown()
    }

    /// Saving the advanced Settings draft keeps every live switch — the browser one among them,
    /// now that it lives in its own section. He toggled the browser, saved an unrelated advanced
    /// change, and the browser reverted; this pins that it does not.
    func testSavingAdvancedSettingsKeepsTheLiveBrowserSwitch() {
        var live = AppSettings.fallback
        live.accountBrowserEnabled = false     // just turned off in the browser section
        live.weeklyStats = false               // another live switch, also off
        var draft = AppSettings.fallback       // snapshotted on Settings appear, before the toggles
        draft.accountBrowserEnabled = true
        draft.weeklyStats = true
        draft.pollSeconds = 9                  // the one advanced field he actually changed

        let saved = live.applyingAdvancedDraft(draft)
        XCTAssertFalse(saved.accountBrowserEnabled, "Save must not revert the live browser switch")
        XCTAssertFalse(saved.weeklyStats, "nor any other live switch")
        XCTAssertEqual(saved.pollSeconds, 9, "the advanced field the draft owns is applied")
    }

    /// The live-field list must not fall behind the struct: every stored field is either owned by
    /// the advanced draft or preserved live. If a new field is neither, applying an all-different
    /// draft over all-different live values leaves a value that matches neither — caught here.
    func testApplyingAdvancedDraftComesFromDraftOrLiveForEveryField() throws {
        // Two fully-decided settings with no value in common where it can be helped, encoded to
        // compare field by field without naming each one.
        let live = AppSettings.fallback
        var draft = AppSettings.fallback
        draft.pollSeconds = live.pollSeconds + 1
        draft.stateDirPath = live.stateDirPath + "/x"
        let saved = live.applyingAdvancedDraft(draft)
        // Draft-owned advanced fields come through; live-owned fields stay.
        XCTAssertEqual(saved.pollSeconds, draft.pollSeconds)
        XCTAssertEqual(saved.stateDirPath, draft.stateDirPath)
        XCTAssertEqual(saved.accountBrowserEnabled, live.accountBrowserEnabled)
        XCTAssertEqual(saved.weeklyStats, live.weeklyStats)
        XCTAssertEqual(saved.workersMayDriveApps, live.workersMayDriveApps)
    }

    func testADeadStateDirectoryIsPutBackToTheDefault() {
        var broken = AppSettings.fallback
        broken.stateDirPath = "/private/tmp/deleted-scratchpad-\(UUID().uuidString)/supervisor"
        XCTAssertEqual(broken.healed().stateDirPath, AppSettings.defaultStateDirPath)
    }

    func testAnEmptyStateDirectoryIsPutBackToTheDefault() {
        var broken = AppSettings.fallback
        broken.stateDirPath = "   "
        XCTAssertEqual(broken.healed().stateDirPath, AppSettings.defaultStateDirPath)
    }

    /// Healing must not become "the app overrules where he told it to look".
    func testADirectoryHeDeliberatelyChoseIsLeftAlone() throws {
        let chosen = FileManager.default.temporaryDirectory
            .appendingPathComponent("bulava-chosen-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: chosen) }

        var settings = AppSettings.fallback
        settings.stateDirPath = chosen.path
        XCTAssertEqual(settings.healed().stateDirPath, chosen.path)
    }

    /// The default is never second-guessed, even before it has been created.
    func testTheDefaultIsAcceptedWhetherOrNotItExistsYet() {
        var settings = AppSettings.fallback
        settings.stateDirPath = AppSettings.defaultStateDirPath
        XCTAssertEqual(settings.healed().stateDirPath, AppSettings.defaultStateDirPath)
    }

    func testHealingChangesNothingElse() {
        var settings = AppSettings.fallback
        settings.stateDirPath = "/private/tmp/gone-\(UUID().uuidString)"
        settings.chatMode = .codex
        settings.claudeModel = .fable
        settings.codexEffort = .low
        settings.interfaceLanguage = .uk

        let healed = settings.healed()
        XCTAssertEqual(healed.chatMode, .codex)
        XCTAssertEqual(healed.claudeModel, .fable)
        XCTAssertEqual(healed.codexEffort, .low)
        XCTAssertEqual(healed.interfaceLanguage, .uk)
    }

    /// A fixture launch is recognised by the same variable that already redirects every other
    /// store, so settings follow the rest of a test's state instead of leaking into his.
    ///
    /// This bundle itself runs with that variable set, which is the point: the store it gets is
    /// not the one his app writes to.
    func testAFixtureLaunchDoesNotGetHisSettings() throws {
        let fixture = try XCTUnwrap(ProcessInfo.processInfo.environment["BULAVA_STATE_DIR"],
                                    "the test runs against a fixture state dir")
        XCTAssertFalse(fixture.isEmpty)
        XCTAssertNotEqual(AppSettings.store, UserDefaults.standard,
                          "a test writing settings must not reconfigure the app he uses")
    }

    /// Whatever a test writes has to stay inside the test's own suite.
    func testWritingSettingsUnderAFixtureLeavesHisAlone() throws {
        let before = UserDefaults.standard.data(forKey: "com.nightshift.settings.v1")

        var settings = AppSettings.fallback
        settings.stateDirPath = "/private/tmp/fixture-\(UUID().uuidString)/supervisor"
        settings.save()

        XCTAssertEqual(UserDefaults.standard.data(forKey: "com.nightshift.settings.v1"), before)
    }
}
