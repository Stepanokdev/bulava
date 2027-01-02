import Foundation

nonisolated struct ChatSessionBinding: Codable, Equatable, Sendable {

    var primaryProjectID: UUID?
    var projectPath: String
    var claudeSessionID: String?

    var codexThreadID: String?
    /// A fingerprint of the context the Codex thread was last given. A Codex turn carries nothing
    /// but the message; the context goes in at the start of a thread, and again whenever it changes —
    /// a new folder, a new word about the product, a newer engine.
    var codexContextDigest: String?
    var activeRunID: String?
    var branch: String?
    var startedAt: Date
    var outcomeAt: Date?

    var lastCompletedTurnKey: String?

    var lastReportedTurnKey: String?
    var reportPaths: [String]
    /// The moments he answered a screen of Claude's own — a permission dialog, a choice — in this
    /// chat. The transcript keeps no trace of such an answer, so the chat's feed splits the turn
    /// at these: what Claude did after the answer shows below it (`ChatTranscriptFeed.fold`), and
    /// the same way after Bulava restarts and reads the transcript again from the start.
    var screenAnswers: [Date]
    /// The folder this conversation worked in before he moved it, until the new folder's session
    /// or thread has been handed the conversation. A session belongs to the folder it was started in,
    /// so moving a chat starts a new one — and that new session knows nothing of what was said. While
    /// this is set, the next message carries the last part of the conversation with it
    /// (`ChatFolderMove.preamble`). A session having started is not enough to clear it: the message
    /// that carries the hand-over can still fail on its way, and its retry must carry it again.
    var movedFrom: String?
    /// The message carrying the hand-over now (`movedFrom`), so a second message sent while it is on
    /// its way does not carry the same conversation again. A failed one gives it up to the next.
    var handoffEntryID: UUID?

    init(primaryProjectID: UUID?, projectPath: String, claudeSessionID: String? = nil,
         codexThreadID: String? = nil, codexContextDigest: String? = nil,
         activeRunID: String? = nil, branch: String? = nil, startedAt: Date = Date(),
         outcomeAt: Date? = nil, lastCompletedTurnKey: String? = nil,
         lastReportedTurnKey: String? = nil, reportPaths: [String] = [], screenAnswers: [Date] = [],
         movedFrom: String? = nil, handoffEntryID: UUID? = nil) {
        self.primaryProjectID = primaryProjectID
        self.projectPath = projectPath
        self.claudeSessionID = claudeSessionID
        self.codexThreadID = codexThreadID
        self.codexContextDigest = codexContextDigest
        self.activeRunID = activeRunID
        self.branch = branch
        self.startedAt = startedAt
        self.outcomeAt = outcomeAt
        self.lastCompletedTurnKey = lastCompletedTurnKey
        self.lastReportedTurnKey = lastReportedTurnKey
        self.reportPaths = reportPaths
        self.screenAnswers = screenAnswers
        self.movedFrom = movedFrom
        self.handoffEntryID = handoffEntryID
    }

    /// A folder chosen for a chat before anything was said in it — and nothing else: no session,
    /// no run, no report. What `ChatFolderMove` writes for a chat that has not started.
    var isOnlyAChosenFolder: Bool {
        primaryProjectID != nil && claudeSessionID == nil && codexThreadID == nil
            && activeRunID == nil && reportPaths.isEmpty
    }

    // MARK: Turn keys

    static func turnKeyParts(_ key: String) -> (prompt: String, segment: Int) {
        guard let hash = key.lastIndex(of: "#"),
              let n = Int(key[key.index(after: hash)...]), n >= 0 else { return (key, 0) }
        return (String(key[..<hash]), n)
    }

    func hasReported(turnKey: String) -> Bool {
        guard let reported = lastReportedTurnKey else { return false }
        let done = Self.turnKeyParts(reported), asked = Self.turnKeyParts(turnKey)
        return done.prompt == asked.prompt && asked.segment <= done.segment
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        primaryProjectID = try? c.decodeIfPresent(UUID.self, forKey: .primaryProjectID)
        projectPath = (try? c.decode(String.self, forKey: .projectPath)) ?? ""
        claudeSessionID = try? c.decodeIfPresent(String.self, forKey: .claudeSessionID)
        codexThreadID = try? c.decodeIfPresent(String.self, forKey: .codexThreadID)
        codexContextDigest = try? c.decodeIfPresent(String.self, forKey: .codexContextDigest)
        activeRunID = try? c.decodeIfPresent(String.self, forKey: .activeRunID)
        branch = try? c.decodeIfPresent(String.self, forKey: .branch)
        startedAt = (try? c.decode(Date.self, forKey: .startedAt)) ?? Date()
        outcomeAt = try? c.decodeIfPresent(Date.self, forKey: .outcomeAt)
        lastCompletedTurnKey = try? c.decodeIfPresent(String.self, forKey: .lastCompletedTurnKey)
        lastReportedTurnKey = try? c.decodeIfPresent(String.self, forKey: .lastReportedTurnKey)
        reportPaths = (try? c.decode([String].self, forKey: .reportPaths)) ?? []
        screenAnswers = (try? c.decode([Date].self, forKey: .screenAnswers)) ?? []
        movedFrom = try? c.decodeIfPresent(String.self, forKey: .movedFrom)
        handoffEntryID = try? c.decodeIfPresent(UUID.self, forKey: .handoffEntryID)
    }
}

/// The models and depths one conversation runs on.
///
/// A dialog's own, not the app's: one chat can be on the deepest model while another is on the
/// cheapest, and choosing in one never moves the other. Settings holds the default a new chat
/// starts from.
nonisolated struct RunChoices: Codable, Equatable, Sendable {
    var claudeModel: ClaudeModelChoice
    var claudeEffort: ClaudeEffortChoice
    var codexModel: String
    var codexEffort: CodexEffortChoice

    init(claudeModel: ClaudeModelChoice = .auto, claudeEffort: ClaudeEffortChoice = .auto,
         codexModel: String = "", codexEffort: CodexEffortChoice = .auto) {
        self.claudeModel = claudeModel
        self.claudeEffort = claudeEffort
        self.codexModel = codexModel
        self.codexEffort = codexEffort
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        claudeModel = (try? c.decode(ClaudeModelChoice.self, forKey: .claudeModel)) ?? .auto
        claudeEffort = (try? c.decode(ClaudeEffortChoice.self, forKey: .claudeEffort)) ?? .auto
        codexModel = (try? c.decode(String.self, forKey: .codexModel)) ?? ""
        codexEffort = (try? c.decode(CodexEffortChoice.self, forKey: .codexEffort)) ?? .auto
    }
}

nonisolated struct Chat: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var productID: UUID

    var title: String
    var createdAt: Date

    var updatedAt: Date

    var archived: Bool
    var pinned: Bool

    var firstMessage: String

    var session: ChatSessionBinding?

    /// Nil until the chat has choices of its own — a chat made before this existed, or a new one
    /// nobody has sent from yet. Such a chat follows the default.
    var run: RunChoices?

    /// The automation run this conversation is. Such a chat is kept out of the product's list of
    /// conversations — a year of weekly runs would bury his own — but never out of anything that
    /// tells him something is waiting.
    var automationRunID: UUID?

    /// An assistant of his started this conversation (connected through the link), not he. Listed apart
    /// from his own chats; everything else about it is an ordinary chat.
    var byAgent: Bool = false

    /// A quick chat: its messages are answered, not prepared and reviewed — no classification, no
    /// precedent search, no Codex. Asked for when the chat is made (`chat.create {quick}`) and kept with
    /// it; the mode every other chat works in is not touched. Codex is left out only in a plain folder:
    /// in one with git commits the work is code, and it is reviewed like anybody's.
    var quick: Bool = false

    /// The separate copy this conversation works in instead of his folder.
    var workCopyID: UUID?

    /// He asked for this conversation to work in a separate copy. The copy is made with the first
    /// message, from the branch his folder is on at that moment.
    var wantsCopy: Bool = false

    /// The pipeline this conversation's messages go through. Nil follows the chat mode in
    /// Settings, which is what every chat did before pipelines could be chosen.
    var pipelineID: String?

    var isAutomationRun: Bool { automationRunID != nil }

    init(id: UUID = UUID(), productID: UUID, title: String = "", createdAt: Date = Date(),
         updatedAt: Date = Date(), archived: Bool = false, pinned: Bool = false,
         firstMessage: String = "", session: ChatSessionBinding? = nil) {
        self.id = id
        self.productID = productID
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.archived = archived
        self.pinned = pinned
        self.firstMessage = firstMessage
        self.session = session
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        productID = try c.decode(UUID.self, forKey: .productID)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        createdAt = (try? c.decode(Date.self, forKey: .createdAt)) ?? Date()
        updatedAt = (try? c.decode(Date.self, forKey: .updatedAt)) ?? createdAt
        archived = (try? c.decode(Bool.self, forKey: .archived)) ?? false
        pinned = (try? c.decode(Bool.self, forKey: .pinned)) ?? false
        firstMessage = (try? c.decode(String.self, forKey: .firstMessage)) ?? ""
        session = try? c.decodeIfPresent(ChatSessionBinding.self, forKey: .session)
        run = try? c.decodeIfPresent(RunChoices.self, forKey: .run)
        automationRunID = try? c.decodeIfPresent(UUID.self, forKey: .automationRunID)
        byAgent = (try? c.decode(Bool.self, forKey: .byAgent)) ?? false
        quick = (try? c.decode(Bool.self, forKey: .quick)) ?? false
        workCopyID = try? c.decodeIfPresent(UUID.self, forKey: .workCopyID)
        wantsCopy = (try? c.decode(Bool.self, forKey: .wantsCopy)) ?? false
        pipelineID = try? c.decodeIfPresent(String.self, forKey: .pipelineID)
    }

    static func title(from message: String) -> String {
        let flat = message
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !flat.isEmpty else { return String(localized: "New chat") }

        var candidate = flat
        if let stop = flat.firstIndex(where: { ".!?".contains($0) }),
           flat.distance(from: flat.startIndex, to: stop) > 12 {
            candidate = String(flat[flat.startIndex..<stop])
        }
        if candidate.count <= 52 { return candidate }
        let cut = String(candidate.prefix(52))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > 20 {
            return String(cut[cut.startIndex..<space]) + "…"
        }
        return cut + "…"
    }
}
