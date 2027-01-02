import AppKit
import CoreGraphics
import Foundation
import UserNotifications

/// Automations: deciding when one runs, giving the run a copy and a fresh conversation, reading
/// how it ended, and handing its work over.
///
/// A run is an ordinary chat underneath — the same engine start, the same review, the same
/// outcome, the same questions on the phone — whose folder is its own copy. Everything the app
/// already does for a conversation it does for a run; what is added here is the clock, the copy,
/// and the record of what each run did.
extension AppModel {

    // MARK: - The clock

    /// Called on every poll. Cheap unless something is due: the schedules are arithmetic, and each
    /// check that goes out to git, the network or Mail runs at most once at a time per automation.
    func automationsTick(now: Date = Date()) async {
        // First, so nothing below reads a run's conversation as an ordinary one.
        relinkCopyChats()
        // A finished run whose branch was merged outside Bulava is reconciled HERE, before any
        // schedule decision below. Otherwise, on a restart at a scheduled time, a due slot would be
        // recorded "skipped" against a run that is really merged, and the advanced watermark would
        // lose that occurrence for good — a later async reconcile cannot bring the slot back.
        await reconcileWaitingRuns()
        // Before anything is handed over, and for automations switched off too, so what they show
        // as gathered is true.
        for automation in automations.automations { reconcileWatchItems(automation.id) }
        for automation in automations.automations where automation.enabled {
            switch automation.trigger {
            case .manual:
                break
            case .schedule(let schedule):
                settleSchedule(automation, schedule, now: now)
            case .watch, .event:
                pollWatch(automation, now: now)
            }
        }
        advanceRuns(now: now)
        followHandedMerges(now: now)
        if lastCopySweep.map({ now.timeIntervalSince($0) > 600 }) ?? true {
            lastCopySweep = now
            // Reconciliation already ran at the top of the tick; the sweep also reconciles any run it
            // strands as it removes a copy (copyFate), so it needs no separate pass here.
            Task { await sweepCopies() }
        }
        syncFolderWatchers()
    }

    private func settleSchedule(_ automation: Automation, _ schedule: AutomationSchedule, now: Date) {
        let owed = AutomationClock.owed(schedule, evaluatedThrough: automation.evaluatedThrough ?? automation.createdAt,
                                        now: now)
        guard owed.through != automation.evaluatedThrough else { return }
        for time in owed.skipped {
            var run = AutomationRun(automationID: automation.id,
                                    occurrence: AutomationClock.occurrenceKey(time, schedule),
                                    reason: .scheduled(time), state: .skipped,
                                    briefRevision: automation.briefRevision, createdAt: time)
            run.note = String(localized: "The Mac was asleep or Bulava was closed at that time.")
            run.finishedAt = time
            run.seen = true
            automations.record(run)
        }
        // The night is recorded first and the watermark moved second. A crash in between replays
        // the same occurrence, which is refused as a duplicate — never a night that was neither
        // run nor written down.
        if let due = owed.due {
            let late = now.timeIntervalSince(due) > AutomationClock.lateAfter
            beginRun(automation, occurrence: AutomationClock.occurrenceKey(due, schedule),
                     reason: late ? .caughtUp(due) : .scheduled(due), items: [], now: now)
        }
        automations.advanceWatermark(automation.id, to: owed.through)
    }

    // MARK: - Making and changing them

    func createAutomation(_ automation: Automation) {
        automations.add(automation)
        navigate(to: .automation(automation.id))
    }

    /// Apply an edit. A new brief is a new version; a new trigger starts its watch from what is
    /// there now and its schedule from now, so an edit never runs the nights before it.
    @discardableResult
    func editAutomation(_ id: UUID, to edited: Automation) -> Bool {
        automations.update(id) { a in
            if a.brief != edited.brief { a.briefRevision += 1 }
            if a.trigger != edited.trigger {
                a.watch = edited.trigger.watchesSomething ? WatchState() : nil
                a.evaluatedThrough = Date()
            }
            a.name = edited.name
            a.brief = edited.brief
            a.trigger = edited.trigger
            a.projectID = edited.projectID
            a.productID = edited.productID
            a.baseBranch = edited.baseBranch
            a.confirmFirst = edited.confirmFirst
            a.workMode = edited.workMode
            a.carryFiles = edited.carryFiles
            a.pipelineID = edited.pipelineID
            a.readFolders = edited.readFolders
            a.allowedTools = edited.allowedTools
            a.writesReport = edited.writesReport
        }
    }

    /// On or off. Switched back on, it starts from now: the nights it was off were not missed.
    func setAutomationEnabled(_ id: UUID, _ on: Bool) {
        automations.update(id) { a in
            guard a.enabled != on else { return }
            a.enabled = on
            if on {
                a.pausedReason = nil
                a.evaluatedThrough = Date()
            }
        }
    }

    /// The automation goes. Its runs' conversations stay, as ordinary archived chats, so what it
    /// did can still be read and searched.
    func deleteAutomation(_ id: UUID) -> String? {
        let runs = automations.runs(for: id)
        // A finished run's conversation he went on with is working too, and a job's goes on in the
        // folder that is about to go.
        let talking = runs.contains { run in
            run.chatID.map { directPhase(for: $0).isActive || sendingChatIDs.contains($0)
                             || generatingChatReportIDs.contains($0) } ?? false
        }
        if talking || runs.contains(where: { !$0.state.isTerminal }) {
            return String(localized: "A run is still going. Stop it first.")
        }
        if runs.contains(where: { $0.state == .finished && $0.result == .changes && $0.handoff == .waiting }) {
            return String(localized: "A run's changes are still waiting. Merge or discard them first.")
        }
        for run in runs { if let chatID = run.chatID { conversations.releaseAutomationChat(chatID) } }
        let job = automations.automation(id: id)?.doesJob == true || runs.contains(where: \.isJob)
        automations.remove(id)
        // A job's folder is its own and has no other owner: it goes too, after what its runs wrote
        // for him is carried out, and the chats that recorded a report there are pointed at it.
        if job, let folder = JobFolders.existing(for: id) {
            let from = Slug.canonicalPath(folder.appendingPathComponent("artifacts").path) + "/"
            let path = folder.path
            Task { await client.forgetPlainFolder(projectPath: path) }
            if let kept = JobFolders.remove(for: id) { repointReports(from: from, to: kept.path + "/") }
        }
        if route == .automation(id) { navigate(to: .automations) }
        return nil
    }

    // MARK: - Starting a run

    /// Start the automation once, now, by his hand.
    func runAutomationNow(_ id: UUID, occurrence: String? = nil) {
        guard let automation = automations.automation(id: id) else { return }
        // Asked before anything is taken off the watch: a refused start keeps what was gathered.
        if let why = reasonNotToStart(automation, now: Date()) {
            toast = ToastMessage(text: why, kind: .info)
            return
        }
        // What a watch has gathered goes with a run he starts himself — that is what "now" means —
        // and leaves the watch only once that run is on the record. What an earlier run already
        // owns is not handed to this one.
        reconcileWatchItems(id)
        let items = Array((automations.automation(id: id)?.watch?.pending ?? []).prefix(AutomationBrief.batchLimit))
        if case .recorded = beginRun(automation, occurrence: occurrence ?? "manual:\(UUID().uuidString)", reason: .manual,
                                     items: items, now: Date(), byHand: true), !items.isEmpty {
            releasePending(items, from: id)
        }
    }

    /// Take items off a watch's gathered list once a run owns them. Matched by what they are owned
    /// under, so letting go of an item a run holds does not take its retry with it.
    func releasePending(_ items: [WatchItem], from automationID: UUID) {
        let taken = Set(items.map(Self.ownershipKey))
        automations.update(automationID) { a in
            a.watch?.pending.removeAll { taken.contains(Self.ownershipKey($0)) }
            if a.watch?.pending.isEmpty == true { a.watch?.pendingSince = nil }
        }
    }

    /// The earlier run that holds the next one back — on a question, unfinished, with changes
    /// waiting, or still working in a job's folder — or nil when nothing of its own does. The same
    /// conditions as the first three reasons of `reasonNotToStart`, so a skip can be said where he
    /// will act on it: in that run's chat.
    func runHoldingBack(_ automation: Automation) -> AutomationRun? {
        let mine = automations.runs(for: automation.id)
        if let r = mine.first(where: { !$0.state.isTerminal }) { return r }
        if let r = mine.first(where: { $0.state == .finished && $0.result == .changes && $0.handoff == .waiting }) {
            return r
        }
        if automation.doesJob {
            return mine.first(where: { r in r.chatID.map { directPhase(for: $0).isActive || sendingChatIDs.contains($0) } ?? false })
        }
        return nil
    }

    /// A scheduled run was skipped: said where he will see it. Skips used to be written only into
    /// the automation's history, folded away under "N skipped" — a question left unanswered on
    /// 5 Nov quietly cost the next day's run, and a folder disconnected in October cost eighteen.
    ///   • held back by an earlier run: a line in that run's chat, on the Mac and the phone, saying
    ///     what to do there for the next run to happen;
    ///   • every skip whose reason is new: a notification, once — not one per day for the same wall.
    func announceSkip(_ automation: Automation, why: String, at now: Date, previous: AutomationRun?) {
        let when = Fmt.stamp(now)
        if let holder = runHoldingBack(automation), let chat = holder.chatID {
            let text = String(format: String(localized: "Automation «%@» did not start on schedule (%@): %@ The next run happens once this one is settled."),
                              automation.name, when, why)
            conversations.postNotice(text, productID: automation.productID, chatID: chat)
        }
        if !(previous?.state == .skipped && previous?.note == why) {
            notify(title: String(format: String(localized: "Automation «%@» skipped a run"), automation.name), body: why)
        }
    }

    /// Why a run cannot start right now, or nil. Each reason is something he can act on or wait out.
    func reasonNotToStart(_ automation: Automation, now: Date) -> String? {
        let mine = automations.runs(for: automation.id)
        // A run still going holds the next one back. A run that ended on a question does not: the
        // question stays in its own chat, with the badge, for as long as he leaves it, and the
        // automation goes on. Holding every later run on it cost the bug reports four days and the
        // evening todo three in one week (3–10 Nov), each recorded as "has not finished".
        if mine.contains(where: { !$0.state.isTerminal }) {
            return String(localized: "The previous run has not finished yet.")
        }
        if mine.contains(where: { $0.state == .finished && $0.result == .changes && $0.handoff == .waiting }) {
            return String(localized: "The previous run's changes are still waiting for you — merge or discard them first, so the next run does not pile work on top of work nobody has looked at.")
        }
        // A job's runs all work in the automation's one folder. If an earlier run's conversation is
        // still working there — he carried it on after it ended — the next run waits, so two sessions
        // never write that one folder at the same time.
        if automation.doesJob,
           mine.contains(where: { r in r.chatID.map { directPhase(for: $0).isActive || sendingChatIDs.contains($0) } ?? false }) {
            return String(localized: "An earlier run of this automation is still working in its folder.")
        }
        guard let project = projects.project(id: automation.projectID),
              products.product(id: automation.productID)?.allProjectIDs.contains(project.id) == true else {
            return String(localized: "Its folder is no longer connected to the product.")
        }
        guard FileManager.default.fileExists(atPath: project.path) else {
            return String(format: String(localized: "The folder %@ is not there any more."), project.displayPath)
        }
        let week = capacity.claude.sevenDay
        if let week, week.usedPercent >= 97, let reset = week.resetsAt, reset > now,
           !capacity.claude.isStale(now: now) {
            return String(format: String(localized: "Claude's weekly limit is used up until %@."), Fmt.stamp(reset))
        }
        return nil
    }

    /// What became of an occurrence handed to `beginRun`.
    enum BeginOutcome: Equatable {
        /// A run is on the record and owns the items it was given.
        case recorded(UUID)
        /// Already on the record from an earlier ask: the items belong to that run.
        case duplicate
        /// Could not start now. Items stay where they were; a scheduled time is recorded as skipped.
        case refused
    }

    @discardableResult
    func beginRun(_ automation: Automation, occurrence: String, reason: AutomationRun.Reason,
                  items: [WatchItem], now: Date, byHand: Bool = false) -> BeginOutcome {
        guard !automations.hasRun(occurrence: occurrence, for: automation.id) else { return .duplicate }
        if let why = reasonNotToStart(automation, now: now) {
            if byHand { toast = ToastMessage(text: why, kind: .info); return .refused }
            // What a watch found stays gathered for the next chance instead of being lost to a skip.
            if !items.isEmpty { return .refused }
            let previous = automations.runs(for: automation.id).first
            var run = AutomationRun(automationID: automation.id, occurrence: occurrence, reason: reason,
                                    state: .skipped, briefRevision: automation.briefRevision, createdAt: now)
            run.note = why
            run.finishedAt = now
            run.seen = true
            automations.record(run)
            announceSkip(automation, why: why, at: now, previous: previous)
            return .refused
        }
        let state: AutomationRun.State
        if automation.confirmFirst && !byHand {
            state = .awaitingApproval
        } else if automation.trigger.schedule?.waitUntilAway == true && !byHand {
            state = .awaitingAway
        } else {
            state = .preparing
        }
        var run = AutomationRun(automationID: automation.id, occurrence: occurrence, reason: reason,
                                state: state, briefRevision: automation.briefRevision, items: items,
                                createdAt: now)
        run.brief = automation.brief
        run.projectID = automation.projectID
        run.baseBranch = automation.baseBranch ?? ""
        run.checkOnly = automation.checksOnly ? true : nil
        run.job = automation.doesJob ? true : nil
        run.writesReport = automation.reportsAfterRun
        guard automations.record(run) else { return .duplicate }
        switch state {
        case .awaitingApproval:
            notify(title: automation.name, body: String(localized: "Wants to run. Open Bulava to start it or skip it."))
        case .preparing:
            Task { await prepareAndStart(run.id) }
        default:
            break
        }
        return .recorded(run.id)
    }

    func approveRun(_ runID: UUID) {
        guard let run = automations.run(id: runID), run.state == .awaitingApproval else { return }
        automations.updateRun(runID) { $0.state = .preparing; $0.seen = true }
        Task { await prepareAndStart(runID) }
    }

    func skipRun(_ runID: UUID) {
        guard let run = automations.run(id: runID),
              run.state == .awaitingApproval || run.state == .awaitingAway else { return }
        automations.updateRun(runID) {
            $0.state = .skipped
            $0.note = String(localized: "You skipped this run.")
            $0.finishedAt = Date()
            $0.seen = true
        }
    }

    /// Give the run its copy and its conversation, then send it the brief.
    ///
    /// Every step that can fail stops the run with the reason, in words: no copy means no run — it
    /// never falls back to his folder. The copy's and the chat's ids are written down before either
    /// exists, so a run interrupted half way is resumed, not started a second time; and after every
    /// wait the run is asked again whether it is still wanted — he may have stopped it meanwhile.
    func prepareAndStart(_ runID: UUID) async {
        guard !automationPreparing.contains(runID) else { return }
        automationPreparing.insert(runID)
        defer { automationPreparing.remove(runID) }

        guard let run = automations.run(id: runID), run.state == .preparing,
              let automation = automations.automation(id: run.automationID) else { return }
        guard let product = products.product(id: automation.productID),
              let project = projects.project(id: run.projectID ?? automation.projectID),
              product.allProjectIDs.contains(project.id) else {
            failRun(runID, String(localized: "Its folder is no longer connected to the product."))
            return
        }
        let baseBranch: String? = run.baseBranch.map { $0.isEmpty ? nil : $0 } ?? automation.baseBranch
        let brief = run.brief ?? automation.brief
        if run.isJob {
            await startJob(run, automation: automation, product: product, brief: brief)
            return
        }

        let chatID = run.chatID ?? UUID()
        var copyID = run.workspaceID ?? UUID()
        if run.chatID == nil || run.workspaceID == nil {
            automations.updateRun(runID) { $0.chatID = chatID; $0.workspaceID = copyID }
        }

        var copy: WorkCopy
        if let existing = automations.copy(id: copyID), existing.state == .active,
           await WorkCopies.isOurs(existing) {
            copy = existing
        } else {
            guard let sourceRoot = await WorkCopies.topLevel(of: project.path) else {
                failRun(runID, Self.copyProblem(.notARepository))
                return
            }
            if let half = automations.copy(id: copyID), half.state != .removed {
                // Made half way before a quit: not trusted, taken away, and made again under a new
                // name so nothing of the first attempt is mistaken for the second. Its record may
                // predate its branch, so the folder's own marker says whether it is ours. The
                // automation's own folder, still parked because the quit came first, is simply free.
                let stillParked = await WorkCopies.isParked(half.checkoutRoot, automationID: automation.id,
                                                            sourceRoot: sourceRoot)
                if stillParked {
                    automations.updateCopy(copyID) { $0.state = .removed; $0.removedAt = Date() }
                } else if await WorkCopies.takeAwayHalfMade(half) {
                    automations.updateCopy(copyID) { $0.state = .removed; $0.removedAt = Date() }
                }
                copyID = UUID()
                automations.updateRun(runID) { $0.workspaceID = copyID }
            }
            let home = await freeHome(of: automation, sourceRoot: sourceRoot)
            let branch = "bulava/\(WorkCopies.branchSlug(automation.name))/\(Self.branchStamp(Date()))"
            let carry = automation.carryFiles ?? []
            func record(at folder: String) {
                // On the record before git is asked for anything, so a sweep can never meet this
                // copy as a stranger.
                automations.addCopy(WorkCopy(id: copyID, path: folder, checkoutRoot: folder,
                                             sourcePath: project.path, sourceRoot: sourceRoot,
                                             projectID: project.id, branch: "", baseRef: "", baseSHA: "",
                                             owner: .run(runID), state: .preparing))
            }
            var made: Result<WorkCopy, WorkCopies.Failure>
            if let home {
                record(at: home)
                made = FileManager.default.fileExists(atPath: home)
                    ? await WorkCopies.adoptHome(home, automationID: automation.id, sourcePath: project.path,
                                                 projectID: project.id, baseRef: baseBranch, branch: branch,
                                                 owner: .run(runID), id: copyID, carry: carry)
                    : await WorkCopies.make(sourcePath: project.path, projectID: project.id, baseRef: baseBranch,
                                            branch: branch, owner: .run(runID), id: copyID, at: home, carry: carry)
                // The folder could not be taken up — something there that is not provably its
                // parked folder, or git stopped half way. It is left as it is, and this run gets a
                // folder of its own, as every run did before.
                if case .failure(let f) = made, Self.homeCanFallBack(f) {
                    let own = WorkCopies.plannedCheckoutRoot(sourceRoot: sourceRoot, id: copyID)
                    record(at: own)
                    made = await WorkCopies.make(sourcePath: project.path, projectID: project.id, baseRef: baseBranch,
                                                 branch: branch, owner: .run(runID), id: copyID, carry: carry)
                }
            } else {
                record(at: WorkCopies.plannedCheckoutRoot(sourceRoot: sourceRoot, id: copyID))
                made = await WorkCopies.make(sourcePath: project.path, projectID: project.id, baseRef: baseBranch,
                                             branch: branch, owner: .run(runID), id: copyID, carry: carry)
            }
            switch made {
            case .success(let ready):
                copy = ready
                automations.addCopy(ready)
            case .failure(let f):
                automations.updateCopy(copyID) { $0.state = .removed; $0.removedAt = Date() }
                failRun(runID, Self.copyProblem(f))
                return
            }
        }
        guard automations.run(id: runID)?.state == .preparing else {
            _ = await removeCopy(copy.id, force: false, branch: .delete)
            return
        }
        await readyForUnattendedWork(copy)
        guard automations.run(id: runID)?.state == .preparing else {
            _ = await removeCopy(copy.id, force: false, branch: .delete)
            return
        }

        let chat = conversations.newAutomationChat(id: chatID, for: product.id, runID: runID,
                                                   copyID: copy.id, title: runChatTitle(automation))
        send(run, brief: brief, automation: automation, product: product, chat: chat)
    }

    /// A job's run: its automation's plain folder, then the conversation. No copy and no git — the
    /// folder is the automation's own and is kept, and nothing in it is reset or handed over. His
    /// folders are given to the run to read (`jobReadFolders(_:)`).
    private func startJob(_ run: AutomationRun, automation: Automation, product: Product, brief: String) async {
        let runID = run.id
        let chatID = run.chatID ?? UUID()
        if run.chatID == nil { automations.updateRun(runID) { $0.chatID = chatID } }
        guard let folder = JobFolders.prepare(for: automation.id, name: automation.name) else {
            failRun(runID, String(format: String(localized: "Could not make the automation's own folder in %@."),
                                  JobFolders.root.path))
            return
        }
        await readyForUnattendedJob(folder.path)
        guard automations.run(id: runID)?.state == .preparing else { return }
        await letGoOfEarlierQuestions(automation, for: runID)
        guard automations.run(id: runID)?.state == .preparing else { return }
        let chat = conversations.newAutomationChat(id: chatID, for: product.id, runID: runID,
                                                   copyID: nil, title: runChatTitle(automation))
        send(run, brief: brief, automation: automation, product: product, chat: chat)
    }

    private func runChatTitle(_ automation: Automation) -> String {
        "\(automation.name) · \(Fmt.dayLabel(Date()))"
    }

    /// The brief goes into the run's conversation. Not as his work in the product: a run that starts
    /// at night is not what he last worked on, and must not move the product up his list.
    private func send(_ run: AutomationRun, brief: String, automation: Automation, product: Product, chat: Chat) {
        if let pipeline = automation.pipelineID, !pipeline.isEmpty {
            conversations.setPipeline(pipeline, for: chat.id)
        }
        automations.updateRun(run.id) {
            $0.state = .running
            $0.startedAt = Date()
        }
        let message = AutomationBrief.message(brief: brief, reason: run.reason, items: run.items)
        if let send = sendAutomationBrief {
            send(message, product.id, chat.id, run.entryID)
        } else {
            sendDirectMessage(message, productID: product.id, chatID: chat.id, entryID: run.entryID,
                              countsAsWork: false)
        }
    }

    /// A job's folder is new to Claude like any copy: trusted now, so a run at night is not stopped
    /// by the question.
    func readyForUnattendedJob(_ folder: String) async {
        if let override = readyJobOverride { await override(folder); return }
        ClaudeFolderTrust.grant(forProjectPath: folder)
    }

    /// The automation's own folder, when this run may have it: no other record holds it. One that
    /// still does — a finished run the sweep has not got to — is settled now, the way the sweep
    /// would; if it cannot be, nil, and the run is given a folder of its own instead.
    private func freeHome(of automation: Automation, sourceRoot: String) async -> String? {
        let home = WorkCopies.homeRoot(sourceRoot: sourceRoot, automationID: automation.id)
        func holders() -> [WorkCopy] {
            automations.copies.filter {
                $0.state != .removed && Slug.canonicalPath($0.checkoutRoot) == Slug.canonicalPath(home)
            }
        }
        for holder in holders() where !copyOperations.contains(holder.id) {
            if let fate = await copyFate(holder) {
                _ = await removeCopy(holder.id, force: fate.force, branch: fate.branch)
            }
        }
        guard holders().isEmpty else { return nil }
        // Its folders from before it was pointed at another repository. One under another name is
        // simply not this one; one under the same name — another repository called the same — has
        // the path but not the repository, and would refuse this run every time. Both are given
        // up here, by the run itself, so nothing else can be taking them up at the same moment.
        let mine = "-auto-" + String(automation.id.uuidString.prefix(8)).lowercased()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: WorkCopies.root.path)) ?? []
        for name in names where name.hasSuffix(mine) {
            let folder = WorkCopies.root.appendingPathComponent(name).path
            guard await WorkCopies.parkedOwner(of: folder) == automation.id,
                  let theirs = await WorkCopies.repositoryRoot(ofCheckout: folder) else { continue }
            let current = Slug.canonicalPath(folder) == Slug.canonicalPath(home)
                && theirs == Slug.canonicalPath(sourceRoot)
            if !current {
                await WorkCopies.removeHome(folder, automationID: automation.id, sourceRoot: theirs)
            }
        }
        return home
    }

    /// Whether a run that could not take up its automation's folder may still run in a new one.
    /// Not when a new one would fail the same way: no repository, no start branch, no disk.
    nonisolated static func homeCanFallBack(_ failure: WorkCopies.Failure) -> Bool {
        switch failure {
        case .notOurs, .createFailed, .gitFailed: true
        default: false
        }
    }

    /// The automation whose own folder this copy is, when it is one.
    func homeAutomation(of copy: WorkCopy) -> UUID? {
        guard case .run(let runID) = copy.owner, let run = automations.run(id: runID) else { return nil }
        let home = WorkCopies.homeRoot(sourceRoot: copy.sourceRoot, automationID: run.automationID)
        return Slug.canonicalPath(home) == Slug.canonicalPath(copy.checkoutRoot) ? run.automationID : nil
    }

    /// What a copy needs before anyone can work in it with nobody watching: Claude has to trust
    /// the folder, and his MCP answers for the original have to hold for the copy. Both are keyed by
    /// exact path, so a new copy starts with neither.
    func readyForUnattendedWork(_ copy: WorkCopy) async {
        if let override = readyCopyOverride { await override(copy); return }
        ClaudeFolderTrust.grant(forProjectPath: copy.path)
        _ = await client.carryMcpDecisions(from: copy.sourcePath, to: copy.path)
    }

    nonisolated static func branchStamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmm"
        return f.string(from: date)
    }

    nonisolated static func copyProblem(_ failure: WorkCopies.Failure) -> String {
        switch failure {
        case .notARepository:
            return String(localized: "The folder is not a git repository, so there is nothing to make a separate copy of.")
        case .noBase(let name):
            return name.isEmpty
                ? String(localized: "Could not tell which branch to start from.")
                : String(format: String(localized: "There is no branch “%@” to start from."), name)
        case .lowDisk(let gb):
            return Fmt.count("Only %lld GB left on the disk — not enough for a separate copy and a build.", gb)
        case .createFailed(let detail):
            return String(format: String(localized: "git could not make the copy: %@"), detail)
        case .notOurs:
            return String(localized: "The copy's folder is not the one Bulava made, so it was left alone.")
        case .conflict(let files):
            return files.isEmpty
                ? String(localized: "The changes conflict with the branch. They are still in the copy — open it to resolve them.")
                : String(format: String(localized: "The changes conflict with the branch in %@. They are still in the copy — open it to resolve them."),
                         files.prefix(5).joined(separator: ", "))
        case .targetDirty(let branch):
            return String(format: String(localized: "Your folder has uncommitted changes on %@. Commit or put them aside, then merge again."), branch)
        case .targetElsewhere(let path):
            return String(format: String(localized: "The branch is open in another checkout (%@), so it was not moved under it."), path)
        case .targetMoved:
            return String(localized: "The branch moved while merging. Nothing was changed — merge again.")
        case .nothingToMerge:
            return String(localized: "There is nothing in the copy to merge.")
        case .gitFailed(let detail):
            return detail
        }
    }

    // MARK: - Following a run

    private func advanceRuns(now: Date) {
        for run in automations.runs where !run.state.isTerminal || run.result == .needsYou
            || (run.result == .changes && run.handoff == .waiting) {
            switch run.state {
            case .awaitingAway:
                followAway(run, now: now)
            case .preparing:
                // A preparation that is not happening any more was interrupted by a quit or a crash.
                if !automationPreparing.contains(run.id), now.timeIntervalSince(run.createdAt) > 300 {
                    Task { await prepareAndStart(run.id) }
                }
            case .running, .finished:
                followConversation(run, now: now)
            default:
                break
            }
        }
    }

    private func followAway(_ run: AutomationRun, now: Date) {
        let away = Self.secondsSinceInput() >= Double(AutomationSchedule.awayMinutes * 60)
        let due: Date? = {
            if case .scheduled(let at) = run.reason { return at }
            if case .caughtUp(let at) = run.reason { return at }
            return nil
        }()
        let overdue = due.map { now.timeIntervalSince($0) > Double(AutomationSchedule.awayWindowHours * 3600) } ?? true
        guard away || overdue else { return }
        automations.updateRun(run.id) { $0.state = .preparing }
        Task { await prepareAndStart(run.id) }
    }

    nonisolated static func secondsSinceInput() -> Double {
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    /// Read the run's conversation and decide whether it has ended, and how.
    private func followConversation(_ run: AutomationRun, now: Date) {
        guard let chatID = run.chatID, let chat = conversations.chat(id: chatID) else {
            if run.state == .running { failRun(run.id, String(localized: "Its conversation is gone.")) }
            return
        }
        let phase = directPhase(for: chatID)
        if run.state == .finished {
            // Its own report being written is not more work: the run stays what it ended as.
            if generatingChatReportIDs.contains(chatID) { return }
            // He answered the question it stopped on, or asked for more on top of its changes, and
            // it is working again: what it hands over is decided when it stops this time.
            if phase.isActive || sendingChatIDs.contains(chatID) {
                automations.updateRun(run.id) {
                    $0.state = .running; $0.result = nil; $0.finishedAt = nil; $0.handoff = nil
                }
                if let copyID = run.workspaceID { automations.updateCopy(copyID) { $0.state = .active } }
            }
            return
        }
        if phase.isActive || sendingChatIDs.contains(chatID) { return }

        let binding = chat.session
        let instance = binding.flatMap { matchingInstance(for: $0) }
        // A job that declared it failed, or stopped twice without saying how it ended, has nothing
        // to answer: it is a failure, red and counted, and a question it never asked must not hold
        // the next evening's run back.
        let failedJob = run.isJob && instance?.pendingQuestion == nil && instance?.doneResult == "needs-user"
            && (instance?.outcome == nil || instance?.outcome == .failed)
        if let instance, !failedJob, instance.pendingQuestion != nil || instance.doneResult == "needs-user"
            || instance.outcome == .blocked || instance.outcome == .needsInput {
            settle(run, result: .needsYou, summary: instance.outcomeSummary, now: now)
            return
        }
        // Given up on by the engine: frozen on its turn and not brought back by restarts, or silent
        // past the engine's stall window, with no verdict and nothing asked. Nothing will end such a
        // run by itself, and one that read "running" for ever would hold every later run back. A
        // frozen worker can still read as busy — its status is the last thing it wrote — so the
        // engine giving up on it counts whatever that status says.
        if let instance, Self.engineGaveUp(stalled: instance.stalled, frozenGaveUp: instance.frozenRecovery == .gaveUp,
                                           done: instance.doneResult, question: instance.pendingQuestion != nil,
                                           outcome: instance.outcome, turnRunning: instance.turnRunning) {
            failRun(run.id, String(localized: "It stopped responding, and the engine gave up on it."))
            return
        }
        let ended = instance.map { $0.doneResult != nil || ($0.outcome != nil && !$0.turnRunning) } ?? false
            || binding?.outcomeAt != nil
        if ended {
            let outcome = instance?.outcome
            let done = instance?.doneResult
            let lastAsked = conversations.entries(inChat: chatID).last(where: { $0.kind == .user })?.id
            Task {
                await self.conclude(run.id, chatID: chatID, lastAsked: lastAsked, outcome: outcome,
                                    done: done, summary: instance?.outcomeSummary)
            }
            return
        }
        // Nothing running and nothing said: the start was refused, or the message never landed.
        if let problem = chatErrors[chatID] {
            failRun(run.id, problem)
            return
        }
        if instance == nil, let started = run.startedAt, now.timeIntervalSince(started) > 900,
           !(binding.map { matchingInstance(for: $0) != nil } ?? false) {
            failRun(run.id, String(localized: "The run stopped without saying how it ended."))
        }
    }

    private func conclude(_ runID: UUID, chatID: UUID, lastAsked: UUID?, outcome: WorkerOutcome?,
                          done: String?, summary: String?) async {
        guard let run = automations.run(id: runID), run.state == .running else { return }
        let copy = run.workspaceID.flatMap { automations.copy(id: $0) }
        // A run that moved its copy off its branch (a brief that detaches HEAD to look at another
        // commit) is brought back to it when nothing would be lost — otherwise its copy read as
        // "not ours" for ever and the run never ended. What is out there is said, never dropped.
        var offBranch: WorkCopies.OffBranch = .onBranch
        if let copy { offBranch = await WorkCopies.returnToBranch(copy) }
        let status = await copy.asyncMap { await WorkCopies.status(of: $0) }
        // Read before the wait; true after it only if nobody has asked anything since and nothing
        // started — a follow-up sent meanwhile is a new turn this outcome says nothing about.
        guard automations.run(id: runID)?.state == .running,
              conversations.entries(inChat: chatID).last(where: { $0.kind == .user })?.id == lastAsked,
              !directPhase(for: chatID).isActive, !sendingChatIDs.contains(chatID) else { return }
        if case .strays(let head, let commits, let uncommitted) = offBranch, let copy {
            // Work, or what may be work, sits where the branch does not reach. It is not handed
            // over, not thrown away, and not left to hold the automation: he is asked.
            // Said first, wherever the run is read — its line in the list shows the first line of
            // the summary — and in its chat; what the worker said follows it, kept.
            let explanation = Self.offBranchNote(head: head, commits: commits, uncommitted: uncommitted.count,
                                                 branch: copy.branch, path: copy.checkoutRoot)
            automations.updateRun(runID) { $0.note = explanation }
            settle(run, result: .needsYou, summary: Self.leading(explanation, before: summary), now: Date())
            if let productID = conversations.chat(id: chatID)?.productID {
                conversations.postNotice(explanation, productID: productID, chatID: chatID)
            }
            return
        }
        guard status?.inspected != false else { return }
        if case .returned(let head) = offBranch {
            automations.updateRun(runID) {
                $0.note = String(format: String(localized: "It ended on another commit than its branch (%@), with nothing of its own there; the copy was put back on its branch and read from it."),
                                 String(head.prefix(7)))
            }
        }
        if run.isJob {
            let result = Self.jobResult(outcome: outcome)
            if result == .failed, outcome == nil {
                automations.updateRun(runID) {
                    $0.note = String(localized: "It stopped without saying how it ended.")
                }
            }
            settle(run, result: result, summary: summary, now: Date())
            return
        }
        // A check hands nothing over: what it changed goes with its folder's reset, and is said.
        let checkOnly = automations.run(id: runID)?.checkOnly == true
        let hasWork = !checkOnly && (status?.hasWork ?? false)
        if checkOnly, status?.hasWork == true {
            automations.updateRun(runID) {
                $0.note = String(localized: "It changed files although it was only to check. The changes were thrown away; nothing reached your folder.")
            }
        }
        let result = Self.runResult(outcome: outcome, done: done, copyHasWork: status?.hasWork ?? false,
                                    checkOnly: checkOnly)
        // A reply to a remark made after the work says nothing about the work: «noted, changed
        // nothing» must not stand as the summary of a copy that holds the run's changes.
        let kept = Self.runSummary(turn: summary, turnOutcome: outcome, copyHasWork: hasWork,
                                   earlier: automations.run(id: runID)?.summary)
        settle(run, result: result, summary: kept, now: Date())
    }

    /// `first`, then what was there before it, a blank line between.
    nonisolated static func leading(_ first: String, before rest: String?) -> String {
        guard let rest, !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return first }
        return first + "\n\n" + rest
    }

    /// What a run that left its branch with something out there is settled with: where HEAD is,
    /// what the branch does not hold, and where to look.
    nonisolated static func offBranchNote(head: String, commits: Int, uncommitted: Int,
                                          branch: String, path: String) -> String {
        String(format: String(localized: "It left its branch %@: HEAD is at %@, with %lld commits the branch does not have and %lld files not committed. Nothing was handed over or thrown away — look at the copy in %@."),
               branch, String(head.prefix(7)), commits, uncommitted, path)
    }

    /// How a run ended, from what its worker declared and what its copy holds. A check never ends
    /// with changes to hand over, whatever it left in the folder.
    nonisolated static func runResult(outcome: WorkerOutcome?, done: String?, copyHasWork: Bool,
                                      checkOnly: Bool) -> AutomationRun.Result {
        let hasWork = copyHasWork && !checkOnly
        if outcome == .failed && !hasWork { return .failed }
        if hasWork { return .changes }
        if outcome == .succeededResearch { return .report }
        // It said there was nothing to do, and its copy agrees. The gate writes `debt` for this —
        // it cannot prove "nothing to do" from a diff — but the copy is the proof here, and calling
        // it unreviewed asked him for a report and a look at a run that did nothing.
        if outcome == .succeededNoChange { return .noChange }
        if done == "debt" { return .unverified }
        return .noChange
    }

    /// Whether the engine has given up on a run that will not end by itself: frozen and not brought
    /// back by restarts — whatever status it last wrote — or parked silent with no turn going; and
    /// in either case with no verdict, no declared outcome and no question waiting.
    nonisolated static func engineGaveUp(stalled: Bool, frozenGaveUp: Bool, done: String?, question: Bool,
                                         outcome: WorkerOutcome?, turnRunning: Bool) -> Bool {
        guard done == nil, !question, outcome == nil else { return false }
        return frozenGaveUp || (stalled && !turnRunning)
    }

    /// How a job's run ended (`AutomationWorkMode.job`): what it declared, since there is no copy to
    /// read and nothing for a reviewer to check. Saying nothing is a failure — a job that quietly
    /// broke must not read as a quiet evening.
    nonisolated static func jobResult(outcome: WorkerOutcome?) -> AutomationRun.Result {
        switch outcome {
        case .succeededChanges?: return .done
        case .succeededNoChange?: return .noChange
        case .succeededResearch?: return .report
        case .blocked?, .needsInput?: return .needsYou
        case .failed?, nil: return .failed
        }
    }

    nonisolated static func runSummary(turn: String?, turnOutcome: WorkerOutcome?, copyHasWork: Bool,
                                       earlier: String?) -> String? {
        guard turnOutcome == .succeededNoChange, copyHasWork,
              let earlier, !earlier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return turn }
        return earlier
    }

    func settle(_ run: AutomationRun, result: AutomationRun.Result, summary: String?, now: Date) {
        guard let fresh = automations.run(id: run.id), fresh.state == .running else { return }
        automations.updateRun(run.id) {
            $0.state = .finished
            $0.result = result
            $0.finishedAt = now
            $0.summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            if result == .changes { $0.handoff = .waiting }
            if result == .failed, $0.items.contains(where: { !$0.retried }) { $0.retryOwed = true }
            $0.seen = false
        }
        if let copyID = run.workspaceID {
            automations.updateCopy(copyID) { $0.state = result == .changes ? .waiting : $0.state }
        }
        // Save the branch tip while the worktree is still on disk, so a merge done later outside
        // Bulava — which takes the worktree with it — can still be proven from the source repo. See
        // reconcileHandoff.
        if result == .changes, let copyID = run.workspaceID, let copy = automations.copy(id: copyID) {
            Task { await saveSettledTip(run.id, copy: copy) }
        }
        // A question is not an ending: what the run was handed is settled when it really ends.
        if result != .needsYou { settleWatchItems(run, succeeded: result != .failed) }
        if result == .failed { pauseAfterRepeatedFailures(run.automationID) }
        // A run that got through says the earlier failures of the same automation are history:
        // they no longer wait for him.
        if result != .failed && result != .needsYou {
            for older in automations.runs(for: run.automationID)
            where older.id != run.id && older.isRealFailure && !older.seen && older.createdAt < run.createdAt {
                automations.updateRun(older.id) { $0.seen = true }
            }
        }

        // A run that did something ends with a written report, asked for in the same conversation
        // the way the chat's "Make a report" does it. Before this a run that was never told to
        // write one left a folder of screenshots, and "Open report" opened that folder. Asked
        // before the sweep below, which keeps the copy while its report is being written.
        //
        // Unless its automation said not to: a job's run says in a line what it did, and a report
        // nobody asked for is one more thing waiting to be read.
        let reports = fresh.writesReport ?? true
        if reports, Self.wantsWrittenReport(result), let chatID = run.chatID, fresh.reportAsked != true {
            automations.updateRun(run.id) { $0.reportAsked = true }
            generateChatReport(chatID: chatID, opensWhenDone: false)
        }

        let name = automations.automation(id: run.automationID)?.name ?? String(localized: "Automation")
        if let body = Self.notice(for: result, writesReport: reports) { notify(title: name, body: body) }
        // A job's run is over once it has settled, unless it waits for his answer: its session is
        // let go, so the next run finds the folder free and nothing is left running all day.
        if fresh.isJob, result != .needsYou { Task { await releaseJobSession(run) } }
        // Nothing to hand over: the copy has done its job.
        if result != .changes && result != .needsYou { Task { await sweepCopies() } }
    }

    /// What he is told when a run settles, or nil for a run that needs nothing from him. A failure,
    /// a question and changes waiting always reach him; a run that went well does only when it
    /// ends with a report he asked for.
    nonisolated static func notice(for result: AutomationRun.Result, writesReport: Bool) -> String? {
        switch result {
        case .changes: return String(localized: "Finished with changes. They wait in their copy for you.")
        case .needsYou: return String(localized: "Needs your answer.")
        case .failed: return String(localized: "The run failed.")
        case .report, .done: return writesReport ? String(localized: "Finished with a report.") : nil
        case .unverified: return writesReport ? String(localized: "Finished, but the review could not be completed.") : nil
        case .noChange: return nil
        }
    }

    /// A job's runs share one folder, and an earlier run that ended on a question kept its session
    /// there, waiting on him — a session another run may not take, so the next run's brief was
    /// refused at the door and the question held the automation after all. Before the next run
    /// starts, such a session is let go. The question stays in its chat and in the "waiting for
    /// you" count; his answer later resumes the same Claude conversation there, once the newer run
    /// has finished (`jobFolderBusyForAnswer`). A chat he is writing in right now is left alone.
    func letGoOfEarlierQuestions(_ automation: Automation, for runID: UUID) async {
        for earlier in automations.runs(for: automation.id)
        where earlier.id != runID && earlier.isJob && earlier.state == .finished && earlier.result == .needsYou {
            guard let chatID = earlier.chatID,
                  !directPhase(for: chatID).isActive, !sendingChatIDs.contains(chatID) else { continue }
            guard await releaseJobSession(earlier),
                  let productID = conversations.chat(id: chatID)?.productID else { continue }
            conversations.postNotice(
                String(format: String(localized: "A newer run of «%@» needed the folder, so this run's session was let go. Your question here still waits: answer it once that run has finished, and the conversation goes on where it stopped."),
                       automation.name),
                productID: productID, chatID: chatID)
        }
    }

    /// Stop what is left of a job's run in its folder — the conversation stays, and he can still
    /// write into it; the next message starts it again there.
    /// True when a session of this run was there and is gone now.
    @discardableResult
    func releaseJobSession(_ run: AutomationRun) async -> Bool {
        guard let chatID = run.chatID, let path = conversations.chat(id: chatID)?.session?.projectPath else { return false }
        let live = await client.readInstances()
        guard let instance = live.first(where: { Slug.canonicalPath($0.projectPath) == Slug.canonicalPath(path) }),
              instance.runID == conversations.chat(id: chatID)?.session?.activeRunID,
              !directPhase(for: chatID).isActive, !sendingChatIDs.contains(chatID),
              !generatingChatReportIDs.contains(chatID) else { return false }
        return await releaseProject(path: path, session: instance.session) == nil
    }

    func failRun(_ runID: UUID, _ why: String) {
        guard let run = automations.run(id: runID), !run.state.isTerminal || run.state == .finished else { return }
        automations.updateRun(runID) {
            $0.state = .failed
            $0.note = why
            $0.finishedAt = Date()
            $0.seen = false
            if $0.items.contains(where: { !$0.retried }) { $0.retryOwed = true }
        }
        settleWatchItems(run, succeeded: false)
        if let name = automations.automation(id: run.automationID)?.name {
            notify(title: name, body: why)
        }
        pauseAfterRepeatedFailures(run.automationID)
        if run.isJob { Task { await releaseJobSession(run) } }
        Task { await sweepCopies() }
    }

    /// Two failures in a row switch it off, with the reason on it. A watch that fails every fifteen
    /// minutes would otherwise spend the night — and the week's limit — failing.
    private func pauseAfterRepeatedFailures(_ automationID: UUID) {
        // Runs that ran: a skip, or a run he stopped himself, says nothing about whether it works.
        let recent = automations.runs(for: automationID)
            .filter { $0.state != .skipped && !$0.stoppedByHand && $0.state.isTerminal }
            .prefix(2)
        guard recent.count == 2, recent.allSatisfy(\.isRealFailure) else { return }
        automations.update(automationID) {
            $0.enabled = false
            $0.pausedReason = String(localized: "Switched off after two failed runs in a row. Look at the last one, then switch it back on.")
        }
    }

    /// What a watch handed to a run is remembered once the run got through it, and handed back
    /// once when it did not.
    private func settleWatchItems(_ run: AutomationRun, succeeded: Bool) {
        guard !run.items.isEmpty else { return }
        // A run concluded a second time — its ending was not on disk yet when the app quit — hands
        // nothing back twice, and nothing a retry run already has.
        let owned = ownedKeys(run.automationID)
        automations.update(run.automationID) { a in
            guard a.watch != nil else { return }
            if succeeded {
                a.watch?.remember(run.items.map(\.id))
            } else {
                let waiting = Set((a.watch?.pending ?? []).map(Self.ownershipKey))
                let again = run.items.filter { !$0.retried }.map { item -> WatchItem in
                    var i = item; i.retried = true; return i
                }.filter { !waiting.contains(Self.ownershipKey($0)) && !owned.contains(Self.ownershipKey($0)) }
                a.watch?.pending.append(contentsOf: again)
                if !again.isEmpty, a.watch?.pendingSince == nil { a.watch?.pendingSince = Date() }
                a.watch?.remember(run.items.filter(\.retried).map(\.id))
            }
        }
    }

    func stopRun(_ runID: UUID) {
        guard let run = automations.run(id: runID) else { return }
        if let chatID = run.chatID, directPhase(for: chatID).isActive {
            stopDirectChat(chatID)
        }
        if !run.state.isTerminal || (run.state == .finished && run.result == .needsYou) {
            automations.updateRun(runID) {
                $0.state = .failed
                $0.stoppedByHand = true
                $0.note = String(localized: "You stopped this run.")
                $0.finishedAt = Date()
                $0.seen = true
            }
            // He stopped it on purpose: what it was handed is not tried again behind his back.
            if !run.items.isEmpty {
                automations.update(run.automationID) { $0.watch?.remember(run.items.map(\.id)) }
            }
            Task { await sweepCopies() }
        }
    }

    func markRunSeen(_ runID: UUID) {
        automations.updateRun(runID) { $0.seen = true }
    }

    /// The run's own conversation, in the product's conversation view — where its question is
    /// answered, its work followed, and its result read.
    func openRunChat(_ run: AutomationRun) {
        guard let chatID = run.chatID, let chat = conversations.chat(id: chatID) else { return }
        markRunSeen(run.id)
        // Opening a run whose changes wait is a good moment to notice a merge done outside Bulava.
        if run.result == .changes, run.handoff == .waiting { Task { await reconcileHandoff(run.id) } }
        if chat.archived {
            conversations.viewArchived(chatID, for: chat.productID)
        } else {
            conversations.open(chatID, for: chat.productID)
        }
        navigate(to: .product(chat.productID))
    }

    // MARK: - Handing the work over

    /// Merge a run's changes into the branch it started from. Returns why not, in words.
    func mergeRun(_ runID: UUID) async -> String? {
        guard let run = automations.run(id: runID), let copyID = run.workspaceID,
              let copy = automations.copy(id: copyID), copy.isLive else {
            return String(localized: "This run has no copy to merge.")
        }
        if let busy = runIsWorking(run) { return busy }
        return await mergeCopy(copy, message: mergeMessage(for: run)) { [weak self] in
            self?.automations.updateRun(runID) {
                $0.handoff = .merged
                $0.mergedInto = copy.baseRef
                $0.seen = true
            }
        }
    }

    func mergeMessage(for run: AutomationRun) -> String {
        let name = automations.automation(id: run.automationID)?.name ?? "Bulava"
        let line = run.summary?.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.isEmpty ? name : "\(name): \(line.prefix(120))"
    }

    func mergeCopy(_ copy: WorkCopy, message: String, onMerged: @escaping () -> Void) async -> String? {
        let merged: String? = await withCopy(copy.id, busy: String(localized: "Something else is being done with this copy right now.")) {
            if let problem = await releaseCopySession(copy) { return problem }
            switch await WorkCopies.merge(copy, message: message) {
            case .success(let sha):
                automations.updateCopy(copy.id) { $0.state = .merged; $0.mergedSHA = sha }
                onMerged()
                return nil
            case .failure(.nothingToMerge):
                automations.updateCopy(copy.id) { $0.state = .merged }
                onMerged()
                return nil
            case .failure(let f) where Self.chatCanMerge(f):
                return handMergeToChat(copy) ?? Self.handedOver
            case .failure(let f):
                return Self.copyProblem(f)
            }
        }
        if merged == Self.handedOver { return nil }
        guard merged == nil else { return merged }
        // Taken away after the merge, as its own step: a removal that does not go through leaves a
        // merged copy the sweep finishes later, never a merge reported as failed.
        _ = await removeCopy(copy.id, force: false, branch: .deleteIfIntegrated)
        await refreshCurrentBranches()
        return nil
    }

    // MARK: - A merge the chat finishes

    /// What stops the app from merging alone, but not an agent that can put his changes aside and
    /// resolve a conflict. He pressed «Merge»: being told to commit first is not an answer to that.
    nonisolated static func chatCanMerge(_ failure: WorkCopies.Failure) -> Bool {
        switch failure {
        case .targetDirty, .conflict, .targetMoved: return true
        default: return false
        }
    }

    /// A marker `mergeCopy` returns from inside the copy's lock, never shown.
    nonisolated static let handedOver = "\u{0}handed-over"

    /// The chat a copy belongs to, if it has one to ask.
    func chatID(ofCopy copy: WorkCopy) -> UUID? {
        switch copy.owner {
        case .chat(let id): return id
        case .run(let runID): return automations.run(id: runID)?.chatID
        case .task: return nil
        }
    }

    /// Ask the copy's own chat to merge it. Returns why not, in words; nil once the message went.
    func handMergeToChat(_ copy: WorkCopy) -> String? {
        guard let chatID = chatID(ofCopy: copy), let chat = conversations.chat(id: chatID) else {
            return String(localized: "This copy has no chat to finish the merge.")
        }
        automations.updateCopy(copy.id) { $0.integrating = Date() }
        let text = String(format: String(localized: "Merge this copy into %@. Bulava could not do it by itself: your folder has uncommitted changes, or the branches have diverged. Keep my uncommitted changes, do not commit them."), copy.baseRef)
        switch sendDirectMessage(text, productID: chat.productID, chatID: chatID) {
        case .sent, .alreadySent:
            return nil
        case .noSuchProduct, .empty:
            automations.updateCopy(copy.id) { $0.integrating = nil }
            return String(localized: "This copy has no chat to finish the merge.")
        }
    }

    /// A handed-over merge is over when its chat stops. Git decides how it went: an answer of
    /// «done» proves nothing. Merged — the copy goes as after any merge; not merged — the button
    /// comes back and the chat's answer says what stopped it.
    func followHandedMerges(now: Date) {
        for copy in automations.copies where copy.isLive {
            guard let since = copy.integrating, now.timeIntervalSince(since) > 15,
                  !mergingHandedCopies.contains(copy.id) else { continue }
            if let chatID = chatID(ofCopy: copy),
               directPhase(for: chatID).isActive || sendingChatIDs.contains(chatID) { continue }
            mergingHandedCopies.insert(copy.id)
            Task { [weak self] in
                await self?.settleHandedMerge(copy.id)
                self?.mergingHandedCopies.remove(copy.id)
            }
        }
    }

    func settleHandedMerge(_ copyID: UUID) async {
        guard let copy = automations.copy(id: copyID), copy.isLive, copy.integrating != nil else { return }
        guard await WorkCopies.isIntegrated(copy) else {
            automations.updateCopy(copyID) { $0.integrating = nil }
            return
        }
        let sha = await WorkCopies.tip(of: copy)
        automations.updateCopy(copyID) { $0.state = .merged; $0.mergedSHA = sha; $0.integrating = nil }
        switch copy.owner {
        case .run(let runID):
            automations.updateRun(runID) { $0.handoff = .merged; $0.mergedInto = copy.baseRef; $0.seen = true }
        case .chat(let chatID):
            conversations.setWorkCopy(nil, for: chatID)
            conversations.setWantsCopy(false, for: chatID)
        case .task:
            break
        }
        _ = await removeCopy(copyID, force: false, branch: .deleteIfIntegrated)
        await refreshCurrentBranches()
    }

    /// Why a run's copy must not be merged or thrown away right now: its conversation is working.
    func runIsWorking(_ run: AutomationRun) -> String? {
        guard let chatID = run.chatID else { return nil }
        if directPhase(for: chatID).isActive || sendingChatIDs.contains(chatID) || run.state == .running {
            return String(localized: "It is still working. Wait for it to finish.")
        }
        return nil
    }

    /// Throw a run's changes away, with the copy and its branch. Nothing about the run or the copy
    /// changes unless the removal itself goes through.
    ///
    /// Works whether or not the copy is still here. When it is, the worktree and branch are removed as
    /// before. When it is gone already (cleaned up outside Bulava), there is nothing to remove, but its
    /// branch may still be in the repo — that is deleted if so — and the run is recorded as discarded,
    /// so it stops waiting. Before this, a copy-less discard returned nil silently and changed nothing.
    func discardRun(_ runID: UUID) async -> String? {
        guard let run = automations.run(id: runID) else { return nil }
        if let busy = runIsWorking(run) { return busy }
        if let copyID = run.workspaceID, automations.copy(id: copyID)?.isLive == true {
            let problem = await withCopy(copyID, busy: String(localized: "Something else is being done with this copy right now.")) {
                await removeCopyLocked(copyID, force: true, branch: .delete)
            }
            if problem == nil {
                automations.updateRun(runID) { $0.handoff = .discarded; $0.seen = true }
            }
            return problem
        }
        if let copyID = run.workspaceID, let copy = automations.copy(id: copyID) {
            await WorkCopies.deleteBranchIfPresent(copy.branch, inSourceRepo: copy.sourceRoot)
        }
        automations.updateRun(runID) { $0.handoff = .discarded; $0.seen = true }
        return nil
    }

    /// "I've already dealt with this." For a run whose copy is gone — merged by hand, or otherwise
    /// handled outside Bulava. Records it as merged so the schedule stops waiting on it, without
    /// proving or undoing anything in git: it keeps any branch. For the live-copy case the row offers
    /// "Merge into …" and "Discard" instead; this is the copy-free way to say a waiting run is done.
    func markRunHandled(_ runID: UUID) async -> String? {
        guard let run = automations.run(id: runID) else { return nil }
        if let busy = runIsWorking(run) { return busy }
        let base = run.workspaceID.flatMap { automations.copy(id: $0)?.baseRef } ?? run.baseBranch
        automations.updateRun(runID) { $0.handoff = .merged; $0.mergedInto = base; $0.seen = true }
        return nil
    }

    /// A finished run whose changes still "wait" is reconciled against git. If its branch reached the
    /// base — provable from the tip saved at settle, or from the branch if it is still in the repo,
    /// both read in the SOURCE repository so no worktree is needed — the run is recorded as merged and
    /// stops blocking the schedule. Without that proof it is left waiting: nothing is ever closed on
    /// the strength of a missing folder alone (the row and copy bar then offer a copy-free way out).
    /// Returns whether it closed the run.
    @discardableResult
    func reconcileHandoff(_ runID: UUID) async -> Bool {
        guard let run = automations.run(id: runID),
              run.state == .finished, run.result == .changes, run.handoff == .waiting,
              let copyID = run.workspaceID, let copy = automations.copy(id: copyID) else { return false }
        // A live copy that is still ours is the normal merge path's business, not this one.
        if copy.isLive, await WorkCopies.isOurs(copy) { return false }
        // Two ways to name the branch's tip, both resolved in the source repo: the SHA saved at settle,
        // and the branch ref if it still exists. Either, contained in the base, proves a normal merge.
        let candidates = [run.settledTip, "refs/heads/\(copy.branch)"].compactMap { $0 }
        for tip in candidates {
            if await WorkCopies.tipIsIntegrated(tip: tip, baseRef: copy.baseRef, inSourceRepo: copy.sourceRoot) {
                automations.updateRun(runID) { $0.handoff = .merged; $0.mergedInto = copy.baseRef; $0.seen = true }
                return true
            }
        }
        return false
    }

    /// Re-check every finished run whose changes still wait. A branch merged outside Bulava is picked
    /// up here and stops blocking the schedule. Cheap: a live, still-ours copy returns at once, so only
    /// a copy-free waiting run actually reaches git.
    func reconcileWaitingRuns() async {
        for run in automations.runs
        where run.state == .finished && run.result == .changes && run.handoff == .waiting {
            await reconcileHandoff(run.id)
        }
    }

    /// Record a run's branch tip while its worktree is still on disk (see `settledTip`). Written once.
    func saveSettledTip(_ runID: UUID, copy: WorkCopy) async {
        guard automations.run(id: runID)?.settledTip == nil, let tip = await WorkCopies.tip(of: copy) else { return }
        automations.updateRun(runID) { if $0.settledTip == nil { $0.settledTip = tip } }
    }

    /// Nothing may still be running in a folder that is about to move or go. Asked of the engine
    /// now, not of the last snapshot; a stop that did not take stops whatever was to follow.
    func releaseCopySession(_ copy: WorkCopy) async -> String? {
        let path = Slug.canonicalPath(copy.path)
        let live = await client.readInstances()
        guard let instance = live.first(where: { Slug.canonicalPath($0.projectPath) == path }) else { return nil }
        if let failure = await releaseProject(path: copy.path, session: instance.session) {
            return Self.releaseProblem(failure)
        }
        return nil
    }

    /// One operation on a copy at a time: a merge, a removal and a sweep must never interleave on
    /// the same folder.
    private func withCopy<T>(_ id: UUID, busy: T, _ body: () async -> T) async -> T {
        guard !copyOperations.contains(id) else { return busy }
        copyOperations.insert(id)
        defer { copyOperations.remove(id) }
        return await body()
    }

    @discardableResult
    func removeCopy(_ copyID: UUID, force: Bool, branch: WorkCopies.BranchFate) async -> String? {
        await withCopy(copyID, busy: String(localized: "Something else is being done with this copy right now.")) {
            await removeCopyLocked(copyID, force: force, branch: branch)
        }
    }

    /// The removal itself, for a caller already holding the copy.
    private func removeCopyLocked(_ copyID: UUID, force: Bool, branch: WorkCopies.BranchFate) async -> String? {
        guard let copy = automations.copy(id: copyID) else { return nil }
        if let problem = await releaseCopySession(copy) { return problem }
        // An automation's own folder is not removed when its run is done with it: it is parked for
        // the next run, its build and local files kept. Everything else about the ending is the same.
        let home = homeAutomation(of: copy)
        let done = if let home {
            await WorkCopies.park(copy, automationID: home, force: force, branch: branch)
        } else {
            await WorkCopies.remove(copy, force: force, branch: branch)
        }
        switch done {
        case .success:
            automations.updateCopy(copyID) { $0.state = .removed; $0.removedAt = Date() }
            followCarriedReports(of: copy)
            if home == nil, readyCopyOverride == nil { ClaudeFolderTrust.forget(forProjectPath: copy.checkoutRoot) }
            return nil
        case .failure(let f):
            return Self.copyProblem(f)
        }
    }

    /// What a run left in `artifacts/`: the copy's folder while the copy is there, the folder it was
    /// carried to once the copy is gone. Nil when it left nothing.
    func reportFolder(for run: AutomationRun) -> URL? {
        if run.isJob {
            // The job's own folder while the automation is there, the place it was carried to once
            // it is gone. Every run of the job writes into the same one (`reportPage(for:)`).
            if let live = JobFolders.existing(for: run.automationID)?.appendingPathComponent("artifacts", isDirectory: true),
               Self.hasVisibleFiles(live) { return live }
            let kept = JobFolders.kept(for: run.automationID)
            return Self.hasVisibleFiles(kept) ? kept : nil
        }
        guard let copyID = run.workspaceID, let copy = automations.copy(id: copyID) else { return nil }
        if copy.isLive {
            let live = URL(fileURLWithPath: copy.path).appendingPathComponent("artifacts", isDirectory: true)
            if Self.hasVisibleFiles(live) { return live }
        }
        let kept = WorkCopies.keptArtifacts(for: copy)
        return Self.hasVisibleFiles(kept) ? kept : nil
    }

    /// The run's written report, when it has one: the page its report turn recorded, wherever the
    /// copy has gone since; otherwise the newest report in what it left. Screenshots and a video
    /// are not one — they are evidence, and say nothing about what was done or how it was checked.
    func reportPage(for run: AutomationRun) -> URL? {
        if let chatID = run.chatID, let paths = conversations.chat(id: chatID)?.session?.reportPaths {
            for path in paths.reversed() where FileManager.default.fileExists(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        // A job's folder is shared by all its runs: only what this run wrote while it ran is its own.
        if run.isJob {
            guard let started = run.startedAt else { return nil }
            let until = (run.finishedAt ?? Date()).addingTimeInterval(120)
            return reportFolder(for: run).flatMap { Self.newestWrittenReport(in: $0, written: started...until) }
        }
        return reportFolder(for: run).flatMap { Self.newestWrittenReport(in: $0) }
    }

    /// Files a run left with no written report beside them. Shown as what they are. Not for a job:
    /// its folder holds every run's files, and none of them is evidence of this one.
    func evidenceOnlyFolder(for run: AutomationRun) -> URL? {
        guard !run.isJob, reportPage(for: run) == nil else { return nil }
        return reportFolder(for: run)
    }

    nonisolated static func wantsWrittenReport(_ result: AutomationRun.Result) -> Bool {
        result == .changes || result == .done || result == .report || result == .unverified
    }

    /// The newest written report in an `artifacts/` folder: a dated report page as `artifact`
    /// builds it (`<date-title>/index.html`), else a document at the top — `.md`, `.html`, `.pdf`.
    nonisolated static func newestWrittenReport(in artifacts: URL, written: ClosedRange<Date>? = nil) -> URL? {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: artifacts.path)) ?? [])
            .filter { !$0.hasPrefix(".") && $0 != "latest" }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        func inTime(_ url: URL) -> Bool { written.map { $0.contains(modified(url)) } ?? true }
        let pages = names.map { artifacts.appendingPathComponent($0).appendingPathComponent("index.html") }
            .filter { fm.fileExists(atPath: $0.path) && inTime($0) }
        if let page = pages.max(by: { modified($0) < modified($1) }) { return page }
        let documents = names.map { artifacts.appendingPathComponent($0) }
            .filter { ["md", "html", "pdf"].contains($0.pathExtension.lowercased()) && inTime($0) }
        return documents.max(by: { modified($0) < modified($1) })
    }

    nonisolated static func hasVisibleFiles(_ url: URL) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).contains { !$0.hasPrefix(".") }
    }

    /// Open a run's written report: a page in Bulava's report viewer, any other document as itself.
    func openReport(of run: AutomationRun) {
        guard let page = reportPage(for: run) else { return }
        markRunSeen(run.id)
        if page.pathExtension.lowercased() == "html" {
            let title = run.chatID.flatMap { conversations.chat(id: $0)?.title }
                ?? automations.automation(id: run.automationID)?.name ?? ""
            openChatReport(path: page.path, title: title)
        } else {
            NSWorkspace.shared.open(page)
        }
    }

    /// A removed copy's `artifacts/` was carried to `copies-kept`; the reports its conversations
    /// recorded follow it there, so "Open the report" — on the Mac and on the phone — still opens.
    func followCarriedReports(of copy: WorkCopy) {
        let from = Slug.canonicalPath(URL(fileURLWithPath: copy.path).appendingPathComponent("artifacts").path) + "/"
        repointReports(from: from, to: WorkCopies.keptArtifacts(for: copy).path + "/")
    }

    func openEvidence(of run: AutomationRun) {
        guard let folder = evidenceOnlyFolder(for: run) else { return }
        markRunSeen(run.id)
        NSWorkspace.shared.open(folder)
    }

    func openCopy(_ copyID: UUID) {
        guard let copy = automations.copy(id: copyID), FileManager.default.fileExists(atPath: copy.path) else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: copy.path, isDirectory: true))
    }

    func copyDiff(_ copyID: UUID) async -> String {
        guard let copy = automations.copy(id: copyID) else { return "" }
        return await WorkCopies.diff(of: copy)
    }

    func copyStatus(_ copyID: UUID) async -> WorkCopyStatus {
        guard let copy = automations.copy(id: copyID) else { return .missing }
        return await WorkCopies.status(of: copy)
    }

    // MARK: - A run that is over

    /// Why nothing can be sent in this chat any more, or nil while it can go on.
    ///
    /// A run whose copy has been cleaned up, or a job whose folder is gone, has nowhere to work.
    /// Sending into it was refused only after the message left — a failed bubble, a toast, and in
    /// 1.15.3 a repair and an anonymous report for a run that was simply over (21.10). He asked
    /// for the field to say so before anything is typed (22.10): this is what the Mac's composer
    /// and the phone's show in its place. The same answers as `executionProject`, read without
    /// waiting; that one still has the last word for a send that slips past.
    func chatClosure(_ chatID: UUID?) -> ChatClosure? {
        guard let chatID, let chat = conversations.chat(id: chatID) else { return nil }
        let automationID = chat.automationRunID.flatMap { automations.run(id: $0)?.automationID }
        if let copyID = chat.workCopyID {
            if copyOperations.contains(copyID) {
                return ChatClosure(message: String(localized: "Its copy is being merged or cleaned up right now. Send again in a moment."),
                                   startAgain: nil, passing: true)
            }
            if automations.copy(id: copyID)?.isLive == true { return nil }
            guard chat.isAutomationRun else { return nil } // an ordinary chat gets a new copy
            return ChatClosure(message: String(localized: "This run's copy has already been cleaned up, so there is nowhere to continue it. Start the automation again for a fresh run."),
                               startAgain: automationID)
        }
        if let runID = chat.automationRunID, let run = automations.run(id: runID), run.isJob {
            guard JobFolders.existing(for: run.automationID) == nil else { return nil }
            return ChatClosure(message: String(localized: "This run's folder is gone, so there is nowhere to continue it. Start the automation again for a fresh run."),
                               startAgain: run.automationID)
        }
        if chat.isAutomationRun {
            return ChatClosure(message: String(localized: "This run has no copy to work in."), startAgain: automationID)
        }
        return nil
    }

    // MARK: - A copy for an ordinary chat

    /// The folder this conversation's worker actually runs in: its copy when it has one, his
    /// folder otherwise. A run whose copy is gone is refused rather than sent home.
    func executionProject(for chatID: UUID, primary: Project) async -> Result<Project, ChatCopyRefusal> {
        guard let chat = conversations.chat(id: chatID) else { return .success(primary) }
        if let copyID = chat.workCopyID, let copy = automations.copy(id: copyID) {
            if copyOperations.contains(copyID) {
                return .failure(ChatCopyRefusal(message: String(localized: "Its copy is being merged or cleaned up right now. Send again in a moment."),
                                                needsYou: true))
            }
            // Asked again after the wait: a merge or a removal may have taken it meanwhile.
            if copy.isLive, await WorkCopies.isOurs(copy), !copyOperations.contains(copyID),
               automations.copy(id: copyID)?.isLive == true {
                var inCopy = primary
                inCopy.path = copy.path
                return .success(inCopy)
            }
            if chat.isAutomationRun {
                return .failure(ChatCopyRefusal(message: String(localized: "This run's copy has already been cleaned up, so there is nowhere to continue it. Start the automation again for a fresh run."),
                                                needsYou: true, startAgain: chat.automationRunID.flatMap { automations.run(id: $0)?.automationID }))
            }
        } else if let runID = chat.automationRunID, let run = automations.run(id: runID), run.isJob {
            // A job works in its automation's own plain folder, kept between runs — so a run he
            // answers or asks more of the next day still has somewhere to go on.
            guard let folder = JobFolders.existing(for: run.automationID) else {
                return .failure(ChatCopyRefusal(message: String(localized: "This run's folder is gone, so there is nowhere to continue it. Start the automation again for a fresh run."),
                                                needsYou: true, startAgain: run.automationID))
            }
            var inFolder = primary
            inFolder.path = folder.path
            return .success(inFolder)
        } else if chat.isAutomationRun {
            return .failure(ChatCopyRefusal(message: String(localized: "This run has no copy to work in.")))
        }
        guard chat.wantsCopy else { return .success(primary) }

        // Two first messages sent close together wait on the same copy instead of making two.
        if let making = chatCopyMaking[chatID] {
            return await making.value.map { copy in var p = primary; p.path = copy.path; return p }
        }
        let making = Task { () -> Result<WorkCopy, ChatCopyRefusal> in
            await self.makeChatCopy(chatID: chatID, primary: primary)
        }
        chatCopyMaking[chatID] = making
        let result = await making.value
        chatCopyMaking[chatID] = nil
        return result.map { copy in var p = primary; p.path = copy.path; return p }
    }

    /// An ordinary chat that asked for a copy: made with its first message, from the branch his
    /// folder is on now — the work he is in the middle of is what he asked about.
    private func makeChatCopy(chatID: UUID, primary: Project) async -> Result<WorkCopy, ChatCopyRefusal> {
        let base = await WorkCopies.currentBranch(of: primary.path)
        let id = UUID()
        if let sourceRoot = await WorkCopies.topLevel(of: primary.path) {
            let planned = WorkCopies.plannedCheckoutRoot(sourceRoot: sourceRoot, id: id)
            automations.addCopy(WorkCopy(id: id, path: planned, checkoutRoot: planned, sourcePath: primary.path,
                                         sourceRoot: sourceRoot, projectID: primary.id, branch: "", baseRef: "",
                                         baseSHA: "", owner: .chat(chatID), state: .preparing))
        }
        let made = await WorkCopies.make(sourcePath: primary.path, projectID: primary.id, baseRef: base,
                                         branch: "bulava/chat-\(chatID.uuidString.prefix(8).lowercased())",
                                         owner: .chat(chatID), id: id)
        switch made {
        case .success(let copy):
            automations.addCopy(copy)
            await readyForUnattendedWork(copy)
            conversations.setWorkCopy(copy.id, for: chatID)
            // A session belongs to the folder it was started in: the copy starts its own.
            conversations.clearSession(for: chatID, primaryProjectID: primary.id, projectPath: copy.path)
            return .success(copy)
        case .failure(let f):
            automations.updateCopy(id) { $0.state = .removed; $0.removedAt = Date() }
            return .failure(ChatCopyRefusal(message: Self.copyProblem(f)))
        }
    }

    /// The live copy a chat works in, if it has one.
    func liveCopy(forChat chatID: UUID?) -> WorkCopy? {
        guard let chatID, let id = conversations.chat(id: chatID)?.workCopyID,
              let copy = automations.copy(id: id), copy.isLive else { return nil }
        return copy
    }

    /// Merge an ordinary chat's copy into the branch it was made from.
    func mergeChatCopy(_ chatID: UUID) async -> String? {
        guard let copy = liveCopy(forChat: chatID) else { return nil }
        if directPhase(for: chatID).isActive || sendingChatIDs.contains(chatID) {
            return String(localized: "It is still working. Wait for it to finish.")
        }
        let title = conversations.chat(id: chatID)?.title ?? "Bulava"
        return await mergeCopy(copy, message: title) { [weak self] in
            self?.conversations.setWorkCopy(nil, for: chatID)
            self?.conversations.setWantsCopy(false, for: chatID)
        }
    }

    func discardChatCopy(_ chatID: UUID) async -> String? {
        guard let copy = liveCopy(forChat: chatID) else { return nil }
        if directPhase(for: chatID).isActive || sendingChatIDs.contains(chatID) {
            return String(localized: "It is still working. Wait for it to finish.")
        }
        let problem = await removeCopy(copy.id, force: true, branch: .delete)
        if problem == nil {
            conversations.setWorkCopy(nil, for: chatID)
            conversations.setWantsCopy(false, for: chatID)
        }
        return problem
    }

    // MARK: - Conversations an older build unlinked

    /// Put back what tells a conversation it is a run, or that it works in a copy, from the records
    /// that own the copy.
    ///
    /// An older Bulava reads `chats.json` without these fields and writes it back without them.
    /// 4 Oct: an installed 1.10 took over from a Debug build in the middle of an automation's run, and
    /// the run's chat became an ordinary one bound to his folder — the next thing he typed into it
    /// resumed the run's conversation there, on his branch, while the run was alive in its copy. The
    /// runs and the copies live in files an older build never opens, so they still know which chat
    /// is whose. A chat that already agrees is left as it is; on every tick this costs a comparison.
    func relinkCopyChats() {
        for run in automations.runs {
            guard let chatID = run.chatID, let copyID = run.workspaceID,
                  // A deleted automation's chats are ordinary on purpose (`releaseAutomationChat`).
                  automations.automation(id: run.automationID) != nil,
                  let copy = automations.copy(id: copyID) else { continue }
            relinkCopyChat(chatID, runID: run.id, copy: copy)
        }
        for copy in automations.copies where copy.isLive {
            guard case .chat(let chatID) = copy.owner else { continue }
            relinkCopyChat(chatID, runID: nil, copy: copy)
        }
    }

    private func relinkCopyChat(_ chatID: UUID, runID: UUID?, copy: WorkCopy) {
        guard let chat = conversations.chat(id: chatID), !sendingChatIDs.contains(chatID),
              chat.workCopyID == nil || chat.workCopyID == copy.id else { return }
        let session = copy.isLive ? reboundToCopy(chat.session, copy: copy) : nil
        let unlinked = (runID != nil && chat.automationRunID == nil) || chat.workCopyID == nil
            || (copy.isLive && !chat.wantsCopy) || session != nil
        guard unlinked else { return }
        conversations.relinkCopy(chatID, runID: runID,
                                 copyID: copy.id, session: session)
    }

    /// The binding moved into the copy, or nil when it is already there or must not be moved yet. A
    /// turn running where the binding points is left to end: the next tick moves it.
    func reboundToCopy(_ old: ChatSessionBinding?, copy: WorkCopy) -> ChatSessionBinding? {
        guard let old, Slug.canonicalPath(old.projectPath) != Slug.canonicalPath(copy.path) else { return nil }
        if let there = matchingInstance(for: old), there.active || there.turnRunning || there.waitingToContinue {
            return nil
        }
        let inCopy = snapshot.instances.first { Slug.canonicalPath($0.projectPath) == Slug.canonicalPath(copy.path) }
        return ChatSessionBinding(primaryProjectID: old.primaryProjectID ?? copy.projectID,
                                  projectPath: copy.path,
                                  claudeSessionID: inCopy?.sessionID ?? old.claudeSessionID,
                                  codexThreadID: old.codexThreadID,
                                  activeRunID: inCopy?.runID,
                                  branch: copy.branch.isEmpty ? inCopy?.branch : copy.branch,
                                  startedAt: inCopy?.startedAt ?? old.startedAt,
                                  outcomeAt: old.outcomeAt,
                                  lastCompletedTurnKey: old.lastCompletedTurnKey,
                                  lastReportedTurnKey: old.lastReportedTurnKey,
                                  reportPaths: old.reportPaths)
    }

    // MARK: - Cleaning up

    /// Take away every copy whose work is over: merged, thrown away, or never holding any. A copy
    /// with work nobody has decided about, with ignored files that are somebody's, or with
    /// anything still running in it stays.
    func sweepCopies() async {
        guard !sweepingCopies else { return }
        sweepingCopies = true
        defer { sweepingCopies = false }

        for copy in automations.copies where copy.needsReconciling {
            guard !copyOperations.contains(copy.id) else { continue }
            // A message on its way into it: it is in use, whatever its owner says.
            if conversations.chats.contains(where: { $0.workCopyID == copy.id && sendingChatIDs.contains($0.id) }) {
                continue
            }
            if case .run(let runID) = copy.owner, automationPreparing.contains(runID) { continue }
            if case .chat(let chatID) = copy.owner, chatCopyMaking[chatID] != nil { continue }
            guard let decision = await copyFate(copy) else { continue }
            _ = await removeCopy(copy.id, force: decision.force, branch: decision.branch)
        }
        // Strangers are looked at only when nothing is being made: a copy half way through being
        // made has its marker before it has a finished record.
        if automationPreparing.isEmpty, chatCopyMaking.isEmpty, copyOperations.isEmpty {
            await sweepOrphanCopies()
            await sweepAbandonedHomes()
        }
    }

    /// The parked folder of an automation he deleted. Only that: an automation that is still there
    /// gives up a folder it has outgrown — another repository — when its next run starts
    /// (`freeHome`), so a removal here can never meet a run taking the same folder up.
    ///
    /// Deleted, not merely unknown. A deleted automation's runs stay on the record; an automation
    /// this Bulava never had has none. Taking "not in the list" for "deleted" would let a list that
    /// failed to load — or another Bulava's model looking at the same folders, as the test host's
    /// does — wipe every automation's folder.
    private func sweepAbandonedHomes() async {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: WorkCopies.root.path) else { return }
        for name in names {
            let folder = WorkCopies.root.appendingPathComponent(name).path
            guard let automationID = await WorkCopies.parkedOwner(of: folder),
                  automations.automation(id: automationID) == nil,
                  automations.runs.contains(where: { $0.automationID == automationID }),
                  let sourceRoot = await WorkCopies.repositoryRoot(ofCheckout: folder) else { continue }
            await WorkCopies.removeHome(folder, automationID: automationID, sourceRoot: sourceRoot)
        }
    }

    private func copyFate(_ copy: WorkCopy) async -> (force: Bool, branch: WorkCopies.BranchFate)? {
        // Something is working in it right now.
        let path = Slug.canonicalPath(copy.path)
        if let instance = snapshot.instances.first(where: { Slug.canonicalPath($0.projectPath) == path }),
           instance.active || instance.turnRunning || instance.waitingToContinue {
            return nil
        }
        // Its run's report is being written in it: the report reads the work, and the screenshots
        // it reuses are in this copy's `artifacts/`.
        if case .run(let runID) = copy.owner, let chatID = automations.run(id: runID)?.chatID,
           generatingChatReportIDs.contains(chatID) {
            return nil
        }
        // Its folder was given back to the automation and a quit came before this record said so.
        // Finishing the park again only deals with the branch, as it was meant to.
        if copy.state != .removed, let automationID = homeAutomation(of: copy),
           await WorkCopies.isParked(copy.checkoutRoot, automationID: automationID, sourceRoot: copy.sourceRoot) {
            let thrownAway = copy.state == .discarded
            return (thrownAway, thrownAway ? .delete : .deleteIfIntegrated)
        }
        switch copy.state {
        case .merged:
            return (false, .deleteIfIntegrated)
        case .discarded:
            return (true, .delete)
        case .removed:
            return nil
        case .preparing:
            // Interrupted while being made. Its owner either resumes it or has given up on it.
            if case .run(let runID) = copy.owner, let run = automations.run(id: runID), !run.state.isTerminal {
                return nil
            }
        case .active, .waiting:
            break
        }
        guard FileManager.default.fileExists(atPath: copy.checkoutRoot) else {
            // Removed by hand. The record follows what is on disk — and so must its run. Before this,
            // the copy was marked gone while the run was left `handoff == .waiting` forever, which
            // blocked every future run (reasonNotToStart), refused the automation's deletion, and hid
            // the merge/discard buttons (they needed a live copy). Now: if the branch reached its base,
            // the run is recorded as merged; otherwise it stays waiting but resolvable without a copy.
            if case .run(let runID) = copy.owner { await reconcileHandoff(runID) }
            automations.updateCopy(copy.id) { $0.state = .removed; $0.removedAt = Date() }
            return nil
        }
        let ownerDone: Bool
        switch copy.owner {
        case .run(let runID):
            guard let run = automations.run(id: runID) else { ownerDone = true; break }
            if run.state == .finished, run.result == .changes, run.handoff == .waiting { return nil }
            if run.state == .finished, run.result == .needsYou { return nil }
            ownerDone = run.state.isTerminal
        case .chat(let chatID):
            guard let chat = conversations.chat(id: chatID) else { ownerDone = true; break }
            ownerDone = chat.archived || Date().timeIntervalSince(chat.updatedAt) > 24 * 3600
        case .task(let taskID):
            // A card's copy stays while the card is open and still points at it.
            guard let task = backlog.task(id: taskID) else { ownerDone = true; break }
            let stillItsFolder = task.worktree.map { Slug.canonicalPath($0) == Slug.canonicalPath(copy.path) } ?? false
            ownerDone = isFinished(task) || !stillItsFolder
        }
        guard ownerDone else { return nil }
        let status = await WorkCopies.status(of: copy)
        guard status.exists, status.inspected else { return nil }
        if case .task = copy.owner {
            // The card's commits live on in its branch, which the card's review and merge read; the
            // folder can go once nothing uncommitted or ignored-and-his is left in it.
            guard status.uncommitted.isEmpty, status.keepsakes.isEmpty else { return nil }
            return (false, status.commitsAhead > 0 ? .keep : .deleteIfIntegrated)
        }
        // A check leaves nothing to decide about: whatever it changed goes, its reports carried out.
        if case .run(let runID) = copy.owner, automations.run(id: runID)?.checkOnly == true {
            return (true, .delete)
        }
        // The automation's own folder keeps what git ignores, so those files hold nothing back.
        let parks = homeAutomation(of: copy) != nil
        if status.hasWork {
            // Work nobody has decided about is never removed by a sweep.
            if case .run = copy.owner {
                automations.updateCopy(copy.id) { $0.state = .waiting }
            }
            return nil
        }
        guard parks || status.keepsakes.isEmpty else { return nil }
        return (false, .delete)
    }

    /// A copy git knows about and our records do not — Bulava quit between making it and writing
    /// it down. Removed only when it is provably ours and holds no commit of its own.
    private func sweepOrphanCopies() async {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: WorkCopies.root.path) else { return }
        let known = Set(automations.copies.map { Slug.canonicalPath($0.checkoutRoot) })
        for name in names {
            let folder = WorkCopies.root.appendingPathComponent(name).path
            guard !known.contains(Slug.canonicalPath(folder)) else { continue }
            let common = await WorkCopies.git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: folder)
            let commonDir = common.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard common.ok, commonDir.hasSuffix("/.git") else { continue }
            let sourceRoot = (commonDir as NSString).deletingLastPathComponent
            let gitDir = await WorkCopies.git(["rev-parse", "--absolute-git-dir"], in: folder)
            let marker = (gitDir.stdout.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
                .appendingPathComponent("bulava-copy")
            guard let id = (try? String(contentsOfFile: marker, encoding: .utf8))
                .flatMap({ UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { continue }
            let branch = await WorkCopies.currentBranch(of: folder) ?? ""
            let probe = WorkCopy(id: id, path: folder, checkoutRoot: folder, sourcePath: sourceRoot,
                                 sourceRoot: sourceRoot, projectID: UUID(), branch: branch,
                                 baseRef: branch, baseSHA: "HEAD", owner: .run(UUID()))
            let status = await WorkCopies.status(of: probe)
            guard status.exists, status.inspected, status.uncommitted.isEmpty, status.keepsakes.isEmpty else { continue }
            // Commits nothing else in the repository has: those would be lost with the branch.
            let ahead = await WorkCopies.git(["log", "--oneline", "HEAD", "--not", "--exclude=\(branch)",
                                              "--branches", "--remotes"], in: folder)
            guard ahead.ok, ahead.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            // Asked again after every wait above: it may have been written down, or started, since.
            guard automationPreparing.isEmpty, chatCopyMaking.isEmpty,
                  !automations.copies.contains(where: { $0.id == id || Slug.canonicalPath($0.checkoutRoot) == Slug.canonicalPath(folder) })
            else { continue }
            _ = await WorkCopies.remove(probe, force: false, branch: .delete)
        }
    }

    // MARK: - What wants him

    /// Runs waiting for him across every automation: changes to merge, a question, a failure, a
    /// run asking to start.
    var automationRunsWantingHim: [AutomationRun] {
        automations.runs.filter(runWantsHim)
    }

    /// Whether a run is waiting for him right now. A question counts until it is answered — opening
    /// its conversation and leaving it unanswered does not make it go away.
    func runWantsHim(_ run: AutomationRun) -> Bool {
        let live = run.chatID.map { directPhase(for: $0).wantsAttention } ?? false
        switch run.state {
        case .running: return live
        case .finished where run.result == .needsYou: return true
        default: return run.wantsHim
        }
    }

    /// Open whatever is waiting in a product: its own conversation when one of those is, and
    /// otherwise the automation run that is — a product whose only question sits in a run must
    /// not open onto an empty chat.
    func openWhatWaits(inProduct id: UUID) {
        let chatWaits = conversations.chats(for: id, includingAutomationRuns: false).contains { directPhase(for: $0.id).wantsAttention }
        if !chatWaits, let run = automationRunsWantingHim(inProduct: id).first {
            if run.chatID != nil, run.state == .running || run.result == .needsYou {
                openRunChat(run)
            } else {
                navigate(to: .automation(run.automationID))
            }
            return
        }
        open(product: id)
    }

    func automationRunsWantingHim(inProduct productID: UUID) -> [AutomationRun] {
        let mine = Set(automations.automations(for: productID).map(\.id))
        return automationRunsWantingHim.filter { mine.contains($0.automationID) }
    }

    /// What the product row and the menu bar show for its automations.
    func automationState(forProductID id: UUID) -> WorkState? {
        let mine = Set(automations.automations(for: id).map(\.id))
        let runs = automations.runs.filter { mine.contains($0.automationID) }
        var states: [WorkState] = []
        for run in runs {
            if run.state == .awaitingApproval { states.append(.needsAnswer) }
            if run.state == .running, let chatID = run.chatID {
                states.append(directPhase(for: chatID).wantsAttention ? .needsAnswer : .running)
            }
            if run.state == .finished, run.result == .needsYou, runWantsHim(run) { states.append(.needsAnswer) }
            if run.state == .finished, run.result == .changes, run.handoff == .waiting { states.append(.reportReady) }
            if run.isRealFailure, !run.seen { states.append(.failed) }
        }
        guard !states.isEmpty else { return nil }
        let order: [WorkState] = [.needsAnswer, .failed, .reportReady, .running]
        return order.first { states.contains($0) }
    }

    /// The runs a product's automations have made, newest first.
    func lastRun(of automationID: UUID) -> AutomationRun? {
        automations.runs(for: automationID).first
    }

    func nextRuns(of automation: Automation, count: Int = 3, now: Date = Date()) -> [Date] {
        guard automation.enabled, let schedule = automation.trigger.schedule else { return [] }
        return AutomationClock.next(schedule, after: max(now, automation.evaluatedThrough ?? now), count: count)
    }

    // MARK: - Keeping the Mac up for it

    /// A scheduled run due in the next twelve hours keeps an idle Mac on mains power from falling
    /// asleep before it. Taken while the Mac is still awake — an assertion taken at the due time
    /// could not stop the sleep that came first.
    var automationDueSoon: Bool {
        let horizon = Date().addingTimeInterval(12 * 3600)
        if automations.runs.contains(where: { $0.state == .awaitingAway || $0.state == .preparing || $0.state == .running }) {
            return true
        }
        return automations.automations.contains { automation in
            guard automation.enabled, automation.trigger.schedule != nil else { return false }
            return nextRuns(of: automation, count: 1).first.map { $0 <= horizon } ?? false
        }
    }

    // MARK: - What the run is told

    /// The part of a conversation's context that a copy adds: the rules of working in one, and for
    /// an automation run, the run's own section — why it started, what earlier runs found, and
    /// whatever the event carried, fenced off as data.
    func copyContext(chatID: UUID, copy: WorkCopy?) -> String {
        if copy == nil, let job = jobContext(chatID: chatID) { return "\n\n" + job }
        guard let copy else { return "" }
        let cache = WorkCopies.buildCache(for: copy).path
        guard let runID = conversations.chat(id: chatID)?.automationRunID,
              let run = automations.run(id: runID),
              let automation = automations.automation(id: run.automationID) else {
            return "\n\n" + AutomationBrief.copyRules(copy, buildCache: cache, automation: false)
        }
        let past = automations.runs(for: automation.id).filter { $0.id != run.id && $0.state.isTerminal }
        let section = AutomationBrief.contextSection(AutomationBrief.Context(
            automationName: automation.name, briefRevision: run.briefRevision,
            reasonText: AutomationBrief.reasonLine(run.reason, when: run.createdAt), copy: copy,
            buildCache: cache, pastRuns: past, items: run.items, untrustedPayload: true,
            checkOnly: run.checkOnly == true, keptFolder: homeAutomation(of: copy) != nil,
            writesReport: run.writesReport))
        return "\n\n" + section
    }

    /// A job's run is told what it is, where it works, what it may read and use, and how to end —
    /// in place of the copy's rules, which do not apply to it.
    func jobContext(chatID: UUID) -> String? {
        guard let runID = conversations.chat(id: chatID)?.automationRunID,
              let run = automations.run(id: runID), run.isJob,
              let automation = automations.automation(id: run.automationID),
              let folder = JobFolders.existing(for: automation.id) else { return nil }
        let past = automations.runs(for: automation.id).filter { $0.id != run.id && $0.state.isTerminal }
        return AutomationBrief.jobSection(AutomationBrief.JobContext(
            automationName: automation.name, briefRevision: run.briefRevision,
            reasonText: AutomationBrief.reasonLine(run.reason, when: run.createdAt),
            folder: folder.path, readFolders: jobReadFolders(automation),
            tools: automation.allowedTools ?? [], writesReport: run.writesReport ?? automation.reportsAfterRun,
            pastRuns: past, items: run.items))
    }

    /// The job run a conversation is, with its automation, or nil for any other conversation.
    /// Why a message cannot go into this run's chat now, or nil. A job's runs share one folder, and
    /// a question an earlier run ended on no longer holds the next run back — so he can come to
    /// answer it while a newer run of the same job is working there. Two sessions must never write
    /// that folder at once: the answer waits for the newer run to end.
    func jobFolderBusyForAnswer(chatID: UUID) -> String? {
        guard let job = jobRun(forChat: chatID) else { return nil }
        let other = automations.runs(for: job.automation.id).first { r in
            r.id != job.run.id && (r.state == .running || r.state == .preparing
                || (r.chatID.map { directPhase(for: $0).isActive || sendingChatIDs.contains($0) } ?? false))
        }
        guard other != nil else { return nil }
        return String(format: String(localized: "A newer run of «%@» is working in its folder now. Send this again once it has finished."),
                      job.automation.name)
    }

    func jobRun(forChat chatID: UUID) -> (run: AutomationRun, automation: Automation)? {
        guard let runID = conversations.chat(id: chatID)?.automationRunID,
              let run = automations.run(id: runID), run.isJob,
              let automation = automations.automation(id: run.automationID) else { return nil }
        return (run, automation)
    }

    /// What the engine is told about a job's run, on its start and on every send, so a resumed run
    /// stays one: no git (`SUPERVISOR_PLAIN_FOLDER`), and the services its automation may use
    /// without anybody there to approve them (`SUPERVISOR_ALLOW_TOOLS`). Empty for any other chat.
    func jobEnv(forChat chatID: UUID) -> [String: String] {
        guard let job = jobRun(forChat: chatID) else { return [:] }
        var env = ["SUPERVISOR_PLAIN_FOLDER": "1"]
        let tools = (job.automation.allowedTools ?? []).filter { !$0.isEmpty }
        if !tools.isEmpty { env["SUPERVISOR_ALLOW_TOOLS"] = tools.joined(separator: ",") }
        return env
    }

    /// The start of an automation's run stopped on a question — no git, uncommitted work, the
    /// project's MCP servers, files too big for a checkpoint. Nobody is there to answer it, so the
    /// run fails now, with the reason, instead of waiting out the time a silent run is given.
    func failAutomationStart(chatID: UUID, exitCode: Int32, detail: String) {
        guard let runID = conversations.chat(id: chatID)?.automationRunID,
              let run = automations.run(id: runID), !run.state.isTerminal else { return }
        let why: String
        switch exitCode {
        case 76: why = String(localized: "It could not start: its folder has no git.")
        case 77: why = String(localized: "It could not start: its folder has uncommitted changes.")
        case 78: why = String(localized: "It could not start: the project's MCP servers have not been allowed or refused yet.")
        default: why = String(localized: "It could not start: the folder is too big for a checkpoint.")
        }
        let first = detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        failRun(runID, first.isEmpty ? why : why + " " + first)
    }

    /// What a job's run reads: his folders in the product, and the ones its automation names.
    /// Given to the run as folders beside its own (`--add-dir`), and named in its context as for
    /// reading only.
    func jobReadFolders(_ automation: Automation) -> [String] {
        var out: [String] = []
        if let product = products.product(id: automation.productID) {
            out += product.allProjectIDs.compactMap { projects.project(id: $0)?.path }
        }
        out += (automation.readFolders ?? []).filter { !$0.isEmpty }
        var seen = Set<String>()
        return out.filter { seen.insert(Slug.canonicalPath($0)).inserted }
    }

    /// The reports chats recorded under one folder, pointed at the folder they were carried to.
    func repointReports(from: String, to: String) {
        for chat in conversations.chats {
            guard let paths = chat.session?.reportPaths,
                  paths.contains(where: { Slug.canonicalPath($0).hasPrefix(from) }) else { continue }
            conversations.updateSession(for: chat.id) { session in
                session.reportPaths = session.reportPaths.map { path in
                    let canonical = Slug.canonicalPath(path)
                    return canonical.hasPrefix(from) ? to + canonical.dropFirst(from.count) : path
                }
            }
        }
    }

    // MARK: - Telling him

    func notify(title: String, body: String) {
        // The test host is the real app with nobody in front of it.
        guard NSClassFromString("XCTestCase") == nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}

/// A chat that cannot take a message any more, and what to do instead.
nonisolated struct ChatClosure: Equatable, Sendable {
    var message: String
    /// The automation to run again, when a fresh run is the way on.
    var startAgain: UUID?
    /// It will pass by itself: a merge or a clean-up under way, not a run that is over.
    var passing = false
}

/// Why a conversation that should work in a copy was not sent anywhere.
nonisolated struct ChatCopyRefusal: Error, Equatable, Sendable {
    var message: String
    /// Nothing is broken: the run's copy or folder is gone, or is being taken away right now. Only
    /// he can go on — wait, or start the automation again — so nothing is repaired or reported.
    var needsYou = false
    /// The automation a fresh run would come from, when starting one is the way on.
    var startAgain: UUID?
}

extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async -> T) async -> T? {
        guard let value = self else { return nil }
        return await transform(value)
    }
}
