import XCTest
@testable import Bulava

/// Busy Chat on the Mac: which entries its face shows, how his messages' state reads, how the
/// engine's answers and receipts come into the conversation, and that a message goes the Busy way
/// only when the experiment is on and the Busy face sent it.
nonisolated final class BusyChatTests: XCTestCase {

    private let product = UUID()
    private let chat = UUID()

    private func entry(_ kind: ConversationEntry.Kind, _ text: String = "", blocks: [ConversationBlock] = [],
                       finished: Bool? = nil, at: TimeInterval = 0) -> ConversationEntry {
        ConversationEntry(productID: product, chatID: chat, kind: kind, at: Date(timeIntervalSince1970: at),
                          text: text, blocks: blocks, turnFinished: finished)
    }

    // MARK: What the face shows

    func testTheFaceShowsHisWordsTheAgentsWordsAndQuestionsAndNoneOfTheConsole() {
        let mine = entry(.user, "Кнопку зроби зеленою", at: 1)
        let running = entry(.foreman, "", blocks: [.markdown(id: "m", "Дивлюсь…")], finished: false, at: 2)
        let steps = BlockActivity(toolCallID: "t1", verbKey: "runs %@", object: "tests", status: .done)
        let finished = entry(.foreman, "", blocks: [.markdown(id: "a", "Почав."), .activity(steps),
                                                     .markdown(id: "b", "  Готово: кнопка зелена.  ")],
                             finished: true, at: 3)
        let onlySteps = entry(.foreman, "", blocks: [.activity(steps)], finished: true, at: 4)
        var said = entry(.foreman, "Ось як вийшло",
                         blocks: [.markdown(id: "said", "Ось як вийшло"),
                                  .gallery(id: "p", [ArtifactRef(runID: "busy-x", relativePath: "a.png")])],
                         finished: true, at: 5)
        said.busySaid = true
        let question = entry(.question, "Яку кнопку лишити?", at: 6)
        var notice = entry(.foreman, "Login expired", finished: true, at: 7)
        notice.hiddenNotice = true
        let event = entry(.event, "службове", at: 8)
        let task = entry(.task, "картка", at: 9)

        let items = BusyChatItem.items(from: [mine, running, finished, onlySteps, said, question, notice, event, task])
        XCTAssertEqual(items.map(\.id), [mine.id, finished.id, said.id, question.id],
                       "his message, the end of a finished turn, a said answer, a question — nothing else")
        guard case .agent(_, let end, let none) = items[1], case .agent(_, let words, let pictures) = items[2] else {
            return XCTFail("the agent's items")
        }
        XCTAssertEqual(end, "Готово: кнопка зелена.", "a turn says its LAST words, trimmed")
        XCTAssertTrue(none.isEmpty)
        XCTAssertEqual(words, "Ось як вийшло")
        XCTAssertEqual(pictures, [ArtifactRef(runID: "busy-x", relativePath: "a.png")])
    }

    func testAFinishedTurnSpeaksWhenItEndedAfterWhatWasSaidDuringIt() {
        let first = entry(.user, "Зроби експорт", at: 1)
        var turn = entry(.foreman, "", blocks: [.markdown(id: "m", "Готово: експорт є.")], finished: true, at: 2)
        turn.turnEndedAt = Date(timeIntervalSince1970: 10)
        let clarification = entry(.user, "І з датами", at: 5)
        var said = entry(.foreman, "Взяв і дати", blocks: [.markdown(id: "said", "Взяв і дати")], finished: true, at: 6)
        said.busySaid = true
        let items = BusyChatItem.items(from: [first, turn, clarification, said])
        XCTAssertEqual(items.map(\.id), [first.id, clarification.id, said.id, turn.id],
                       "start → his clarification → said mid-turn → the turn's last words")
        XCTAssertEqual(items.last?.at, Date(timeIntervalSince1970: 10), "said when the turn ended")
        XCTAssertEqual(BusyChatItem.saidAt(said), Date(timeIntervalSince1970: 6))
    }

    func testCodexsFinishedAnswerIsShownAndItsUnfinishedOneIsNot() {
        let answer = entry(.codex, "", blocks: [.markdown(id: "c", "Відповідь Codex")], finished: true, at: 3)
        let running = entry(.codex, "", blocks: [.markdown(id: "c", "…")], finished: nil, at: 4)
        XCTAssertEqual(BusyChatItem.items(from: [answer, running]).map(\.id), [answer.id])
    }

    func testHisMessageSaysWhereItIs() {
        var e = entry(.user, "x")
        XCTAssertEqual(BusyDelivery.of(e, waitingForStep: false), .sent)
        e.delivery = .queued
        XCTAssertEqual(BusyDelivery.of(e, waitingForStep: true), .waitingForStep)
        XCTAssertEqual(BusyDelivery.of(e, waitingForStep: false), .queued)
        e.delivery = .failed
        XCTAssertEqual(BusyDelivery.of(e, waitingForStep: false), .failed)
        XCTAssertEqual(BusyDelivery.of(e, waitingForStep: true), .waitingForStep,
                       "the engine's inbox holds it: waiting, whatever the console's queues made of it")
        e.delivery = nil
        XCTAssertEqual(BusyDelivery.of(e, waitingForStep: true), .waitingForStep)
        let read = Date(timeIntervalSince1970: 100)
        e.readAt = read
        XCTAssertEqual(BusyDelivery.of(e, waitingForStep: true), .read(read), "read outranks everything")
    }

    @MainActor
    func testThePhoneIsToldWhereHisMessageIsInBusyChat() {
        XCTAssertEqual(LinkProjection.busy(.waitingForStep)?.code, "waiting")
        let read = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertEqual(LinkProjection.busy(.read(read))?.code, "read")
        XCTAssertTrue(LinkProjection.busy(.read(read))?.label.contains(Fmt.clock(read)) == true)
        for nothing: BusyDelivery in [.sending, .queued, .sent, .failed] {
            XCTAssertNil(LinkProjection.busy(nothing), "the console's own line says those")
        }
    }

    // MARK: The engine's files

    func testAnswersAreReadFromTheOutboxAndAHalfWrittenLineIsLeftForLater() {
        let id = UUID()
        let data = Data("""
        {"id":"\(id.uuidString.lowercased())","at":"2026-12-21T01:12:00+0200","text":"Взяв","images":[],"run_id":"RUN-1"}
        {"id":"not-a-uuid","text":"x"}
        {"id":"\(UUID().uuidString)","text":"","images":[]}
        {"id":"\(UUID().uuidString)","text":"обірв
        """.utf8)
        let said = BusySaid.parse(data)
        XCTAssertEqual(said.count, 1)
        XCTAssertEqual(said.first?.id, id)
        XCTAssertEqual(said.first?.runID, "RUN-1")
        XCTAssertEqual(said.first?.at, BusyChatClock.date("2026-12-20T23:12:00Z"), "the engine's +0200 is read")
    }

    func testAReceiptFromTheWatchdogIsNotARead() throws {
        let id = UUID()
        let read = try XCTUnwrap(BusyReceipt.parse(Data(#"{"id":"\#(id)","seen_at":"2026-12-21T01:13:00+0200","seen_by":"tool-call"}"#.utf8)))
        XCTAssertEqual(read.entryID, id)
        XCTAssertTrue(read.readByAgent)
        let moved = try XCTUnwrap(BusyReceipt.parse(Data(#"{"id":"\#(id)","seen_at":"2026-12-21T01:13:00+0200","seen_by":"watchdog"}"#.utf8)))
        XCTAssertFalse(moved.readByAgent, "moved into the ordinary delivery, not read")
        XCTAssertNil(BusyReceipt.parse(Data(#"{"id":"\#(id)"}"#.utf8)))
    }

    // MARK: Delivery

    func testTheEnginesBusyAnswerIsItsOwnTier() {
        let ok = RelayResult.read(output: "TIER=busy-inbox\n↳ Агент працює", exitCode: 0, launched: true, endedBy: .exited)
        XCTAssertEqual(ok.tier, .busyInbox)
        XCTAssertFalse(ok.confirmed, "accepted, not yet read")
        let odd = RelayResult.read(output: "TIER=busy-inbox", exitCode: 1, launched: true, endedBy: .exited)
        XCTAssertEqual(odd.tier, .error)
    }

    @MainActor
    func testTheBusyFlagReachesTheEngineAsAFlagAndTheMessageStaysAnArgument() async throws {
        let stub = FileManager.default.temporaryDirectory.appendingPathComponent("busy-stub-\(UUID()).sh")
        try "printf '%s\\n' \"$@\"\n".write(to: stub, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: stub) }
        let message = "--busy; rm -rf / $(whoami)"
        let call = SupervisorClient.workerSendInvocation(
            script: stub.path, projectPath: "/tmp/p", sessionID: nil, branch: nil, runID: "R",
            message: message, messageID: nil, intent: .conversation, pipeline: "plain", busy: true)
        let r = await Shell.run(call.command, args: call.args, timeout: 20)
        let args = r.stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(Array(args.prefix(7)), ["--mode", "conversation", "--message-id", "-", "--pipeline", "plain", "--busy"])
        XCTAssertEqual(Array(args.dropFirst(7).prefix(5)), ["/tmp/p", "-", "-", "R", message])
        let plain = SupervisorClient.workerSendInvocation(
            script: stub.path, projectPath: "/tmp/p", sessionID: nil, branch: nil, runID: "R",
            message: "m", messageID: nil, intent: .conversation, pipeline: "plain")
        XCTAssertFalse(plain.command.contains("--busy"))
    }

    func testSettingsDefaultToOffAndAreKeptByAnAdvancedSave() throws {
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"stateDirPath":"/tmp/x","pollSeconds":4}"#.utf8))
        XCTAssertFalse(decoded.busyChatEnabled, "an experiment is off until he turns it on")
        XCTAssertTrue(decoded.busyChatShown)
        var live = AppSettings.fallback
        live.busyChatEnabled = true
        live.busyChatShown = false
        let merged = live.applyingAdvancedDraft(AppSettings.fallback)
        XCTAssertTrue(merged.busyChatEnabled)
        XCTAssertFalse(merged.busyChatShown)
    }

    // MARK: Into the conversation

    @MainActor
    func testAnswersAndReceiptsComeIntoTheirChat() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("busy-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); unsetenv("BULAVA_STATE_DIR") }
        let supervisor = root.appendingPathComponent("supervisor")
        setenv("BULAVA_STATE_DIR", root.appendingPathComponent("app").path, 1)
        let projectDir = root.appendingPathComponent("p")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        let busy = supervisor.appendingPathComponent("busy/\(Slug.forEngine(projectDir.path))")
        try FileManager.default.createDirectory(at: busy.appendingPathComponent("files"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: busy.appendingPathComponent("seen"), withIntermediateDirectories: true)
        let model = AppModel()
        model.settings.busyChatEnabled = true
        let reports = root.appendingPathComponent("reports")

        let chat = model.conversations.newChat(for: product)
        model.conversations.bindSession(ChatSessionBinding(primaryProjectID: nil, projectPath: projectDir.path,
                                                           activeRunID: "RUN-BUSY"), to: chat.id)
        XCTAssertEqual(model.conversations.chat(id: chat.id)?.session?.activeRunID, "RUN-BUSY")
        let picture = busy.appendingPathComponent("files/shot-1.png")  // in the project's own files/
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: picture)
        let said = UUID(), stranger = UUID()
        try """
        {"id":"\(said)","at":"2026-12-21T01:12:00+0200","text":"Ось як вийшло","images":["\(picture.path)"],"run_id":"RUN-BUSY"}
        {"id":"\(stranger)","text":"чужий прогін","images":[],"run_id":"RUN-NOBODY"}

        """.write(to: busy.appendingPathComponent("outbox.jsonl"), atomically: true, encoding: .utf8)

        let mine = model.conversations.appendUser("Як там?", productID: product, chatID: chat.id)
        model.conversations.updateDelivery(entryID: mine.id, .queued)
        model.busyChatSent.insert(mine.id)
        let other = model.conversations.appendUser("А тут?", productID: product, chatID: chat.id)
        model.conversations.updateDelivery(entryID: other.id, .queued)
        try #"{"id":"\#(mine.id)","seen_at":"2026-12-21T01:13:00+0200","seen_by":"tool-call"}"#
            .write(to: busy.appendingPathComponent("seen/1-a.json"), atomically: true, encoding: .utf8)
        try #"{"id":"\#(other.id)","seen_at":"2026-12-21T01:14:00+0200","seen_by":"watchdog"}"#
            .write(to: busy.appendingPathComponent("seen/2-b.json"), atomically: true, encoding: .utf8)

        // A message the engine still holds for the agent's next step — sent before this app started.
        let waiting = model.conversations.appendUser("Ти тут?", productID: product, chatID: chat.id)
        model.conversations.updateDelivery(entryID: waiting.id, .queued)
        try FileManager.default.createDirectory(at: busy.appendingPathComponent("inbox"), withIntermediateDirectories: true)
        try #"{"id":"\#(waiting.id)","at":"2026-12-21T01:15:00+0200","text":"Ти тут?","run_id":"RUN-BUSY"}"#
            .write(to: busy.appendingPathComponent("inbox/3-c.json"), atomically: true, encoding: .utf8)

        model.ingestBusyChat(stateDir: supervisor, artifactBase: reports)
        model.ingestBusyChat(stateDir: supervisor, artifactBase: reports)   // a second pass changes nothing
        XCTAssertEqual(model.busyDelivery(of: try XCTUnwrap(model.conversations.entry(id: waiting.id))), .waitingForStep,
                       "known from the engine's inbox, not from this app's memory")

        let entries = model.conversations.entries(inChat: chat.id)
        let answer = try XCTUnwrap(entries.first { $0.id == said })
        XCTAssertEqual(answer.busySaid, true)
        XCTAssertEqual(entries.filter { $0.id == said }.count, 1, "written once")
        XCTAssertNil(model.conversations.entry(id: stranger), "a run no chat holds is nobody's answer")
        let ref = try XCTUnwrap(answer.blocks.first { $0.kind == .gallery }?.artifacts.first)
        let copy = try XCTUnwrap(ref.resolve(base: reports), "the picture is where the thread shows run files")
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: picture))

        let read = try XCTUnwrap(model.conversations.entry(id: mine.id))
        XCTAssertEqual(read.readAt, BusyChatClock.date("2026-12-20T23:13:00Z"))
        XCTAssertNil(read.delivery, "read, no longer waiting")
        XCTAssertFalse(model.busyChatSent.contains(mine.id))
        let moved = try XCTUnwrap(model.conversations.entry(id: other.id))
        XCTAssertNil(moved.readAt, "moved into the ordinary delivery is not read")
        XCTAssertEqual(moved.delivery, .queued)

        let items = model.busyChatItems(inChat: chat.id)
        XCTAssertTrue(items.contains { $0.id == said }, "and the Busy face shows the answer")
    }

    @MainActor
    func testTheWayIsFixedWhenHePressesSendAndKeptForSendAgain() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("busy-\(UUID())")
        setenv("BULAVA_STATE_DIR", root.path, 1)
        defer { unsetenv("BULAVA_STATE_DIR"); try? FileManager.default.removeItem(at: root) }
        let model = AppModel()
        let chat = model.conversations.newChat(for: product).id
        func message() -> UUID { model.conversations.appendUser("x", productID: product, chatID: chat).id }

        let off = message()
        model.settings.busyChatEnabled = false
        model.settings.busyChatShown = true
        XCTAssertFalse(model.captureBusyChatMode(for: off), "the Mac's experiment off: the Mac never sends that way")
        XCTAssertFalse(model.busyChatSend(entryID: off, chatID: chat))
        let fromPhone = message()
        model.busyChatOverride[fromPhone] = true
        XCTAssertTrue(model.captureBusyChatMode(for: fromPhone), "the phone's own switch is its consent")
        XCTAssertNil(model.busyChatOverride[fromPhone])

        model.settings.busyChatEnabled = true
        let busy = message()
        XCTAssertTrue(model.captureBusyChatMode(for: busy), "written in the Busy face")
        model.setBusyChatShown(false)                                   // he switches to the console
        XCTAssertTrue(model.busyChatSend(entryID: busy, chatID: chat), "still the Busy way")
        XCTAssertTrue(model.busyChatSend(entryID: busy, chatID: chat), "and again for «send again» after a failure")
        XCTAssertEqual(model.conversations.entry(id: busy)?.sentBusy, true, "kept on the message, across a relaunch")

        let console = message()
        XCTAssertFalse(model.captureBusyChatMode(for: console), "written in the console")
        model.setBusyChatShown(true)                                    // and back to Busy Chat
        XCTAssertFalse(model.busyChatSend(entryID: console, chatID: chat), "still the console's way, sent again too")

        let older = message()                                           // sent before Busy Chat existed
        XCTAssertFalse(model.busyChatSend(entryID: older, chatID: chat))
    }

    @MainActor
    func testAnAnswerWaitsForItsChatsBindingAndForeignFoldersSpeakForNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("busy-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); unsetenv("BULAVA_STATE_DIR") }
        let supervisor = root.appendingPathComponent("supervisor"), reports = root.appendingPathComponent("reports")
        let project = root.appendingPathComponent("project"), other = root.appendingPathComponent("other")
        for d in [project, other] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let mineDir = supervisor.appendingPathComponent("busy/\(Slug.forEngine(project.path))")
        let otherDir = supervisor.appendingPathComponent("busy/\(Slug.forEngine(other.path))")
        for d in [mineDir, otherDir] {
            for sub in ["files", "seen", "inbox"] {
                try FileManager.default.createDirectory(at: d.appendingPathComponent(sub), withIntermediateDirectories: true)
            }
        }
        setenv("BULAVA_STATE_DIR", root.appendingPathComponent("app").path, 1)
        let model = AppModel()
        model.settings.busyChatEnabled = true
        let chat = model.conversations.newChat(for: product)

        // Pictures: one in this project's files, one outside it, one a link to outside.
        let good = mineDir.appendingPathComponent("files/good.png")
        try Data([1, 2, 3]).write(to: good)
        let outside = root.appendingPathComponent("secret.png")
        try Data([9, 9]).write(to: outside)
        let link = mineDir.appendingPathComponent("files/link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let said = UUID(), foreign = UUID()
        try """
        {"id":"\(said)","text":"Ось","images":["\(good.path)","\(outside.path)","\(link.path)"],"run_id":"RUN-LATE"}

        """.write(to: mineDir.appendingPathComponent("outbox.jsonl"), atomically: true, encoding: .utf8)
        try """
        {"id":"\(foreign)","text":"чужий проєкт, той самий прогін","images":[],"run_id":"RUN-LATE"}

        """.write(to: otherDir.appendingPathComponent("outbox.jsonl"), atomically: true, encoding: .utf8)

        model.ingestBusyChat(stateDir: supervisor, artifactBase: reports)
        XCTAssertNil(model.conversations.entry(id: said), "no chat holds the run yet")

        model.conversations.bindSession(ChatSessionBinding(primaryProjectID: nil, projectPath: project.path,
                                                           activeRunID: "RUN-LATE"), to: chat.id)
        model.ingestBusyChat(stateDir: supervisor, artifactBase: reports)   // the outbox has not changed
        model.ingestBusyChat(stateDir: supervisor, artifactBase: reports)
        let answer = try XCTUnwrap(model.conversations.entry(id: said), "read again once the chat holds the run")
        XCTAssertEqual(model.conversations.entries(inChat: chat.id).filter { $0.id == said }.count, 1)
        let refs = answer.blocks.first { $0.kind == .gallery }?.artifacts ?? []
        XCTAssertEqual(refs.map(\.relativePath), ["good.png"], "only a regular file of this project's own files/")
        XCTAssertNil(model.conversations.entry(id: foreign), "another project's folder is not this chat's")

        // A receipt in another project's folder does not mark this chat's message read.
        let mine = model.conversations.appendUser("Як там?", productID: product, chatID: chat.id)
        try #"{"id":"\#(mine.id)","seen_at":"2026-12-21T01:13:00+0200","seen_by":"tool-call"}"#
            .write(to: otherDir.appendingPathComponent("seen/1.json"), atomically: true, encoding: .utf8)
        try #"{"id":"\#(mine.id)","text":"x"}"#
            .write(to: otherDir.appendingPathComponent("inbox/1.json"), atomically: true, encoding: .utf8)
        model.ingestBusyChat(stateDir: supervisor, artifactBase: reports)
        XCTAssertNil(model.conversations.entry(id: mine.id)?.readAt)
        XCTAssertFalse(model.busyChatSent.contains(mine.id))
    }
}
