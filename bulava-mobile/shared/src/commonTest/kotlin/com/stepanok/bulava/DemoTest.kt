package com.stepanok.bulava

import com.stepanok.bulava.state.Decided
import com.stepanok.bulava.state.DecisionDraft
import com.stepanok.bulava.demo.DemoAutomations
import com.stepanok.bulava.demo.DemoMac
import com.stepanok.bulava.demo.DemoSession
import com.stepanok.bulava.link.AutomationSave
import com.stepanok.bulava.link.AutomationWhen
import com.stepanok.bulava.link.CallResult
import com.stepanok.bulava.link.LinkState
import com.stepanok.bulava.platform.KeyValueStore
import com.stepanok.bulava.platform.LinkTransport
import com.stepanok.bulava.platform.Notifier
import com.stepanok.bulava.platform.PhoneNotification
import com.stepanok.bulava.platform.PickedFile
import com.stepanok.bulava.platform.PlatformServices
import com.stepanok.bulava.state.AppController
import com.stepanok.bulava.state.Draft
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.isActive
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

/** The demo: the real screens' controller, a Mac inside the phone, and nothing of the real session touched. */
class DemoTest {

    /** The phone the demo runs on. Anything the demo does to it is written down. */
    private class Watched : PlatformServices {
        val touched = mutableListOf<String>()
        override val platformName = "ios"
        override fun deviceName() = "Test iPhone"
        override fun osVersion() = "iOS 26"
        override fun appVersion() = "1.0"
        override fun transport(): LinkTransport { touched += "transport"; error("the demo opened a real socket") }
        override val secure = store("secure")
        override val prefs = store("prefs")
        override val notifier = object : Notifier {
            override fun post(note: PhoneNotification) { touched += "notify" }
            override fun cancel(id: String) { touched += "cancel" }
        }
        override fun openUrl(url: String) { touched += "open $url" }
        override fun scanCode(onResult: (String?) -> Unit) { touched += "scan" }
        override fun pickImage(onResult: (PickedFile?) -> Unit) { touched += "pickImage" }
        override fun pickFile(onResult: (PickedFile?) -> Unit) { touched += "pickFile" }
        override fun discover(desktopID: String, onFound: (List<String>) -> Unit) { touched += "discover" }
        override fun keepLinkAlive(active: Boolean, macName: String) { touched += "keepAlive" }
        override fun notificationsAllowed() = true
        override fun requestNotifications() { touched += "requestNotifications" }
        override fun openAppSettings() { touched += "settings" }

        private fun store(name: String) = object : KeyValueStore {
            override fun get(key: String): String? = null
            override fun put(key: String, value: String) { touched += "$name.put $key" }
            override fun remove(key: String) { touched += "$name.remove $key" }
        }
    }

    /** On the test's clock, as foreground work — `backgroundScope` is not run by `advanceUntilIdle`. */
    private fun TestScope.demoScope() = CoroutineScope(StandardTestDispatcher(testScheduler) + SupervisorJob())

    private fun TestScope.demo(real: PlatformServices, language: String = "en", scope: CoroutineScope = demoScope()) =
        DemoSession.instant(real, language, { 1_790_000_000_000L + testScheduler.currentTime }, scope)

    @Test
    fun aMessageWrittenInBusyChatGoesAsBusyAndOneInTheConsoleDoesNot() = runTest {
        val real = Watched()
        val c = demo(real).controller
        advanceUntilIdle()
        assertTrue(c.can("chat.busy"), "the demo Mac offers Busy Chat")

        c.setBusyChat(true)
        val busyChat = c.newChatID()
        c.setDraft(busyChat, Draft("Як там експорт?"))
        c.send(DemoMac.LEDGER, busyChat)
        c.setBusyChat(false)                    // switched after Send: the message keeps its way
        advanceUntilIdle()
        val mine = assertNotNull(c.chats.value[busyChat]).entries.first { it.kind == "user" }
        assertEquals("waiting", mine.busy?.code, "sent with busy: true, so the Mac says it waits for the next step")

        val console = c.newChatID()
        c.setDraft(console, Draft("А тут?"))
        c.send(DemoMac.LEDGER, console)
        advanceUntilIdle()
        assertEquals(null, assertNotNull(c.chats.value[console]).entries.first { it.kind == "user" }.busy,
            "written in the console: no Busy way")
        assertFalse(real.touched.any { it.contains("busyChat") }, "the switch is the demo's own, not the real phone's")
    }

    @Test
    fun aNewMessageIsAnsweredTurnedIntoWorkAndReportedWithoutAMac() = runTest {
        val real = Watched()
        val c = demo(real).controller
        advanceUntilIdle()
        assertIs<LinkState.Connected>(c.link.state.value)
        val home = assertNotNull(c.home.value)
        assertEquals(listOf(DemoMac.LEDGER, DemoMac.CAFE), home.products.map { it.id })
        assertEquals(listOf("ask", "automation", "decide", "question"), home.attention.map { it.kind }.sorted(),
            "a question, a folder waiting for trust, an automation that asks to start, and questions waiting for decisions")

        val chat = c.newChatID()
        c.setDraft(chat, Draft("How is the budget screen built?"))
        c.send(DemoMac.LEDGER, chat)
        advanceUntilIdle()
        assertTrue(c.outbox.value.isEmpty(), "the message arrived, so nothing is left to send")
        assertTrue(assertNotNull(c.home.value).products.first().chats.any { it.id == chat }, "the first message made the chat")
        val answer = assertNotNull(c.chats.value[chat]).entries.last { it.kind == "agent" }
        assertEquals(true, answer.finished)
        assertTrue(answer.text.contains("How is the budget screen built?"))

        val yes = answer.actions.first { it.style == "primary" }
        assertTrue(c.invokeNow(yes))
        advanceUntilIdle()
        assertFalse(c.invokeNow(yes), "pressed twice, the work starts once")
        val cards = assertNotNull(c.chats.value[chat]).entries.filter { it.kind == "report" }
        assertEquals(1, cards.size)
        val card = assertNotNull(cards.single().card)
        assertEquals("reportReady", card.status.code)
        assertFalse(assertNotNull(c.chats.value[chat]).state.busy)

        val report = assertNotNull(c.openReport(assertNotNull(card.actions.first { it.kind == "report" }.target)))
        assertTrue(report.html.contains(card.title))
        val merge = card.actions.first { it.id.startsWith("demo.merge") }
        assertTrue(c.invokeNow(merge))
        advanceUntilIdle()
        assertEquals("merged", assertNotNull(c.chats.value[chat]).entries.last { it.kind == "report" }.card?.status?.code)
        assertFalse(c.invokeNow(merge), "merged once")

        // Permissions belong to the real session: the demo shows notifications as off and asks for nothing.
        assertFalse(c.platform.notificationsAllowed())
        c.platform.requestNotifications()
        c.platform.openAppSettings()
        c.platform.keepLinkAlive(true, "Demo Mac")
        assertEquals(emptyList(), real.touched, "the demo reached nothing of the real phone")
    }

    @Test
    fun theQuestionAndTheFolderAreAnsweredFromThePhone() = runTest {
        val c = demo(Watched()).controller
        advanceUntilIdle()
        c.openChat("demo-ship")
        c.openChat("demo-charts")
        advanceUntilIdle()

        val question = assertNotNull(c.chats.value["demo-ship"]).entries.first { it.kind == "question" }
        c.answer(question.id, listOf(listOf("42")), "")
        advanceUntilIdle()
        val ship = assertNotNull(c.chats.value["demo-ship"])
        assertEquals(false, ship.entries.first { it.id == question.id }.question?.answerable)
        assertEquals("42", ship.entries.last { it.kind == "user" }.text)
        assertEquals("event", ship.entries.last().kind)

        val trust = assertNotNull(c.chats.value["demo-charts"]).entries.first { it.asks.isNotEmpty() }.asks.single().actions.single()
        assertTrue(c.invokeNow(trust))
        advanceUntilIdle()
        assertEquals(listOf("automation", "decide"), assertNotNull(c.home.value).attention.map { it.kind }.sorted(),
            "both requests are answered; the questions and the automation wait for answers of their own")
        // Answered from the phone, as on a real Mac: the questions stop waiting, and opened again
        // they show what was sent.
        c.setDecisionDraft(DemoMac.PLAN_REF, DecisionDraft(choices = mapOf("widgets" to "Take it")))
        val sent = assertIs<Decided.Sent>(c.decide(DemoMac.PLAN_REF, "demo-1", null)).sent
        advanceUntilIdle()
        assertEquals(listOf("automation"), assertNotNull(c.home.value).attention.map { it.kind }, "only the automation waits now")
        val questions = assertNotNull(c.openReport("demo.report:${DemoMac.PLAN_REPORT}")?.decisions)
        assertEquals(sent?.id, questions.latest?.id)
        assertEquals(mapOf("widgets" to "Take it"), questions.latest?.choices)
        assertTrue(assertNotNull(c.chats.value["demo-charts"]).entries.any { it.kind == "agent" && it.finished == true })
    }

    @Test
    fun chatsKeepTheMacsOrderAndTheAutomationRunIsFoldedApart() = runTest {
        val c = demo(Watched()).controller
        advanceUntilIdle()
        fun ledger() = assertNotNull(c.home.value).products.first { it.id == DemoMac.LEDGER }.chats.map { it.id }
        val before = ledger()
        // Written in, the oldest chat stays where it is: the Mac lists chats by when they began.
        c.setDraft("demo-sync", Draft("And the widgets?"))
        c.send(DemoMac.LEDGER, "demo-sync")
        advanceUntilIdle()
        assertEquals(before, ledger())

        val cafe = assertNotNull(c.home.value).products.first { it.id == DemoMac.CAFE }
        assertEquals(listOf(DemoMac.LINKS_RUN), cafe.automationChats.map { it.id })
        assertEquals("Weekly link check", cafe.automationChats.single().automation)
        assertTrue(cafe.chats.none { it.id == DemoMac.LINKS_RUN || it.automation != null }, "a run is not one of the person's chats")
    }

    @Test
    fun anAutomationIsStartedMadeChangedAndDeletedFromThePhone() = runTest {
        val c = demo(Watched()).controller
        advanceUntilIdle()
        val home = { assertNotNull(c.home.value) }
        assertTrue(c.can("automations"))
        assertEquals(1, home().automations?.waiting)
        val ask = home().attention.single { it.kind == "automation" }
        assertEquals(AppController.Destination.AutomationPage(DemoAutomations.MORNING), AppController.place(ask, home()),
            "it has no chat yet: a tap leads to the automation")

        val start = ask.actions.first()
        assertTrue(c.invokeNow(start))
        advanceUntilIdle()
        assertEquals(0, home().automations?.waiting)
        assertFalse(c.invokeNow(start), "the same button again is refused")
        val page = done(c.automation(DemoAutomations.MORNING, seen = false))
        val run = page.runs.first().runs.single()
        assertEquals("finished", run.state.code)
        val chat = assertNotNull(run.chat)
        assertEquals("chat", run.actions.single().kind)
        assertEquals(chat.id, run.actions.single().target)

        val press = "8C2D2B0E-0000-4000-8000-000000000001"
        repeat(2) { done(c.runAutomation(DemoAutomations.LINKS, press)) }
        advanceUntilIdle()
        assertEquals(2, done(c.automation(DemoAutomations.LINKS, seen = true)).runs.count { it.quiet == null }, "one press is one run")

        val form = done(c.automationForm(null, DemoMac.CAFE))
        assertEquals(DemoMac.CAFE, form.productID)
        val save = AutomationSave(id = "NEW", new = true, productID = form.productID, projectID = form.projectID,
            name = "Sunday tidy", brief = "Tidy up.", `when` = AutomationWhen("weekly", days = listOf(1), hour = 10), mode = "job")
        repeat(2) { assertEquals("NEW", done(c.saveAutomation(save)).id) }
        assertEquals(3, home().automations?.total ?: 0, "sent twice, made once")
        done(c.setAutomation("NEW", false))
        assertFalse(done(c.automation("NEW", seen = true)).automation.enabled)
        done(c.deleteAutomation("NEW"))
        assertEquals("not_found", assertIs<AppController.Asked.Refused>(c.automation("NEW", seen = true)).code)
    }

    private fun <T> done(asked: AppController.Asked<T>): T = when (asked) {
        is AppController.Asked.Done -> asked.value
        is AppController.Asked.Refused -> error("refused: ${asked.code} ${asked.message}")
    }

    @Test
    fun anAgentsChatIsMarkedAndAChatShowsItsRunAndItsPipeline() = runTest {
        val c = demo(Watched()).controller
        advanceUntilIdle()
        val ledger = assertNotNull(c.home.value).products.first { it.id == DemoMac.LEDGER }
        assertEquals(listOf(DemoMac.AGENT_CHAT), ledger.chats.filter { it.agent == true }.map { it.id })

        c.openChat(DemoMac.LINKS_RUN)
        advanceUntilIdle()
        val state = assertNotNull(c.chats.value[DemoMac.LINKS_RUN]).state
        assertEquals(DemoAutomations.LINKS, state.place?.automationID)
        val run = assertNotNull(state.run)
        assertFalse(run.strip, "a finished run has no line under the chat, only its full view")
        assertTrue(run.stops.all { it.state == "done" })

        c.setOption("pipeline", "standard", DemoMac.LINKS_RUN)
        advanceUntilIdle()
        assertEquals("standard", assertNotNull(c.home.value).composer.pipeline?.selected)
        c.setOption("pipeline", "two-claudes", DemoMac.LINKS_RUN)
        advanceUntilIdle()
        assertEquals("standard", assertNotNull(c.home.value).composer.pipeline?.selected, "one that cannot run is not taken")
    }

    @Test
    fun whatTheDemoDoesNotSimulateIsSaidAtOnceNotTimedOut() = runTest {
        val c = demo(Watched()).controller
        advanceUntilIdle()
        val before = testScheduler.currentTime
        val r = c.link.call("folder.connect")
        assertIs<CallResult.Failed>(r)
        assertEquals("not_in_demo", r.error.code)
        assertTrue(r.error.message.isNotBlank())
        assertEquals(before, testScheduler.currentTime, "answered without waiting")
    }

    @Test
    fun leavingTheDemoStopsItsWorkMidSentence() = runTest {
        val scope = demoScope()
        val session = demo(Watched(), scope = scope)
        val c = session.controller
        advanceUntilIdle()
        val chat = c.newChatID()
        c.setDraft(chat, Draft("Anything"))
        c.send(DemoMac.CAFE, chat)
        session.close()
        advanceUntilIdle()
        assertFalse(scope.isActive, "its answers and work stop with it")
        assertIs<CallResult.Failed>(c.link.call("home.subscribe"), "and nothing is answered any more")
    }

    @Test
    fun theDemoSpeaksThePhonesLanguage() = runTest {
        val c = demo(Watched(), language = "uk").controller
        advanceUntilIdle()
        val home = assertNotNull(c.home.value)
        assertEquals("Демо-Mac", home.desktop.name)
        assertEquals("Облік витрат для iPhone", home.products.first().brief)
    }

    @Test
    fun theDemosCodeAsksForTheDemoAndPairsWithNothing() = runTest {
        val real = Watched()
        val c = AppController(real, demoScope()) { 1_790_000_000_000L + testScheduler.currentTime }
        advanceUntilIdle()
        val before = real.touched.toList()
        assertTrue(c.handleLink(" ${AppController.DEMO_LINK}\n"), "the code is understood, as scanned")
        assertEquals(1, c.demoRequests.replayCache.size, "the demo is asked for, even before a screen listens")
        advanceUntilIdle()
        assertIs<LinkState.Unpaired>(c.link.state.value, "no pairing is started")
        assertEquals(before, real.touched, "no socket, no stored pairing")
        c.demoStarted()
        assertTrue(c.demoRequests.replayCache.isEmpty(), "a screen that comes back later does not start it again")
        assertFalse(c.handleLink("bulava://demo/other"), "only the code itself")
    }
}
