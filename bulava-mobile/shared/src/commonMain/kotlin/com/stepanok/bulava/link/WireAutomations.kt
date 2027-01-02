package com.stepanok.bulava.link

import kotlinx.serialization.Serializable

// The automations, a chat's run step by step, and where a chat works. The Mac's side is
// `Night Shift/MobileLink/LinkWireAutomations.swift`; the rules are those of `Wire.kt`.

@Serializable
data class AutomationsSummary(val total: Int = 0, val waiting: Int = 0)

@Serializable
data class Automations(
    /** Runs that wait for the director, newest first, whichever automation they belong to. */
    val waiting: List<AutomationRun> = emptyList(),
    val groups: List<AutomationGroup> = emptyList(),
    val canCreate: Boolean = false,
)

@Serializable
data class AutomationGroup(
    val productID: String = "",
    val product: String = "",
    val automations: List<Automation> = emptyList(),
)

@Serializable
data class Automation(
    val id: String,
    val productID: String = "",
    val name: String = "",
    /** When it starts, in words: "Weekdays at 09:00". */
    val line: String = "",
    val folder: String? = null,
    val enabled: Boolean = false,
    /** "Next run tomorrow 09:00", "Switched itself off". */
    val status: String = "",
    /** neutral | attention */
    val statusTone: String = "neutral",
    /** The last runs, oldest first. */
    val recent: List<RunDot> = emptyList(),
    val waiting: Int = 0,
)

@Serializable
data class RunDot(val tone: String = "neutral", val quiet: Boolean = false, val label: String = "")

@Serializable
data class AutomationPage(
    val automation: Automation,
    val product: String = "",
    /** Why it switched itself off; null while it is on, and when the director switched it off. */
    val paused: String? = null,
    val facts: List<Fact> = emptyList(),
    val brief: String = "",
    val revision: Int = 0,
    val runs: List<RunLine> = emptyList(),
)

@Serializable
data class Fact(
    /** folder | tray | eye | tools | check | branch | ask | report | quiet | calendar | warning | info */
    val icon: String = "info",
    val text: String = "",
    val detail: String? = null,
    /** neutral | attention | active */
    val tone: String = "neutral",
)

/** One run, or a stretch of quiet ones folded under what [quiet] says. */
@Serializable
data class RunLine(val quiet: String? = null, val runs: List<AutomationRun> = emptyList())

@Serializable
data class AutomationRun(
    val id: String,
    val automationID: String = "",
    val automation: String = "",
    /**
     * Codes: asks | away | preparing | question | running | skipped | stopped | failed | merged |
     * discarded | changes | done | nothing | report | unverified | finished.
     */
    val state: Status = Status(),
    val atMs: Long = 0,
    /** When, in the Mac's words: "Today 09:00". */
    val at: String = "",
    val reason: String = "",
    /** The first line of what it said about itself, or why it did not run. */
    val gist: String? = null,
    /** Its conversation. Whole, because the home carries only the newest runs'. */
    val chat: ChatSummary? = null,
    val writingReport: Boolean? = null,
    val actions: List<Action> = emptyList(),
)

@Serializable
data class AutomationForm(
    /** Null for a new one. */
    val id: String? = null,
    val productID: String = "",
    val projectID: String = "",
    val name: String = "",
    val brief: String = "",
    /** The brief's version the form was opened on; sent back with the form. */
    val revision: Int = 0,
    /** Null when it starts on a watch or an event, which are set up at the Mac; [whenOnMac] says which. */
    val `when`: AutomationWhen? = null,
    val whenOnMac: String? = null,
    /** branch | checkOnly | job */
    val mode: String = "branch",
    val confirmFirst: Boolean = false,
    /** Null follows the mode: a report for work on code, none for a job. */
    val report: Boolean? = null,
    val places: List<AutomationPlace> = emptyList(),
    /** Weekdays in the order the week is read, 1 is Sunday, and their short names from Sunday. */
    val weekOrder: List<Int> = listOf(2, 3, 4, 5, 6, 7, 1),
    val dayNames: List<String> = emptyList(),
    /** Its first option, "", is "as in chats". Null when the Mac could not read its pipelines. */
    val pipeline: OptionGroup? = null,
)

@Serializable
data class AutomationPlace(
    val productID: String = "",
    val name: String = "",
    val folders: List<AutomationFolder> = emptyList(),
    /** The folder a new automation of this product starts with. */
    val folder: String? = null,
)

@Serializable
data class AutomationFolder(
    val id: String,
    val name: String = "",
    /** Work on code needs git; a folder without it can only be given a job. */
    val git: Boolean = true,
)

@Serializable
data class AutomationWhen(
    /** manual | hourly | daily | weekdays | weekly | biweekly | monthly */
    val kind: String = "daily",
    /** Every how many hours, 1–12. */
    val every: Int = 6,
    /** 1 is Sunday. */
    val days: List<Int> = listOf(2),
    val monthDay: Int = 1,
    val hour: Int = 9,
    val minute: Int = 0,
    /** Only once the director has stepped away from the Mac. */
    val away: Boolean = false,
)

@Serializable
data class AutomationNext(val line: String? = null)

@Serializable
data class AutomationSave(
    /** Made here for a new one, so a request sent twice makes one automation. */
    val id: String,
    val new: Boolean = false,
    val productID: String = "",
    val projectID: String = "",
    val name: String = "",
    val brief: String = "",
    val revision: Int = 0,
    /** Null keeps the one it has. */
    val `when`: AutomationWhen? = null,
    val mode: String = "branch",
    val confirmFirst: Boolean = false,
    val report: Boolean? = null,
    val pipeline: String? = null,
)

@Serializable
data class AutomationSaved(val id: String = "")

// MARK: A chat's run

@Serializable
data class ChatRun(
    /** The pipeline it goes through, by name. */
    val pipeline: String? = null,
    /** "The worker is on it". */
    val sentence: String = "",
    val detail: String? = null,
    val tone: String = "neutral",
    /** False when nothing drives it any more: it is drawn standing still. */
    val live: Boolean = false,
    /** Whether the line under the chat is shown; the full view is offered either way. */
    val strip: Boolean = false,
    /** The step it is at, for the line under the chat. */
    val current: String? = null,
    val startedAtMs: Long? = null,
    /** When something was last heard from it. */
    val lastAtMs: Long? = null,
    val stops: List<RunStop> = emptyList(),
)

/** One stop of the rail: a step, or several that go side by side. */
@Serializable
data class RunStop(val state: String = "queued", val tone: String = "neutral", val steps: List<RunStep> = emptyList())

@Serializable
data class RunStep(
    val id: String = "",
    val title: String = "",
    /**
     * queued | running | delivered | done | verified | failed | retrying | waiting | skipped |
     * unavailable | cancelled | parked
     */
    val state: String = "queued",
    val label: String = "",
    val tone: String = "neutral",
    /** "round 2 of 5". */
    val round: String? = null,
    val note: String? = null,
)

/** The Mac's bar above a conversation that works in a copy, or that is an automation's run. */
@Serializable
data class ChatPlace(
    val automationID: String? = null,
    /** "A run of “Morning check”". */
    val title: String? = null,
    val line: String = "",
    /** Shows what the copy holds. */
    val changes: Action? = null,
)
