import SwiftUI
import UniformTypeIdentifiers
import os

struct ConversationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.surfaceShown) private var surfaceShown
    let productID: UUID

    @State private var dropTargeted = false

    /// The thread's own scroll view, reached from here for what SwiftUI decides: a find jump, his
    /// own message taking him to the end. Following the end and keeping his place in every chat
    /// are the list's — see `ThreadList`.
    @State private var thread = ThreadListHandle()
    /// Find holds the thread on its result until his hand moves it.
    @State private var findHolds = false

    /// Find in this conversation. It belongs to the view and not to the model on purpose: it owns
    /// scrolling and focus, and it has to die with the thread it was searching.
    @State private var find = FindSession()
    @State private var findShown = false
    /// Counts the jumps that have settled on their message — see `FindMark.jump`.
    @State private var findJump = 0
    @FocusState private var findFocused: Bool

    private var product: Product? { model.products.product(id: productID) }

    private var chatID: UUID? { model.conversations.displayedChatID(for: productID) }
    /// An archived chat opened from Archives or search: shown for reading, never written to.
    private var archived: Chat? { model.conversations.viewedArchivedChat(for: productID) }
    private var entries: [ConversationEntry] {
        guard let chatID else { return [] }
        return model.visibleEntries(inChat: chatID)
    }
    private var phase: DirectChatPhase { model.directPhase(for: chatID) }
    private var activity: NowLine? { model.directActivity(for: chatID) }
    private var queueCount: Int { model.directQueueCount(for: chatID) }
    private var isFresh: Bool { entries.isEmpty }

    var body: some View {
        Group {
            ZStack {
                Group {
                    if isFresh {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                invitation
                                footer
                            }
                            .frame(maxWidth: Metrics.readingWidth, alignment: .leading)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 30)
                            .padding(.top, 26)
                            .padding(.bottom, 24)
                        }
                    } else {
                        // The thread is AppKit's: one scroll view that knows where every row
                        // stands, measures each row once, and keeps what he reads where it is —
                        // see `ThreadList`.
                        // Read here, not inside the reader's closure: the body depends on it
                        // and hands the list over when the thread changes.
                        let chatThread = chatID.map { model.conversations.thread(inChat: $0) }
                        let revision = chatThread?.revision ?? -1
                        let message = threadMessage
                        let footerRow = threadFooter
                        GeometryReader { geometry in
                            ThreadList(chatID: chatID, thread: chatThread, revision: revision,
                                       message: message, estimate: Self.estimate, footer: footerRow,
                                       insets: geometry.safeAreaInsets,
                                       environment: rowEnvironment, handle: thread,
                                       places: model.threadPlaces,
                                       onHandScroll: { on in if on { findHolds = false } })
                                .ignoresSafeArea(.container, edges: .vertical)
                        }
                    }
                }
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        WorkCopyBar(chatID: chatID)
                        findLayer()
                    }
                }

                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let archived {
                        ArchivedChatBar(chat: archived)
                    } else {
                        Composer(productID: productID)
                    }
                }

                if dropTargeted { fileDropOverlay }
            }
            // Not `dropDestination(for: URL.self)`: a dragged screenshot thumbnail carries no file
            // URL at all — the shot is still a promise on its way to the desktop — so that reading
            // saw an empty drop and refused it. Taking the item providers instead lets the PNG the
            // thumbnail really is carrying through.
            .onDrop(of: [.fileURL, .image], isTargeted: Binding(
                get: { dropTargeted },
                // An archived chat takes nothing: the files would wait in the live chat's draft,
                // out of sight, and the overlay would promise a message that cannot be sent.
                set: { dropTargeted = $0 && archived == nil })) { providers in
                guard archived == nil else { return false }
                return model.importDrop(providers, into: productID)
            }
            .animation(Motion.hover, value: dropTargeted)
            .environment(\.findMark, findMark)
            .environment(\.chatReadOnly, archived != nil)
            .task(id: chatID) {
                // Where the chat opens — its end, or where he was reading in it — is the list's
                // (`ThreadController.update`): it saw him leave.
                closeFind(focusComposer: false)
                model.syncDirectChats()
            }

            // The run's steps, from the engine's journal, for the line under the chat.
            .task(id: chatID) { await model.watchChatRun(chatID: chatID) }

            // ⌘F, ⌘G and ⇧⌘G come from the menu bar, which cannot see this view's state.
            .onChange(of: model.findOpenRequest) { _, _ in if surfaceShown { openFind() } }
            .onChange(of: model.findNextRequest) { _, _ in if surfaceShown { step(1) } }
            .onChange(of: model.findPreviousRequest) { _, _ in if surfaceShown { step(-1) } }

            .onChange(of: find.query) { _, _ in
                refreshFind()
                if let place = find.active { go(to: place) }
            }
            // An answer still being written grows the results under the reader. The cursor is
            // held by identity, so it stays on the very result they are standing on.
            .onChange(of: tailSignature) { _, _ in refreshFind() }
            // An explanation finishing adds words to a turn that is otherwise standing still,
            // so the counter has to be told about it the same way. Watching the assembled prose
            // rather than the store's count also catches "Explain again", which replaces one in
            // place; while nobody is searching it is empty and this costs nothing.
            .onChange(of: explainedProse) { _, _ in refreshFind() }

            .onChange(of: findShown) { _, shown in model.findBarOpen = shown }
            .onChange(of: find) { _, now in
                model.findPosition = now.places.isEmpty ? "" : "\((now.activeIndex ?? 0) + 1)/\(now.places.count)"
            }
            // Hidden under a section, the conversation lets go of what its leaving used to end: a
            // find bar open there would keep the keyboard and the menu's Find Next for a thread
            // nobody can see (20 Dec, review of the kept conversation).
            .onChange(of: surfaceShown) { _, shown in
                guard !shown else { return }
                closeFind(focusComposer: false)
                model.findBarOpen = false
            }
            .onDisappear {
                model.findBarOpen = false
            }

            // A working agent does not add entries — it grows the last one, and the status line
            // under it changes as it goes. Watching only the COUNT meant the thread sat still
            // while text streamed in below the fold, and every answer had to be scrolled to by
            // hand.
            // His own message takes him to the end, wherever he was; following the end otherwise
            // is the list's own business.
            .onChange(of: tailSignature) { old, new in
                guard old.prefix(36) == new.prefix(36), entries.last?.kind == .user else { return }
                thread.scrollToEnd()
            }
        }
    }

    /// Everything that can change the height of the thread without adding an entry: the last
    /// entry's own growth, the activity line, the queue, the phase.
    private var tailSignature: String {
        var parts = [chatID?.uuidString ?? "-", "\(entries.count)"]
        if let last = entries.last {
            parts.append("\(last.id):\(last.text.count):\(last.blocks.count):\(last.attachments.count)")
        }
        parts.append(activity?.key ?? "")
        parts.append(activity?.object ?? "")
        parts.append(activity?.detail ?? "")
        parts.append("\(phase)")
        parts.append("\(queueCount)")
        return parts.joined(separator: "|")
    }

    private var fileDropOverlay: some View {
        ZStack {
            Palette.content.opacity(0.72)
                .background(.ultraThinMaterial)
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .strokeBorder(Palette.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                .padding(18)
            VStack(spacing: 9) {
                Image(systemName: "doc.badge.plus")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(Palette.accentEmphasis)
                Text("Drop files to attach them")
                    .font(Typo.cardTitle)
                    .foregroundStyle(Palette.text)
                Text("They will be added to this message")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.textSecondary)
            }
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    // MARK: - Find in this conversation

    /// The bar sits in the thread's top safe area, so a result scrolled to lands below it instead
    /// of behind it. The gradient is the same trick the composer plays at the other end: the
    /// inset reserves the room, and the thread still passes under it as it scrolls.
    @ViewBuilder private func findLayer() -> some View {
        if findShown {
            FindBar(session: $find,
                    focused: $findFocused,
                    onStep: { delta in step(delta) },
                    onClose: { closeFind(focusComposer: true) })
                // Right-hand end of the reading column — the same edge the composer ends on, and
                // out of the way of the prose, which is set left.
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 30)
                .padding(.top, 12)
                .padding(.bottom, 10)
                .frame(maxWidth: Metrics.readingWidth + 60)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(colors: [Palette.content, Palette.content.opacity(0)],
                                   startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                )
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private var findMark: FindMark {
        guard findShown, let active = find.active else { return FindMark() }
        var mark = FindMark(query: find.query,
                            activeEntryID: active.entryID,
                            activeBlockID: active.blockID)
        // Only while Find holds the thread: a row built later, under his own scrolling, must
        // not pull him back to the phrase.
        mark.jump = findHolds ? findJump : 0
        if case .range(let occurrence) = active.mark { mark.activeOccurrence = occurrence }
        return mark
    }

    private func openFind() {
        withAnimation(Motion.arrive) { findShown = true }
        refreshFind()
        // ⌘F pressed a second time, with the bar already up and the caret back in the composer:
        // setting a focus flag that is already true changes nothing, so it is put down and taken
        // up again on the next turn of the loop.
        findFocused = false
        _Concurrency.Task { @MainActor in if surfaceShown { findFocused = true } }
    }

    private func closeFind(focusComposer: Bool) {
        guard findShown || !find.query.isEmpty else { return }
        withAnimation(Motion.arrive) { findShown = false }
        find.clear()
        findFocused = false
        findHolds = false
        if focusComposer { model.composerFocusRequest = UUID() }
    }

    private func refreshFind() {
        guard findShown, !find.query.isEmpty else {
            if !find.isEmpty { find.refresh([]) }
            // Nothing to stand on any more, so the thread goes back to following its own tail.
            // Without this, deleting the phrase left a live answer pinned and apparently frozen.
            if find.query.isEmpty { findHolds = false }
            return
        }
        find.refresh(ConversationFind.places(in: entries, query: find.query,
                                             explained: explainedProse))
    }

    /// What each turn's explanation panel is showing, for the index to walk with everything else
    /// on the page. Empty while nobody is searching — rendering every stored explanation to plain
    /// text costs more than the thread itself, and nothing needs it until a phrase is typed.
    private var explainedProse: [UUID: String] {
        guard findShown, !find.query.isEmpty else { return [:] }
        var out: [UUID: String] = [:]
        // Straight from the store: Find needs the words of the explanations there are, and the
        // full state — which fingerprints each turn's whole content to tell whether it went stale
        // — asked for every answer of a long thread on every streamed chunk held the window still.
        for entry in entries where entry.kind == .foreman {
            let brief = model.explanations.explanation(.turn(entry.id), .brief)?.text
            let steps = model.explanations.explanation(.turn(entry.id), .stepByStep)?.text
            guard brief != nil || steps != nil else { continue }
            let text = ConversationFind.explainedText(brief: brief, stepByStep: steps)
            if !text.isEmpty { out[entry.id] = text }
        }
        return out
    }

    /// To a result: its message under the find bar, then — for a phrase in prose — the phrase
    /// itself, put there by the text that holds it once the row is drawn (`ProseNSTextView.aim`).
    /// The list knows where every message stands, so the jump lands on the first try.
    private func go(to place: FindPlace) {
        findHolds = true
        let row = thread.row(entry: place.entryID, block: place.blockID)
        thread.scroll(toRow: row)
        guard place.inProse else { return }
        let target = place.scrollID
        _Concurrency.Task { @MainActor in
            for _ in 0..<25 {
                guard findHolds, find.active?.scrollID == target else { return }
                if thread.isPlaced(row) { break }
                try? await _Concurrency.Task.sleep(for: .milliseconds(40))
            }
            guard findHolds, find.active?.scrollID == target else { return }
            findJump += 1
        }
    }

    private func step(_ delta: Int) {
        guard findShown else { return }
        if let place = find.step(delta) { go(to: place) }
    }

    private static let log = Logger(subsystem: "app.bulava", category: "thread")

    // MARK: - Invitation

    private var invitation: some View {
        InviteState(
            systemImage: "moon.stars",
            title: Text("Start a Night Shift conversation"),
            message: "Write exactly as you would in the terminal. Follow-up messages stay in this chat, and you can resume it later.")
        .padding(.vertical, 60)
    }

    // MARK: - Rows

    /// A message as its row draws it. Each row's content carries what the thread's environment
    /// would have handed it — the list hosts every row on its own.
    private var threadMessage: (ConversationEntry, ThreadEntryPart?) -> AnyView {
        let mark = findMark
        let readOnly = archived != nil
        return { [model, productID] entry, part in
            // The parts of a long answer stand one under the other as its groups of blocks did;
            // the room under a message goes under its last part.
            AnyView(EntryView(entry: entry, productID: productID, part: part)
                .padding(.bottom, part.map { $0.role == .tail ? 22 : 0 } ?? 22)
                .modifier(ThreadColumn())
                .environment(model)
                .environment(\.findMark, mark)
                .environment(\.chatReadOnly, readOnly))
        }
    }

    /// The lines under the last message, as the list's last row.
    private var threadFooter: ThreadFooter {
        let mark = findMark
        let readOnly = archived != nil
        return ThreadFooter(revision: footerRevision, content: {
            AnyView(footer
                .modifier(ThreadColumn())
                .environment(model)
                .environment(\.findMark, mark)
                .environment(\.chatReadOnly, readOnly))
        })
    }

    /// What every row is drawn with besides its own message — see `ThreadList.environment`. Not
    /// whether the conversation is on screen: no row reads it, and with it every drawn row was handed
    /// its content again each time a section was opened and closed (24 Dec).
    private var rowEnvironment: String {
        let mark = findMark
        return "\(mark.query)|\(mark.activeEntryID?.uuidString ?? "-")|\(mark.activeBlockID ?? "-")|"
            + "\(mark.activeOccurrence ?? -1)|\(mark.jump)|\(archived != nil)"
    }

    /// The lines under the last message: the session's status, folders the check did not look
    /// at, and what to do now the turn has ended.
    @ViewBuilder private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !entries.contains(where: { $0.kind == .question }) {
                SessionStatusRow(phase: phase, activity: activity, queueCount: queueCount,
                                 degradation: model.directDegradation(for: chatID),
                                 run: chatID.flatMap { model.chatRuns[$0] })
                    .padding(.top, 12)
            }
            UncheckedFoldersRow(chatID: chatID)
            ChatOutcomeActions(chatID: chatID)
        }
    }

    /// What the lines under the last message show — not the answer growing above them: they were
    /// handed over and measured again on every streamed chunk for nothing. A change of their own
    /// size reaches the list anyway (`ThreadRowHost.onResize`).
    private var footerRevision: Int {
        var hasher = Hasher()
        hasher.combine(chatID)
        hasher.combine("\(phase)")
        hasher.combine(activity?.key)
        hasher.combine(activity?.object)
        hasher.combine(activity?.detail)
        hasher.combine(queueCount)
        hasher.combine(entries.last?.kind == .question)
        hasher.combine(entries.last?.turnFinished)
        return hasher.finalize()
    }

    /// A height to place a message at before it is drawn: its words at the column's width.
    /// Read from the byte counts, not the characters: counting characters walks every message
    /// of the chat on every streamed chunk (a profile, 23 Dec). Two bytes a letter, as Ukrainian
    /// and Russian take in UTF-8, give a height close enough to place a row before it is drawn.
    private static func estimate(_ entry: ConversationEntry) -> CGFloat {
        let bytes = max(entry.text.utf8.count, entry.blocks.reduce(0) { $0 + $1.text.utf8.count })
        return 70 + (CGFloat(bytes) / 190).rounded(.up) * 22 + CGFloat(entry.blocks.count) * 12
    }

}

/// Under the last answer, when the check after it did not look at the folder the work was done in.
///
/// The check runs in the chat's folder only. A chat left in the product's default folder whose agent
/// worked next door ends with nothing checked there and the changed repository never checked at all;
/// the review knew, and the screen said nothing. This says it, names the folder, and offers to check
/// it — or to move the chat there, so the next answer is checked where the work is.
private struct UncheckedFoldersRow: View {
    @Environment(AppModel.self) private var model
    let chatID: UUID?

    @State private var report: UncheckedFolders?
    @State private var pendingMove: UncheckedFolders.Folder?

    private var phaseActive: Bool { model.directPhase(for: chatID).isActive }
    private var chat: Chat? { chatID.flatMap { model.conversations.chat(id: $0) } }
    /// Read again when the turn ends, when something new is said, and when a check from here ends.
    private var refreshKey: String {
        let last = chatID.flatMap { model.conversations.entries(inChat: $0).last?.id.uuidString } ?? "-"
        return "\(chatID?.uuidString ?? "-")|\(phaseActive)|\(last)|\(model.elsewhereRevision)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Never empty. A view with nothing in it never appears in the thread's lazy stack, so a
            // task hung on it never runs — and the report it would load is the only thing that could
            // make it non-empty. The first version of this row showed nothing, ever, for that reason.
            Color.clear.frame(height: 0)
            if let report, report.needsAttention, !phaseActive, let chatID {
                VStack(alignment: .leading, spacing: 10) {
                    let unchecked = report.folders.filter { $0.result == nil }
                    if !unchecked.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.circle")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Palette.orange)
                                .padding(.top, 1)
                            Text(verbatim: headline(report, unchecked: unchecked))
                                .font(Typo.caption)
                                .foregroundStyle(Palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    ForEach(report.folders.filter { !$0.isSettled }) { folder in
                        folderRow(folder, report: report, chatID: chatID)
                    }
                }
                .padding(.top, 14)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: refreshKey) { report = await model.uncheckedFolders(chatID: chatID) }
        .confirmationDialog(Text(String(format: String(localized: "Move this chat to “%@”?"),
                                        pendingMove?.name ?? "")),
                            isPresented: Binding(get: { pendingMove != nil },
                                                 set: { if !$0 { pendingMove = nil } }),
                            titleVisibility: .visible, presenting: pendingMove) { folder in
            Button { move(to: folder) } label: { Text("Move") }
            Button(role: .cancel) { pendingMove = nil } label: { Text("Cancel") }
        } message: { folder in
            Text(String(format: String(localized: "The conversation stays here. The agent starts a new session in “%@” and gets the last messages of this chat. Its session in “%@” ends, along with anything it left running there."),
                        folder.name, report?.primaryName ?? ""))
        }
    }

    private func headline(_ report: UncheckedFolders, unchecked: [UncheckedFolders.Folder]) -> String {
        let names = unchecked.map(\.name).joined(separator: ", ")
        return report.primaryUntouched
            ? String(format: String(localized: "No checks ran: nothing changed in “%@”. The changes are in %@ and were not checked."),
                     report.primaryName, names)
            : String(format: String(localized: "The changes in %@ were not checked: the check after an answer runs only in “%@”."),
                     names, report.primaryName)
    }

    @ViewBuilder
    private func folderRow(_ folder: UncheckedFolders.Folder, report: UncheckedFolders,
                           chatID: UUID) -> some View {
        if model.checkingElsewhere[chatID]?.contains(folder.path) == true {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(verbatim: String(format: String(localized: "Checking “%@”…"), folder.name))
                    .font(Typo.caption)
                    .foregroundStyle(Palette.textTertiary)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if let result = folder.result {
                    Text(verbatim: result.sentence(folder: folder.name))
                        .font(Typo.caption)
                        .foregroundStyle(result.verdict == .failed ? Palette.orange : Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WrappingHStack(horizontalSpacing: 8, verticalSpacing: 8) {
                    if let log = folder.result?.log {
                        Button("Open log") { model.openCheckLog(log) }
                            .buttonStyle(.bulava(.secondary))
                    }
                    // Only while the run whose answer this is still holds its folder: a stopped run
                    // has nothing left to check from, and a press would only report that.
                    if report.canCheck {
                        Button {
                            check(folder, runID: report.runID, chatID: chatID)
                        } label: {
                            Text(verbatim: folder.result == nil
                                 ? String(format: String(localized: "Check “%@”"), folder.name)
                                 : String(localized: "Check again"))
                        }
                        .buttonStyle(.bulava(folder.result == nil ? .primary : .secondary))
                    }
                    // Moving is for a folder of the product's, in a chat that may move now.
                    if folder.projectID != nil, model.chatFolderLock(chatID: chatID) == nil {
                        Button {
                            pendingMove = folder
                        } label: {
                            Text(verbatim: String(format: String(localized: "Move the chat to “%@”"), folder.name))
                        }
                        .buttonStyle(.bulava(.secondary))
                        .help(Text("The next answer is then checked in that folder"))
                    }
                }
            }
        }
    }

    private func check(_ folder: UncheckedFolders.Folder, runID: String?, chatID: UUID) {
        Task { await model.checkElsewhere(chatID: chatID, folder: folder, runID: runID) }
    }

    private func move(to folder: UncheckedFolders.Folder) {
        pendingMove = nil
        guard let projectID = folder.projectID, let chat else { return }
        let chatID = chat.id, productID = chat.productID
        Task {
            if let problem = await model.chooseChatFolder(projectID, productID: productID, chatID: chatID) {
                model.toast = ToastMessage(text: problem, kind: .error)
            }
        }
    }
}

/// Under the last answer, once a turn has ended: everything to do about the result — merge or discard
/// a run's changes, mark it done or reviewed, make a report, open one. These used to live only in the
/// inspector (a 5-pt dot) or the top copy bar, so a finished chat looked like it offered nothing. The
/// list is decided by `AppModel.chatOutcomeActions` (tested there); this draws it. Shown whether or
/// not the chat ever asked a question — the status row above hides itself once it has.
private struct ChatOutcomeActions: View {
    @Environment(AppModel.self) private var model
    let chatID: UUID?
    @State private var working = false
    @State private var confirmingDiscard = false
    @State private var problem: String?

    private var chat: Chat? { chatID.flatMap { model.conversations.chat(id: $0) } }
    private var run: AutomationRun? { chat?.automationRunID.flatMap { model.automations.run(id: $0) } }
    private var copyIsLive: Bool { run?.workspaceID.flatMap { model.automations.copy(id: $0)?.isLive } ?? false }

    var body: some View {
        let actions = model.chatOutcomeActions(forChat: chatID)
        if let chatID, !actions.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                WrappingHStack(horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                        button(for: action, chatID: chatID)
                    }
                }
                .disabled(working)
                if let problem {
                    Text(verbatim: problem)
                        .font(Typo.caption)
                        .foregroundStyle(Palette.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .confirmationDialog(Text("Throw these changes away?"), isPresented: $confirmingDiscard,
                                titleVisibility: .visible) {
                Button("Discard changes", role: .destructive) { discard(chatID) }
                Button("Keep", role: .cancel) {}
            } message: {
                Text(copyIsLive
                     ? "The changes and their branch are deleted. Your folder is not touched."
                     : "The run is marked thrown away, and its branch is removed if it is still in your repo. Your folder is not touched.")
            }
        }
    }

    @ViewBuilder private func button(for action: AppModel.OutcomeAction, chatID: UUID) -> some View {
        switch action {
        case .merge(let into):
            Button(String(format: String(localized: "Merge into %@"), into)) { performMerge(chatID) }
                .buttonStyle(.bulava(.primary))
        case .markDone:
            Button("Done") { markDone() }
                .buttonStyle(.bulava(.primary))
                .help(Text("You have already merged or dealt with this. Marks it done so the next run is no longer held back."))
        case .discard:
            Button("Discard changes") { confirmingDiscard = true }
                .buttonStyle(.bulava(.danger))
        case .markReviewed:
            Button("Mark reviewed") { if let run { model.markRunSeen(run.id) } }
                .buttonStyle(.bulava(.secondary))
        case .createReport:
            Button("Create report") { model.generateChatReport(chatID: chatID) }
                .buttonStyle(.bulava(.secondary))
        case .openReport(let path):
            Button("Open report") {
                let questions = DecisionSet.load(besides: URL(fileURLWithPath: path))
                model.openChatReport(chatID: chatID, path: path, title: questions?.title ?? chat?.title ?? "")
            }
            .buttonStyle(.bulava(.secondary))
        case .writingReport:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Writing the report…")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.textTertiary)
            }
        }
    }

    private func performMerge(_ chatID: UUID) {
        working = true
        Task {
            problem = run != nil ? await model.mergeRun(run!.id) : await model.mergeChatCopy(chatID)
            working = false
        }
    }

    private func discard(_ chatID: UUID) {
        working = true
        Task {
            problem = run != nil ? await model.discardRun(run!.id) : await model.discardChatCopy(chatID)
            working = false
        }
    }

    private func markDone() {
        guard let run else { return }
        working = true
        Task {
            problem = await model.markRunHandled(run.id)
            working = false
        }
    }
}

private struct SessionStatusRow: View {
    let phase: DirectChatPhase
    let activity: NowLine?
    let queueCount: Int
    /// Working a hand short. The engine has always recorded this; until now nothing showed it, so
    /// a run continuing without Codex looked exactly like one that had both engineers on it.
    var degradation: String?
    /// The latest run of this chat, step by step, when the engine has journalled one.
    var run: ChatRun?

    /// "Work stopped" says THAT it stopped. When the engine said why — a review that needs a
    /// decision, a permission it was refused — the line says that instead of sending the reader
    /// up the thread to guess.
    private var label: String {
        if phase == .needsReview, case .waitingForYou(let why)? = run?.graph.overall,
           let why, !why.isEmpty {
            return String(format: String(localized: "Work stopped: %@"), RunNoteWording.interfaceText(why))
        }
        return phase.label
    }

    private var showsRun: Bool {
        guard let run, run.document != nil else { return false }
        if phase.isActive { return true }
        switch run.graph.overall {
        case .waitingForYou, .waitingForCodex, .waitingForLimit: return true
        default: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                if phase.isActive {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: phase.symbol)
                }
                // A refusal can be a page long — thirty repositories, each named (7 Dec). Under the
                // thread it is a line or four; the whole of it is in the notice that came with it,
                // with Copy, and here on hover. Unbounded, it outgrew its row while the lazy stack
                // still placed the row by its old height, and the text was drawn over the messages.
                Text(label)
                    .foregroundStyle(phase.isFailure ? Palette.red
                                     : phase.wantsAttention ? Palette.orange
                                     : Palette.textSecondary)
                    .lineLimit(4)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(label)
                if phase == .auditing {
                    Text(verbatim: "AUDIT")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Palette.accentEmphasis)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Palette.accentSoft))
                }
                Spacer(minLength: 0)
                if queueCount > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                        Text(String(localized: "Queued up"))
                        Text(verbatim: "\(queueCount)")
                    }
                    .foregroundStyle(Palette.textSecondary)
                }
            }
            if showsRun, let run {
                RunStrip(run: run)
                    .padding(.leading, 23)
            }
            if let activity, phase == .working {
                Text(activity.sentence)
                    .foregroundStyle(Palette.textFaint)
                    .lineLimit(2)
                    .padding(.leading, 23)
            }
            if let degradation, phase.isActive {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "person.fill.questionmark")
                    Text(degradation)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(Palette.textFaint)
                .padding(.leading, 23)
            }
        }
        .font(Typo.meta)
        .padding(.horizontal, phase.isActive || queueCount > 0 ? 10 : 0)
        .padding(.vertical, phase.isActive || queueCount > 0 ? 8 : 4)
        .background {
            if phase.isActive || queueCount > 0 {
                RoundedRectangle(cornerRadius: Metrics.radiusPanel, style: .continuous)
                    .fill(Palette.panel.opacity(0.75))
            }
        }
    }
}

// MARK: - An archived chat, read only

/// Takes the composer's place while an archived chat is open. The thread above stays readable;
/// the one way to write in it again is to bring it back first.
private struct ArchivedChatBar: View {
    @Environment(AppModel.self) private var model
    let chat: Chat

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "archivebox")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Palette.textSecondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("This chat is archived")
                    .font(Typo.body.weight(.semibold))
                    .foregroundStyle(Palette.text)
                Text("You can read it. Unarchive it to write here again.")
                    .font(Typo.caption)
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button { model.unarchiveChat(chat) } label: {
                Label { Text("Unarchive") } icon: { Image(systemName: "arrow.uturn.backward") }
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.bulava(.primary))
            .help(Text("Return this chat to the list and write in it again"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .fill(Palette.panel.opacity(0.92))
                .background(.ultraThinMaterial,
                            in: RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.radiusModal, style: .continuous)
                .strokeBorder(Palette.lineStrong, lineWidth: 1)
        )
        .floatingShadow()
        // The composer's own frame, so the thread above ends where it always does.
        .padding(.horizontal, 30)
        .padding(.top, 34)
        .padding(.bottom, 18)
        .frame(maxWidth: Metrics.readingWidth + 60)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(colors: [Palette.content.opacity(0), Palette.content],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        )
    }
}

private struct ChatReadOnlyKey: EnvironmentKey {
    static let defaultValue = false
}

private struct SurfaceShownKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// True inside an archived chat opened for reading. Controls that would write to the chat,
    /// answer for it or act on its work read this and stand down.
    var chatReadOnly: Bool {
        get { self[ChatReadOnlyKey.self] }
        set { self[ChatReadOnlyKey.self] = newValue }
    }

    /// False while the conversation is kept, hidden, under a section (ContentView's DetailSurface):
    /// what the menu bar sends a conversation — ⌘F, ⌘G — is not for one nobody can see.
    var surfaceShown: Bool {
        get { self[SurfaceShownKey.self] }
        set { self[SurfaceShownKey.self] = newValue }
    }
}




/// The reading column every row of the thread is set in.
private struct ThreadColumn: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: Metrics.readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 30)
    }
}
