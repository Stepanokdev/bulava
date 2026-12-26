import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum ComposerIntent: Equatable {

    case newTask

    case instruct(taskID: UUID)

    case changes(taskID: UUID)

    case answer(taskID: UUID)

    case followUp(taskID: UUID)

    var taskID: UUID? {
        switch self {
        case .newTask: nil
        case .instruct(let id), .changes(let id), .answer(let id), .followUp(let id): id
        }
    }
}

/// A file dropped on a chat that has not finished arriving. The message it is for waits for it.
nonisolated struct IncomingAttachment: Identifiable, Equatable, Sendable {
    let id = UUID()
    var name: String?
}

extension AppModel {

    // MARK: - Priming the composer

    func beginInstructing(_ task: BacklogTask) { primeComposer(.instruct(taskID: task.id)) }
    func beginAskingChanges(_ task: BacklogTask) { primeComposer(.changes(taskID: task.id)) }
    func beginAnswering(_ task: BacklogTask) { primeComposer(.answer(taskID: task.id)) }
    func beginFollowUp(_ task: BacklogTask) { primeComposer(.followUp(taskID: task.id)) }

    func focusComposer() { primeComposer(.newTask) }

    private func primeComposer(_ intent: ComposerIntent) {
        composerIntent = intent
        composerFocusRequest = UUID()
    }

    // MARK: - Drafts belong to a chat
    //
    // A draft is keyed by the chat it is written in — the product's own id only while the product
    // has no chat yet. Keyed by product, two chats of one product shared one field, and anything
    // that finished late — a transcription, "Stop and edit" handing a message back — landed in
    // whichever of them was open by then.

    /// Where the field of this product's open chat keeps its words and files.
    func draftSlot(for productID: UUID) -> UUID {
        conversations.currentChatID(for: productID) ?? productID
    }

    /// The slot of the chat an entry belongs to.
    func draftSlot(for entry: ConversationEntry) -> UUID { entry.chatID ?? draftSlot(for: entry.productID) }

    // MARK: - Dictation

    /// Fix which chat a recording belongs to: the one open when he pressed the mic. Its words —
    /// or the recording itself, when they cannot be read — go there however he moves around
    /// while recording or while it is being read.
    func beginDictation(for productID: UUID) {
        dictationSlots[productID] = draftSlot(for: productID)
    }

    /// The chat the recording that just stopped belongs to; the open one if nothing was fixed.
    func takeDictationSlot(for productID: UUID) -> UUID {
        defer { dictationSlots[productID] = nil }
        return dictationSlots[productID] ?? draftSlot(for: productID)
    }

    func cancelDictation(for productID: UUID) { dictationSlots[productID] = nil }

    // MARK: - Text drafts

    func draftText(slot: UUID) -> String { composerDrafts[slot] ?? "" }

    func setDraftText(_ text: String, slot: UUID) {
        if text.isEmpty { composerDrafts[slot] = nil } else { composerDrafts[slot] = text }
    }

    func draftText(for productID: UUID) -> String { draftText(slot: draftSlot(for: productID)) }

    func setDraftText(_ text: String, for productID: UUID) {
        setDraftText(text, slot: draftSlot(for: productID))
    }

    /// Adds words to whatever is already in that chat's field, on a line of their own.
    func appendToDraft(_ addition: String, slot: UUID) {
        let current = draftText(slot: slot)
        setDraftText(current.isEmpty ? addition : current + "\n" + addition, slot: slot)
        composerFocusRequest = UUID()
    }

    func takeDraftText(for productID: UUID) -> String {
        let slot = draftSlot(for: productID)
        defer { composerDrafts[slot] = nil }
        return composerDrafts[slot] ?? ""
    }

    // MARK: - Attachment drafts

    func draftAttachments(slot: UUID) -> [Attachment] { composerAttachments[slot] ?? [] }

    func draftAttachments(for productID: UUID) -> [Attachment] {
        draftAttachments(slot: draftSlot(for: productID))
    }

    func addDraftAttachment(_ attachment: Attachment, slot: UUID) {
        composerAttachments[slot, default: []].append(attachment)
        composerFocusRequest = UUID()
    }

    func addDraftAttachment(_ attachment: Attachment, to productID: UUID) {
        addDraftAttachment(attachment, slot: draftSlot(for: productID))
    }

    func removeDraftAttachment(_ attachmentID: UUID, slot: UUID) {
        composerAttachments[slot]?.removeAll { $0.id == attachmentID }
        if composerAttachments[slot]?.isEmpty == true { composerAttachments[slot] = nil }
    }

    func takeDraftAttachments(slot: UUID) -> [Attachment] {
        defer { composerAttachments[slot] = nil }
        return composerAttachments[slot] ?? []
    }

    func takeDraftAttachments(for productID: UUID) -> [Attachment] {
        takeDraftAttachments(slot: draftSlot(for: productID))
    }

    // MARK: - Taking files and pictures in
    //
    // Everything below names the draft it is for, fixed when the gesture was made: a file can take
    // a while to arrive, and he may be in another chat by then.

    /// An archived or closed chat takes nothing: the files would wait in a draft he cannot see, for
    /// a message that cannot be sent.
    func takesAttachments(for productID: UUID) -> Bool {
        conversations.viewedArchivedChat(for: productID) == nil
            && chatClosure(conversations.currentChatID(for: productID)) == nil
    }

    /// Attaches files. Each is waited for in the draft until its copy is made.
    func importFiles(_ urls: [URL], slot: UUID) {
        attachFiles(urls.filter(\.isFileURL).map {
            IncomingFile(url: $0, incoming: awaitAttachment(named: $0.lastPathComponent, slot: slot))
        }, slot: slot)
    }

    private struct IncomingFile {
        var url: URL
        var incoming: IncomingAttachment
    }

    private func awaitAttachment(named name: String?, slot: UUID) -> IncomingAttachment {
        let incoming = IncomingAttachment(name: name)
        composerIncoming[slot, default: []].append(incoming)
        return incoming
    }

    /// Copies the files of one gesture one after the other, so they stay in the order he gave them.
    /// One he took off meanwhile is not attached.
    private func attachFiles(_ files: [IncomingFile], slot: UUID, then done: (@MainActor () -> Void)? = nil) {
        guard !files.isEmpty else { return }
        let copy = capture.copyFile
        _Concurrency.Task { @MainActor in
            for file in files where self.incomingAttachments(slot: slot).contains(file.incoming) {
                let url = file.url
                let result = await _Concurrency.Task.detached(priority: .userInitiated) { copy(url) }.value
                guard self.incomingAttachments(slot: slot).contains(file.incoming) else {
                    if case .copied(let attachment) = result { self.capture.discard(attachment) }
                    continue
                }
                self.dropIncomingAttachment(file.incoming.id, slot: slot)
                switch result {
                case .copied(let attachment): self.addDraftAttachment(attachment, slot: slot)
                case .folder:
                    self.toast = ToastMessage(text: String(localized: "Drop files here; add folders as product resources."),
                                              kind: .info)
                case .failed: self.reportNotAttached(url.lastPathComponent)
                }
            }
            done?()
        }
    }

    private func reportNotAttached(_ name: String?) {
        let text = name.map { String(format: String(localized: "Could not attach %@"), $0) }
            ?? String(localized: "Could not attach the image")
        toast = ToastMessage(text: text, kind: .error)
    }

    /// Attaches whatever a pasteboard is actually carrying — the clipboard on ⌘V, or the drag
    /// pasteboard of a drop on the field.
    ///
    /// Answers `false` when there is nothing to attach, and that answer matters: ⌘V in the
    /// composer has to fall through to an ordinary text paste unless this took the contents.
    @discardableResult
    func importPasteboard(_ pasteboard: NSPasteboard, slot: UUID) -> Bool {
        let items = AttachmentPasteboard.items(pasteboard)
        attachFiles(items.compactMap { take($0, slot: slot) }, slot: slot)
        return !items.isEmpty
    }

    /// Attaches the picture of an item now, or hands back its file, already waited for.
    private func take(_ item: AttachmentPasteboard.Item, slot: UUID) -> IncomingFile? {
        if let image = item.image {
            importImageData(image.data, type: image.type,
                            named: image.name ?? item.file?.lastPathComponent, slot: slot)
            return nil
        }
        return item.file.map {
            IncomingFile(url: $0, incoming: awaitAttachment(named: $0.lastPathComponent, slot: slot))
        }
    }

    @discardableResult
    func importPasteboard(_ pasteboard: NSPasteboard, into productID: UUID) -> Bool {
        importPasteboard(pasteboard, slot: draftSlot(for: productID))
    }

    /// A name the clipboard is carrying for the pixels it hands over, if it is carrying one.
    ///
    /// A screenshot taken with ⌃⌘⇧4 has none — there is no file yet, and the generated name is the
    /// only honest answer. An image copied from a web page or a document usually does, and the
    /// name is often the only place the sender put a word about what the picture IS.
    nonisolated static func pasteboardName(from item: NSPasteboardItem) -> String? {
        for type in ["public.url-name", "com.apple.pasteboard.promised-suggested-file-name"] {
            if let name = item.string(forType: .init(type))?
                .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return name
            }
        }
        if let string = item.string(forType: .init("public.url")),
           let url = URL(string: string) {
            let last = url.lastPathComponent
            if !last.isEmpty, last != "/" { return last }
        }
        return nil
    }

    /// Files a loose image — pasted pixels, or a screenshot handed over as raw data — as an
    /// attachment of its own.
    ///
    /// macOS hands a dragged screenshot thumbnail over as BYTES, not as a file: the shot is still
    /// only a promise on its way to the desktop, so the drag carries `public.png` and a suggested
    /// name and no file URL anyone can open. Everything downstream wants a file, so the bytes get
    /// written into the attachment store here.
    @discardableResult
    func importImageData(_ data: Data, type: UTType = .png, named name: String? = nil,
                         slot: UUID) -> Bool {
        // Bytes known only to be "some image" get re-encoded rather than saved under
        // a guessed extension.
        var data = data
        var type = type
        if type == .image || type == .tiff {
            guard let png = AttachmentPasteboard.pngData(from: data) else {
                reportNotAttached(name)
                return false
            }
            data = png
            type = .png
        }
        let filename = Self.uniqueFilename(Self.imageFilename(named: name, type: type),
                                           taken: draftAttachments(slot: slot).map(\.filename))
        guard let attachment = capture.writeData(data, filename: filename, kind: .image) else {
            reportNotAttached(name)
            return false
        }
        addDraftAttachment(attachment, slot: slot)
        return true
    }

    @discardableResult
    func importImageData(_ data: Data, type: UTType = .png, named name: String? = nil,
                         into productID: UUID) -> Bool {
        importImageData(data, type: type, named: name, slot: draftSlot(for: productID))
    }

    /// A name the attachment chip can show and a file the agent can open.
    ///
    /// The screenshot's own suggested name is kept — it is what he will recognise — but it arrives
    /// without a guarantee of an extension, and an image saved without one is a file nothing knows
    /// how to open.
    nonisolated static func imageFilename(named name: String?, type: UTType,
                                          at date: Date = Date()) -> String {
        let trimmed = name?.trimmingCharacters(in: .whitespaces)
        let base = (trimmed?.isEmpty == false ? trimmed : nil)
            ?? "\(String(localized: "Pasted image")) \(Self.stamp(date))"
        // Only a suffix that actually names an image counts as one. A screenshot is called
        // "Screenshot 2026-09-11 at 4.04.47 PM", so the text after the last dot is "47 PM" —
        // treating that as the extension writes a file nothing can open.
        let suffix = (base as NSString).pathExtension
        if !suffix.isEmpty, let known = UTType(filenameExtension: suffix), known.conforms(to: .image) {
            return base
        }
        return "\(base).\(type.preferredFilenameExtension ?? "png")"
    }

    /// A name no other attachment already waiting in this message carries.
    ///
    /// The generated name is stamped to the second, so several images arriving in one gesture all
    /// got the SAME one: four screenshots went out as four copies of "Pasted image
    /// 2026-09-15 at 11.56.32.png". The director had written what each bug was in those file
    /// names, and by the time the agent read the message there was no way to tell which was
    /// which — or that there had been four different descriptions at all. Finder's own answer to
    /// a collision: number them.
    nonisolated static func uniqueFilename(_ name: String, taken: [String]) -> String {
        guard taken.contains(name) else { return name }
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            if !taken.contains(candidate) { return candidate }
            n += 1
        }
    }

    nonisolated static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter.string(from: date)
    }

    // MARK: - Files still on their way

    func incomingAttachments(slot: UUID) -> [IncomingAttachment] { composerIncoming[slot] ?? [] }

    /// Stops waiting for a file that has not arrived. If it does later, it is not attached.
    /// `false` when it was not waited for any more.
    @discardableResult
    func dropIncomingAttachment(_ id: UUID, slot: UUID) -> Bool {
        guard composerIncoming[slot]?.contains(where: { $0.id == id }) == true else { return false }
        composerIncoming[slot]?.removeAll { $0.id == id }
        if composerIncoming[slot]?.isEmpty == true { composerIncoming[slot] = nil }
        return true
    }

    /// Takes a drop: each thing from the drag's own pasteboard, and what is not on it yet from the
    /// drag's promise of it. `overText`: dropped where words cannot go, so a picture beside them
    /// is what was meant.
    ///
    /// Called while the drop is being made: AppKit gives promised files at no other time, so a test
    /// hands over its own `promises`.
    @discardableResult
    func importDrop(from pasteboard: NSPasteboard, slot: UUID, overText: Bool = false,
                    promises: (NSPasteboard) -> [NSFilePromiseReceiver?] = AttachmentPasteboard.promises) -> Bool {
        let items = readyItems(pasteboard, overText: overText)
        guard !items.isEmpty else { return importPasteboard(pasteboard, slot: slot) }
        let promised = items.contains { $0 == nil } ? promises(pasteboard) : items.map { _ in nil }
        var files: [IncomingFile] = []
        for (item, promise) in zip(items, promised) {
            if let item {
                take(item, slot: slot).map { files.append($0) }
            } else if let promise {
                receive(promise, slot: slot)
            } else {
                reportNotAttached(nil)
            }
        }
        attachFiles(files, slot: slot)
        return true
    }

    /// What of a drag can be read now; `nil` for what cannot, a file not written yet included.
    private func readyItems(_ pasteboard: NSPasteboard, overText: Bool) -> [AttachmentPasteboard.Item?] {
        AttachmentPasteboard.eachItem(pasteboard, overText: overText).map { item in
            guard let item, item.image == nil, let file = item.file else { return item }
            return FileManager.default.fileExists(atPath: file.path) ? item : nil
        }
    }

    /// Has a promised file written into a folder of its own, attaches it, and removes the folder.
    private func receive(_ promise: NSFilePromiseReceiver, slot: UUID) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("promised-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else {
            reportNotAttached(nil)
            return
        }
        // One promise can be of several files; the reader is called once for each.
        var waiting = promise.fileTypes.map { _ in awaitAttachment(named: nil, slot: slot) }
        promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: .main) { url, error in
            MainActor.assumeIsolated {
                guard !waiting.isEmpty else { return }
                let incoming = waiting.removeFirst(), last = waiting.isEmpty
                guard error == nil else {
                    if self.dropIncomingAttachment(incoming.id, slot: slot) { self.reportNotAttached(url.lastPathComponent) }
                    if last { try? FileManager.default.removeItem(at: folder) }
                    return
                }
                self.attachFiles([IncomingFile(url: url, incoming: incoming)], slot: slot) {
                    if last { try? FileManager.default.removeItem(at: folder) }
                }
            }
        }
    }

    // MARK: - Sending

    nonisolated static func answeredNumber(in text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let colon = trimmed.firstIndex(of: ":"),
              trimmed.distance(from: trimmed.startIndex, to: colon) <= 2,
              let n = Int(trimmed[trimmed.startIndex..<colon]), n >= 1 else { return nil }
        return n
    }

    func send(_ raw: String, attachments: [Attachment] = []) {
        composerIntent = .newTask
        sendDirectMessage(raw, attachments: attachments)
    }

    // MARK: - Pause / resume

    func pause(task: BacklogTask) {
        guard let path = task.projectPath else { return }
        note(.workersStopped, .info, "Ставлю на паузу «\(task.title)».", projectPath: path, taskID: task.id)
        if let productID = productID(for: task) {
            conversations.postEvent(String(localized: "The task is paused — it stops after the current step."),
                                    productID: productID, tone: .neutral, taskID: task.id)
        }
        perform(String(localized: "Pausing after the current step")) {
            await self.client.stopNightShift(project: path)
        }
    }

    func resume(task: BacklogTask) {
        dispatch(task: task, continuing: true)
    }

    // MARK: - Project lookups for a task

    func project(for task: BacklogTask) -> Project? {
        if let id = task.projectID, let p = projects.project(id: id) { return p }
        if let path = task.projectPath { return projects.project(path: path) }
        return nil
    }

    func projectRemote(for task: BacklogTask) -> String? {
        project(for: task)?.gitRemote
    }
}

extension AppModel {

    /// The run waiting on this card's question, if one still is.
    private func questionHolder(for entry: ConversationEntry) -> SupervisorInstance? {
        entry.chatID
            .flatMap { conversations.chat(id: $0)?.session }
            .flatMap { matchingInstance(for: $0) }
            // Written as a `map` over the question rather than a comparison against `nil`: Swift
            // 6.4 calls that comparison ambiguous here, and the whole target stopped compiling.
            .flatMap { instance -> SupervisorInstance? in instance.pendingQuestion.map { _ in instance } }
            // Or the run still being started for it, waiting on a screen of Claude's own.
            ?? startingInstance(for: entry.chatID)
    }

    /// The phone's way in: the same answer, waited for. Returns nil once it went in, or why not.
    ///
    /// A screen of Claude's own is answered with keys, and the keys can be refused — the screen moved
    /// on, or the answer is not one of its choices. The Mac says so in a toast; the phone was told
    /// "sent", showed the answer as a message, and nothing reached Claude (6 Oct: four answers to a
    /// permission dialog, each a bubble, none a keypress). Now the phone hears the reason, and the
    /// chat gets the answer only once Claude did.
    func answerUnboundQuestionWaiting(entry: ConversationEntry, text: String) async -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let holding = questionHolder(for: entry), let pending = holding.pendingQuestion,
              pending.source == .terminal, pending.reasonCode != "codex_unavailable", !t.isEmpty else {
            answerUnboundQuestion(entry: entry, text: text)
            return nil
        }
        let answeredAt = Date()
        noteScreenAnswer(chatID: entry.chatID, at: answeredAt)
        let result = await client.answerTerminalQuestion(session: holding.session, expected: pending, answer: t,
                                                         slug: holding.slug)
        guard result.ok else {
            let detail = (result.stderr.isEmpty ? result.stdout : result.stderr)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? String(localized: "Could not answer Claude.") : detail
        }
        // At the moment it was given: what Claude did after it is drawn below it.
        conversations.appendUser(t, productID: entry.productID, chatID: entry.chatID, at: answeredAt)
        if let productID = task(forInstance: holding)?.productID { products.worked(productID) }
        note(.answerSent, .info, "Відповідь надіслано — «\(holding.projectName)» продовжує.",
             detail: t, projectPath: holding.projectPath, taskID: task(forInstance: holding)?.id)
        await refresh()
        return nil
    }

    func answerUnboundQuestion(entry: ConversationEntry, text: String) {
        conversations.appendUser(text, productID: entry.productID, chatID: entry.chatID)

        let holding = questionHolder(for: entry)
        guard let holding else {
            // Into the question's own chat: the answer may have come from the phone, and the chat
            // open on the Mac can be a different one.
            conversations.appendForeman(String(localized: "That worker is no longer waiting for an answer — the question is gone."),
                                        productID: entry.productID, chatID: entry.chatID)
            conversations.remove(entryID: entry.id)
            return
        }
        answerQuestion(holding, text)

    }
}
