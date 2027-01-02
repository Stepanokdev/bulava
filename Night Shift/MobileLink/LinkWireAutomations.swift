import Foundation

// What the automations, the run's steps and the chat's place send to the phone. The same rules as
// `LinkWire.swift`: a field is only ever added, with a default, and codes travel as strings.

// MARK: - Automations

/// The line in the home that says there are automations, and how many of their runs wait for him.
nonisolated struct AutomationsSummaryDTO: Codable, Equatable, Sendable {
    var total: Int
    var waiting: Int
}

nonisolated struct AutomationsDTO: Codable, Equatable, Sendable {
    /// Runs that wait for him, newest first, whichever automation they belong to.
    var waiting: [AutomationRunDTO]
    var groups: [AutomationGroupDTO]
    var canCreate: Bool
}

nonisolated struct AutomationGroupDTO: Codable, Equatable, Sendable {
    var productID: String
    var product: String
    var automations: [AutomationDTO]
}

nonisolated struct AutomationDTO: Codable, Equatable, Sendable {
    var id: String
    var productID: String
    var name: String
    /// When it starts, in words: "Weekdays at 09:00".
    var line: String
    var folder: String?
    var enabled: Bool
    /// "Next run tomorrow 09:00", "Switched itself off".
    var status: String
    /// neutral | attention
    var statusTone: String
    /// The last runs, oldest first.
    var recent: [RunDotDTO]
    var waiting: Int
}

nonisolated struct RunDotDTO: Codable, Equatable, Sendable {
    var tone: String
    var quiet: Bool
    var label: String
}

nonisolated struct AutomationPageDTO: Codable, Equatable, Sendable {
    var automation: AutomationDTO
    var product: String
    /// Why it switched itself off; nil while it is on and when he switched it off.
    var paused: String?
    var facts: [FactDTO]
    var brief: String
    var revision: Int
    var runs: [RunLineDTO]
}

nonisolated struct FactDTO: Codable, Equatable, Sendable {
    /// folder | tray | eye | tools | check | branch | ask | report | quiet | calendar | warning | info
    var icon: String
    var text: String
    var detail: String?
    var tone: String
}

/// One run, or a stretch of quiet ones folded under what `quiet` says.
nonisolated struct RunLineDTO: Codable, Equatable, Sendable {
    var quiet: String?
    var runs: [AutomationRunDTO]
}

nonisolated struct AutomationRunDTO: Codable, Equatable, Sendable {
    var id: String
    var automationID: String
    var automation: String
    /// Codes: asks | away | preparing | question | running | skipped | stopped | failed | merged |
    /// discarded | changes | done | nothing | report | unverified | finished.
    var state: StatusDTO
    var atMs: Int64
    /// When, in the Mac's words: "Today 09:00".
    var at: String
    var reason: String
    /// The first line of what it said about itself, or why it did not run.
    var gist: String?
    /// Its conversation. Whole, because the home carries only the newest runs' (`automationChatsSent`).
    var chat: ChatSummaryDTO?
    var writingReport: Bool?
    var actions: [ActionDTO]
}

// MARK: The form

nonisolated struct AutomationFormDTO: Codable, Equatable, Sendable {
    /// Nil for a new one.
    var id: String?
    var productID: String
    var projectID: String
    var name: String
    var brief: String
    /// The brief's version the form was opened on; sent back with the form.
    var revision: Int
    /// Nil when it starts on a watch or an event, which are set up at the Mac; `whenOnMac` says which.
    var when: AutomationWhenDTO?
    var whenOnMac: String?
    /// branch | checkOnly | job
    var mode: String
    var confirmFirst: Bool
    /// Nil follows the mode: a report for work on code, none for a job.
    var report: Bool?
    var places: [AutomationPlaceDTO]
    /// Weekdays in the order the week is read, 1 is Sunday, and their short names from Sunday.
    var weekOrder: [Int]
    var dayNames: [String]
    /// Its first option, "", is "as in chats".
    var pipeline: OptionGroupDTO?
}

nonisolated struct AutomationPlaceDTO: Codable, Equatable, Sendable {
    var productID: String
    var name: String
    var folders: [AutomationFolderDTO]
    /// The folder a new automation of this product starts with.
    var folder: String?
}

nonisolated struct AutomationFolderDTO: Codable, Equatable, Sendable {
    var id: String
    var name: String
    /// Work on code needs git; a folder without it can only be given a job.
    var git: Bool
}

nonisolated struct AutomationWhenDTO: Codable, Equatable, Sendable {
    /// manual | hourly | daily | weekdays | weekly | biweekly | monthly
    var kind: String
    /// Every how many hours, 1–12.
    var every: Int = 6
    /// 1 is Sunday.
    var days: [Int] = [2]
    var monthDay: Int = 1
    var hour: Int = 9
    var minute: Int = 0
    /// Only once he has stepped away from the Mac.
    var away: Bool = false
}

nonisolated struct AutomationNextDTO: Codable, Equatable, Sendable {
    /// "Next: tomorrow 09:00 · …"; nil when nothing is scheduled.
    var line: String?
}

nonisolated struct AutomationSaveDTO: Codable, Equatable, Sendable {
    /// Made by the phone for a new one, so a request sent twice makes one automation.
    var id: String
    var new: Bool
    var productID: String
    var projectID: String
    var name: String
    var brief: String
    var revision: Int
    /// Nil keeps the one it has.
    var when: AutomationWhenDTO?
    var mode: String
    var confirmFirst: Bool
    var report: Bool?
    /// "" or nil is "as in chats".
    var pipeline: String?
}

nonisolated struct AutomationSavedDTO: Codable, Equatable, Sendable {
    var id: String
}

// MARK: - A chat's run, step by step

nonisolated struct ChatRunDTO: Codable, Equatable, Sendable {
    /// The pipeline it goes through, by name.
    var pipeline: String?
    /// "The worker is on it".
    var sentence: String
    var detail: String?
    var tone: String
    /// False when nothing drives it any more: it is drawn standing still.
    var live: Bool
    /// Whether the line under the chat is shown; the full view is offered either way.
    var strip: Bool
    /// The step it is at, for the line under the chat.
    var current: String?
    var startedAtMs: Int64?
    /// When something was last heard from it.
    var lastAtMs: Int64?
    var stops: [RunStopDTO]
}

/// One stop of the rail: a step, or several that go side by side.
nonisolated struct RunStopDTO: Codable, Equatable, Sendable {
    var state: String
    var tone: String
    var steps: [RunStepDTO]
}

nonisolated struct RunStepDTO: Codable, Equatable, Sendable {
    var id: String
    var title: String
    /// queued | running | delivered | done | verified | failed | retrying | waiting | skipped |
    /// unavailable | cancelled | parked
    var state: String
    var label: String
    var tone: String
    var round: String?
    var note: String?
}

// MARK: - Where a chat works

/// The Mac's bar above a conversation that works in a copy, or that is an automation's run.
nonisolated struct ChatPlaceDTO: Codable, Equatable, Sendable {
    var automationID: String?
    /// "A run of “Morning check”".
    var title: String?
    var line: String
    /// Shows what the copy holds.
    var changes: ActionDTO?
}
