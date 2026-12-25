import Foundation
import OSLog

/// Where the chat history lives on disk: one file per chat.
///
/// It was one file, `conversations.json`, ninety megabytes on his Mac by December, and every change
/// to any chat wrote all of it again: a background queue spent a quarter of its time encoding the
/// whole history every two seconds while a single answer streamed into one chat (20 Dec). Now each
/// chat is `conversations/<chat id>.json` and the entries with no chat are `conversations/loose.json`;
/// a change writes the files of the chats it touched and nothing else.
///
/// The first launch with this moves the old file over in one step that cannot be seen half done:
/// every file is written into a folder beside the real one, a marker last, and the folder is then
/// renamed into place. Stopped anywhere before the rename, the old file is still the history and
/// the next launch starts the move again; after it, the folder is complete. The old file is kept
/// beside it as `conversations.json.before-split`, the copy to go back to.
///
/// Others read this history too — the week's numbers, the engine's chat export and trace — through
/// `readableFiles(legacy:)` or their own reader of the same two shapes.
nonisolated struct ChatHistoryFiles: Sendable {

    /// The single file the history used to be (and still is, for a store that never moved).
    let legacy: URL
    /// The folder it is now.
    let folder: URL

    static let marker = ".complete"
    static let looseName = "loose.json"
    static let keptSuffix = ".before-split"

    init(legacy: URL) {
        self.legacy = legacy
        self.folder = Self.folder(for: legacy)
    }

    /// `…/conversations.json` → `…/conversations/`.
    static func folder(for legacy: URL) -> URL {
        legacy.deletingPathExtension()
    }

    static func isComplete(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(marker).path)
    }

    /// The files that hold the history now, for anyone who only reads it: the folder's files once
    /// it is complete, else the old single file (if there is one).
    static func readableFiles(legacy: URL) -> [URL] {
        let folder = folder(for: legacy)
        if isComplete(folder) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.filter { $0.hasSuffix(".json") }.sorted().map { folder.appendingPathComponent($0) }
        }
        return FileManager.default.fileExists(atPath: legacy.path) ? [legacy] : []
    }

    func file(forChat chatID: UUID?) -> URL {
        folder.appendingPathComponent(chatID.map { "\($0.uuidString).json" } ?? Self.looseName)
    }

    // MARK: Loading

    nonisolated enum Mode: Sendable, Equatable {
        /// One file per chat, in `folder`.
        case split
        /// The old single file: the move could not be made (a disk that refused it), so the history
        /// stays where it is and is written the old way rather than not at all.
        case single
        /// Nothing is written: the history on disk could neither be read nor set aside, and any
        /// write would land on top of it.
        case readOnly
    }

    /// The whole history, moving the old file over first if it has not been moved yet.
    func load() -> (entries: [ConversationEntry], mode: Mode) {
        let fm = FileManager.default
        if Self.isComplete(folder) {
            // A move whose rename landed but whose last step did not: the old file goes aside now.
            if fm.fileExists(atPath: legacy.path) { keepLegacyAside() }
            return (readFolder(), .split)
        }
        // A folder with no marker is not one this code finished. It is never read as the history.
        CoalescedWrites.shared.flush(legacy)   // a single-file write still waiting is the newest
        let old = (try? Data(contentsOf: legacy)).flatMap { try? JSONDecoder.iso.decode([ConversationEntry].self, from: $0) }
        if old == nil, fm.fileExists(atPath: legacy.path) {
            // There is a file and it would not read. It is set aside whole, under a name nothing
            // writes to, and the history starts again in the folder: kept as the single file, the
            // first new message would have been written over it (review, 20 Dec).
            let aside = URL(fileURLWithPath: legacy.path + ".unreadable-\(Int(Date().timeIntervalSince1970))")
            do { try fm.moveItem(at: legacy, to: aside) } catch {
                // Not even that: nothing of it may be touched, and nothing is saved over it.
                Log.lifecycle.error("conversations.json does not read and cannot be set aside — history not saved this run")
                return ([], .readOnly)
            }
            Log.lifecycle.error("conversations.json does not read — kept as \(aside.lastPathComponent, privacy: .public)")
            return migrate([]) ? ([], .split) : ([], .readOnly)
        }
        let entries = old ?? []
        if migrate(entries) {
            return (entries, .split)
        }
        return (entries, .single)
    }

    private func readFolder() -> [ConversationEntry] {
        let fm = FileManager.default
        // A write still waiting is the newest truth about its chat — and may be the only one, for a
        // chat whose file it is about to create.
        CoalescedWrites.shared.flushAll(in: folder)
        let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".json") }
            // The entries with no chat first, as they came first in the single file; then the chats.
            .sorted { a, b in a == Self.looseName ? b != Self.looseName : (b == Self.looseName ? false : a < b) }
        var all: [ConversationEntry] = []
        for name in names {
            let url = folder.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            if let part = try? JSONDecoder.iso.decode([ConversationEntry].self, from: data) {
                all.append(contentsOf: part)
            } else {
                // Not read, and not to be written over by a later save of that chat: set aside whole.
                let aside = url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
                try? fm.moveItem(at: url, to: aside)
                Log.lifecycle.error("chat history file \(name, privacy: .public) does not read — set aside")
            }
        }
        return all
    }

    /// Writes every chat's file into a folder beside the real one, the marker last, and renames it
    /// into place. False when any step failed — nothing then replaces the old file.
    private func migrate(_ entries: [ConversationEntry]) -> Bool {
        let fm = FileManager.default
        let parent = folder.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".\(folder.lastPathComponent).moving-\(UUID().uuidString)")
        // A move stopped in the middle earlier left its staging folder: it was never in use.
        if let leftovers = try? fm.contentsOfDirectory(atPath: parent.path) {
            for name in leftovers where name.hasPrefix(".\(folder.lastPathComponent).moving-") {
                try? fm.removeItem(at: parent.appendingPathComponent(name))
            }
        }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for (chat, part) in Self.grouped(entries) {
                let url = staging.appendingPathComponent(chat.map { "\($0.uuidString).json" } ?? Self.looseName)
                try JSONEncoder.compact.encode(part).write(to: url, options: .atomic)
            }
            // Read back before it is trusted: the same entries, in the same order, chat by chat.
            let back = ChatHistoryFiles(legacy: legacy).readStaging(staging)
            guard back.count == entries.count, Set(back.map(\.id)) == Set(entries.map(\.id)) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try Data().write(to: staging.appendingPathComponent(Self.marker))
            if fm.fileExists(atPath: folder.path) { try fm.removeItem(at: folder) }   // unfinished, never read
            try fm.moveItem(at: staging, to: folder)
        } catch {
            try? fm.removeItem(at: staging)
            Log.lifecycle.error("chat history not moved to one file per chat: \(error.localizedDescription, privacy: .public)")
            return false
        }
        if fm.fileExists(atPath: legacy.path) { keepLegacyAside() }
        return true
    }

    private func readStaging(_ staging: URL) -> [ConversationEntry] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? []).filter { $0.hasSuffix(".json") }
        return names.flatMap { name -> [ConversationEntry] in
            guard let data = try? Data(contentsOf: staging.appendingPathComponent(name)) else { return [] }
            return (try? JSONDecoder.iso.decode([ConversationEntry].self, from: data)) ?? []
        }
    }

    private func keepLegacyAside() {
        let fm = FileManager.default
        var aside = URL(fileURLWithPath: legacy.path + Self.keptSuffix)
        if fm.fileExists(atPath: aside.path) {
            aside = URL(fileURLWithPath: legacy.path + Self.keptSuffix + "-\(Int(Date().timeIntervalSince1970))")
        }
        do { try fm.moveItem(at: legacy, to: aside) } catch {
            Log.lifecycle.error("the old conversations.json was not set aside: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Saving

    /// The entries of each chat, in the order they stand in the history.
    static func grouped(_ entries: [ConversationEntry]) -> [(UUID?, [ConversationEntry])] {
        var order: [UUID?] = []
        var parts: [UUID?: [ConversationEntry]] = [:]
        for entry in entries {
            if parts[entry.chatID] == nil { order.append(entry.chatID); parts[entry.chatID] = [] }
            parts[entry.chatID]!.append(entry)
        }
        return order.map { ($0, parts[$0] ?? []) }
    }

    /// Schedules the files of these chats (nil: the entries with no chat) to be written from this
    /// snapshot of the history, in the background. A chat with nothing left gets an empty file.
    ///
    /// On the calling thread only the snapshot is taken — an array shares its storage until it is
    /// changed — and a job is queued per chat; each chat's entries are picked out of the snapshot
    /// in the background, when its file is written. Picking them out here, on every change, was a
    /// walk of the whole history on the main thread each time a streamed answer grew (20 Dec).
    func saveSoon(_ entries: [ConversationEntry], chats: Set<UUID?>, delay: TimeInterval) {
        for chat in chats {
            CoalescedWrites.shared.schedule(file(forChat: chat), delay: delay) {
                try? JSONEncoder.compact.encode(entries.filter { $0.chatID == chat })
            }
        }
    }

    /// The same, given each chat's entries already: nothing of the rest of the history is kept.
    func saveSoon(_ byChat: [UUID?: [ConversationEntry]], delay: TimeInterval) {
        for (chat, entries) in byChat {
            CoalescedWrites.shared.schedule(file(forChat: chat), delay: delay) {
                try? JSONEncoder.compact.encode(entries)
            }
        }
    }
}
