package com.stepanok.bulava.ui.chat

import com.stepanok.bulava.link.ChatState
import com.stepanok.bulava.link.Entry

/**
 * Busy Chat on the phone: the same conversation for a busy person, chosen as the Mac chooses it
 * (`BusyChatItem.items` in `AppModel+BusyChat.swift`) — his messages, what the agent said with `say`,
 * the last words of each finished turn, and the questions it waits on. No steps, no tool calls, no
 * cards. A turn's last words are placed by when it ended, after everything said during it.
 *
 * His messages carry where they are in Busy Chat (`busy`: waiting for the agent's next step, or
 * read) in place of the console's delivery line; "not delivered" stays when the Mac says nothing else.
 */
fun busyEntries(entries: List<Entry>): List<Entry> {
    val shown = entries.mapNotNull { e ->
        when (e.kind) {
            // A message he took back and replaced keeps its strike-through and shows its Busy line
            // under it, as on the Mac; any other takes the Busy line in place of the console's.
            "user" -> if (e.delivery?.code == "replaced") e
                      else e.busy?.let { e.copy(delivery = it, busy = null) } ?: e
            "question" -> e
            "agent", "codex" -> when {
                e.said == true -> e
                e.finished == true -> finalWords(e)
                else -> null          // a turn still running is the console's
            }
            else -> null
        }
    }
    return shown.withIndex()
        .sortedWith(compareBy<IndexedValue<Entry>>({ busyAt(it.value) }, { it.index }))
        .map { it.value }
}

/**
 * The status line in Busy Chat: what the run is (working, waiting for you, replied) without the
 * step it is on — "Reading Export.swift" is the console's.
 */
fun busyStatus(state: ChatState): ChatState = state.copy(activity = null)

/** The lines under his message, in order: its delivery (or Busy line), then a Busy line kept beside a strike-through. */
fun receiptLines(e: Entry): List<com.stepanok.bulava.link.Delivery> = listOfNotNull(e.delivery, e.busy)

/** The console shows none of Busy Chat's lines: those belong to the Busy face. */
fun consoleEntries(entries: List<Entry>): List<Entry> =
    if (entries.none { it.busy != null }) entries else entries.map { if (it.busy != null) it.copy(busy = null) else it }

/** When it was said: a finished turn's words when it ended; everything else when it was written. */
fun busyAt(e: Entry): Long =
    if (e.said != true && e.finished == true) e.endedAtMs ?: e.atMs else e.atMs

/** A finished turn reduced to its last words: its final markdown block, or its text. */
private fun finalWords(e: Entry): Entry? {
    val last = e.blocks.lastOrNull { it.kind == "markdown" && it.text.isNotBlank() }
    return when {
        // Its buttons stay: an offer like "fix it and add the test?" is a question to him.
        // The text too: Find reads it, and must find only what is on screen.
        last != null -> e.copy(blocks = listOf(last.copy(text = last.text.trim())), text = last.text.trim(), explanation = null)
        e.blocks.none { it.kind == "markdown" } && e.text.isNotBlank() ->
            e.copy(blocks = emptyList(), text = e.text.trim(), explanation = null)
        else -> null
    }
}
