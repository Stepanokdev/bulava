import SwiftUI
import AppKit

extension AppModel {

    // MARK: - Selection

    var selectedProductID: UUID? { route.productID }
    var selectedProduct: Product? { products.product(id: selectedProductID) }

    func open(product id: UUID) {
        conversations.leaveAutomationChat(for: id)
        navigate(to: .product(id))
    }

    // MARK: - Chats

    func openChat(_ chat: Chat) {
        conversations.open(chat.id, for: chat.productID)
        if route != .product(chat.productID) { navigate(to: .product(chat.productID)) }
        composerIntent = .newTask
        composerFocusRequest = UUID()
    }

    func newChat(in productID: UUID) {
        let chat = conversations.newChat(for: productID)
        openChat(chat)
    }

    func beginRenamingChat(_ chat: Chat) { renamingChatID = chat.id }

    /// Asked by the sidebar only after the reader confirmed. The chat is looked up again by id: the
    /// dialog may have stayed open while it was archived some other way, and a stale copy must
    /// not move anything.
    func archiveChat(_ chat: Chat) {
        guard let live = conversations.chat(id: chat.id), !live.archived else { return }
        // Read before the flag flips — afterwards the store no longer counts it as open and
        // answers with some other chat.
        let wasOpen = conversations.currentChatID(for: live.productID) == live.id
        conversations.setArchived(live.id, true)
        if wasOpen {
            conversations.open(conversations.chats(for: live.productID).first?.id
                               ?? conversations.newChat(for: live.productID).id,
                               for: live.productID)
        }
    }

    /// Opens an archived chat to read. It stays in Archives, and the screen shows it without a
    /// composer until the reader unarchives it; the live chat stays where the app writes.
    func viewArchivedChat(_ chat: Chat) {
        conversations.viewArchived(chat.id, for: chat.productID)
        if route != .product(chat.productID) { navigate(to: .product(chat.productID)) }
    }

    /// Back to the chat list, and opened, with the composer ready.
    func unarchiveChat(_ chat: Chat) {
        conversations.setArchived(chat.id, false)
        if let restored = conversations.chat(id: chat.id) { openChat(restored) }
    }
    func openProducts() { navigate(to: .products) }
    func openPreflight() { navigate(to: .preflight) }
    func openSkills() { navigate(to: .skills) }
    func openAutomations() { navigate(to: .automations) }
    func openPipelines() { navigate(to: .pipelines) }
    func openBrowser() { navigate(to: .browser) }
    func openPipeline(_ id: String) { navigate(to: .pipeline(id)) }

    // MARK: - Getting a fresh machine ready
    //
    // These are the readiness screen's buttons. Everything that can be done for the reader is done
    // for them; the one thing that cannot — signing in to an account — opens a terminal and says
    // so, instead of pretending a button could do it.

    /// - Parameter quietly: true when the app decided to do this itself at launch. The work is
    ///   identical; only the talking differs — nobody asked, so a success says nothing and a
    ///   refusal leaves the readiness screen to explain itself.
    @discardableResult
    func installEngine(quietly: Bool = false) async -> Bool {
        guard !installingEngine else { return false }
        // Claimed here, before the first await. Read it after one and the launch-time install and
        // a button press can both pass the guard on their way to the same directory.
        installingEngine = true
        defer { installingEngine = false }

        // Asked of the machine before anything is written. Installing means rsyncing over the
        // engine's directory and rewriting Claude Code's hooks; a worker mid-turn would find the
        // scripts it is about to call replaced underneath it. The engine outlives the app on
        // purpose, so "the app just started" proves nothing — this looks for the processes.
        if var busy = EngineBusy.blocker(instances: await client.readInstances()) {
            // Daemons an earlier run left behind are the engine's own, and nothing is working in
            // them: somebody who pressed "Install" gets the install, not a sentence about them. An
            // open session is different — somebody may be looking at it — so that one is asked
            // about on the readiness screen, with a button.
            if !quietly, busy.holders.isEmpty, busy.orphanSessions.isEmpty, !busy.leftovers.isEmpty {
                await endLeftovers(busy)
                if let still = await EngineBusy.waitUntilFree(
                    check: { [client] in EngineBusy.blocker(instances: await client.readInstances()) },
                    wait: { try? await Task.sleep(for: .milliseconds(250)) }, attempts: 12) {
                    busy = still
                } else {
                    return await installEngineNow(quietly: quietly)
                }
            }
            engineBlocker = busy
            if !quietly {
                toast = ToastMessage(
                    title: String(localized: "The engine was not updated"),
                    text: String(format: String(localized:
                        "The engine cannot be replaced while %@. Try again when the work is done."), busy.text),
                    kind: .error,
                    key: "engine.install",
                    actions: busy.holders.isEmpty && !busy.hasLeftovers ? []
                        : [ToastAction(title: String(localized: "Show what is holding it")) { [weak self] in
                            self?.openPreflight()
                        }])
            }
            return false
        }
        return await installEngineNow(quietly: quietly)
    }

    /// After a launch whose install was refused, try again whenever the engine is free.
    ///
    /// The install at launch was the only attempt. On a Mac where a run was supervised at that
    /// moment the engine stayed a version behind the app until the next launch, and the next
    /// launch met the same runs: after 1.15 the role pipelines it shipped ran on 1.14's engine.
    /// The rule about WHEN it may be replaced is unchanged — `installEngine` still asks the machine
    /// and refuses while anything holds it — this only keeps asking. Waiting while held costs a
    /// look at the instances; an install that was tried and failed waits longer each time, so a
    /// broken one is not reported every minute.
    func keepTryingEngineInstall() {
        guard engineRetryTask == nil else { return }
        engineRetryTask = Task { [weak self] in
            var failedWait: Duration = .seconds(60)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self else { return }
                switch EngineInstaller.state() {
                case .ready, .development, .unavailable:
                    self.engineRetryTask = nil
                    return
                case .stale, .notInstalled:
                    break
                }
                guard !self.installingEngine,
                      EngineBusy.blocker(instances: await self.client.readInstances()) == nil else { continue }
                if await self.installEngine(quietly: true) {
                    await self.refreshReadiness(depth: .free)
                    self.engineRetryTask = nil
                    return
                }
                try? await Task.sleep(for: failedWait)
                failedWait = min(failedWait * 2, .seconds(30 * 60))
            }
        }
    }

    private func installEngineNow(quietly: Bool) async -> Bool {

        let outcome = await EngineInstaller.install()
        note(.taskEdited, outcome.ok ? .info : .problem,
             outcome.ok ? "Движок встановлено" : "Не вдалося встановити движок",
             detail: outcome.log)
        // Nothing here repairs it — the engine is the app's own — so it is only reported. A Mac
        // without Apple's command line tools is not a failure of Bulava's: it is said, with the
        // button that installs them, and a report from every launch of every such Mac would bury
        // the failures nobody has explained.
        if !outcome.ok && !outcome.needsCommandLineTools {
            reportIncident(code: "engine.install_failed",
                           message: String(SkillsPanelBody.plainMessage(outcome.log).suffix(800)),
                           outcome: "not_attempted")
        }
        if outcome.ok && quietly { resolveToast(key: "engine.install"); return true }
        toast = engineInstallToast(for: outcome)
        return outcome.ok
    }

    /// What an install says in the corner when it is over. One key for the whole story, so "not
    /// updated" is replaced by "ready" where it stood.
    func engineInstallToast(for outcome: EngineInstaller.Outcome) -> ToastMessage {
        if outcome.ok {
            return ToastMessage(text: String(localized: "The engine is ready — night-shift works in the terminal too."),
                                kind: .success, key: "engine.install")
        }
        if outcome.needsCommandLineTools {
            return ToastMessage(title: String(localized: "The engine could not be installed"),
                                text: outcome.log, kind: .error, key: "engine.install",
                                actions: [ToastAction(title: String(localized: "Install command line tools")) { [weak self] in
                                    self?.installCommandLineTools()
                                }])
        }
        return ToastMessage(title: String(localized: "The engine could not be installed"),
                            // The installer's last word is usually the reason; all of it is
                            // under Details, for a bug report.
                            text: SkillsPanelBody.plainMessage(outcome.log)
                                .split(whereSeparator: \.isNewline).last.map(String.init)
                                ?? String(localized: "The installer stopped without saying why."),
                            kind: .error, key: "engine.install",
                            detail: outcome.log.isEmpty ? nil : outcome.log)
    }

    /// What is holding the engine, refreshed alongside readiness so the screen can offer a way
    /// through rather than only a reason.
    func refreshEngineBlocker() async {
        switch EngineInstaller.state() {
        case .stale, .notInstalled:
            engineBlocker = EngineBusy.blocker(instances: await client.readInstances())
        case .development, .ready, .unavailable:
            engineBlocker = nil
        }
    }

    /// Stop the work that holds the engine, then install it.
    ///
    /// The wall this ends: the engine is older than the app, so Bulava starts nothing until it is
    /// replaced — and replacing it was refused because a run was still supervised. Stopping that
    /// run from the other screen did not help either, because `night-shift stop` deliberately
    /// leaves the tmux session open and an open session holds the engine too. So the refusal named
    /// the run, and there was no way to act on the name.
    ///
    /// It is one press and it interrupts real work, so the screen asks first.
    func stopHolderAndInstallEngine() async {
        guard !installingEngine, !stoppingForEngine else { return }
        stoppingForEngine = true
        defer { stoppingForEngine = false }

        // Asked again here, not taken from the screen. What was drawn a minute ago may have
        // finished on its own, restarted under a new session, or been joined by a second run.
        await refreshEngineBlocker()
        let holders = engineBlocker?.holders ?? []

        for holder in holders {
            if let failure = await releaseProject(path: holder.projectPath, session: holder.session) {
                toast = ToastMessage(text: Self.engineHolderProblem(failure, name: holder.name),
                                     kind: .error)
                await refreshEngineBlocker()
                await refreshReadiness(force: true)
                return
            }
        }
        // Stopped is not the same as gone. The pump and the pipeline exit on their own next poll,
        // and installing inside that gap is refused for a process already on its way out. What is
        // left after that is left over for good — a daemon whose run is gone, a session nobody
        // closed — and those are the engine's own, so they are ended rather than reported.
        var stillHeld = await EngineBusy.waitUntilFree(
            check: { [client] in EngineBusy.blocker(instances: await client.readInstances()) },
            wait: { try? await Task.sleep(for: .milliseconds(250)) },
            attempts: holders.isEmpty ? 1 : 40)
        if let held = stillHeld, held.holders.isEmpty, held.hasLeftovers {
            await endLeftovers(held)
            stillHeld = await EngineBusy.waitUntilFree(
                check: { [client] in EngineBusy.blocker(instances: await client.readInstances()) },
                wait: { try? await Task.sleep(for: .milliseconds(250)) },
                attempts: 20)
        }
        engineBlocker = stillHeld
        if let stillHeld {
            // Something else holds it — another product's work, a review, a process with no run
            // left behind it. Naming it is the whole point; installing over it is not.
            toast = ToastMessage(
                text: String(format: String(localized:
                    "The engine cannot be replaced while %@. Try again when the work is done."),
                             stillHeld.text),
                kind: .error)
            await refreshReadiness(force: true)
            return
        }
        await installEngine()
        await refreshEngineBlocker()
        await refreshReadiness(force: true)
    }

    /// Ends what an earlier run left behind: its daemons, checked again just before each signal,
    /// and worker sessions no run accounts for.
    private func endLeftovers(_ blocker: EngineBusy.Blocker) async {
        let survivors = await EngineBusy.end(blocker.leftovers)
        for session in blocker.orphanSessions {
            _ = await client.killSession(session)
        }
        note(.taskEdited, survivors.isEmpty ? .info : .problem,
             survivors.isEmpty ? "Залишки попередніх запусків зупинено" : "Не всі залишки зупинились",
             detail: (blocker.leftovers.map { "\($0.name) (\($0.pid))" } + blocker.orphanSessions)
                .joined(separator: ", "))
    }

    /// Why the work could not be stopped, in the words that say what to do next.
    nonisolated static func engineHolderProblem(_ failure: ProjectRelease.Failure,
                                                name: String) -> String {
        switch failure {
        case .stopRefused(let detail):
            return detail.isEmpty
                ? String(format: String(localized: "Could not stop “%@”."), name)
                : String(format: String(localized: "Could not stop “%@”: %@"), name, detail)
        case .instanceRemains:
            return String(format: String(localized: "“%@” still counts as running. Try again in a moment."), name)
        case .sessionRemains:
            return String(format: String(localized: "“%@” stopped, but its session is still open."), name)
        }
    }

    /// The row under a message that stopped on a missing tool: the readiness screen's own install,
    /// for a tool it knows the formula of. Nothing for any other name.
    func installMissingTool(_ tool: String) {
        guard let formula = StartRefusal.brewFormula(forTool: tool) else { return }
        installWithHomebrew([formula])
    }

    /// Runs Homebrew in a terminal the reader can watch. Installing packages silently, in the
    /// background, on someone's machine is not something this app does.
    func installWithHomebrew(_ names: [String], cask: Bool = false) {
        let brew = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
            .first { FileManager.default.fileExists(atPath: $0) }
        guard let brew else {
            toast = ToastMessage(text: String(localized: "Homebrew is not installed on this Mac."),
                                 kind: .error)
            if let url = URL(string: "https://brew.sh") { NSWorkspace.shared.open(url) }
            return
        }
        // `brew install` would work out on its own that these are casks, but saying so is what
        // keeps a formula of the same name from being installed instead.
        let flag = cask ? "--cask " : ""
        runInTerminal("\(brew) install \(flag)\(names.joined(separator: " "))")
    }

    /// Apple's own installer for its command line tools, which git and python3 come with.
    ///
    /// It is macOS's dialog, and this only asks for it: the tools take minutes to arrive, the
    /// readiness screen reads itself again when Bulava comes back to the front, and the button
    /// stays while they are missing — a dialog dismissed with «Not Now» can be asked for again.
    /// xcode-select says when it put the dialog up; anything else it says («already installed»,
    /// «no install could be requested») is the reason nothing appeared, and is shown as it was said.
    func installCommandLineTools() {
        Task { [weak self] in
            let result = await Shell.run("/usr/bin/xcode-select --install 2>&1", timeout: 30)
            if let card = Self.commandLineToolsCard(xcodeSelectSaid: result.combined) { self?.toast = card }
        }
    }

    /// What Bulava adds to xcode-select's answer: nothing when it put macOS's dialog up — the dialog
    /// is the answer, and whether the tools were installed there or the dialog was cancelled is
    /// read off the disk the next time readiness looks — and xcode-select's own words when it did not.
    static func commandLineToolsCard(xcodeSelectSaid output: String) -> ToastMessage? {
        let said = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.contains("install requested") else { return nil }
        return ToastMessage(title: String(localized: "macOS did not start the installation"),
                            text: said.split(whereSeparator: \.isNewline).last.map(String.init)
                                ?? String(localized: "The installer stopped without saying why."),
                            kind: .error)
    }

    func signIn(command: String) {
        runInTerminal(command)
    }

    /// The newer Codex, installed where the old one was, in a Terminal he can watch. The menu
    /// picks up its models on the next refresh — no Bulava release involved.
    func updateCodex(command: String) {
        runInTerminal(command)
    }

    /// Opens Terminal and types the command in.
    ///
    /// This needs permission to control Terminal, which is asked for the first time it happens and
    /// can be refused. A refusal used to be silent — the button simply did nothing, which is worse
    /// than not having the button. So a failure hands the command over instead, and it is on the
    /// clipboard by the time the message is read.
    private func runInTerminal(_ command: String) {
        if let terminalRunner { terminalRunner(command); return }
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\")
                             .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        Task { [weak self] in
            let result = await Shell.run("/usr/bin/osascript -e \"$1\" 2>&1", args: [script], timeout: 30)
            guard !result.ok else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            self?.toast = ToastMessage(
                text: String(format: String(localized: "Bulava could not open Terminal. The command is on your clipboard: %@"),
                             command),
                kind: .error)
        }
    }

    // MARK: - Attribution

    func productID(for task: BacklogTask) -> UUID? {
        if let id = task.productID, products.product(id: id) != nil { return id }
        if let pid = task.projectID, let p = products.product(forProjectID: pid) { return p.id }
        if let path = task.projectPath,
           let p = products.product(forProjectPath: path, projects: projects) { return p.id }
        return nil
    }

    func productID(for instance: SupervisorInstance) -> UUID? {
        products.product(forProjectPath: instance.projectPath, projects: projects)?.id
    }

    // MARK: - Tasks by product

    func tasks(for productID: UUID) -> [BacklogTask] {
        backlog.tasks.filter { self.productID(for: $0) == productID }
    }

    func openTasks(for productID: UUID) -> [BacklogTask] {
        tasks(for: productID)
            .filter { !isFinished($0) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func isFinished(_ task: BacklogTask) -> Bool {
        task.state == .merged || task.state == .approved || task.state == .closed
    }

    func isFinished(taskID: UUID) -> Bool {
        guard let t = backlog.task(id: taskID) else { return true }
        return isFinished(t)
    }

    func state(forProductID id: UUID) -> WorkState? {
        var states = openTasks(for: id).map { task in
            workState(of: task)
        }

        if let instance = liveInstance(forProductID: id) {
            switch instance.phase {
            case .awaitingDecision, .blocked:
                states.append(.needsAnswer)
            case .pausedForLimit:
                states.append(.paused)
            case .offline:

                states.append(.paused)
            case .stalled:

                states.append(.needsAnswer)
            case .done, .idle:
                break
            case .starting, .working, .reviewing:
                states.append(instance.pendingQuestion != nil ? .needsAnswer : .running)
            }
        }

        for item in workItems.items(forProductID: id) where state(of: item) == .partial {
            states.append(.partial)
        }
        // Runs of its automations count like any other work of the product: a question one of
        // them is holding is a question waiting in this product, whether or not its chat is listed.
        if let automation = automationState(forProductID: id) { states.append(automation) }
        guard !states.isEmpty else { return nil }
        let order: [WorkState] = [.needsAnswer, .stopped, .partial, .failed, .reportReady,
                                  .running, .paused, .planned]
        return order.first { states.contains($0) } ?? states.first
    }

    func reportsWaiting(forProductID id: UUID) -> Int {
        openTasks(for: id).filter { $0.state == .review }.count
    }

    func liveInstance(forProductID id: UUID) -> SupervisorInstance? {
        guard let product = products.product(id: id) else { return nil }
        let paths = product.allProjectIDs.compactMap { projects.project(id: $0)?.path }
        for path in paths {
            if let inst = liveInstance(forProjectPath: path) { return inst }
        }
        return nil
    }

    // MARK: - History

    func history(for productID: UUID) -> [HistoryItem] {
        tasks(for: productID)
            .filter { isFinished($0) }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { task in
                HistoryItem(
                    id: task.id,
                    title: task.title,
                    finishedAt: task.finalizingSince ?? task.updatedAt,
                    summary: conversations.closingLine(taskID: task.id) ?? task.detail,
                    hasReport: reportPaths[task.id] != nil,
                    outcome: task.lastOutcome,
                    closedByYou: task.state == .closed)
            }
    }

    // MARK: - Queue projection ("Now and next")

    func nowAndNext(for productID: UUID) -> [BacklogTask] {

        let open = openTasks(for: productID).filter { !$0.isNote }

        let live = open.filter { task in
            switch workState(of: task) {
            case .running, .needsAnswer, .paused: return true

            case .planned, .reportReady, .partial, .failed, .stopped, .done: return false
            }
        }
        let liveIDs = Set(live.map(\.id))
        let queued = open
            .filter { !liveIDs.contains($0.id) }
            .filter { workState(of: $0) == .planned }
            .sorted { a, b in
                a.priority != b.priority ? a.priority < b.priority : a.createdAt < b.createdAt
            }
        return live + queued
    }

    // MARK: - The product sheet

    func beginNewProduct() { productSheet = .newProduct }

    func beginAddingResource(to productID: UUID) { productSheet = .addResource(productID: productID) }

    // MARK: - Product lifecycle

    func beginRenaming(_ product: Product) { renamingProductID = product.id }

    /// "Remove product" asks first. It used to act on the click: 14 Oct a product went with a run
    /// still working in it, and its chat came back only by editing the app's files by hand.
    func askToRemoveProduct(_ product: Product) { removingProductID = product.id }

    /// What the question under "Remove …?" says: where the chats go, and whether work is running.
    func removalNote(for product: Product) -> String {
        var note = String(localized: "Its chats leave the list. Undo brings them back, and so does adding the same folder again.")
        if liveInstance(forProductID: product.id) != nil {
            note += "\n\n" + String(localized: "A task is working in it right now. It keeps working; bring the product back to see it.")
        }
        return note
    }

    /// Takes the product off the list. Its chats, their history and anything still running stay as
    /// they are, so Undo — or adding the same folder again — gives back exactly what was there.
    func removeProduct(_ product: Product) {
        let wasSelected = route.productID == product.id
        products.remove(product.id)
        pendingProposals[product.id] = nil
        if wasSelected {
            if let next = products.sorted.first { route = .product(next.id) } else { route = .products }
        }
        let id = product.id
        toast = ToastMessage(text: String(format: String(localized: "Removed %@"), product.name),
                             kind: .success,
                             actions: [ToastAction(title: String(localized: "Undo")) { [weak self] in
                                 self?.undoRemoveProduct(id)
                             }])
    }

    func undoRemoveProduct(_ id: UUID) {
        guard let product = products.restore(id) else { return }
        route = .product(product.id)
    }

    /// A folder added again after its product was removed: the chats that worked in it come with it,
    /// together with the automations that ran there. Returns how many chats came back.
    @discardableResult
    func adoptRemovedProducts(into product: Product) -> Int {
        var moved = 0
        for old in products.removedProducts(sharingProjects: Set(product.allProjectIDs)) {
            moved += conversations.moveChats(from: old.id, to: product.id)
            for automation in automations.automations where automation.productID == old.id {
                automations.update(automation.id) { $0.productID = product.id }
            }
            products.forgetRemoved(old.id)
        }
        return moved
    }

    /// How long a removed product waits to be undone before its history is let go.
    static let removedProductKeep: TimeInterval = 30 * 24 * 3600

    func expireRemovedProducts(now: Date = Date()) {
        for id in products.expireRemoved(before: now.addingTimeInterval(-Self.removedProductKeep)) {
            conversations.removeAll(for: id)
        }
    }

    // MARK: - Product resources

    struct ResolvedResource: Identifiable {
        var id: UUID
        var resource: ProductResource
        var project: Project?
        var isLive: Bool
    }

    func tasks(ofProduct productID: UUID?) -> [BacklogTask] {
        guard let productID else { return backlog.tasks }
        return backlog.tasks.filter { self.productID(for: $0) == productID }
    }

    func productProjects(_ productID: UUID?) -> [Project]? {

        guard let scope = scope(forProductID: productID) else { return nil }
        return scope.all
    }

    func resources(for product: Product) -> [ResolvedResource] {
        product.resources.map { r in
            let project = r.projectID.flatMap { projects.project(id: $0) }
            let live = project.map { liveInstance(forProjectPath: $0.path) != nil } ?? false
            return ResolvedResource(id: r.id, resource: r, project: project, isLive: live)
        }
    }

    // MARK: Folders that turned out to be workspaces

    /// Look over a product's folders for one that is really a workspace.
    ///
    /// Products connected before Bulava knew the difference still hold the container itself, and a
    /// run in one cannot start — the engine refuses it, correctly, and the director is left with a
    /// refusal and no way to act on it. This is that way: found once when the product is opened, off
    /// the main actor, and offered as something to press.
    func findWorkspaceResources(in product: Product) async {
        let folders: [(UUID, String)] = product.resources.compactMap { resource in
            guard let id = resource.projectID, let project = projects.project(id: id) else { return nil }
            return (resource.id, project.path)
        }
        guard !folders.isEmpty else { return }
        for (resourceID, path) in folders {
            let connection = await WorkspaceScan.connection(for: path)
            if connection.isExpansion { workspaceResources[resourceID] = connection }
        }
    }

    /// Connect a workspace's repositories one by one, and let go of the workspace itself.
    ///
    /// The folder is only disconnected, never touched on disk — including a `.git` a failed start
    /// may have left in it. Whose repository that is cannot be known from here, and a product
    /// screen is not the place to find out by deleting it.
    func connectRepositoriesInside(resourceID: UUID, productID: UUID) {
        guard let product = products.product(id: productID),
              let container = product.resources.first(where: { $0.id == resourceID }),
              let connection = workspaceResources[resourceID], connection.isExpansion else { return }

        // The container's access policy is the director's decision about that whole tree. Expanding
        // it must not quietly turn "ask before editing" into write access to fifteen repositories.
        let access = container.access
        let containerProjectID = container.projectID
        var added: [UUID] = []

        for folder in connection.folders {
            let project = projects.add(path: folder.path)
            enrichProjectGit(project.id)
            added.append(project.id)
            guard !product.allProjectIDs.contains(project.id) else { continue }
            products.addResource(ProductResource(name: folder.name,
                                                 kind: project.kind == .unknown ? .folder : .repository,
                                                 access: access,
                                                 projectID: project.id),
                                 to: productID)
        }
        products.removeResource(resourceID, from: productID)
        workspaceResources[resourceID] = nil

        // A conversation bound to the folder that just stopped being a resource would keep starting
        // its worker there — in the one folder the engine now refuses.
        if let containerProjectID {
            rebindChats(inProduct: productID, awayFrom: containerProjectID, to: added.first)
        }
        toast = ToastMessage(text: String(format: String(localized: "Connected %lld repositories"),
                                          connection.folders.count), kind: .success)
    }

    /// Move conversations off a folder that is no longer part of the product.
    ///
    /// A chat remembers the folder it was started in, and it wins over the product's own resources
    /// every time a message is sent. Left alone, every old chat in a repaired product would keep
    /// launching its worker in the container — the one folder the engine now refuses — and the
    /// repair would look like it had done nothing.
    ///
    /// The engine session ids go with it. A Claude session and a Codex thread belong to the
    /// directory they were started in; carrying their ids into a different repository would resume
    /// a conversation about somebody else's files. The next message starts a session where the work
    /// actually is.
    func rebindChats(inProduct productID: UUID, awayFrom projectID: UUID, to replacement: UUID?) {
        let destination = replacement.flatMap { projects.project(id: $0) }
            ?? products.product(id: productID)?.defaultProjectID.flatMap { projects.project(id: $0) }

        for chat in conversations.chats(for: productID, includingAutomationRuns: false) {
            guard let session = chat.session else { continue }
            let boundToIt = session.primaryProjectID == projectID
                || projects.project(id: projectID).map {
                    Slug.canonicalPath($0.path) == Slug.canonicalPath(session.projectPath)
                } == true
            guard boundToIt else { continue }

            guard let destination else {
                // Nothing to move it to. Dropping the binding is still better than keeping one that
                // points at a folder the product no longer has: the next message picks a primary.
                conversations.updateSession(for: chat.id) { $0.primaryProjectID = nil }
                continue
            }
            conversations.bindSession(ChatSessionBinding(primaryProjectID: destination.id,
                                                         projectPath: destination.path),
                                      to: chat.id)
        }
    }
}

// MARK: - Readiness

extension AppModel {

    /// - Parameter depth: `.free` skips the two probes that spend quota and reuses their last
    ///   verdict. The background refresh passes it; anything a person or a dispatch is waiting on
    ///   asks for the full check.
    func refreshReadiness(force: Bool = false,
                          depth: PreflightRunner.Depth = .full) async {
        if !force, let checked = readinessCheckedAt, Date().timeIntervalSince(checked) < 1200 { return }
        // The unit tests run inside this very application. Their launch, and their twenty-minute
        // loop, must not turn into paid calls — that was ~105 test runs a week, each buying a
        // Claude turn and a Codex turn. A test that wants the real check asks for `.full`.
        if depth == .free, PreflightRunner.isTestHost { readinessCheckedAt = Date(); return }
        readinessChecking = true
        await readiness.run(model: self, depth: depth)
        await refreshEngineBlocker()
        readinessChecking = false
        readinessCheckedAt = Date()
        liftResolvedReadinessHolds()
    }

    private func liftResolvedReadinessHolds() {

        for task in backlog.tasks where !task.holds.isEmpty {
            let still = task.holds.filter { holdStillApplies($0, for: task) }
            guard still.count != task.holds.count else { continue }

            if still.isEmpty {
                backlog.setHolds(task.id, [])
                backlog.setExternalBlocker(task.id, nil)
                if let productID = productID(for: task) {
                    conversations.postEventOnce(
                        String(format: String(localized: "Everything “%@” needs is in place — starting it."), task.title),
                        productID: productID, tone: .neutral, taskID: task.id)
                }

                if task.autoResume, let fresh = backlog.task(id: task.id), fresh.state == .ready {
                    dispatch(task: fresh, userInitiated: false)
                }
            } else {

                backlog.setHolds(task.id, still)
                backlog.setExternalBlocker(task.id, still.map(\.sentence).joined(separator: " · "))
            }
        }

        let prefix = String(localized: "Waiting on: ").trimmingCharacters(in: .whitespaces)
        for task in backlog.tasks where task.holds.isEmpty {
            guard let blocker = task.externalBlocker, blocker.hasPrefix(prefix) else { continue }
            let reasons = PreflightRunner.reasonsBlockingDispatch(
                summary: readiness.summary,
                deliversPullRequest: deliversPullRequest(task),
                needsAppDriving: task.surfaceVisual)
            guard reasons.isEmpty else { continue }
            backlog.setExternalBlocker(task.id, nil)
            if let productID = productID(for: task) {
                conversations.postEventOnce(
                    String(format: String(localized: "Everything “%@” needs is in place — starting it."), task.title),
                    productID: productID, tone: .neutral, taskID: task.id)
            }
        }
    }

    func holdStillApplies(_ hold: TaskHold, for task: BacklogTask) -> Bool {
        let fm = FileManager.default
        let path = hold.path.isEmpty ? (task.projectPath ?? "") : hold.path
        switch ReadinessGap.Kind(rawValue: hold.kind) {
        case .folderMissing:
            var isDir: ObjCBool = false
            return !(fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue)
        case .folderUnreadable:
            return !fm.isReadableFile(atPath: path)
        case .nowhereToWrite:

            guard let project = projects.project(path: path) else { return true }
            let writable = products.products.contains { $0.writableProjectIDs.contains(project.id) }
            return !writable
        case .missingTool:
            guard readinessCheckedAt != nil else { return true }
            return PreflightRunner.reasonsBlockingDispatch(
                summary: readiness.summary,
                deliversPullRequest: deliversPullRequest(task),
                needsAppDriving: task.surfaceVisual).contains(hold.what)
        default:

            return false
        }
    }

    func blockedByReadiness(task: BacklogTask) -> Bool {

        guard readinessCheckedAt != nil else {
            if !readinessChecking { Task { await refreshReadiness(force: true) } }
            if let productID = productID(for: task) {
                conversations.postEventOnce(
                    String(localized: "Checking what Bulava needs before starting — one moment."),
                    productID: productID, tone: .neutral, taskID: task.id)
            }
            return true
        }

        let reasons = PreflightRunner.reasonsBlockingDispatch(
            summary: readiness.summary,
            deliversPullRequest: deliversPullRequest(task),
            needsAppDriving: task.surfaceVisual)
        guard !reasons.isEmpty else { return false }

        let joined = reasons.joined(separator: " · ")

        let blocker = String(format: String(localized: "Waiting on: %@"), joined)
        if task.externalBlocker != blocker {
            backlog.setExternalBlocker(task.id, blocker)
            if let productID = productID(for: task) {
                conversations.postEventOnce(
                    String(format: String(localized: "Cannot start work yet — %@"), joined),
                    productID: productID, tone: .attention, taskID: task.id)
            }
            toast = ToastMessage(text: String(localized: "Bulava is not ready to work — open Check readiness"),
                                 kind: .error)
        }
        return true
    }

    func deliversPullRequest(_ task: BacklogTask) -> Bool {
        guard let projectID = task.projectID, let project = projects.project(id: projectID) else {
            return false
        }
        return project.deliveryMode == .client
    }
}

// MARK: - What is actually waiting on the director

extension AppModel {

    struct PendingDecision: Identifiable, Sendable {
        var id: UUID
        var title: String
        var productName: String

        var needs: [String]
        var outcome: String?

        var hasRealReason: Bool = true
    }

    nonisolated static func hasStopped(_ task: BacklogTask) -> Bool {
        switch task.state {
        case .review, .blocked, .failed: return true
        default: return false
        }
    }

    func pendingDecisions() async -> [PendingDecision] {
        var out: [PendingDecision] = []
        for task in backlog.tasks where task.state == .blocked {
            let product = productID(for: task).flatMap { products.product(id: $0) }
            var needs: [String] = []
            if let runID = task.boundRunID {
                let findings = await client.runFindings(runID: runID)
                needs = findings
                    .filter { ["blocker", "needs_scope", "needs-user"].contains($0.cls.lowercased()) }
                    .map(\.text)
            }

            if needs.isEmpty, let path = task.projectPath,
               let reason = await client.reviewReason(slug: Slug.forPath(path)) {
                needs = [reason]
            }

            if needs.isEmpty, let blocker = task.externalBlocker { needs = [blocker] }
            var explained = !needs.isEmpty
            if needs.isEmpty, task.lastOutcome != nil {
                needs = [String(localized: "The run stopped and did not say why in a form I can read. What it did is in the report.")]
                explained = false
            }
            out.append(PendingDecision(id: task.id, title: task.title,
                                       productName: product?.name ?? "",
                                       needs: needs, outcome: task.lastOutcome,
                                       hasRealReason: explained))
        }
        return out
    }
}

// MARK: - Work items in the conversation

extension AppModel {

    func openItems(for productID: UUID) -> [WorkItem] {
        workItems.items(forProductID: productID)
            .filter { !isItemFinished($0) }
            .sorted(by: WorkItemStore.precedes)
    }

    func openItems(inChat chatID: UUID?, productID: UUID) -> [WorkItem] {
        let home = homeChatID(for: productID)
        return openItems(for: productID).filter { owningChat($0.chatID, home: home) == chatID }
    }

    func looseTasks(inChat chatID: UUID?, productID: UUID) -> [BacklogTask] {
        looseTasks(for: productID).filter { chatShowing($0, productID: productID) == chatID }
    }

    func chatShowing(_ task: BacklogTask, productID: UUID) -> UUID? {
        let asked = workItems.item(forStreamID: task.id)?.chatID ?? task.chatID
        return owningChat(asked, home: homeChatID(for: productID))
    }

    private func owningChat(_ asked: UUID?, home: UUID?) -> UUID? {
        guard let asked, conversations.chat(id: asked) != nil else { return home }
        return asked
    }

    private func homeChatID(for productID: UUID) -> UUID? {
        let mine = conversations.chats.filter { $0.productID == productID }
        let live = mine.filter { !$0.archived }
        return (live.isEmpty ? mine : live).min { $0.createdAt < $1.createdAt }?.id
    }

    func looseTasks(for productID: UUID) -> [BacklogTask] {
        openTasks(for: productID).filter { workItems.item(forStreamID: $0.id) == nil }
    }

    func openItemReport(_ item: WorkItem) {
        let tasks = streamTasks(of: item)
        guard !tasks.isEmpty else {
            toast = ToastMessage(text: String(localized: "No report yet for this task"), kind: .info)
            return
        }
        guard item.isMultiStream else { openReport(tasks[0]); return }
        guard !preparingReport.contains(item.id) else { return }
        markPreparing(item.id)
        Task {
            let url = await renderItemReport(item)
            clearPreparing(item.id)
            guard let url else {
                toast = ToastMessage(text: String(localized: "Could not build the report"), kind: .error)
                return
            }
            reportViewer = ReportViewer(taskID: nil, itemID: item.id, title: item.title,
                                        htmlURL: url, isVideo: false)
        }
    }

    /// The one report of a piece of work with several streams, written to disk. The Mac's report
    /// window and the phone both open what this returns.
    func renderItemReport(_ item: WorkItem) async -> URL? {
        let key = String(item.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let delivered = deliveredStreamCount(item)
        let failed = failedStreamCount(item)
        var sections: [ReportHTML.ItemSection] = []
        for (index, stream) in item.streams.enumerated() {
            guard let task = backlog.task(id: stream.id) else { continue }
            sections.append(await itemSection(number: index + 1, stream: stream, task: task))
        }
        return await client.renderItemReport(
            itemKey: key, title: item.title, productName: products.product(id: item.productID)?.name ?? "",
            sections: sections, delivered: delivered, failed: failed,
            unfinished: item.streams.count - delivered - failed, missing: item.missingVariants,
            generatedAt: Fmt.stamp(Date()))
    }

    func openProductReport(productID: UUID) {
        guard let product = products.product(id: productID) else { return }
        guard hasFinishedWork(productID) else {
            toast = ToastMessage(text: String(localized: "Nothing has finished in this product yet"), kind: .info)
            return
        }
        guard !preparingReport.contains(productID) else { return }
        markPreparing(productID)
        Task {
            let url = await renderProductReport(productID: productID)
            clearPreparing(productID)
            guard let url else {
                toast = ToastMessage(text: String(localized: "Could not build the report"), kind: .error)
                return
            }
            reportViewer = ReportViewer(taskID: nil, itemID: productID,
                                        title: product.name, htmlURL: url, isVideo: false)
            note(.reportReady, .good, "Звіт по всій роботі: \(product.name)",
                 taskID: nil, link: .report(productID))
        }
    }

    private func finishedWork(_ productID: UUID) -> [BacklogTask] {
        tasks(for: productID)
            .filter { Self.hasStopped($0) || isFinished($0) }
            .sorted { ($0.dispatchedAt ?? $0.createdAt) > ($1.dispatchedAt ?? $1.createdAt) }
    }

    func hasFinishedWork(_ productID: UUID) -> Bool { !finishedWork(productID).isEmpty }

    /// Everything a product has been through, as one report on disk — the newest twenty pieces.
    func renderProductReport(productID: UUID) async -> URL? {
        guard let product = products.product(id: productID) else { return nil }
        let finished = finishedWork(productID)
        guard !finished.isEmpty else { return nil }
        let key = "product-" + String(productID.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let shown = Array(finished.prefix(20))
        var sections: [ReportHTML.ItemSection] = []
        for (index, task) in shown.enumerated() {
            let stream = WorkItem.Stream(id: task.id, title: task.title,
                                         projectName: name(of: task.projectPath) ?? "")
            sections.append(await itemSection(number: index + 1, stream: stream, task: task))
        }
        let delivered = sections.filter { $0.outcome == .delivered }.count
        let failed = sections.filter { $0.outcome == .failed }.count
        return await client.renderItemReport(
            itemKey: key,
            title: String(format: String(localized: "%@ — everything done so far"), product.name),
            productName: product.name, sections: sections,
            delivered: delivered, failed: failed, unfinished: sections.count - delivered - failed,
            missing: max(0, finished.count - shown.count),
            generatedAt: Fmt.stamp(Date()))
    }

    private func itemSection(number: Int, stream: WorkItem.Stream,
                             task: BacklogTask) async -> ReportHTML.ItemSection {
        let package = await loadReview(for: task)
        let ev = evidence(for: task, package: package)
        let manifest = await client.reportManifest(task8: task.reportKey)
        let state = workState(of: task)

        let outcome: ReportHTML.ItemSection.Outcome = switch state {
        case .reportReady, .done: .delivered
        case .failed:             .failed
        default:                  .unfinished
        }

        let hasResidue = !(ev?.criteria.isEmpty ?? true) || !(package?.findings.isEmpty ?? true)
        let absence: String? = {
            if manifest?.hasContent == true { return nil }

            if !task.wantsReport {
                return String(localized: "Groundwork: it brought the workspace to a known state. Its checks are below.")
            }
            switch state {
            case .failed:  return hasResidue
                ? String(localized: "This stream failed before it produced a result. The checks and the reviewer's notes below are what it left behind.")
                : String(localized: "This stream failed before it produced a result, and left nothing behind to look at.")
            case .running: return String(localized: "This stream was still running when the report was built.")
            case .planned: return String(localized: "This stream had not started yet.")
            default:       return String(localized: "This stream produced no before/after — nothing visual was captured.")
            }
        }()

        return ReportHTML.ItemSection(
            number: number,
            title: stream.title,
            projectName: stream.projectName.isEmpty ? (package?.projectName ?? "") : stream.projectName,
            outcome: outcome,
            stateLabel: String(localized: state.labelKey),
            gateBlocker: approvalBlocker(task: task, package: package),
            summary: manifest?.summary,
            manifest: manifest,
            assetPrefix: "\(task.reportKey)/",
            criteria: (ev?.criteria ?? []).map {
                ReportHTML.ItemSection.Criterion(name: $0.criterion, status: $0.status.rawValue,
                                                 command: $0.command, note: $0.note)
            },
            evidenceOverall: ev?.overallStatus.rawValue,
            commits: package?.commits ?? [],
            filesChanged: package?.changedFiles.count ?? 0,
            insertions: package?.insertions ?? 0,
            deletions: package?.deletions ?? 0,
            findings: package?.findings ?? [],
            absenceNote: absence)
    }

    func deliveredParts(of item: WorkItem) -> [BacklogTask] {
        streamTasks(of: item).filter { $0.state == .review || $0.state == .merged }
    }

    nonisolated static func aimOfRemark(parts: [UUID], explicit: UUID?) -> UUID? {
        if let explicit, parts.contains(explicit) || parts.isEmpty { return explicit }
        if let explicit { return explicit }
        if parts.count == 1 { return parts[0] }
        return nil
    }

    func beginAskingChangesOnItem(_ item: WorkItem, streamID: UUID? = nil) {
        let parts = deliveredParts(of: item)
        if let aim = Self.aimOfRemark(parts: parts.map(\.id), explicit: streamID),
           let aimed = parts.first(where: { $0.id == aim }) ?? backlog.task(id: aim) {
            beginAskingChanges(aimed); return
        }
        if parts.count > 1 {
            let names = parts.enumerated()
                .map { "\($0.offset + 1). \(partName($0.element, in: item))" }
                .joined(separator: "\n")
            postForemanText(String(format: String(localized: "Which part do you mean?\n%@"), names),
                            productID: item.productID)
            return
        }
        guard let target = parts.first ?? streamTasks(of: item).last else { return }
        beginAskingChanges(target)
    }

    func partName(_ task: BacklogTask, in item: WorkItem) -> String {
        if let stream = item.streams.first(where: { $0.id == task.id }) {
            if !stream.projectName.isEmpty { return stream.projectName }
            if !stream.title.isEmpty { return stream.title }
        }
        return task.title
    }

    func openVariantGallery(_ item: WorkItem) { variantGalleryItemID = item.id }
}

// MARK: - What a conversation may open

extension AppModel {

    /// The folders a conversation's paths may resolve to, read now: what the phone may open and
    /// link (MobileLink, LinkProjection) is decided on this, never on a kept answer — a folder
    /// disconnected a second ago is no longer one.
    func fileRoots(forProductID id: UUID?, chatID: UUID? = nil) -> [URL] {
        guard let id else { return [] }
        return computeFileRoots(forProductID: id, chatID: chatID)
    }

    /// The same, for drawing: asked by every Markdown block of every answer on screen, inside its
    /// body. Walking the backlog and asking the disk about each folder per block and per redraw was
    /// a visible part of opening a long chat (7 Dec), so the answer is kept for a few seconds. Only
    /// what a path in an answer is drawn as depends on it; opening it goes through the live check.
    func fileRootsForDrawing(forProductID id: UUID?, chatID: UUID? = nil) -> [URL] {
        guard let id else { return [] }
        let key = id.uuidString + (chatID?.uuidString ?? "")
        if let kept = fileRootsCache[key], Date().timeIntervalSince(kept.at) < 5 { return kept.roots }
        let roots = computeFileRoots(forProductID: id, chatID: chatID)
        if fileRootsCache.count > 200 { fileRootsCache.removeAll(keepingCapacity: true) }
        fileRootsCache[key] = (Date(), roots)
        return roots
    }

    private func computeFileRoots(forProductID id: UUID, chatID: UUID?) -> [URL] {
        var roots: [URL] = []

        if let product = products.product(id: id) {
            for resource in product.resources {
                guard let projectID = resource.projectID,
                      let project = projects.project(id: projectID),
                      !project.path.isEmpty else { continue }
                roots.append(URL(fileURLWithPath: project.path))
            }
        }

        for task in backlog.tasks where task.productID == id {
            roots.append(settings.paths.reportDir(task8: task.reportKey))
        }
        for item in workItems.items where item.productID == id {
            let key = String(item.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
            roots.append(settings.paths.reportDir(task8: key))
        }
        let productKey = "product-" + String(id.uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        roots.append(settings.paths.reportDir(task8: productKey))

        if let chatID, let session = conversations.chat(id: chatID)?.session {
            for path in session.reportPaths where !path.isEmpty {
                roots.append(URL(fileURLWithPath: path))
            }
        }

        return roots.filter { $0.path != "/" && FileManager.default.fileExists(atPath: $0.path) }
    }
}

// MARK: - Skills

extension AppModel {

    private func actionProjectPath(for skill: InstalledSkill, productID: UUID?) -> String? {
        if !skill.projectPath.isEmpty { return skill.projectPath }
        if skill.scope == .project {

            guard let productID, let path = skillProjectPath(productID) else { return nil }
            return path
        }
        if let productID, let path = skillProjectPath(productID) { return path }
        return projects.projects.first?.path
            ?? FileManager.default.homeDirectoryForCurrentUser.path
    }

    private func skillProjectPath(_ productID: UUID) -> String? {
        guard let product = products.product(id: productID) else { return nil }
        if let id = product.defaultProjectID, let p = projects.project(id: id), !p.path.isEmpty {
            return p.path
        }

        for resource in product.resources {
            guard let id = resource.projectID, let p = projects.project(id: id),
                  !p.path.isEmpty else { continue }
            return p.path
        }
        return nil
    }

    /// Where a product's slash commands come from: its primary folder first, then the others it
    /// holds. One place, so the Mac's composer and the phone's offer the same list.
    ///
    /// With a chat, "primary" is that chat's folder — the one its agent starts in, whose commands
    /// it will actually find — and not the product's default.
    func slashCommandRoots(for productID: UUID, chatID: UUID? = nil) -> SlashCommandCatalog.Roots {
        let product = products.product(id: productID)
        let primaryPath = chatFolder(productID: productID, chatID: chatID)
            .map { Slug.canonicalPath($0.path) }
        var seen = Set<String>()
        let added = (product?.resources ?? []).compactMap { resource -> URL? in
            guard let projectID = resource.projectID,
                  let project = projects.project(id: projectID) else { return nil }
            let path = Slug.canonicalPath(project.path)
            guard path != primaryPath, seen.insert(path).inserted else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return SlashCommandCatalog.Roots(
            primaryProject: primaryPath.map { URL(fileURLWithPath: $0, isDirectory: true) },
            addedProjects: added.sorted { $0.path < $1.path }
        )
    }

    func skillInventory(fast: Bool = false) async -> SkillInventory {
        await client.skillInventory(projectPaths: projects.projects.map(\.path), fast: fast)
    }

    func mcpInventory(fast: Bool = false) async -> MCPInventory {
        await client.mcpInventory(fast: fast)
    }

    func skillProjectPaths(_ productID: UUID) -> [String] {
        guard let product = products.product(id: productID) else { return [] }
        return product.resources.compactMap { resource in
            guard let id = resource.projectID, let p = projects.project(id: id),
                  !p.path.isEmpty else { return nil }
            return p.path
        }
    }

    @discardableResult
    func removeSkill(_ skill: InstalledSkill, productID: UUID?) async -> (ok: Bool, message: String) {
        guard let path = actionProjectPath(for: skill, productID: productID) else {
            let m = String(localized: "No project to act on.")
            toast = ToastMessage(text: m, kind: .error)
            return (false, m)
        }
        let r = await client.removeSkill(skill, projectPath: path)
        note(.taskEdited, r.ok ? .info : .problem,
             r.ok ? "Скіл «\(skill.name)» видалено" : "Не вдалося видалити скіл «\(skill.name)»",
             detail: r.message, projectPath: path)
        toast = ToastMessage(text: r.ok ? String(format: String(localized: "Deleted %@"), skill.name)
                                        : r.message,
                             kind: r.ok ? .success : .error)
        return r
    }

    @discardableResult
    func updateSkill(_ skill: InstalledSkill, productID: UUID?) async -> (ok: Bool, message: String) {
        guard let path = actionProjectPath(for: skill, productID: productID) else {
            let m = String(localized: "No project to act on.")
            toast = ToastMessage(text: m, kind: .error)
            return (false, m)
        }
        toast = ToastMessage(text: String(format: String(localized: "Updating %@ — it is re-audited first"),
                                          skill.name), kind: .info)
        let r = await client.updateSkill(skill, projectPath: path)
        note(.taskEdited, r.ok ? .info : .problem,
             r.ok ? "Скіл «\(skill.name)» оновлено" : "Оновлення скіла «\(skill.name)» не пройшло",
             detail: r.message, projectPath: path)
        toast = ToastMessage(text: r.ok ? String(format: String(localized: "Updated %@"), skill.name)
                                        : r.message,
                             kind: r.ok ? .success : .error)
        return r
    }
}
