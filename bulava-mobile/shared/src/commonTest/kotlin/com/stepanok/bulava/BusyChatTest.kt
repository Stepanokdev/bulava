package com.stepanok.bulava

import com.stepanok.bulava.link.Activity
import com.stepanok.bulava.link.Block
import com.stepanok.bulava.link.Delivery
import com.stepanok.bulava.link.Entry
import com.stepanok.bulava.link.ChatState
import com.stepanok.bulava.link.Status
import com.stepanok.bulava.ui.chat.busyEntries
import com.stepanok.bulava.ui.chat.busyStatus
import com.stepanok.bulava.ui.chat.findMatches
import com.stepanok.bulava.ui.chat.consoleEntries
import com.stepanok.bulava.ui.chat.receiptLines
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/** Busy Chat on the phone chooses and orders a chat the way the Mac's Busy face does. */
class BusyChatTest {

    private fun md(id: String, text: String) = Block(id = id, kind = "markdown", text = text)
    private val step = Block(id = "s", kind = "activity", activity = Activity(sentence = "Reading Export.swift", status = "done"))

    @Test
    fun onlyTheConversationAndATurnsLastWordsWhenItEnded() {
        val first = Entry(id = "u1", kind = "user", atMs = 1, text = "Зроби експорт")
        val turn = Entry(id = "t", kind = "agent", atMs = 2, finished = true, endedAtMs = 10,
            blocks = listOf(md("a", "Почав."), step, md("b", "  Готово: експорт є.  ")))
        val running = Entry(id = "r", kind = "agent", atMs = 3, finished = false, blocks = listOf(md("m", "Дивлюсь…")))
        val clarification = Entry(id = "u2", kind = "user", atMs = 5, text = "І з датами",
            delivery = Delivery("queued", "In line"), busy = Delivery("read", "Прочитано о 3:41"))
        val said = Entry(id = "s1", kind = "agent", atMs = 6, said = true, finished = true,
            blocks = listOf(md("said", "Взяв і дати"), Block(id = "p", kind = "gallery")))
        val question = Entry(id = "q", kind = "question", atMs = 7, text = "Яку кнопку лишити?")
        val event = Entry(id = "e", kind = "event", atMs = 8, text = "службове")
        val onlySteps = Entry(id = "o", kind = "agent", atMs = 9, finished = true, blocks = listOf(step))
        val codex = Entry(id = "c", kind = "codex", atMs = 11, finished = true, blocks = listOf(md("c", "Відповідь Codex")))

        val shown = busyEntries(listOf(first, turn, running, clarification, said, question, event, onlySteps, codex))
        assertEquals(listOf("u1", "u2", "s1", "q", "t", "c"), shown.map { it.id },
            "his words, what was said during the turn and the question before the turn's end; no steps, no running turn")
        val end = shown.first { it.id == "t" }
        assertEquals(listOf("Готово: експорт є."), end.blocks.map { it.text }, "only its last words")
        assertNull(end.explanation)
        assertEquals("read", shown.first { it.id == "u2" }.delivery?.code, "the Busy state in place of the console's line")
        assertEquals(2, shown.first { it.id == "s1" }.blocks.size, "a said answer keeps its pictures")
    }

    @Test
    fun aMessageHeReplacedStaysStruckThroughThoughTheAgentHadReadIt() {
        val replaced = Entry(id = "u", kind = "user", atMs = 1, text = "Зроби синім",
            delivery = Delivery("replaced", "Replaced"), busy = Delivery("read", "Прочитано о 3:41"))
        val shown = busyEntries(listOf(replaced)).single()
        assertEquals("replaced", shown.delivery?.code, "struck through")
        assertEquals(listOf("replaced", "read"), receiptLines(shown).map { it.code }, "and its Busy line under it")
        val plain = Entry(id = "p", kind = "user", atMs = 2, text = "x", busy = Delivery("read", "Прочитано о 3:42"))
        assertEquals(listOf("read"), receiptLines(busyEntries(listOf(plain)).single()).map { it.code }, "one line, not two")
        assertEquals(emptyList(), receiptLines(consoleEntries(listOf(plain)).single()), "the console shows no Busy line")
    }

    @Test
    fun findSeesOnlyTheWordsOnScreen() {
        val turn = Entry(id = "t", kind = "agent", atMs = 2, finished = true, endedAtMs = 3,
            text = "Проміжна думка про кеш. Готово: експорт є.",
            blocks = listOf(md("a", "Проміжна думка про кеш."), md("b", "Готово: експорт є.")))
        val shown = busyEntries(listOf(turn))
        assertEquals("Готово: експорт є.", shown.single().text)
        assertEquals(emptyList(), findMatches(shown, "кеш"), "a hidden word is not found")
        assertEquals(listOf(0), findMatches(shown, "експорт"))
    }

    @Test
    fun theStatusLineSaysWhatTheRunIsNotWhichStepItIsOn() {
        val working = ChatState(id = "c", status = Status("working", "Bulava is working", "neutral", true),
            activity = "Reading ExportController.swift", degradation = "Working without Codex")
        val busy = busyStatus(working)
        assertNull(busy.activity, "the step is the console's")
        assertEquals("Bulava is working", busy.status.label)
        assertEquals("Working without Codex", busy.degradation)
    }

    @Test
    fun hisMessageWithoutABusyStateKeepsItsDelivery() {
        val failed = Entry(id = "u", kind = "user", atMs = 1, text = "x", delivery = Delivery("failed", "Not delivered"))
        assertEquals("failed", busyEntries(listOf(failed)).single().delivery?.code)
    }
}
