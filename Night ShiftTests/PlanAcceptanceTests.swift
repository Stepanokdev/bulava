import XCTest
@testable import Bulava

/// A long project from its first piece to «Прийняти», on what the engine really leaves on disk.
///
/// `engine/tests/plan-accept-fixture.sh` takes a plan of two pieces through the real Stop gate —
/// each piece accepted by a review with the verifier on, the run closed by the whole task's
/// outcome — and leaves the run's folder where it is. Here the app's own loader reads that folder
/// with the hints the app takes from the instance, and the app's own acceptance decision is asked.
///
/// 1.20.16 closed a plan and left the last piece's record in `review.json`, so the app announced
/// the end and refused to accept it. And the evidence of a closed plan was the last piece's,
/// measured from that piece's base, which the loader does not take for the run's.
nonisolated final class PlanAcceptanceTests: XCTestCase {

    private static let engine = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("engine")

    private struct Run: Decodable {
        let project: String
        let instance: String
        let state_dir: String
        let run_id: String
        let session_id: String
        let branch: String
        let base_branch: String
        let base_sha: String
        let head_sha: String
        let done: String
        let accepted_pieces: Int
        let plan_dispatch: String
        let second_dispatch: String
        let second_head: String
    }

    private func git(_ args: [String], in project: String) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", project] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus
    }

    private func build(_ stage: String) throws -> Run {
        let script = Self.engine.appendingPathComponent("tests/plan-accept-fixture.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw XCTSkip("the engine's fixture is not in this checkout")
        }
        // Under the home folder, where the engine and Foundation spell a path the same way: the run's
        // folder is named after the project's path, and under /tmp or /var one says /private and the
        // other does not.
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/bulava-plan-accept-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script.path, dir.path, stage]
        p.currentDirectoryURL = Self.engine
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let noise = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "the fixture failed: \(noise)")
        return try JSONDecoder().decode(Run.self, from: data)
    }

    /// What `AppModel.loadReview(for:)` does, with the instance's own values as the hints.
    @MainActor private func decision(_ run: Run, dispatch: String? = nil) async -> (package: ReviewPackage, blocker: String?) {
        let client = SupervisorClient(paths: SupervisorPaths(stateDir: URL(fileURLWithPath: run.state_dir)))
        let package = await client.loadReview(projectPath: run.project, branchHint: run.branch,
                                              baseHint: run.base_sha, baseBranchHint: run.base_branch,
                                              sessionID: run.session_id, runID: run.run_id, dispatchID: dispatch)
        var task = BacklogTask(title: "Тендери: документи і рішення", projectPath: run.project,
                               type: .feature, priority: .p2, state: .review)
        task.boundDispatchID = dispatch
        XCTAssertEqual(task.reviewClass, .code)
        // The app's model, on a state folder of its own (never the director's).
        let appState = FileManager.default.temporaryDirectory
            .appendingPathComponent("bulava-plan-accept-app-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: appState, withIntermediateDirectories: true)
        setenv("BULAVA_STATE_DIR", appState.path, 1)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: appState)
            unsetenv("BULAVA_STATE_DIR")
        }
        return (package, AppModel().approvalBlocker(task: task, package: package))
    }

    @MainActor func testAClosedPlanCanBeAccepted() async throws {
        let run = try build("closed")
        XCTAssertEqual(run.accepted_pieces, 2)
        XCTAssertEqual(run.done, "passed", "the engine closed the run on the whole task's outcome")

        let (package, blocker) = await decision(run)
        XCTAssertEqual(package.disposition, "passed", "the review record is the run's, not the last piece's")
        XCTAssertEqual(package.headSHA, run.head_sha)
        let evidence = try XCTUnwrap(package.evidence, "the build-and-tests evidence is read for this run")
        XCTAssertEqual(evidence.headSHA, run.head_sha, "and it is about the commit being accepted")
        XCTAssertEqual(evidence.baseSHA, run.base_sha, "measured from the run's base")
        XCTAssertEqual(evidence.overallStatus, .pass)
        XCTAssertTrue(evidence.criteria.contains { $0.criterion == "таблиця на місці" && $0.status == .pass && $0.exitCode == 0 },
                      "the task's own check ran")
        XCTAssertNil(blocker, "«Прийняти» is allowed")
    }

    @MainActor func testAPlanWhoseTaskIsNotDeclaredDoneCannotBeAccepted() async throws {
        let run = try build("open")
        XCTAssertEqual(run.accepted_pieces, 2)
        XCTAssertEqual(run.done, "", "every piece is accepted and the run is still open")

        let (package, blocker) = await decision(run)
        XCTAssertEqual(package.disposition, "piece-accepted")
        XCTAssertEqual(blocker, "Рев'ю ще не підтвердило цю роботу — приймати не можна.")
    }

    /// A check that times out when the whole run is verified proves nothing about the commit, and the
    /// app refuses such evidence. The engine used to write that run as passed all the same: finished
    /// by its own account, and impossible to accept. Now the two agree — the run is still open.
    @MainActor func testAPlanWhoseWholeRunCouldNotBeVerifiedIsNotClosed() async throws {
        let run = try build("unproven")
        XCTAssertEqual(run.accepted_pieces, 2)
        XCTAssertEqual(run.done, "", "the engine did not close the run over a check that gave no result")

        let (package, blocker) = await decision(run)
        XCTAssertNotEqual(package.disposition, "passed", "and the record the app reads does not say passed")
        XCTAssertEqual(blocker, "Рев'ю ще не підтвердило цю роботу — приймати не можна.")
    }

    /// Work committed after the last piece is reviewed from that piece, and still the evidence
    /// beside the pass is the run's: from the run's base, which the engine leaves where it was.
    @MainActor func testAPlanClosedByWorkAfterItsLastPieceCanBeAccepted() async throws {
        let run = try build("tail")
        XCTAssertEqual(run.done, "passed")
        let recordedBase = try String(contentsOfFile: run.instance + "/base-sha", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(recordedBase, run.base_sha, "the run's recorded base did not move to the last piece")

        let (package, blocker) = await decision(run)
        XCTAssertEqual(package.disposition, "passed")
        let evidence = try XCTUnwrap(package.evidence, "the evidence is read for the base the task is bound to")
        XCTAssertEqual(evidence.baseSHA, run.base_sha)
        XCTAssertEqual(evidence.headSHA, run.head_sha, "the commit that passed the checks is the one being accepted")
        XCTAssertNil(blocker, "«Прийняти» is allowed")
    }

    /// A second task settled in the same run stays what it was when the plan of the first is
    /// brought back and waits for the director: the run's one review record says `needs-user`
    /// by then, and the second task is judged by its own record and evidence.
    @MainActor func testATaskSettledBetweenKeepsItsAcceptWhileThePlanWaits() async throws {
        let run = try build("between")
        XCTAssertEqual(run.done, "needs-user", "the plan's end waits for the director")
        XCTAssertFalse(run.second_dispatch.isEmpty)

        let shared = await decision(run)
        XCTAssertEqual(shared.package.disposition, "needs-user", "the run's shared record is the plan's by now")

        let second = await decision(run, dispatch: run.second_dispatch)
        XCTAssertEqual(second.package.disposition, "passed", "the second task's own verdict")
        let evidence = try XCTUnwrap(second.package.evidence)
        XCTAssertEqual(evidence.headSHA, run.head_sha)
        XCTAssertEqual(evidence.overallStatus, .pass)
        XCTAssertNil(second.blocker, "the second task can still be accepted")

        let plan = await decision(run, dispatch: run.plan_dispatch)
        XCTAssertEqual(plan.package.disposition, "needs-user")
        XCTAssertNotNil(plan.blocker, "the plan's task cannot")
    }

    /// The plan brought back goes on: it opens its next piece, commits, and stops with a question.
    /// The branch is now past the commit the second task was reviewed at. The second task is still
    /// shown, judged and merged at that commit — not at the branch's tip, which carries the plan's
    /// unfinished piece.
    @MainActor func testATaskSettledBetweenIsAcceptedAtItsOwnCommitWhenTheBranchHasMovedOn() async throws {
        let run = try build("moved")
        XCTAssertEqual(run.done, "needs-user", "the plan's task waits for the director with its piece open")
        XCTAssertNotEqual(run.head_sha, run.second_head, "the plan committed after the second task")

        let second = await decision(run, dispatch: run.second_dispatch)
        XCTAssertEqual(second.package.disposition, "passed", "the second task's verdict was not written over")
        XCTAssertEqual(second.package.headSHA, run.second_head, "the review is of the commit it passed at")
        XCTAssertEqual(second.package.reviewedCommit, run.second_head)
        XCTAssertEqual(second.package.evidence?.headSHA, run.second_head)
        XCTAssertFalse(second.package.diffText.contains("print-half"), "the plan's later commit is not in its diff")
        XCTAssertNil(second.blocker, "the second task can be accepted")

        let plan = await decision(run, dispatch: run.plan_dispatch)
        XCTAssertEqual(plan.package.disposition, "needs-user")
        XCTAssertNotNil(plan.blocker)

        // Accepting it merges that commit, and only that far.
        let client = SupervisorClient(paths: SupervisorPaths(stateDir: URL(fileURLWithPath: run.state_dir)))
        let result = await client.merge(projectPath: run.project, branch: second.package.branch,
                                        target: second.package.mergeTarget, commit: second.package.reviewedCommit)
        XCTAssertTrue(result.isSuccess, result.message)
        XCTAssertEqual(git(["merge-base", "--is-ancestor", run.second_head, "main"], in: run.project), 0,
                       "the reviewed commit is on the target")
        XCTAssertNotEqual(git(["merge-base", "--is-ancestor", run.head_sha, "main"], in: run.project), 0,
                          "the plan's unfinished commit is not")
    }

    /// The same, in a project that delivers by pull request: the app's own «Прийняти»
    /// (`AppModel.approve`) with a remote and `gh`. The pull request is opened from a branch
    /// pinned at the second task's reviewed commit, and the plan's later commit is not in what
    /// was pushed for it. `origin` is a bare repository beside the project; `gh` is a stand-in
    /// that records what it was asked.
    @MainActor func testAcceptingItThroughAPullRequestOffersOnlyItsOwnCommit() async throws {
        let run = try build("moved")
        let root = URL(fileURLWithPath: run.project).deletingLastPathComponent()
        let origin = root.appendingPathComponent("origin.git").path
        XCTAssertEqual(git(["init", "--bare", "-q", origin], in: run.project), 0)
        XCTAssertEqual(git(["remote", "add", "origin", origin], in: run.project), 0)
        let asked = root.appendingPathComponent("gh-asked.txt")
        let gh = root.appendingPathComponent("gh-stand-in")
        try """
        #!/bin/bash
        printf '%s\n' "$*" >> "\(asked.path)"
        case "$*" in *"pr create"*) echo "https://example.invalid/pull/1" ;; esac
        exit 0
        """.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)

        let appState = FileManager.default.temporaryDirectory
            .appendingPathComponent("bulava-plan-accept-pr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: appState, withIntermediateDirectories: true)
        setenv("BULAVA_STATE_DIR", appState.path, 1)
        setenv("BULAVA_GH", gh.path, 1)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: appState)
            unsetenv("BULAVA_STATE_DIR"); unsetenv("BULAVA_GH")
        }
        let model = AppModel()
        await model.client.updatePaths(SupervisorPaths(stateDir: URL(fileURLWithPath: run.state_dir)))
        let project = model.projects.add(path: run.project)
        model.projects.setDelivery(project.id, .client)
        model.projects.setGitInfo(project.id, remote: origin, defaultBranch: "main")
        var opened: [URL] = []
        model.openLink = { opened.append($0) }

        var task = BacklogTask(title: "Нова задача: звіт для ради", projectPath: run.project,
                               type: .feature, priority: .p2, state: .review)
        task.projectID = project.id
        task.boundBranch = run.branch; task.boundBaseSHA = run.base_sha; task.boundBaseBranch = run.base_branch
        task.boundSessionID = run.session_id; task.boundRunID = run.run_id
        task.boundDispatchID = run.second_dispatch
        let loaded = await model.loadReview(for: task)
        let package = try XCTUnwrap(loaded)
        XCTAssertEqual(package.reviewedCommit, run.second_head)
        XCTAssertNil(model.approvalBlocker(task: task, package: package))

        let done = expectation(description: "the acceptance finished")
        var said = "", ok = false
        model.approve(task: task, package: package) { text, success in said = text; ok = success; done.fulfill() }
        await fulfillment(of: [done], timeout: 120)
        XCTAssertTrue(ok, said)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://example.invalid/pull/1"])

        let pin = "\(run.branch)-accepted-\(run.second_head.prefix(9))"
        let questions = try String(contentsOf: asked, encoding: .utf8)
        XCTAssertTrue(questions.contains("pr create --base main --head \(pin) "), questions)
        func remote(_ args: [String]) -> Int32 { git(["--git-dir", origin] + args, in: run.project) }
        XCTAssertEqual(remote(["merge-base", "--is-ancestor", run.second_head, "refs/heads/\(pin)"]), 0,
                       "the branch pushed for the pull request holds the reviewed commit")
        XCTAssertEqual(remote(["merge-base", "--is-ancestor", "refs/heads/\(pin)", run.second_head]), 0,
                       "and ends at it")
        XCTAssertNotEqual(remote(["cat-file", "-e", "\(run.head_sha)^{commit}"]), 0,
                          "the plan's later commit was not pushed at all")
        XCTAssertNotEqual(remote(["rev-parse", "--verify", "-q", "refs/heads/\(run.branch)"]), 0,
                          "nor the branch it sits on")
    }

    /// Right after the second task is settled, before the plan is brought back: the run's one
    /// `done` and one review record say `passed`, and they are the second task's. The card of the
    /// first task — its plan set aside with a piece still to do — does not move to Review on them
    /// and cannot be accepted on them; the second task's card does and can.
    @MainActor func testTheFirstTasksCardIsNotSettledByTheSecondTasksVerdict() async throws {
        let run = try build("aside")
        XCTAssertEqual(run.done, "passed", "the run's verdict, which is the second task's")
        XCTAssertEqual(run.accepted_pieces, 1, "the first task's plan is set aside with a piece left")

        let second = await decision(run, dispatch: run.second_dispatch)
        XCTAssertEqual(second.package.disposition, "passed")
        XCTAssertNil(second.blocker, "the second task can be accepted")

        let first = await decision(run, dispatch: run.plan_dispatch)
        XCTAssertNil(first.package.disposition, "the shared verdict is not the first task's")
        XCTAssertNil(first.package.evidence, "nor is the evidence")
        XCTAssertEqual(first.blocker, "Рев'ю ще не підтвердило цю роботу — приймати не можна.")

        // The cards, reconciled with what the app reads of the run.
        let appState = FileManager.default.temporaryDirectory
            .appendingPathComponent("bulava-plan-accept-cards-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: appState, withIntermediateDirectories: true)
        setenv("BULAVA_STATE_DIR", appState.path, 1)
        addTeardownBlock { try? FileManager.default.removeItem(at: appState); unsetenv("BULAVA_STATE_DIR") }
        let store = BacklogStore()
        func card(_ title: String, dispatch: String, ago: TimeInterval) -> UUID {
            var t = BacklogTask(title: title, projectPath: run.project, type: .feature, priority: .p2, state: .executing)
            t.id = UUID(); t.dispatchedAt = Date().addingTimeInterval(-ago)
            t.boundDispatchID = dispatch; t.boundRunID = run.run_id
            return store.add(t).id
        }
        let firstCard = card("Тендери: документи і рішення", dispatch: run.plan_dispatch, ago: 7200)
        let secondCard = card("Нова задача: звіт для ради", dispatch: run.second_dispatch, ago: 3600)
        let client = SupervisorClient(paths: SupervisorPaths(stateDir: URL(fileURLWithPath: run.state_dir)))
        let snapshot = await client.snapshot()
        let instance = try XCTUnwrap(snapshot.instances.first { $0.runID == run.run_id })
        XCTAssertEqual(instance.doneResult, "passed")
        XCTAssertEqual(instance.doneDispatches, [run.second_dispatch], "the engine says whose verdict it is")
        store.reconcile(with: snapshot)
        XCTAssertEqual(store.tasks.first { $0.id == firstCard }?.state, .executing,
                       "the first task is not finished: its card stays where it was")
        XCTAssertNotEqual(store.tasks.first { $0.id == secondCard }?.state, .executing,
                          "the second task's card takes the verdict")
    }

    /// The second task got a follow-up before it was settled, so its verdict came under the
    /// follow-up's dispatch. A card bound to its first message is still that task's card: after
    /// the plan brought back has its own verdict and has committed on top, the card is judged by
    /// the second task's own record and accepted at the commit that record is about.
    @MainActor func testACardBoundToTheTasksFirstMessageKeepsItsAcceptAfterAFollowUp() async throws {
        let run = try build("followed")
        XCTAssertEqual(run.done, "needs-user", "the plan's task has its verdict: it waits for the director")
        XCTAssertNotEqual(run.head_sha, run.second_head)

        let shared = await decision(run)
        XCTAssertEqual(shared.package.disposition, "needs-user")

        let second = await decision(run, dispatch: run.second_dispatch)
        XCTAssertEqual(second.package.disposition, "passed", "judged by the task's own verdict, kept under its first message too")
        XCTAssertEqual(second.package.reviewedCommit, run.second_head)
        XCTAssertEqual(second.package.evidence?.headSHA, run.second_head)
        XCTAssertNil(second.blocker, "the second task can still be accepted")

        let client = SupervisorClient(paths: SupervisorPaths(stateDir: URL(fileURLWithPath: run.state_dir)))
        let result = await client.merge(projectPath: run.project, branch: second.package.branch,
                                        target: second.package.mergeTarget, commit: second.package.reviewedCommit)
        XCTAssertTrue(result.isSuccess, result.message)
        XCTAssertEqual(git(["merge-base", "--is-ancestor", run.second_head, "main"], in: run.project), 0)
        XCTAssertNotEqual(git(["merge-base", "--is-ancestor", run.head_sha, "main"], in: run.project), 0,
                          "the plan's later commit is not merged with it")
    }
}
