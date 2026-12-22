import Foundation

// MARK: - Busy Chat
//
// A second face of the same chat, for a busy person: what he wrote, what the agent said to him with
// `$IDIR/say` while it worked (pictures included), the last answer of each turn and the questions it
// asks — and none of the console. What he writes there reaches a working agent after its next step
// (`worker-send.sh --busy`, `hooks/busy-inbox.sh`), not when its work ends.
//
// The engine keeps, per project, `$SUP_STATE/busy/<slug>/`:
//   outbox.jsonl   the agent's answers, one JSON line each: {id, at, text, images[], run_id}
//   seen/<…>.json  his messages the agent has read: {id, seen_at, …} — id is the entry's own
// This file reads both into the conversation. Nothing here writes to the engine.

/// What the Busy face shows of a chat, in order. Pure, so the choice is tested without a window.
nonisolated enum BusyChatItem: Identifiable, Equatable, Sendable {
    /// His message, with its attachments and where it is: sent, waiting to be read, read, failed.
    case mine(ConversationEntry)
    /// The agent to him: an answer said with `say`, or the last words of a finished turn.
    case agent(ConversationEntry, text: String, pictures: [ArtifactRef])
    /// A question the agent is waiting on.
    case question(ConversationEntry)

    var id: UUID {
        switch self {
        case .mine(let e), .question(let e): e.id
        case .agent(let e, _, _): e.id
        }
    }

    /// When it was said: a finished turn's words were said when it ended, not when it began —
    /// after every message he wrote and everything said with `say` during it.
    var at: Date {
        switch self {
        case .mine(let e), .question(let e): e.at
        case .agent(let e, _, _): Self.saidAt(e)
        }
    }

    static func saidAt(_ entry: ConversationEntry) -> Date {
        entry.busySaid == true ? entry.at : (entry.turnEndedAt ?? entry.at)
    }

    static func items(from entries: [ConversationEntry]) -> [BusyChatItem] {
        // In the order things were said; equal times keep the conversation's own order.
        unordered(entries).enumerated()
            .sorted { ($0.element.at, $0.offset) < ($1.element.at, $1.offset) }
            .map(\.element)
    }

    private static func unordered(_ entries: [ConversationEntry]) -> [BusyChatItem] {
        entries.compactMap { entry -> BusyChatItem? in
            guard entry.hiddenNotice != true else { return nil }
            switch entry.kind {
            case .user:
                return .mine(entry)
            case .question:
                return .question(entry)
            case .foreman, .codex:
                if entry.busySaid == true {
                    let text = entry.blocks.first { $0.kind == .markdown }?.text ?? entry.text
                    let pictures = entry.blocks.filter { $0.kind == .gallery }.flatMap(\.artifacts)
                    return .agent(entry, text: text, pictures: pictures)
                }
                // A turn still running is the console's business; its end is said here.
                guard entry.turnFinished == true else { return nil }
                guard let last = finalWords(of: entry) else { return nil }
                return .agent(entry, text: last, pictures: [])
            case .task, .report, .decision, .event:
                return nil
            }
        }
    }

    /// The last thing a turn said in words: its final markdown block. Steps, tool calls and
    /// consultations are the console's.
    static func finalWords(of entry: ConversationEntry) -> String? {
        let last = entry.blocks.last { $0.kind == .markdown }?.text ?? entry.text
        let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Where one of his messages is, as the Busy face says it.
nonisolated enum BusyDelivery: Equatable, Sendable {
    case sending
    /// Taken by the engine while the agent works: it reads it after its next step.
    case waitingForStep
    /// In line for when the agent's current work ends (the console's way, or an idle start).
    case queued
    case read(Date)
    case sent
    case failed

    /// The engine's word first: read when its receipt says so, waiting while its inbox holds the
    /// message. The console's own delivery flag knows only the console's queues — it reads a Busy
    /// message it cannot find there as delivered, or as lost.
    static func of(_ entry: ConversationEntry, waitingForStep: Bool) -> BusyDelivery {
        if let read = entry.readAt { return .read(read) }
        if waitingForStep { return .waitingForStep }
        switch entry.delivery {
        case .failed: return .failed
        case .queued: return .queued
        case .replaced, nil: return .sent
        }
    }
}

/// One answer the engine wrote to `outbox.jsonl`.
nonisolated struct BusySaid: Equatable, Sendable {
    var id: UUID
    var at: Date
    var text: String
    var images: [String]
    var runID: String?

    /// Lines that are not whole JSON objects with an id and something to say are skipped: the
    /// engine writes each line under a lock, so a partial one is only ever the last, mid-write.
    static func parse(_ data: Data) -> [BusySaid] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let raw = object["id"] as? String, let id = UUID(uuidString: raw) else { return nil }
            let words = (object["text"] as? String) ?? ""
            let images = (object["images"] as? [String]) ?? []
            guard !words.isEmpty || !images.isEmpty else { return nil }
            return BusySaid(id: id, at: (object["at"] as? String).flatMap(BusyChatClock.date) ?? Date(),
                            text: words, images: images, runID: object["run_id"] as? String)
        }
    }
}

/// A read receipt the engine wrote to `seen/`.
nonisolated struct BusyReceipt: Equatable, Sendable {
    var entryID: UUID
    var seenAt: Date
    /// `tool-call` and `stop` handed it to the agent. `watchdog` only moved it, after the turn had
    /// ended, into the ordinary delivery — the agent has not read it yet.
    var seenBy: String

    var readByAgent: Bool { seenBy != "watchdog" }

    static func parse(_ data: Data) -> BusyReceipt? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["id"] as? String, let id = UUID(uuidString: raw),
              let seen = (object["seen_at"] as? String).flatMap(BusyChatClock.date) else { return nil }
        return BusyReceipt(entryID: id, seenAt: seen, seenBy: (object["seen_by"] as? String) ?? "")
    }
}

/// The engine writes `%Y-%m-%dT%H:%M:%S%z` (+0200, no colon) — not what ISO8601DateFormatter's
/// default reads — and may one day write the colon form; both are taken.
nonisolated enum BusyChatClock {
    static func date(_ raw: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: raw) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return f.date(from: raw)
    }
}

extension AppModel {

    /// Whether the Busy face is what this window shows for chats.
    var busyChatFaceShown: Bool { settings.busyChatEnabled && settings.busyChatShown }

    func setBusyChatShown(_ shown: Bool) {
        guard settings.busyChatShown != shown else { return }
        settings.busyChatShown = shown
        settings.save()
    }

    /// Whether this message goes the Busy way, decided once as it is sent: written in the Mac's Busy
    /// face (the Mac's experiment on), or sent by the phone, which says which face it was written in
    /// (`busyChatOverride`) — its own experimental switch is its consent, whatever the Mac's is.
    /// The answer is kept on the message itself; its context, its delivery and any later "send
    /// again" all read it, whatever the face shows by then.
    @discardableResult
    func captureBusyChatMode(for entryID: UUID) -> Bool {
        let override = busyChatOverride.removeValue(forKey: entryID)
        let busy = override ?? (settings.busyChatEnabled && settings.busyChatShown)
        conversations.setSentBusy(entryID: entryID, busy)
        return busy
    }

    /// The way chosen when the message was sent. A message with no recorded way (sent before Busy
    /// Chat existed) goes the console's way.
    func busyChatSend(entryID: UUID, chatID: UUID) -> Bool {
        conversations.entry(id: entryID)?.sentBusy == true
    }

    /// The items of a chat's Busy face.
    func busyChatItems(inChat chatID: UUID) -> [BusyChatItem] {
        BusyChatItem.items(from: conversations.entries(inChat: chatID))
    }

    func busyDelivery(of entry: ConversationEntry) -> BusyDelivery {
        if sendingChatIDs.contains(entry.chatID ?? UUID()), entry.delivery == nil, entry.readAt == nil,
           entry.id == conversations.entries(inChat: entry.chatID ?? UUID()).last(where: { $0.kind == .user })?.id,
           !busyChatSent.contains(entry.id) {
            return .sending
        }
        return BusyDelivery.of(entry, waitingForStep: busyChatSent.contains(entry.id))
    }

    // MARK: Reading the engine

    /// Runs for the app's lifetime; reads the engine's Busy Chat folders while the experiment is on.
    func runBusyChatFeed() async {
        while !Task.isCancelled {
            // Always: a phone in Busy Chat uses it with the Mac's own switch off. With nothing in
            // the engine's busy folder this is one directory listing.
            ingestBusyChat()
            try? await Task.sleep(for: .milliseconds(1500))
        }
    }

    /// One pass: new answers into their chats, new receipts onto his messages. The folders are
    /// the engine's state and the thread's run files unless a caller (a test) names others.
    func ingestBusyChat(stateDir: URL? = nil, artifactBase base: URL? = nil) {
        let root = (stateDir ?? settings.paths.stateDir).appendingPathComponent("busy", isDirectory: true)
        let pictures = base ?? artifactBase
        let fm = FileManager.default
        guard let slugs = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        for slug in slugs where !slug.hasPrefix(".") {
            let folder = root.appendingPathComponent(slug, isDirectory: true)
            ingestOutbox(folder.appendingPathComponent("outbox.jsonl"), slug: slug, base: pictures)
            ingestReceipts(folder.appendingPathComponent("seen", isDirectory: true), slug: slug)
            noteWaiting(folder.appendingPathComponent("inbox", isDirectory: true), slug: slug)
        }
    }

    /// His messages still in the engine's inbox wait for the agent's next step — whichever device
    /// sent them and whether or not this app was running when it did.
    private func noteWaiting(_ inbox: URL, slug: String) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: inbox.path) else { return }
        for name in names where name.hasSuffix(".json") {
            guard let data = try? Data(contentsOf: inbox.appendingPathComponent(name)),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let raw = object["id"] as? String, let id = UUID(uuidString: raw),
                  let entry = conversations.entry(id: id), entry.readAt == nil,
                  belongs(entry, to: slug), !busyChatSent.contains(id) else { continue }
            busyChatSent.insert(id)
        }
    }

    /// The chat a folder's message belongs to: bound to that project (the engine's slug of its
    /// folder, spelled as the engine spells it — `forEngine`, not the sidebar's `forPath`, which
    /// differ under /var and /tmp) and, for an answer, to the run that said it.
    func busyChat(slug: String, runID: String?) -> Chat? {
        conversations.chats.first { chat in
            guard let session = chat.session, Slug.forEngine(session.projectPath) == slug else { return false }
            return runID == nil || session.activeRunID == runID
        }
    }

    private func ingestOutbox(_ file: URL, slug: String, base: URL) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int,
              busyOutboxSizes[file.path] != size,
              let data = try? Data(contentsOf: file) else { return }
        var allTaken = true
        for said in BusySaid.parse(data) where conversations.entry(id: said.id) == nil {
            // Said by a run of this project; the chat holding that run is the one it said it to. A
            // run no chat holds YET (the binding comes a moment after the run starts) is read again
            // next pass; one nobody has held for a week is a chat deleted meanwhile, and let go.
            guard let runID = said.runID, let chat = busyChat(slug: slug, runID: runID) else {
                if said.at > Date().addingTimeInterval(-7 * 24 * 3600) { allTaken = false }
                continue
            }
            guard let pictures = busyPictures(said, slug: slug, base: base,
                                              files: file.deletingLastPathComponent().appendingPathComponent("files", isDirectory: true))
            else { allTaken = false; continue }
            var blocks: [ConversationBlock] = []
            if !said.text.isEmpty { blocks.append(.markdown(id: "said", said.text)) }
            if !pictures.isEmpty { blocks.append(.gallery(id: "said-pictures", pictures)) }
            var entry = ConversationEntry(id: said.id, productID: chat.productID, chatID: chat.id,
                                          kind: .foreman, at: said.at, text: said.text, blocks: blocks,
                                          turnFinished: true)
            entry.busySaid = true
            conversations.append(entry)
        }
        // Read again next pass while a picture could not be copied yet.
        if allTaken { busyOutboxSizes[file.path] = size }
    }

    /// The answer's pictures, copied where the conversation keeps run files (`artifactBase`), so
    /// the thread and the phone show them like any other gallery. Only regular files the engine put
    /// in this project's own `files/` — a path anywhere else, or a link, is not copied. Nil when
    /// one that qualifies could not be copied (tried again next pass).
    private func busyPictures(_ said: BusySaid, slug: String, base: URL, files: URL) -> [ArtifactRef]? {
        let folderName = "busy-" + slug.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let folder = base.appendingPathComponent(folderName, isDirectory: true)
        let fm = FileManager.default
        let own = files.standardizedFileURL.path
        var refs: [ArtifactRef] = []
        for path in said.images {
            let source = URL(fileURLWithPath: path).standardizedFileURL
            let name = source.lastPathComponent
            guard !name.isEmpty, !name.hasPrefix("."), name.lowercased().hasSuffix(".png"),
                  source.deletingLastPathComponent().path == own,
                  (try? fm.attributesOfItem(atPath: source.path))?[.type] as? FileAttributeType == .typeRegular
            else { continue }
            let target = folder.appendingPathComponent(name)
            if !fm.fileExists(atPath: target.path) {
                do {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                    try fm.copyItem(at: source, to: target)
                } catch {
                    return nil
                }
            }
            refs.append(ArtifactRef(runID: folderName, relativePath: name))
        }
        return refs
    }

    /// His message is this project's to speak about only when its chat is bound to the project.
    private func belongs(_ entry: ConversationEntry, to slug: String) -> Bool {
        guard let chatID = entry.chatID, let path = conversations.chat(id: chatID)?.session?.projectPath else { return false }
        return Slug.forEngine(path) == slug
    }

    private func ingestReceipts(_ folder: URL, slug: String) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasSuffix(".json") && !busyReceiptsRead.contains(folder.path + "/" + name) {
            let file = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: file), let receipt = BusyReceipt.parse(data) else { continue }
            guard let entry = conversations.entry(id: receipt.entryID) else {
                busyReceiptsRead.insert(file.path)   // no such message here: nothing to mark, ever
                continue
            }
            // Another project's folder does not speak for this chat's message.
            guard belongs(entry, to: slug) else { continue }
            busyReceiptsRead.insert(file.path)
            // Moved to the ordinary delivery: it waits in line now, like a console message.
            if receipt.readByAgent { conversations.markRead(entryID: receipt.entryID, at: receipt.seenAt) }
            busyChatSent.remove(receipt.entryID)
        }
    }
}
