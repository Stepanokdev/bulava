import XCTest
@testable import Bulava

/// Repairing a product whose folder turned out to be a workspace.
///
/// The folder is expanded into the repositories inside it — but a product is more than a list of
/// folders. A chat remembers where it was started, a resource carries the director's decision about
/// whether Bulava may write there, and both outlive the resource being replaced. Each of those was
/// wrong in the first version of this, in a way that left the repair looking like it had worked
/// while the next message still went to the folder the engine refuses.
nonisolated final class WorkspaceRepairTests: XCTestCase {

    private var root: URL!
    private var state: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("repair-\(UUID().uuidString)", isDirectory: true)
        state = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("repair-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        setenv("BULAVA_STATE_DIR", state.path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("BULAVA_STATE_DIR")
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: state)
    }

    /// A REAL repository, not a `.git` directory with a plausible file in it.
    ///
    /// The fixtures used to be hand-built: `HEAD`, `refs/heads/main` with `abc123` inside. That was
    /// enough while the app decided for itself what a repository is. It no longer does — the engine
    /// answers, and the engine asks git. A shape git refuses is now classified as a damaged store,
    /// which is the right answer to the wrong fixture.
    private func makeRepo(_ relative: String) {
        let dir = root.appendingPathComponent(relative, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? "x".write(to: dir.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        run(["git", "init", "-q"], in: dir)
        run(["git", "config", "user.email", "t@t"], in: dir)
        run(["git", "config", "user.name", "t"], in: dir)
        run(["git", "add", "-A"], in: dir)
        run(["git", "commit", "-qm", "init"], in: dir)
    }

    private func run(_ argv: [String], in dir: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = argv
        p.currentDirectoryURL = dir
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    /// A product connected the way they were connected before Bulava knew the difference: the
    /// workspace itself, as one folder.
    @MainActor
    private func productHoldingTheWorkspace(access: ResourceAccess) -> (AppModel, Product) {
        makeRepo("frontend-app-home")
        makeRepo("src/edx-platform")

        let model = AppModel()
        let container = model.projects.add(path: root.path)
        let resource = ProductResource(name: "abinito-verawood", kind: .folder,
                                       access: access, projectID: container.id)
        let product = model.products.add(name: "Verawood", resources: [resource])
        return (model, product)
    }

    // MARK: - Permissions

    @MainActor
    func testTheRepositoriesInheritWhatTheDirectorAllowedOnTheFolder() async {
        let (model, product) = productHoldingTheWorkspace(access: .source)
        await model.findWorkspaceResources(in: product)
        let resourceID = try! XCTUnwrap(product.resources.first?.id)

        model.connectRepositoriesInside(resourceID: resourceID, productID: product.id)

        let after = try! XCTUnwrap(model.products.product(id: product.id))
        XCTAssertEqual(after.resources.count, 2, "the workspace was not expanded")
        XCTAssertTrue(after.resources.allSatisfy { $0.access == .source },
                      "“ask before editing” became write access to every repository inside")
    }

    @MainActor
    func testAWritableFolderStaysWritable() async {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        await model.findWorkspaceResources(in: product)
        let resourceID = try! XCTUnwrap(product.resources.first?.id)

        model.connectRepositoriesInside(resourceID: resourceID, productID: product.id)

        let after = try! XCTUnwrap(model.products.product(id: product.id))
        XCTAssertTrue(after.resources.allSatisfy { $0.access == .workspace })
        XCTAssertFalse(after.allProjectIDs.contains(where: {
            model.projects.project(id: $0)?.path == Slug.canonicalPath(self.root.path)
        }), "the workspace itself is still a run target")
    }

    // MARK: - Old chats

    @MainActor
    func testAnOldChatStopsAimingAtTheFolderTheEngineRefuses() async {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        let container = try! XCTUnwrap(model.projects.project(path: root.path))

        let chat = model.conversations.newChat(for: product.id)
        model.conversations.bindSession(
            ChatSessionBinding(primaryProjectID: container.id, projectPath: container.path,
                               claudeSessionID: "SESSION-IN-THE-CONTAINER",
                               codexThreadID: "THREAD-IN-THE-CONTAINER"),
            to: chat.id)

        await model.findWorkspaceResources(in: product)
        let resourceID = try! XCTUnwrap(product.resources.first?.id)
        model.connectRepositoriesInside(resourceID: resourceID, productID: product.id)

        let session = try! XCTUnwrap(model.conversations.chat(id: chat.id)?.session)
        XCTAssertNotEqual(session.primaryProjectID, container.id,
                          "the next message would start a worker in the workspace again")
        XCTAssertNotEqual(Slug.canonicalPath(session.projectPath), Slug.canonicalPath(root.path))
        let after = try! XCTUnwrap(model.products.product(id: product.id))
        XCTAssertTrue(after.allProjectIDs.contains(where: { $0 == session.primaryProjectID }),
                      "the chat was moved to a folder that is not part of the product")
        XCTAssertNil(session.claudeSessionID,
                     "a Claude session belongs to the directory it was started in")
        XCTAssertNil(session.codexThreadID,
                     "a Codex thread belongs to the directory it was started in")
    }

    /// A rebound chat has a folder but no session in it, and a message needs somewhere to land.
    ///
    /// The first version of the repair left a binding that named no session and had no run behind
    /// it. The delivery path reads any binding as "already started", skipped the launch, and handed
    /// the engine a session id it did not have — `TIER=none`, nothing typed, nothing said. The chat
    /// was moved correctly and then sat mute.
    @MainActor
    func testARepairedChatHasNothingToSendToUntilASessionIsStarted() async {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        let container = try! XCTUnwrap(model.projects.project(path: root.path))
        let chat = model.conversations.newChat(for: product.id)
        model.conversations.bindSession(
            ChatSessionBinding(primaryProjectID: container.id, projectPath: container.path,
                               claudeSessionID: "SESSION-IN-THE-CONTAINER"),
            to: chat.id)

        await model.findWorkspaceResources(in: product)
        model.connectRepositoriesInside(resourceID: try! XCTUnwrap(product.resources.first?.id),
                                        productID: product.id)

        let session = try! XCTUnwrap(model.conversations.chat(id: chat.id)?.session)
        XCTAssertFalse(AppModel.bindingCanReceive(sessionID: session.claudeSessionID,
                                                  hasLiveInstance: false),
                       "the next message would be sent to a session that does not exist")
        XCTAssertTrue(AppModel.bindingCanReceive(sessionID: "S-1", hasLiveInstance: false),
                      "a resumable session is still something to send to")
        XCTAssertTrue(AppModel.bindingCanReceive(sessionID: nil, hasLiveInstance: true),
                      "a run of its own is still something to send to")
    }

    /// Both delivery paths ask the same question, so a chat bound to a folder the product no longer
    /// holds is corrected once, wherever the message came from.
    @MainActor
    func testASavedFolderThatIsNoLongerPartOfTheProductIsNotUsed() async {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        let container = try! XCTUnwrap(model.projects.project(path: root.path))

        let chat = model.conversations.newChat(for: product.id)
        model.conversations.bindSession(
            ChatSessionBinding(primaryProjectID: container.id, projectPath: container.path),
            to: chat.id)

        await model.findWorkspaceResources(in: product)
        model.connectRepositoriesInside(resourceID: try! XCTUnwrap(product.resources.first?.id),
                                        productID: product.id)
        let repaired = try! XCTUnwrap(model.products.product(id: product.id))

        // Ask again with the stale id put back by hand: what matters is that the answer never is
        // the folder the product has let go of, whatever a chat remembers.
        model.conversations.updateSession(for: chat.id) { $0.primaryProjectID = container.id }
        let primary = model.chatPrimary(for: repaired, chatID: chat.id)

        XCTAssertNotNil(primary)
        XCTAssertNotEqual(primary?.id, container.id,
                          "the disconnected workspace came back as the folder to run in")
        XCTAssertTrue(repaired.allProjectIDs.contains(where: { $0 == primary?.id }))
        XCTAssertEqual(model.conversations.chat(id: chat.id)?.session?.primaryProjectID, primary?.id,
                       "the binding was left pointing somewhere else than the run")
    }
    // MARK: - From the chat that was refused

    @MainActor
    private func refusedMessage(_ model: AppModel, _ product: Product, primary: UUID? = nil) -> (Chat, ConversationEntry) {
        let chat = model.conversations.newChat(for: product.id)
        if let primary, let p = model.projects.project(id: primary) {
            model.conversations.bindSession(ChatSessionBinding(primaryProjectID: p.id, projectPath: p.path), to: chat.id)
        }
        let picture = Attachment(kind: .image, filename: "IMG_2508.png", relativePath: "shot.png")
        let sent = model.conversations.appendUser("fix the swipe", productID: product.id, chatID: chat.id,
                                                  attachments: [picture])
        model.conversations.updateDelivery(entryID: sent.id, .failed)
        return (chat, sent)
    }

    /// 7 Dec: a robotics chat was refused for its workspace twice and said so only in words; the
    /// button to split it sat in the product panel. The refusal now carries it under the message
    /// it refused, and the press sends that very message — its picture with it — into a repository.
    @MainActor
    func testARefusedChatOffersTheSplitUnderItsMessageAndThePressSendsThatMessage() async throws {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        let (chat, sent) = refusedMessage(model, product)
        let workspace = Slug.canonicalPath(root.path)

        XCTAssertTrue(model.stopOnStartTheyMustClear(chatID: chat.id, entryID: sent.id,
                                                     output: "❌ У цій теці 2 репозиторії.\nstart-refused=folder",
                                                     folder: workspace))
        for _ in 0..<400 where model.workspaceBlocked[chat.id] == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        let block = try XCTUnwrap(model.workspaceBlocked[chat.id], "no offer under the refused message")
        XCTAssertEqual(block.entryID, sent.id)
        XCTAssertEqual(block.resourceID, product.resources.first?.id)
        XCTAssertTrue(model.chatHasAQuestionForYou(chat.id), "the offer is a question for the person")

        model.connectWorkspace(thenRetry: UUID(), in: chat.id)
        XCTAssertNotNil(model.workspaceBlocked[chat.id], "a press for another message must do nothing")
        XCTAssertEqual(model.products.product(id: product.id)?.resources.count, 1)

        var started: [UUID] = []
        model.claudeDeliveryStarted = { id, _ in started.append(id) }
        model.connectWorkspace(thenRetry: sent.id, in: chat.id)
        XCTAssertNil(model.workspaceBlocked[chat.id], "the offer stays up after it was used")
        let after = try XCTUnwrap(model.products.product(id: product.id))
        XCTAssertEqual(after.resources.count, 2, "the workspace was not split")
        XCTAssertEqual(started, [chat.id], "the press did not send the refused message once")

        // The attempt itself: it stops at Claude Code's trust of a folder it has never seen — and
        // that folder is the one it was sent to. It must be a repository of the split, not the workspace.
        for _ in 0..<600 where model.conversations.entry(id: sent.id)?.delivery != .failed {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let repos = after.allProjectIDs.compactMap { model.projects.project(id: $0).map { Slug.canonicalPath($0.path) } }
        let tried = try XCTUnwrap(model.trustBlocked[chat.id] ?? model.conversations.chat(id: chat.id)?.session?.projectPath,
                                  "the resend never reached a folder")
        XCTAssertTrue(repos.contains(Slug.canonicalPath(tried)), "sent to \(tried), not into a repository of the split")
        XCTAssertNotEqual(Slug.canonicalPath(tried), workspace, "sent again into the folder the engine refuses")
        let entry = try XCTUnwrap(model.conversations.entry(id: sent.id))
        XCTAssertEqual(entry.attachments.map(\.filename), ["IMG_2508.png"], "sent again without its picture")
        XCTAssertEqual(model.conversations.entries(inChat: chat.id).filter { $0.kind == .user }.count, 1,
                       "the same message was sent again, not a copy of it")

        model.connectWorkspace(thenRetry: sent.id, in: chat.id)
        XCTAssertEqual(model.products.product(id: product.id)?.resources.count, 2, "a second press did something")
    }

    /// The same refusal marker covers other folder problems. A refusal in the product's ordinary
    /// repository is not offered a split of the product's other, workspace folder.
    @MainActor
    func testTheOfferIsForTheFolderTheEngineRefusedNotAnotherOfTheProduct() async throws {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        makeRepo("elsewhere/own")
        let own = model.projects.add(path: root.appendingPathComponent("elsewhere/own").path)
        model.products.addResource(ProductResource(name: "own", kind: .repository, access: .workspace,
                                                   projectID: own.id), to: product.id)
        let current = try XCTUnwrap(model.products.product(id: product.id))
        let (chat, sent) = refusedMessage(model, current, primary: own.id)

        _ = await model.offerWorkspaceSplit(chatID: chat.id, entryID: sent.id, folder: own.path)
        XCTAssertNil(model.workspaceBlocked[chat.id], "offered to split a folder the engine did not refuse")
    }

    /// The offer lives in memory, the refusal on disk. After a restart — a new model reading the
    /// same stores — the refused message is still there, and so is the offer under it; a message
    /// that failed for another reason gets none. Nothing is sent by the launch.
    @MainActor
    func testAfterARestartTheOfferComesBackOnlyUnderTheRefusedMessage() async throws {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        let (chat, sent) = refusedMessage(model, product)
        let (otherChat, otherSent) = refusedMessage(model, product)
        WorkspaceRefusals.record(entryID: sent.id, folder: Slug.canonicalPath(root.path))

        let relaunched = AppModel()
        XCTAssertNotNil(relaunched.conversations.entry(id: sent.id), "the store was not read back")
        await relaunched.restoreWorkspaceOffers()

        XCTAssertEqual(relaunched.workspaceBlocked[chat.id]?.entryID, sent.id)
        XCTAssertNil(relaunched.workspaceBlocked[otherChat.id], "a message failed for another reason got the offer")
        XCTAssertEqual(relaunched.conversations.entry(id: sent.id)?.delivery, .failed, "the launch sent something")
        XCTAssertEqual(relaunched.conversations.entry(id: sent.id)?.attachments.map(\.filename), ["IMG_2508.png"])
        _ = otherSent
    }

    /// A refusal from before this version: no record of the app's own, only the engine's log line.
    /// After the update the offer comes back under that message — and only under it — and the press
    /// sends that message, picture and all.
    @MainActor
    func testARefusalTheOldVersionLeftIsFoundInTheEnginesLogAndSentOnThePress() async throws {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        let (chat, sent) = refusedMessage(model, product)
        let (otherChat, _) = refusedMessage(model, product)
        let late = model.conversations.appendUser("later, failed otherwise", productID: product.id, chatID: otherChat.id,
                                                  at: Date().addingTimeInterval(3600))
        model.conversations.updateDelivery(entryID: late.id, .failed)
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX"); clock.timeZone = .current
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let log = state.appendingPathComponent("supervisor.log")
        try ("\(clock.string(from: Date().addingTimeInterval(5))) [start] REFUSED \(root.path)\n"
             + "    У цій теці 2 репозиторії.\n").write(to: log, atomically: true, encoding: .utf8)

        model.adoptEngineRefusals(log: log)
        let relaunched = AppModel()
        await relaunched.restoreWorkspaceOffers()   // reads the records adopted above, from disk

        XCTAssertEqual(relaunched.workspaceBlocked[chat.id]?.entryID, sent.id, "the old refusal got no offer")
        XCTAssertNil(relaunched.workspaceBlocked[otherChat.id], "a message failed an hour later got the offer")

        var started: [UUID] = []
        relaunched.claudeDeliveryStarted = { id, _ in started.append(id) }
        relaunched.connectWorkspace(thenRetry: sent.id, in: chat.id)
        XCTAssertEqual(started, [chat.id], "the press did not send the refused message")
        XCTAssertEqual(relaunched.conversations.entry(id: sent.id)?.attachments.map(\.filename), ["IMG_2508.png"])
        XCTAssertEqual(relaunched.products.product(id: product.id)?.resources.count, 2)
    }

    /// One log line, two chats refused in the same folder within its window: the line cannot say
    /// which message it refused, so neither gets the offer from it.
    @MainActor
    func testALogLineTwoMessagesCouldOwnOffersNothing() async throws {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        let (first, a) = refusedMessage(model, product)
        let (second, b) = refusedMessage(model, product)
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX"); clock.timeZone = .current
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let log = state.appendingPathComponent("supervisor-ambiguous.log")
        try "\(clock.string(from: Date().addingTimeInterval(5))) [start] REFUSED \(root.path)\n"
            .write(to: log, atomically: true, encoding: .utf8)

        model.adoptEngineRefusals(log: log)

        let recorded = Set(WorkspaceRefusals.all().map(\.0))
        XCTAssertFalse(recorded.contains(a.id), "a line two messages could own was given to the first")
        XCTAssertFalse(recorded.contains(b.id), "a line two messages could own was given to the second")
        _ = (first, second)
    }

    /// After a restart: one message already holds the refusal its log line names. That line is
    /// still its own, and does not become the only match of another refused message.
    @MainActor
    func testALineAlreadyTiedToAMessageIsNotGivenToAnotherAfterARestart() async throws {
        let (model, product) = productHoldingTheWorkspace(access: .workspace)
        let (_, tied) = refusedMessage(model, product)
        let (_, other) = refusedMessage(model, product)
        WorkspaceRefusals.record(entryID: tied.id, folder: Slug.canonicalPath(root.path))
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX"); clock.timeZone = .current
        clock.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let log = state.appendingPathComponent("supervisor-tied.log")
        try "\(clock.string(from: Date().addingTimeInterval(5))) [start] REFUSED \(root.path)\n"
            .write(to: log, atomically: true, encoding: .utf8)

        let relaunched = AppModel()
        relaunched.adoptEngineRefusals(log: log)

        let recorded = Set(WorkspaceRefusals.all().map(\.0))
        XCTAssertTrue(recorded.contains(tied.id))
        XCTAssertFalse(recorded.contains(other.id), "the tied message's line was given to another message")
    }

    /// A folder that is an ordinary repository gets no such offer, whatever the refusal said.
    @MainActor
    func testAnOrdinaryRepositoryGetsNoSplitOffer() async throws {
        makeRepo("only")
        let model = AppModel()
        let project = model.projects.add(path: root.appendingPathComponent("only").path)
        let product = model.products.add(name: "One", resources: [
            ProductResource(name: "only", kind: .repository, access: .workspace, projectID: project.id)])
        let (chat, sent) = refusedMessage(model, product)

        _ = await model.offerWorkspaceSplit(chatID: chat.id, entryID: sent.id, folder: project.path)
        XCTAssertNil(model.workspaceBlocked[chat.id])
    }
}

// MARK: - The call sites, in the source

/// Two view- and delivery-level rules that no unit can reach: which function each delivery path
/// asks for its folder, and that the add sheet will not be confirmed while it is still looking.
/// Read off the source, as the other call-site assertions in this suite are.
nonisolated final class WorkspaceCallSiteTests: XCTestCase {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ relative: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(relative), encoding: .utf8)
    }

    func testBothDeliveryPathsAskForTheProductsOwnFolder() throws {
        let text = try source("Night Shift/App/AppModel+DirectChat.swift")
        let asks = text.components(separatedBy: "chatPrimary(for: product, chatID:").count - 1
        XCTAssertEqual(asks, 2,
                       "Claude and Codex must both resolve the folder through chatPrimary — "
                       + "found \(asks) call(s)")
        XCTAssertFalse(text.contains("?.session?.primaryProjectID\n                .flatMap({ projects.project(id: $0) }) ?? primaryProject"),
                       "a delivery path still trusts a saved id without checking the product")
    }

    func testASessionlessBindingFallsThroughToStartingOne() throws {
        let text = try source("Night Shift/App/AppModel+DirectChat.swift")
        XCTAssertTrue(text.contains("bindingCanReceive(sessionID: held.claudeSessionID"),
                      "the delivery path no longer checks whether the binding can receive anything")
        let check = try XCTUnwrap(text.range(of: "bindingCanReceive(sessionID: held.claudeSessionID")?.lowerBound)
        let launch = try XCTUnwrap(text.range(of: "if binding == nil {")?.lowerBound)
        XCTAssertTrue(check < launch,
                      "the check must run BEFORE the branch that starts a session, or it changes nothing")
    }

    func testTheAddSheetCannotBeConfirmedWhileItIsStillLooking() throws {
        let text = try source("Night Shift/Features/Products/AddProductSheet.swift")
        let canCommit = try XCTUnwrap(text.range(of: "private var canCommit: Bool {")
            .map { text[$0.upperBound...].prefix(400) })
        XCTAssertTrue(canCommit.contains("scanning == 0"),
                      "the form can be confirmed mid-scan, storing half of a workspace")
    }

}
