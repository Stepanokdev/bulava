import SwiftUI
import Observation

@MainActor
@Observable
final class ConversationStore {
    private(set) var entries: [ConversationEntry] = [] {
        didSet { noteChange(from: oldValue) }
    }
    /// `entries(inChat:)` is asked for by every row that wants to know where it stands — whether
    /// it is the last thing he said, whether it can be taken back — and each time it filtered and
    /// sorted the whole history of every chat. Kept until the next change.
    @ObservationIgnored private var inChatCache: [UUID: [ConversationEntry]] = [:]
    private(set) var chats: [Chat] = [] {
        didSet { listCache.removeAll(keepingCapacity: true) }
    }
    /// A product's chats as the lists show them, until `chats` changes. The sidebar asks for every
    /// product's three lists each time it is drawn, and each asking filtered and sorted all of his
    /// thousands of chats: every click on Browser, Pipelines or a chat redrew the sidebar that way
    /// and held the main thread for a tenth of a second (20 Dec).
    private enum ListKind: Hashable { case open(runs: Bool), archived, runs }
    private struct ListKey: Hashable { let product: UUID; let kind: ListKind }
    @ObservationIgnored private var listCache: [ListKey: [Chat]] = [:]

    private func list(_ product: UUID, _ kind: ListKind, _ make: ([Chat]) -> [Chat]) -> [Chat] {
        // Read through the observed property every time, so a view that asks still depends on
        // `chats` and is redrawn when it changes, whether or not the answer came from the cache.
        let all = chats
        let key = ListKey(product: product, kind: kind)
        if let hit = listCache[key] { return hit }
        let made = make(all)
        listCache[key] = made
        return made
    }

    /// Where each entry and each chat stands in its array, by id. A row asking for its chat, the
    /// sidebar asking for each chat's phase, the feed updating each turn of a chat it opens: every
    /// one of them scanned the whole array, ten thousand entries in a long-used app, and a chat
    /// opening asked hundreds of times (7 Dec). A stale position is caught by comparing the id at
    /// it, and the map is rebuilt then — so nothing has to remember to keep it current.
    @ObservationIgnored private var entryAt: [UUID: Int] = [:]
    @ObservationIgnored private var chatAt: [UUID: Int] = [:]

    /// Which entry the next change of `entries` is, when it is one entry changed in place.
    @ObservationIgnored private var changedIndexHint: Int?

    /// One entry changed in place, compared alone (`noteChange`). Nothing is written when the
    /// change leaves it as it was.
    private func mutate(at i: Int, _ change: (inout ConversationEntry) -> Void) {
        var entry = entries[i]
        change(&entry)
        guard entry != entries[i] else { return }
        changedIndexHint = i
        entries[i] = entry
    }

    /// Set when the entries' ids moved — one added, removed or put elsewhere — and cleared by the
    /// rebuild. The map used to be rebuilt whenever an id was NOT in it, and the chat feed asks for
    /// ids that are not there on purpose, three past every turn, to find stale segments: every such
    /// miss rebuilt a map of ten thousand entries, and the window stood still for seconds (20 Dec).
    @ObservationIgnored private var entryAtStale = true

    private func entryIndex(_ id: UUID) -> Int? {
        if !entryAtStale {
            guard let i = entryAt[id] else { return nil }
            if i < entries.count, entries[i].id == id { return i }
        }
        entryAt = Dictionary(entries.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        entryAtStale = false
        return entryAt[id]
    }

    private func chatIndex(_ id: UUID) -> Int? {
        if let i = chatAt[id], i < chats.count, chats[i].id == id { return i }
        chatAt = Dictionary(chats.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        return chatAt[id]
    }

    private let file: JSONFile<[ConversationEntry]>
    private let history: ChatHistoryFiles
    private let historyMode: ChatHistoryFiles.Mode
    private let chatFile: JSONFile<[Chat]>
    /// The chats whose entries changed since the history was last written (nil: entries with no
    /// chat). Only their files are written (ChatHistoryFiles).
    @ObservationIgnored private var unsavedChats: Set<UUID?> = []
    /// Chats removed from the list for good in this run. The list is written in the background and
    /// merged with the file on disk there; a chat removed here and still on disk must not come back.
    @ObservationIgnored private var removedChatIDs: Set<UUID> = []

    init(fileURL: URL = AppSupport.file("conversations.json"),
         chatsURL: URL = AppSupport.file("chats.json")) {
        file = JSONFile<[ConversationEntry]>(url: fileURL)
        history = ChatHistoryFiles(legacy: fileURL)
        chatFile = JSONFile<[Chat]>(url: chatsURL)
        let loaded = history.load()
        historyMode = loaded.mode
        entries = loaded.entries
        unsavedChats = []
        chats = chatFile.load() ?? []
        adoptFinishedTurns()
        heal()
    }

    /// Every change used to empty the whole cache, so one new line in one chat made every row of
    /// every chat filter and sort the entire history again — on each streamed update. Only the chats
    /// whose entries differ are dropped now: every position that changed counts, with the chat it
    /// held before and the one it holds now, so an insert or a removal in the middle, which shifts
    /// everything after it, still drops every chat it touched. Unchanged entries share their
    /// storage, so comparing them is cheap.
    ///
    /// The same walk says which chats' files the next save writes, and whether the ids moved (the
    /// position map is then rebuilt once, at the next lookup).
    private func noteChange(from old: [ConversationEntry]) {
        let new = entries
        // One entry changed in place (`mutate(at:)`): only it is compared. Walking both arrays for
        // each of these was most of what a streaming answer cost the main thread — the feed sets
        // every turn of a long chat on each fold (20 Dec).
        if let i = changedIndexHint {
            changedIndexHint = nil
            if old.count == new.count, i < new.count {
                if old[i].id != new[i].id { entryAtStale = true }
                for entry in [old[i], new[i]] {
                    if let id = entry.chatID { unsavedChats.insert(id); inChatCache[id] = nil } else {
                        unsavedChats.insert(nil); inChatCache.removeAll(keepingCapacity: true)
                    }
                }
                return
            }
        }
        var touched: Set<UUID> = []
        var loose = false
        // What is the same at the start and at the end is not a change, however it moved: an entry
        // taken from the middle shifts everything after it by one, and compared position by position
        // every chat after it read as changed and had its file written again (review, 20 Dec).
        var head = 0
        let shortest = min(old.count, new.count)
        while head < shortest, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < shortest - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        let gone = old[head..<(old.count - tail)]
        let came = new[head..<(new.count - tail)]
        // Within what differs, the same entry on both sides, unchanged, is still not a change.
        let cameByID = Dictionary(came.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let goneByID = Dictionary(gone.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in gone where cameByID[entry.id] != entry {
            if let id = entry.chatID { touched.insert(id) } else { loose = true }
        }
        for entry in came where goneByID[entry.id] != entry {
            if let id = entry.chatID { touched.insert(id) } else { loose = true }
        }
        let idsMoved = old.count != new.count || zip(gone, came).contains { $0.id != $1.id }
        if idsMoved { entryAtStale = true }
        for id in touched { unsavedChats.insert(id) }
        if loose { unsavedChats.insert(nil) }
        guard !inChatCache.isEmpty else { return }
        if loose { inChatCache.removeAll(keepingCapacity: true); return }
        for id in touched { inChatCache[id] = nil }
    }

    /// Writes the files of the chats that changed, in the background, a couple of seconds after
    /// the last change (several changes inside that become one write per file); the app writes
    /// whatever is pending when it quits. A store whose history could not be moved to one file per
    /// chat writes its single file as before.
    private func persist() {
        switch historyMode {
        case .split:
            history.saveSoon(entries, chats: unsavedChats, delay: 2)
            unsavedChats.removeAll(keepingCapacity: true)
        case .single:
            file.saveSoon(entries, delay: 2)
        case .readOnly:
            break
        }
    }

    /// The chat list, written in the background: read, merged with what is on disk and written
    /// there, never on the main thread. It used to be all three, synchronously, on every new
    /// message and every touched chat — two megabytes each way on his Mac.
    private func persistChats() {
        let snapshot = chats
        let removed = removedChatIDs
        let url = chatFile.url
        CoalescedWrites.shared.scheduleUpdate(url, delay: 0.3) { current in
            let stored = current.flatMap { try? JSONDecoder.iso.decode([Chat].self, from: $0) } ?? []
            let merged = ConversationStore.merge(memory: snapshot, stored: stored.filter { !removed.contains($0.id) })
            return (try? JSONEncoder.iso.encode(merged)) ?? current
        }
    }

    nonisolated static func merge(memory: [Chat], stored: [Chat],
                                  removing doomed: Set<UUID> = []) -> [Chat] {
        var merged: [UUID: Chat] = [:]
        for chat in stored { merged[chat.id] = chat }
        for chat in memory {
            if let existing = merged[chat.id], existing.updatedAt > chat.updatedAt { continue }
            var chat = chat
            if chat.session == nil, let keep = merged[chat.id]?.session { chat.session = keep }
            merged[chat.id] = chat
        }
        for id in doomed { merged.removeValue(forKey: id) }
        return merged.values.sorted { $0.createdAt < $1.createdAt }
    }

    private func heal() {
        let known = Set(chats.map(\.id))
        let loose = entries.filter { $0.chatID == nil || !known.contains($0.chatID!) }
        defer { pruneEmptyChats() }
        guard !loose.isEmpty else { return }
        var made = 0
        for productID in Set(loose.map(\.productID)) {
            let mine = loose.filter { $0.productID == productID }.sorted { $0.at < $1.at }
            let seed = mine.first { $0.kind == .user }?.text ?? mine.first?.text ?? ""
            let chat = Chat(productID: productID,
                            title: seed.isEmpty ? String(localized: "Earlier") : Chat.title(from: seed),
                            createdAt: mine.first?.at ?? Date(),
                            updatedAt: mine.last?.at ?? Date(),
                            firstMessage: seed)
            chats.append(chat)
            let ids = Set(mine.map(\.id))
            for i in entries.indices where ids.contains(entries[i].id) { entries[i].chatID = chat.id }
            made += 1
        }
        if made > 0 { persist(); persistChats() }
    }

    private func pruneEmptyChats() {
        let used = Set(entries.compactMap(\.chatID))
        // A new chat he has already set to work in a copy, or to go through a pipeline, or in a
        // folder of his choosing, carries a choice of his: kept, so the first message still goes
        // where and how he said. A binding with a session or a report in it is not that: an empty
        // chat that only remembers a run is not history.
        let empty = chats.filter {
            !used.contains($0.id) && !$0.wantsCopy && $0.pipelineID == nil
                && $0.session?.isOnlyAChosenFolder != true
        }
        guard !empty.isEmpty else { return }

        let doomed = Set(empty.map(\.id))
        removedChatIDs.formUnion(doomed)
        chats.removeAll { doomed.contains($0.id) }
        persistChats()
    }

    // MARK: - Chats

    /// His conversations in this product. Automation runs are not among them: they have their
    /// own screen, and anything that asks what is WAITING passes `includingAutomationRuns`.
    func chats(for productID: UUID) -> [Chat] {
        chats(for: productID, includingAutomationRuns: false)
    }

    func chats(for productID: UUID, includingAutomationRuns: Bool) -> [Chat] {
        list(productID, .open(runs: includingAutomationRuns)) { all in
            all.filter { $0.productID == productID && !$0.archived
                         && (includingAutomationRuns || !$0.isAutomationRun) }
                .sorted { a, b in
                    if a.pinned != b.pinned { return a.pinned }
                    return a.createdAt > b.createdAt
                }
        }
    }

    /// His archived conversations, and any automation run he archived himself — from the phone,
    /// say: kept with the rest of the archive rather than gone from every list.
    func archivedChats(for productID: UUID) -> [Chat] {
        list(productID, .archived) { all in
            all.filter { $0.productID == productID && $0.archived }
                .sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    /// The product's automation runs, as conversations: newest first. Kept apart from his own chats
    /// — an hourly watch alone would bury them — and shown under them, folded, in the product's list.
    func automationChats(for productID: UUID) -> [Chat] {
        list(productID, .runs) { all in
            all.filter { $0.productID == productID && $0.isAutomationRun && !$0.archived }
                .sorted { $0.createdAt > $1.createdAt }
        }
    }

    /// A new conversation for one automation run. Unlike `newChat` it does not become the chat the
    /// window has open: a run starting at night must not take the place of the one he left there.
    /// Made under an id the run chose before anything else, so a restart in the middle finds the
    /// chat it already made instead of making a second one.
    ///
    /// A job's run has no copy (`copyID` nil): it works in its automation's own folder.
    @discardableResult
    func newAutomationChat(id: UUID, for productID: UUID, runID: UUID, copyID: UUID?, title: String) -> Chat {
        if let existing = chat(id: id) { return existing }
        var chat = Chat(id: id, productID: productID, title: title)
        chat.automationRunID = runID
        chat.workCopyID = copyID
        chat.wantsCopy = copyID != nil
        chats.append(chat)
        persistChats()
        return chat
    }

    /// Opening a product means his conversations. A run's chat stays open only while he is
    /// looking at it from its automation: coming back to the product through the sidebar must not
    /// land the next thing he types in last night's run.
    func leaveAutomationChat(for productID: UUID) {
        guard let id = openChatID[productID], chat(id: id)?.isAutomationRun == true else { return }
        openChatID[productID] = chats(for: productID).first?.id
    }

    /// A run's conversation when its automation is deleted: an ordinary chat in the archive.
    func releaseAutomationChat(_ chatID: UUID) {
        guard let i = chatIndex(chatID) else { return }
        chats[i].automationRunID = nil
        chats[i].archived = true
        persistChats()
    }

    func setWorkCopy(_ copyID: UUID?, for chatID: UUID) {
        guard let i = chatIndex(chatID), chats[i].workCopyID != copyID else { return }
        chats[i].workCopyID = copyID
        chats[i].updatedAt = max(chats[i].updatedAt, Date())
        persistChats()
    }

    /// Put back which run a conversation is, which copy it works in, and where its session lives —
    /// each only where given, all in one write. Nothing is written when the chat already agrees.
    func relinkCopy(_ chatID: UUID, runID: UUID?, copyID: UUID, session: ChatSessionBinding?) {
        guard let i = chatIndex(chatID) else { return }
        var chat = chats[i]
        if let runID, chat.automationRunID == nil { chat.automationRunID = runID }
        chat.workCopyID = copyID
        chat.wantsCopy = true
        if let session { chat.session = session }
        guard chat != chats[i] else { return }
        chats[i] = chat
        persistChats()
    }

    func setWantsCopy(_ wants: Bool, for chatID: UUID) {
        guard let i = chatIndex(chatID), chats[i].wantsCopy != wants else { return }
        chats[i].wantsCopy = wants
        persistChats()
    }

    /// Forget where a conversation ran, keeping which project it belongs to: its next message
    /// starts a session wherever it works now. Used when its copy has gone — a session belongs to
    /// the folder it was started in.
    func clearSession(for chatID: UUID, primaryProjectID: UUID?, projectPath: String) {
        guard let i = chatIndex(chatID) else { return }
        chats[i].session = ChatSessionBinding(primaryProjectID: primaryProjectID, projectPath: projectPath)
        chats[i].updatedAt = max(chats[i].updatedAt, Date())
        persistChats()
    }

    func chat(id: UUID) -> Chat? { chatIndex(id).map { chats[$0] } }

    private(set) var openChatID: [UUID: UUID] = [:]

    func open(_ chatID: UUID, for productID: UUID) {
        openChatID[productID] = chatID
        viewingArchivedID[productID] = nil
    }

    /// An archived chat someone opened to read. Kept apart from `openChatID` on purpose: that one
    /// is where the app writes — deliveries, events and entries with no chat of their own land in
    /// `currentChat` — and none of that may be redirected into a chat that is in the archive.
    /// Only what the screen shows reads this.
    private(set) var viewingArchivedID: [UUID: UUID] = [:]

    func viewArchived(_ chatID: UUID, for productID: UUID) {
        guard let chat = chat(id: chatID), chat.archived, chat.productID == productID else { return }
        viewingArchivedID[productID] = chatID
    }

    /// The archived chat on screen for this product, if the reader is looking at one.
    func viewedArchivedChat(for productID: UUID) -> Chat? {
        guard let id = viewingArchivedID[productID], let chat = chat(id: id), chat.archived else { return nil }
        return chat
    }

    /// What the conversation screen shows: an archived chat being read, otherwise the live one.
    func displayedChatID(for productID: UUID) -> UUID? {
        viewedArchivedChat(for: productID)?.id ?? currentChatID(for: productID)
    }

    func currentChatID(for productID: UUID) -> UUID? {
        if let id = openChatID[productID], let chat = chat(id: id), !chat.archived { return id }
        return chats(for: productID).first?.id
    }

    @discardableResult
    func currentChat(for productID: UUID) -> Chat {
        if let id = openChatID[productID], let chat = chat(id: id), !chat.archived { return chat }
        if let existing = chats(for: productID).first { openChatID[productID] = existing.id; return existing }
        let fresh = newChat(for: productID)
        openChatID[productID] = fresh.id
        return fresh
    }

    @discardableResult

    func newChat(for productID: UUID) -> Chat {
        let chat = Chat(productID: productID, title: String(localized: "New chat"))
        chats.append(chat)
        openChatID[productID] = chat.id
        viewingArchivedID[productID] = nil
        return chat
    }

    /// A chat started on another device, under the id that device chose.
    ///
    /// Unlike `newChat` this leaves `openChatID` alone: a phone opening a chat must not move the
    /// chat the Mac has on screen, or the next message typed at the desk lands in the phone's
    /// thread. And the id is the phone's, so asking twice — a reply lost on the way back — finds
    /// the chat the first request made instead of making a second one.
    @discardableResult
    func adoptChat(id: UUID, for productID: UUID) -> Chat {
        if let existing = chat(id: id) { return existing }
        // The window shows `openChatID`, or else the newest chat. A chat the phone just made is
        // the newest, so without pinning what is on screen now the Mac jumped to it and took him
        // away from the conversation he was reading at the desk (22.10).
        if openChatID[productID] == nil, let shown = currentChatID(for: productID) {
            openChatID[productID] = shown
        }
        let chat = Chat(id: id, productID: productID, title: String(localized: "New chat"))
        chats.append(chat)
        return chat
    }

    private func titleIfNeeded(_ chatID: UUID, from text: String) {
        guard let i = chatIndex(chatID), chats[i].firstMessage.isEmpty,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        chats[i].firstMessage = text
        chats[i].title = Chat.title(from: text)
    }

    func rename(_ chatID: UUID, to title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let i = chats.firstIndex(where: { $0.id == chatID }) else { return }
        chats[i].title = String(clean.prefix(80))
        persistChats()
    }

    func setArchived(_ chatID: UUID, _ archived: Bool) {
        guard let i = chatIndex(chatID) else { return }
        chats[i].archived = archived
        if !archived, viewingArchivedID[chats[i].productID] == chatID {
            viewingArchivedID[chats[i].productID] = nil
        }
        persistChats()
    }

    func setRunChoices(_ choices: RunChoices?, for chatID: UUID) {
        guard let i = chatIndex(chatID), chats[i].run != choices else { return }
        chats[i].run = choices
        persistChats()
    }

    /// Pin every chat that has already been written in, and chose no pipeline of its own, to the one
    /// it has been running on. A chat nobody has written in yet is left to follow the default.
    /// Returns how many were pinned.
    @discardableResult
    func keepPipelineOfStartedChats(_ pipelineID: String) -> Int {
        guard !pipelineID.isEmpty else { return 0 }
        let started = Set(entries.compactMap(\.chatID))
        var n = 0
        for i in chats.indices where (chats[i].pipelineID ?? "").isEmpty && started.contains(chats[i].id) {
            chats[i].pipelineID = pipelineID
            n += 1
        }
        if n > 0 { persistChats() }
        return n
    }

    func setPipeline(_ pipelineID: String?, for chatID: UUID) {
        guard let i = chatIndex(chatID), chats[i].pipelineID != pipelineID else { return }
        chats[i].pipelineID = pipelineID
        persistChats()
    }

    func togglePinned(_ chatID: UUID) {
        guard let i = chatIndex(chatID) else { return }
        chats[i].pinned.toggle()
        persistChats()
    }

    func bindSession(_ binding: ChatSessionBinding, to chatID: UUID) {
        guard let i = chatIndex(chatID) else { return }
        chats[i].session = binding
        chats[i].updatedAt = max(chats[i].updatedAt, Date())
        persistChats()
    }

    func updateSession(for chatID: UUID, _ mutate: (inout ChatSessionBinding) -> Void) {
        guard let i = chatIndex(chatID), chats[i].session != nil else { return }
        mutate(&chats[i].session!)
        chats[i].updatedAt = max(chats[i].updatedAt, Date())
        persistChats()
    }

    func addReport(_ path: String, to chatID: UUID) {
        updateSession(for: chatID) { session in
            if !session.reportPaths.contains(path) { session.reportPaths.append(path) }
            session.lastReportedTurnKey = session.lastCompletedTurnKey
            session.outcomeAt = nil
        }
    }

    func completeTurn(_ turnKey: String, at: Date, in chatID: UUID) {
        guard let i = chatIndex(chatID),
              var session = chats[i].session,
              session.lastCompletedTurnKey != turnKey else { return }
        let reported = session.hasReported(turnKey: turnKey)
        session.lastCompletedTurnKey = turnKey
        if reported { session.lastReportedTurnKey = turnKey }
        session.outcomeAt = reported ? nil : at
        chats[i].session = session
        chats[i].updatedAt = max(chats[i].updatedAt, max(at, Date()))
        persistChats()
    }

    private func touch(_ chatID: UUID?) {
        guard let chatID, let i = chatIndex(chatID) else { return }
        chats[i].updatedAt = max(chats[i].updatedAt, Date())
        persistChats()
    }

    // MARK: - Reads

    func all(for productID: UUID) -> [ConversationEntry] {
        entries.filter { $0.productID == productID }
    }

    func live(inChat chatID: UUID, isFinished: (UUID) -> Bool) -> [ConversationEntry] {
        entries(inChat: chatID).filter { entry in
            guard let taskID = entry.taskID else { return true }
            return !isFinished(taskID)
        }
    }

    func live(for productID: UUID, isFinished: (UUID) -> Bool) -> [ConversationEntry] {
        all(for: productID).filter { entry in
            guard let taskID = entry.taskID else { return true }
            return !isFinished(taskID)
        }
    }

    func entry(id: UUID) -> ConversationEntry? { entryIndex(id).map { entries[$0] } }

    func closingLine(taskID: UUID) -> String? {
        entries.last { $0.taskID == taskID && $0.kind == .foreman && !$0.text.isEmpty }?.text
    }

    func entries(inChat chatID: UUID) -> [ConversationEntry] {
        let all = entries   // read first: this is what makes a view that asked depend on it
        if let cached = inChatCache[chatID] { return cached }
        let mine = all.enumerated()
            .filter { $0.element.chatID == chatID }
            .sorted { $0.element.at == $1.element.at ? $0.offset < $1.offset
                                                     : $0.element.at < $1.element.at }
            .map(\.element)
        inChatCache[chatID] = mine
        return mine
    }

    // MARK: - Writes

    func append(_ entry: ConversationEntry) {
        var entry = entry
        if entry.chatID == nil { entry.chatID = currentChat(for: entry.productID).id }
        entries.append(entry)
        if entry.kind == .user { titleIfNeeded(entry.chatID!, from: entry.text) }
        touch(entry.chatID)
        persist()
    }

    @discardableResult
    func appendUser(_ text: String, productID: UUID, chatID: UUID? = nil,
                    attachments: [Attachment] = [], taskID: UUID? = nil,
                    id: UUID = UUID(), at: Date = Date()) -> ConversationEntry {
        var e = ConversationEntry(id: id, productID: productID, kind: .user, at: at, text: text,
                                  taskID: taskID, attachments: attachments)
        e.chatID = chatID
        append(e)
        return e
    }

    @discardableResult
    func appendForeman(_ text: String, productID: UUID, chatID: UUID? = nil,
                       taskID: UUID? = nil, proposalID: UUID? = nil) -> ConversationEntry {
        var e = ConversationEntry(productID: productID, kind: .foreman, text: text,
                                  taskID: taskID, proposalID: proposalID)
        e.chatID = chatID
        append(e)
        return e
    }

    @discardableResult
    func beginForemanTurn(productID: UUID, at: Date = Date(), taskID: UUID? = nil,
                          chatID: UUID? = nil, kind: ConversationEntry.Kind = .foreman) -> UUID {
        var e = ConversationEntry(productID: productID, kind: kind, at: at, taskID: taskID)

        e.chatID = chatID
        append(e)
        return e.id
    }

    func updateBlocks(entryID: UUID, blocks: [ConversationBlock], text: String? = nil,
                      persist shouldPersist: Bool) {
        guard let i = entryIndex(entryID) else { return }
        guard entries[i].blocks != blocks || (text != nil && entries[i].text != text) else { return }
        mutate(at: i) { entry in
            entry.blocks = blocks
            if let text { entry.text = text }
        }
        if shouldPersist { persist() }
    }

    @discardableResult
    func failOrphanedQueued(inChat chatID: UUID, olderThan seconds: TimeInterval,
                            stillParked: Set<UUID> = [], now: Date = Date()) -> [ConversationEntry] {
        var lost: [ConversationEntry] = []
        for i in entries.indices where entries[i].chatID == chatID
            && entries[i].kind == .user && entries[i].delivery == .queued
            && !stillParked.contains(entries[i].id)
            && now.timeIntervalSince(entries[i].at) >= seconds {
            entries[i].delivery = .failed
            lost.append(entries[i])
        }
        if !lost.isEmpty { persist() }
        return lost
    }

    @discardableResult
    func withdrawLostNotice(for entry: ConversationEntry) -> Bool {
        guard let chatID = entry.chatID else { return false }
        let excerpt = String(entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ").prefix(60))
        guard !excerpt.isEmpty else { return false }
        let before = entries.count
        entries.removeAll { candidate in
            candidate.kind == .event && candidate.chatID == chatID
                && candidate.text.contains(excerpt)
                && candidate.text.contains(String(localized: "never reached the worker"))
        }
        guard entries.count != before else { return false }
        persist()
        return true
    }

    func withdrawStaleLostNotices(inChat chatID: UUID) {
        let marker = String(localized: "never reached the worker")
        guard entries.contains(where: {
            $0.chatID == chatID && $0.kind == .event && $0.text.contains(marker)
        }) else { return }
        let delivered = entries.filter {
            $0.chatID == chatID && $0.kind == .user && $0.delivery == nil
        }.map { entry -> String in
            String(entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ").prefix(60))
        }.filter { !$0.isEmpty }
        guard !delivered.isEmpty else { return }
        let before = entries.count
        entries.removeAll { candidate in
            candidate.kind == .event && candidate.chatID == chatID
                && candidate.text.contains(marker)
                && delivered.contains(where: { candidate.text.contains($0) })
        }
        if entries.count != before { persist() }
    }

    /// Busy Chat: the way his message was sent, kept with it (`ConversationEntry.sentBusy`).
    func setSentBusy(entryID: UUID, _ busy: Bool) {
        guard let i = entryIndex(entryID), entries[i].sentBusy != busy else { return }
        mutate(at: i) { $0.sentBusy = busy }
        persist()
    }

    /// Busy Chat: the agent read this message (the engine's receipt). It is no longer waiting.
    func markRead(entryID: UUID, at: Date) {
        guard let i = entryIndex(entryID), entries[i].readAt == nil else { return }
        mutate(at: i) { entry in
            entry.readAt = at
            if entry.delivery == .queued { entry.delivery = nil }
        }
        persist()
    }

    func updateDelivery(entryID: UUID, _ delivery: ConversationEntry.Delivery?) {
        guard let i = entryIndex(entryID),
              entries[i].delivery != delivery else { return }
        entries[i].delivery = delivery
        persist()
    }

    /// Offer, on this message, to let Claude answer the one Codex refused.
    ///
    /// Stored on the entry so it is still there after a relaunch and so a second refused message
    /// gets its own offer rather than the first one's.
    func setCodexWall(entryID: UUID, _ wall: String?) {
        guard let i = entryIndex(entryID),
              entries[i].codexWall != wall else { return }
        entries[i].codexWall = wall
        persist()
    }

    /// Use it, once. Returns the wall it held, or nil when there was nothing open on this entry —
    /// which is how a second press, or a callback from before a relaunch, comes to nothing.
    func consumeCodexWall(entryID: UUID) -> String? {
        guard let i = entryIndex(entryID),
              let wall = entries[i].codexWall else { return nil }
        entries[i].codexWall = nil
        persist()
        return wall
    }

    /// Take the CLI's sign-in notice out of the conversation for good.
    ///
    /// Marked rather than deleted: the chat feed re-reads the session transcript every second and
    /// would write it straight back. Marked on the entry rather than remembered in the app, so it
    /// is still gone tomorrow morning.
    func hideNotice(entryID: UUID) {
        guard let i = entryIndex(entryID),
              entries[i].hiddenNotice != true else { return }
        entries[i].hiddenNotice = true
        persist()
    }

    /// Record whether the turn behind an entry has ended.
    ///
    /// Called by `ChatTranscriptFeed.publish` on every drain with the reducer's own answer, so it
    /// corrects itself as well as sets: a segment the fold decides to keep writing goes back to
    /// unfinished, and the action that reads this disappears while it does. Persisted only on a
    /// change, because the drain runs once a second.
    func setTurnFinished(entryID: UUID, _ finished: Bool, endedAt: Date? = nil) {
        guard let i = entryIndex(entryID) else { return }
        let ended = finished ? (endedAt ?? entries[i].turnEndedAt) : nil
        guard entries[i].turnFinished != finished || entries[i].turnEndedAt != ended else { return }
        mutate(at: i) { entry in
            entry.turnFinished = finished
            entry.turnEndedAt = ended
        }
        persist()
    }

    /// Settle the entries written before anything recorded this, once.
    ///
    /// Launch is the one moment when the answer is knowable without the fold: no feed has started,
    /// so nothing in the file is being written to. An answer that was cut off by a crash is
    /// finished in the only sense that matters here — it is not streaming — and if its session is
    /// resumed the fold says so again on its first drain.
    private func adoptFinishedTurns() {
        var touched = false
        for i in entries.indices where entries[i].kind == .foreman && entries[i].turnFinished == nil {
            entries[i].turnFinished = true
            touched = true
        }
        if touched { persist() }
    }

    func dropIfEmpty(entryID: UUID) {
        guard let i = entryIndex(entryID),
              entries[i].blocks.renderable.isEmpty,
              entries[i].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        entries.remove(at: i)
        persist()
    }

    func anchorTask(_ taskID: UUID, productID: UUID, title: String) {
        guard !entries.contains(where: { $0.kind == .task && $0.taskID == taskID }) else { return }
        append(ConversationEntry(productID: productID, kind: .task, text: title, taskID: taskID))
    }

    @discardableResult
    func dropDeadAnchors(known: Set<UUID>) -> Int {
        let before = entries.count
        entries.removeAll { $0.kind == .task && ($0.taskID.map { !known.contains($0) } ?? true) }
        let removed = before - entries.count
        if removed > 0 { persist() }
        return removed
    }

    func repairEnglishOutcomeLeaks() {
        var touched = 0
        for i in entries.indices {
            let text = entries[i].text
            guard text.contains("Needs you") || text.contains("Review debt") else { continue }
            var fixed = text
                .replacingOccurrences(of: ": Needs you. Треба твоє рішення.",
                                      with: " і чекає на твоє рішення.")
                .replacingOccurrences(of: ": Needs you.", with: " і чекає на твоє рішення.")
                .replacingOccurrences(of: "Review debt", with: String(localized: "Review debt"))
            if fixed.contains("Needs you") {
                fixed = fixed.replacingOccurrences(of: "Needs you", with: String(localized: "Needs you"))
            }
            if fixed != text { entries[i].text = fixed; touched += 1 }
        }
        if touched > 0 { persist() }
    }

    func postQuestion(_ text: String, productID: UUID, taskID: UUID?,
                      decision: DecisionRecord? = nil) {
        if let taskID {
            let existing = entries.filter { $0.kind == .question && $0.taskID == taskID }

            if let i = entries.firstIndex(where: { $0.kind == .question && $0.taskID == taskID
                                                  && $0.text == text }),
               let decision, entries[i].decision != decision {
                entries[i].decision = decision
                persist()
            }
            if existing.contains(where: { $0.text == text }) {
                if existing.count > 1 {

                    let keep = existing.first!.id
                    entries.removeAll { $0.kind == .question && $0.taskID == taskID && $0.id != keep }
                    persist()
                }
                return
            }
            entries.removeAll { $0.kind == .question && $0.taskID == taskID }
        }
        append(ConversationEntry(productID: productID, kind: .question, text: text,
                                 taskID: taskID, decision: decision))
    }

    func syncDirectQuestion(_ question: ConversationEntry?, in chatID: UUID) {
        var changed = false
        if let question {
            if let i = entries.firstIndex(where: { $0.id == question.id }) {
                if entries[i] != question { entries[i] = question; changed = true }
            } else {
                entries.append(question)
                changed = true
            }
            let before = entries.count
            entries.removeAll { $0.kind == .question && $0.taskID == nil && $0.chatID == chatID
                                && $0.id != question.id }
            changed = changed || entries.count != before
        } else {
            let before = entries.count
            entries.removeAll { $0.kind == .question && $0.taskID == nil && $0.chatID == chatID }
            changed = entries.count != before
        }
        if changed { persist() }
    }

    func remove(entryID: UUID) {
        let before = entries.count
        entries.removeAll { $0.id == entryID }
        if entries.count != before { persist() }
    }

    func answers(taskID: UUID, since: Date) -> [String] {
        entries.filter { $0.kind == .user && $0.taskID == taskID && $0.at >= since }
            .map(\.text).filter { !$0.isEmpty }
    }

    func postEvent(_ text: String, productID: UUID,
                   tone: ConversationEntry.Tone = .neutral, taskID: UUID? = nil) {
        append(ConversationEntry(productID: productID, kind: .event, text: text,
                                 tone: tone, taskID: taskID))
    }

    func postEventOnce(_ text: String, productID: UUID,
                       tone: ConversationEntry.Tone = .neutral, taskID: UUID? = nil) {
        guard !entries.contains(where: {
            $0.productID == productID && $0.kind == .event && $0.text == text
        }) else { return }
        postEvent(text, productID: productID, tone: tone, taskID: taskID)
    }

    func postEventOnce(_ text: String, productID: UUID, chatID: UUID,
                       tone: ConversationEntry.Tone = .neutral) {
        guard !entries.contains(where: {
            $0.chatID == chatID && $0.kind == .event && $0.text == text
        }) else { return }
        var entry = ConversationEntry(productID: productID, kind: .event, text: text, tone: tone)
        entry.chatID = chatID
        append(entry)
    }

    /// A line from the app that the person must see in that chat, on the Mac and on the phone
    /// (`ConversationEntry.shown`). Never twice with the same words in one chat — unless `once` is
    /// false, for a line that marks something that can happen again (a chat moved back to a folder
    /// it was in before).
    func postNotice(_ text: String, productID: UUID, chatID: UUID,
                    tone: ConversationEntry.Tone = .attention, once: Bool = true) {
        guard !once || !entries.contains(where: {
            $0.chatID == chatID && $0.kind == .event && $0.text == text
        }) else { return }
        var entry = ConversationEntry(productID: productID, kind: .event, text: text, tone: tone, shown: true)
        entry.chatID = chatID
        append(entry)
    }

    func detach(taskID: UUID, keepingIn productID: UUID) {
        var changed = false
        entries.removeAll { entry in
            let structural = entry.kind == .task || entry.kind == .question || entry.kind == .report
            let match = entry.taskID == taskID && structural
            if match { changed = true }
            return match
        }
        for i in entries.indices where entries[i].taskID == taskID {
            entries[i].taskID = nil
            entries[i].productID = productID
            changed = true
        }
        if changed { persist() }
    }

    /// The whole history of a product that is gone for good: its chats and everything said in them.
    /// A product that is merely REMOVED keeps both, so the removal can be undone.
    func removeAll(for productID: UUID) {
        entries.removeAll { $0.productID == productID }
        // Named as removed, or merging with the file on disk would bring them straight back.
        let doomed = Set(chats.filter { $0.productID == productID }.map(\.id))
        removedChatIDs.formUnion(doomed)
        chats.removeAll { doomed.contains($0.id) }
        persistChats()
        openChatID[productID] = nil
        viewingArchivedID[productID] = nil
        persist()
    }

    /// Hands a removed product's chats, with their history, to the product that took its folder.
    /// Adding the same folder again made a NEW product, and the chat still working in that folder
    /// stayed bound to the old one — invisible, with its run alive behind it.
    @discardableResult
    func moveChats(from oldID: UUID, to newID: UUID) -> Int {
        guard oldID != newID else { return 0 }
        var moved = 0
        for i in chats.indices where chats[i].productID == oldID {
            chats[i].productID = newID
            moved += 1
        }
        for i in entries.indices where entries[i].productID == oldID { entries[i].productID = newID }
        if openChatID[newID] == nil { openChatID[newID] = openChatID[oldID] }
        openChatID[oldID] = nil
        viewingArchivedID[oldID] = nil
        if moved > 0 { persist(); persistChats() }
        return moved
    }

    func move(taskID: UUID, to productID: UUID) {
        var changed = false
        for i in entries.indices where entries[i].taskID == taskID && entries[i].productID != productID {
            entries[i].productID = productID
            changed = true
        }
        if changed { persist() }
    }
}
