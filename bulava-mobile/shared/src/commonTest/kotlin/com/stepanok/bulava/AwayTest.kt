package com.stepanok.bulava

import com.stepanok.bulava.link.Credential
import com.stepanok.bulava.link.LinkClient
import com.stepanok.bulava.link.LinkJson
import com.stepanok.bulava.link.LinkState
import com.stepanok.bulava.link.PairedMac
import com.stepanok.bulava.link.Remote
import com.stepanok.bulava.link.RemoteAddress
import com.stepanok.bulava.link.Unreached
import com.stepanok.bulava.platform.KeyValueStore
import com.stepanok.bulava.platform.LinkTransport
import com.stepanok.bulava.platform.LocalConnection
import com.stepanok.bulava.platform.LocalDoor
import com.stepanok.bulava.platform.Notifier
import com.stepanok.bulava.platform.PhoneNotification
import com.stepanok.bulava.platform.PickedFile
import com.stepanok.bulava.platform.PlatformServices
import com.stepanok.bulava.platform.TransportListener
import com.stepanok.bulava.platform.WebAnswer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Reaching the Mac from another network: which way is tried when, and what is kept for next time. */
@OptIn(ExperimentalCoroutinesApi::class)
class AwayTest {
    private val relay = "56zxghgia7mfaug5lwtol7uppq.link.test"

    /** The network as the phone finds it: what answers, and after how long. Everything else is silence. */
    private inner class Net(val scope: TestScope) : PlatformServices {
        /** Host to the milliseconds it takes to open. */
        val answers = mutableMapOf<String, Long>()
        val dialled = mutableListOf<Pair<String, Long>>()
        val greeted = mutableListOf<String>()
        val open = mutableListOf<Socket>()
        var deaf = false
        var capabilities = "\"home\""
        /** Everything sent after the handshake, and whether it went packed. */
        val sent = mutableListOf<Pair<String, Boolean>>()
        /** The Mac's own answer to an operation; null for silence, "" for a plain yes. */
        var answer: (op: String, args: JsonObject) -> String? = { _, _ -> "" }
        fun drop() { open.toList().forEach { s -> val l = s.listener; s.close(); l?.onClosed("gone") } }
        var found: List<String> = emptyList()
        var changed: () -> Unit = {}
        val life = CoroutineScope(StandardTestDispatcher(scope.testScheduler) + SupervisorJob())

        inner class Socket : LinkTransport {
            var host = ""
            var listener: TransportListener? = null
            override fun open(url: String, pin: String, listener: TransportListener) {
                host = url.removePrefix("wss://").substringBeforeLast(':')
                this.listener = listener
                dialled += host to scope.currentTime
                val after = answers[host] ?: return
                life.launch { delay(after); if (this@Socket.listener != null) { open += this@Socket; listener.onOpen() } }
            }
            override fun sendPacked(text: String): Boolean = take(text, true)
            override fun send(text: String): Boolean = take(text, false)
            private fun take(text: String, packed: Boolean): Boolean {
                if (deaf) return true
                if (text.contains("\"type\":\"hello\"")) {
                    greeted += host
                    listener?.onText("""{"type":"welcome","protocolVersion":1,"desktop":{"id":"D1","name":"Mac"},"capabilities":[$capabilities],
                        "credential":{"deviceID":"d","secret":"s"}}""")
                    return true
                }
                sent += text to packed
                val frame = LinkJson.parseToJsonElement(text).jsonObject
                if (frame["type"]?.jsonPrimitive?.content != "request") return true
                val id = frame["id"]!!.jsonPrimitive.content
                val said = answer(frame["op"]!!.jsonPrimitive.content, frame["args"]!!.jsonObject) ?: return true
                val result = if (said.isEmpty()) "" else ""","result":$said"""
                listener?.onText("""{"type":"response","id":"$id","ok":true$result}""")
                return true
            }
            override fun close() { open -= this; listener = null }
        }

        override val platformName = "ios"
        override fun deviceName() = "Test"
        override fun osVersion() = "26"
        override fun appVersion() = "1.2"
        override fun transport() = Socket()
        override val secure = Memory()
        override val prefs = Memory()
        override val notifier = object : Notifier {
            override fun post(note: PhoneNotification) = Unit
            override fun cancel(id: String) = Unit
        }
        val opened = mutableListOf<String>()
        override fun openUrl(url: String) { opened += url }
        val browser = Channel<Tab>(Channel.UNLIMITED)
        val doors = mutableListOf<Int>()
        var noPort = false
        override suspend fun openLocalDoor(port: Int): LocalDoor? {
            doors += port
            if (noPort) return null
            return object : LocalDoor {
                override val port = if (port == 0) 4711 else port
                override suspend fun accept(): LocalConnection? = browser.receive().takeIf { !it.slept }
                override fun close() = Unit
            }
        }
        override fun scanCode(onResult: (String?) -> Unit) = Unit
        override fun pickImage(onResult: (PickedFile?) -> Unit) = Unit
        override fun pickFile(onResult: (PickedFile?) -> Unit) = Unit
        override fun discover(desktopID: String, onFound: (List<String>) -> Unit) = onFound(found)
        override fun watchNetwork(onChange: () -> Unit) { changed = onChange }
        var internet = true
        /** What the relay itself says about the Mac; null while it does not answer. */
        var status: WebAnswer? = null
        val asked = mutableListOf<Pair<String, Map<String, String>>>()
        override fun hasInternet() = internet
        override suspend fun ask(url: String, headers: Map<String, String>): WebAnswer? { asked += url to headers; return status }
        override fun keepLinkAlive(active: Boolean, macName: String) = Unit
        override fun notificationsAllowed() = true
        override fun requestNotifications() = Unit
        override fun openAppSettings() = Unit

        fun client(remote: RemoteAddress? = RemoteAddress(relay), hosts: List<String> = listOf("10.0.0.2")): LinkClient {
            secure.put(LinkClient.PAIRED_KEY, LinkJson.encodeToString(PairedMac.serializer(), PairedMac(
                "D1", "Mac", "pin", hosts, 47291, Credential("d", "s"), lastHost = hosts.first(), remote = remote)))
            return LinkClient(this, life) { scope.currentTime }
        }
        fun stored() = LinkJson.decodeFromString(PairedMac.serializer(), assertNotNull(secure.get(LinkClient.PAIRED_KEY)))
    }

    /** One request of the phone's browser, and what it was answered. */
    private class Tab(head: String, val slept: Boolean = false) : LocalConnection {
        private var asked: ByteArray? = (head.trimIndent().replace("\n", "\r\n") + "\r\n\r\n").encodeToByteArray()
        var bytes = ByteArray(0)
        var largest = 0
        var closed = false
        val head get() = bytes.decodeToString().substringBefore("\r\n\r\n")
        val body get() = bytes.copyOfRange(head.length + 4, bytes.size)
        override suspend fun read() = asked.also { asked = null }
        override suspend fun write(bytes: ByteArray): Boolean { this.bytes += bytes; largest = maxOf(largest, bytes.size); return true }
        override fun close() { closed = true }
    }

    private class Memory : KeyValueStore {
        private val values = mutableMapOf<String, String>()
        override fun get(key: String) = values[key]
        override fun put(key: String, value: String) { values[key] = value }
        override fun remove(key: String) { values.remove(key) }
    }

    private fun away(state: LinkState) = (state as? LinkState.Connected)?.away

    private fun world(body: suspend TestScope.(Net) -> Unit) = runTest {
        val net = Net(this)
        try { body(net) } finally { net.life.cancel() }
    }

    @Test
    fun deadAddressesAtHomeDoNotHoldTheRelayBack() = world { net ->
        net.answers[relay] = 300
        val link = net.client(hosts = (1..6).map { "10.0.0.$it" })
        link.connect()
        advanceTimeBy(1_000); runCurrent()
        assertTrue(net.dialled.first { it.first == relay }.second < 1_000)
        assertEquals(true, away(link.state.value), "connected through the relay within the first second")
        assertEquals(listOf(relay), net.greeted)
        assertEquals(1, net.open.size, "one session, and nothing else left open")
        assertEquals("10.0.0.1", net.stored().lastHost, "the relay is not remembered as an address at home")
    }

    @Test
    fun atHomeTheRelayIsNotEvenDialled() = world { net ->
        net.answers["10.0.0.2"] = 20
        net.answers[relay] = 20
        val link = net.client()
        link.connect()
        advanceTimeBy(60_000); runCurrent()
        assertEquals(false, away(link.state.value))
        assertTrue(net.dialled.none { it.first == relay })
    }

    @Test
    fun withTheRelayDownHomeWorksAsItAlwaysDid() = world { net ->
        net.answers["10.0.0.3"] = 900
        val link = net.client(hosts = listOf("10.0.0.2", "10.0.0.3"))
        link.connect()
        advanceTimeBy(2_000); runCurrent()
        assertEquals(false, away(link.state.value))
        assertEquals(listOf("10.0.0.3"), net.greeted)
        assertEquals("10.0.0.3", net.stored().lastHost)
    }

    @Test
    fun twoWaysThatOpenTogetherGetOneHello() = world { net ->
        net.answers["10.0.0.2"] = 450
        net.answers[relay] = 50
        val link = net.client()
        link.connect()
        advanceTimeBy(3_000); runCurrent()
        assertEquals(1, net.greeted.size)
        assertEquals(1, net.open.size)
    }

    @Test
    fun comingHomeMovesToTheDirectWayWithoutGoingOffline() = world { net ->
        net.answers[relay] = 100
        val link = net.client()
        val seen = mutableListOf<LinkState>()
        net.life.launch { link.state.collect { seen += it } }
        link.connect()
        advanceTimeBy(20_000); runCurrent()
        assertEquals(true, away(link.state.value))
        // Home again, and the router has given the Mac another address meanwhile.
        net.found = listOf("10.0.0.9:47300")
        net.answers["10.0.0.9"] = 10
        net.changed()
        advanceTimeBy(20_000); runCurrent()
        assertEquals(false, away(link.state.value))
        assertEquals(1, net.open.size)
        assertTrue(seen.dropWhile { it !is LinkState.Connected }.all { it is LinkState.Connected }, "nothing flickered: $seen")
        assertEquals("10.0.0.9", net.stored().lastHost)
        assertEquals(47300, net.stored().port)
    }

    @Test
    fun whatTheOldWayStillCarriedDoesNotOverwriteTheNew() = world { net ->
        net.answers[relay] = 100
        val link = net.client()
        val heard = mutableListOf<String>()
        net.life.launch { link.events.collect { heard += it.data.toString() } }
        link.connect()
        advanceTimeBy(20_000); runCurrent()
        val old = assertNotNull(net.open.single().listener)
        fun home(state: String) = """{"type":"event","event":"home","data":"$state"}"""
        old.onText(home("away")); runCurrent()
        net.found = listOf("10.0.0.9:47300")
        net.answers["10.0.0.9"] = 10
        net.changed()
        advanceTimeBy(20_000); runCurrent()
        assertEquals(false, away(link.state.value))
        net.open.single().listener!!.onText(home("newest")); runCurrent()
        val seen = currentTime
        advanceTimeBy(5_000)
        old.onText(home("stale")); runCurrent()
        assertEquals(listOf("\"away\"", "\"newest\""), heard)
        net.answers.clear()
        net.drop(); runCurrent()
        val offline = assertNotNull(link.state.value as? LinkState.Offline)
        assertEquals(seen, offline.lastSeenMs, "nor does it make the new connection look alive")
    }

    @Test
    fun leavingHomeFindsTheOtherWayByItself() = world { net ->
        net.answers["10.0.0.2"] = 10
        net.answers[relay] = 100
        val link = net.client()
        link.connect()
        advanceTimeBy(1_000); runCurrent()
        assertEquals(false, away(link.state.value))
        // Out of the door: the socket is dead and does not know it.
        net.answers.remove("10.0.0.2")
        net.deaf = true
        net.changed()
        advanceTimeBy(8_100); runCurrent()
        net.deaf = false
        advanceTimeBy(3_000); runCurrent()
        assertEquals(true, away(link.state.value))
    }

    @Test
    fun aConnectionThatSurvivedTheChangeIsKept() = world { net ->
        net.answers["10.0.0.2"] = 10
        val link = net.client()
        link.connect()
        advanceTimeBy(1_000); runCurrent()
        net.changed()
        advanceTimeBy(30_000); runCurrent()
        assertEquals(listOf("10.0.0.2"), net.greeted)
    }

    private fun why(state: LinkState) = (state as? LinkState.Offline)?.why

    @Test
    fun thePhoneSaysWhyTheMacIsOutOfReach() = world { net ->
        val link = net.client()
        link.connect()
        net.internet = false
        advanceTimeBy(60_000); runCurrent()
        assertEquals(Unreached.NoInternet, why(link.state.value))
        net.internet = true
        advanceTimeBy(90_000); runCurrent()
        assertEquals(Unreached.RelayDown, why(link.state.value))
        for (notTheServer in listOf(WebAnswer(404, "404 page not found"), WebAnswer(502, ""), WebAnswer(200, "<html>Sign in to this Wi-Fi</html>"))) {
            net.status = notTheServer
            advanceTimeBy(90_000); runCurrent()
            assertEquals(Unreached.RelayDown, why(link.state.value), "${notTheServer.status}")
        }
        net.status = WebAnswer(200, """{"online":false,"lastSeenMs":1700000000000}""")
        advanceTimeBy(90_000); runCurrent()
        assertEquals(Unreached.MacGone(1_700_000_000_000), why(link.state.value))
        net.status = WebAnswer(200, """{"online":false}""")
        advanceTimeBy(90_000); runCurrent()
        assertEquals(Unreached.MacGone(null), why(link.state.value))
        net.status = WebAnswer(200, """{"online":true}""")
        advanceTimeBy(90_000); runCurrent()
        assertEquals(Unreached.Silent, why(link.state.value))
        net.status = WebAnswer(429, "")
        advanceTimeBy(90_000); runCurrent()
        assertEquals(Unreached.Silent, why(link.state.value), "being told to ask less often is not an outage")
        // Asked of the server's own address, with the key only a paired phone has.
        assertEquals(setOf("https://${relay.substringAfter('.')}/v1/status" to mapOf("X-Bulava-Pin" to "pin")), net.asked.toSet())
        // And forgotten once it is there again.
        net.answers[relay] = 50
        advanceTimeBy(60_000); runCurrent()
        assertEquals(true, away(link.state.value))
        net.answers.clear(); net.drop(); runCurrent()
        assertEquals(Unreached.Silent, why(link.state.value))
    }

    @Test
    fun turnedOffOnTheMacIsSaidAsThat() = world { net ->
        net.answers[relay] = 50
        val link = net.client()
        link.connect()
        advanceTimeBy(20_000); runCurrent()
        assertEquals(true, away(link.state.value))
        net.open.single().listener!!.onText("""{"type":"event","event":"remote","data":{"state":"off"}}"""); runCurrent()
        assertNull(link.paired?.remote)
        net.answers.clear(); net.drop()
        advanceTimeBy(30_000); runCurrent()
        assertEquals(Unreached.HomeOnly(asked = false), why(link.state.value))
        assertTrue(net.asked.isEmpty(), "a Mac that said no is not asked about")
        assertEquals("off", net.stored().remoteState, "nor after a restart")
        link.learn(Remote("ask"))
        advanceTimeBy(60_000); runCurrent()
        assertEquals(Unreached.HomeOnly(asked = true), why(link.state.value))
    }

    @Test
    fun anOlderMacIsNotBlamedForWhatItCannotDo() = world { net ->
        val link = net.client(remote = null)
        link.connect()
        advanceTimeBy(30_000); runCurrent()
        assertEquals(Unreached.OlderMac, why(link.state.value))
        assertTrue(net.asked.isEmpty())
    }

    @Test
    fun aMacStillRegisteringDoesNotTakeTheAddressAway() = world { net ->
        val link = net.client()
        link.learn(Remote("on"))
        assertEquals(RemoteAddress(relay), link.paired?.remote)
        assertEquals("on", link.paired?.remoteState)
    }

    @Test
    fun theSwitchIsOfferedOnlyByAMacThatHasIt() = world { net ->
        net.answers["10.0.0.2"] = 10
        val sent = mutableListOf<String>()
        net.answer = { op, args -> if (op == "remote.set") { sent += args.toString() }; "" }
        fun home(remote: String) = """{"type":"event","event":"home","data":{"products":[]$remote}}"""
        for ((mac, said, expected) in listOf(
            Triple("\"remote\"", ""","remote":{"state":"ask"}""", "ask"),
            Triple("\"remote\"", ""","remote":{"state":"on","host":"$relay","port":443}""", "on"),
            Triple("\"remote\"", "", null),
            Triple("\"skills\"", "", null),
        )) {
            net.capabilities = mac
            net.client()
            val controller = com.stepanok.bulava.state.AppController(net, net.life) { currentTime }
            controller.link.connect()
            advanceTimeBy(1_000); runCurrent()
            net.open.last().listener!!.onText(home(said)); runCurrent()
            assertEquals(expected, controller.awayAccess(controller.home.value, controller.link.state.value), "$mac $said")
            if (expected == "ask") {
                assertTrue(sent.isEmpty(), "nothing is chosen for anybody")
                controller.setAwayAccess(true); runCurrent()
                assertEquals(listOf("""{"on":true}"""), sent)
                assertEquals("on", controller.awayAccess(controller.home.value, controller.link.state.value))
            }
            net.drop(); runCurrent()
            assertNull(controller.awayAccess(controller.home.value, controller.link.state.value), "nothing to press without a Mac")
            controller.link.stop()
        }
    }

    @Test
    fun aPairingFromBeforeLearnsTheWayAtHome() = world { net ->
        // As 1.1 wrote it, with no word about a relay.
        net.secure.put(LinkClient.PAIRED_KEY, """{"desktopID":"D1","name":"Mac","pin":"pin","hosts":["10.0.0.2"],"port":47291,
            "credential":{"deviceID":"d","secret":"s"},"lastHost":"10.0.0.2","language":"uk"}""")
        val link = LinkClient(net, net.life) { currentTime }
        assertNull(link.paired?.remote)
        net.answers["10.0.0.2"] = 10
        link.connect()
        advanceTimeBy(1_000); runCurrent()
        assertEquals(false, away(link.state.value))
        link.learn(Remote("ask"))
        assertNull(net.stored().remote)
        link.learn(Remote("on", relay, 443))
        assertEquals(RemoteAddress(relay), net.stored().remote)
        link.learn(null)
        assertEquals(RemoteAddress(relay), net.stored().remote, "an older Mac says nothing, and that is not a no")
        link.learn(Remote("off"))
        assertNull(net.stored().remote, "turned off on the Mac, it is not dialled any more")
    }

    // A slow network.

    @Test
    fun framesAreCountedAndPackedOnlyOnTheLongWay() = world { net ->
        net.capabilities = "\"home\",\"frames.packed\""
        net.answers["10.0.0.2"] = 10
        val link = net.client()
        link.connect()
        advanceTimeBy(1_000); runCurrent()
        val long = JsonObject(mapOf("text" to kotlinx.serialization.json.JsonPrimitive("word ".repeat(300))))
        link.call("chat.send", long)
        assertTrue(net.sent.none { it.second || it.first.contains("ack") }, "at home nothing changes")

        net.answers.clear(); net.answers[relay] = 10
        net.sent.clear()
        net.drop()
        advanceTimeBy(3_000); runCurrent()
        assertEquals(true, away(link.state.value))
        link.call("chat.send", long)
        link.call("ping")
        assertEquals(listOf("chat.send"), net.sent.filter { it.second }.map { Regex("\"op\":\"([^\"]+)").find(it.first)!!.groupValues[1] })
        runCurrent()
        assertEquals(listOf(1, 2), net.sent.mapNotNull { Regex("\"ack\",\"count\":(\\d+)").find(it.first)?.groupValues?.get(1)?.toInt() })
    }

    @Test
    fun aConnectionThatWentSilentIsNoticedAndMadeAgain() = world { net ->
        net.answers[relay] = 50
        val link = net.client()
        link.connect()
        advanceTimeBy(1_000); runCurrent()
        assertEquals(1, net.greeted.size)
        // No change of network to tell of it: the middle of the way simply stopped passing anything.
        net.deaf = true
        advanceTimeBy(50_000); runCurrent()
        net.deaf = false
        advanceTimeBy(40_000); runCurrent()
        assertEquals(true, away(link.state.value))
        assertTrue(net.greeted.size >= 2)
    }

    @Test
    fun aMessageCaughtInABreakArrivesOnceByItself() = world { net ->
        net.answers[relay] = 50
        net.client()
        val controller = com.stepanok.bulava.state.AppController(net, net.life) { currentTime + 1_000_000 }
        advanceTimeBy(2_000); runCurrent()
        val got = mutableListOf<String>()
        var break_ = true
        net.answer = { op, args ->
            if (op == "chat.send") {
                got += args["entryID"]!!.jsonPrimitive.content
                // It reached the Mac; the connection went before the answer did.
                if (break_) { break_ = false; net.life.launch { net.drop() }; null } else ""
            } else ""
        }
        controller.setDraft("C1", com.stepanok.bulava.state.Draft("Hello from the train"))
        controller.send("P1", "C1")
        advanceTimeBy(10_000); runCurrent()
        assertEquals(2, got.size, "sent again without being asked")
        assertEquals(1, got.toSet().size, "as the same message, which the Mac takes once")
        assertTrue(controller.outbox.value.none { it.failed })
    }

    @Test
    fun aPhotoGoesOnFromWhereTheConnectionBroke() = world { net ->
        net.capabilities = "\"home\",\"upload.resume\""
        net.answers[relay] = 50
        net.client()
        val controller = com.stepanok.bulava.state.AppController(net, net.life) { currentTime + 1_000_000 }
        advanceTimeBy(2_000); runCurrent()
        val bytes = ByteArray(300_000) { (it * 31).toByte() }
        var mac = ByteArray(0)
        var pieces = 0
        var began = 0
        net.answer = { op, args ->
            when (op) {
                "upload.begin" -> { began++; """{"uploadID":"U1","chunkSize":262144}""" }
                "upload.chunk" -> {
                    assertEquals(mac.size, args["offset"]!!.jsonPrimitive.content.toInt(), "no hole and nothing twice")
                    mac += Base64.decode(args["data"]!!.jsonPrimitive.content)
                    // The third piece arrives, and its answer does not.
                    if (++pieces == 3) { net.life.launch { net.drop() }; null } else """{"received":${mac.size}}"""
                }
                "upload.status" -> """{"received":${mac.size}}"""
                "upload.finish" -> """{"ref":"att:1","name":"photo.jpg","kind":"image"}"""
                else -> ""
            }
        }
        var ref: String? = null
        net.life.launch { ref = controller.uploadBytes("photo.jpg", "image", bytes).first?.ref }
        advanceTimeBy(20_000); runCurrent()
        assertEquals("att:1", ref)
        assertEquals(1, began)
        assertTrue(bytes.contentEquals(mac))
    }

    // Files the Mac shares.

    private val key = "/s/p7ubM5qb0saPxViWboo6Ag/"

    private suspend fun TestScope.away(net: Net): com.stepanok.bulava.state.AppController {
        net.capabilities = "\"home\",\"files.away\""
        net.answers[relay] = 50
        net.client()
        val controller = com.stepanok.bulava.state.AppController(net, net.life) { currentTime + 1_000_000 }
        advanceTimeBy(2_000); runCurrent()
        return controller
    }

    @Test
    fun aLinkOfTheHomeNetworkIsReadOverTheLink() = world { net ->
        val controller = away(net)
        val film = ByteArray(700_000) { (it * 13).toByte() }
        val asked = mutableListOf<JsonObject>()
        var broke = false
        net.answer = { op, args ->
            if (op != "share.fetch") "" else {
                asked += args
                val offset = args["offset"]!!.jsonPrimitive.content.toInt()
                val length = args["length"]!!.jsonPrimitive.content.toInt()
                if (offset > 100_000 && !broke) { broke = true; net.life.launch { net.drop() }; null } else
                    """{"status":206,"headers":[["Content-Type","video/mp4"],["Content-Length","700000"]],"total":700000,"version":"v",
                        "data":"${Base64.encode(film, offset, minOf(film.size, offset + length))}"}"""
            }
        }
        controller.openLink("http://MacBook-Pro.local:47292${key}film.mp4"); runCurrent()
        assertEquals(listOf("http://127.0.0.1:4711${key}film.mp4"), net.opened)
        val tab = Tab("GET ${key}film.mp4 HTTP/1.1\nHost: 127.0.0.1:4711\nRange: bytes=0-\nReferer: http://127.0.0.1:4711${key}index.html")
        net.browser.send(tab)
        advanceTimeBy(30_000); runCurrent()
        assertTrue(broke && tab.closed)
        assertTrue(tab.head.startsWith("HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4"))
        assertTrue(film.contentEquals(tab.body), "whole, though the connection broke under it")
        assertTrue(tab.largest <= 512 * 1024 + 200, "never whole in memory")
        assertEquals("bytes=0-", asked.first()["range"]!!.jsonPrimitive.content)
        assertEquals("${key}index.html", asked.first()["from"]!!.jsonPrimitive.content)
    }

    @Test
    fun aPageSaysTheMacCannotBeReached() = world { net ->
        val link = net.client()
        net.answers[relay] = 50
        link.connect()
        advanceTimeBy(1_000); runCurrent()
        val door = com.stepanok.bulava.link.FileDoor(net, link, net.life, { currentTime }) { "$it is out of reach" to "Reload <later>" }
        assertEquals("http://127.0.0.1:4711${key}a.html", door.address("${key}a.html"))
        net.answers.clear(); net.drop()
        val tab = Tab("GET ${key}a.html HTTP/1.1\nHost: 127.0.0.1:4711")
        net.browser.send(tab)
        advanceTimeBy(15_000); runCurrent()
        assertTrue(tab.head.startsWith("HTTP/1.1 503"))
        assertTrue("Mac is out of reach<br>Reload &lt;later&gt;" in tab.body.decodeToString())
        // The system took the listener away while the app slept: the page keeps its address.
        net.browser.send(Tab("", slept = true))
        advanceTimeBy(1_000); runCurrent()
        assertEquals(listOf(0, 4711), net.doors)
        door.close()
    }

    @Test
    fun onlyThisPhonesBrowserIsAnswered() = world { net ->
        val controller = away(net)
        var fetched = 0
        net.answer = { op, _ -> if (op == "share.fetch") fetched++; "" }
        controller.openLink("http://192.168.1.20:47292${key}a.html"); runCurrent()
        val refused = mapOf(
            "GET ${key}a.html HTTP/1.1\nHost: evil.example:4711" to 421,
            "GET ${key}a.html HTTP/1.1" to 421,
            "POST ${key}a.html HTTP/1.1\nHost: 127.0.0.1:4711" to 405,
            "HEAD ${key}a.html HTTP/1.1\nHost: 127.0.0.1:4711" to 405,
            "GET http://127.0.0.1/ HTTP/1.1\nHost: 127.0.0.1:4711" to 400,
            "GET ${key}a.html HTTP/1.1\nHost: 127.0.0.1:4711\nHost: evil.example" to 400,
        )
        for ((request, status) in refused) {
            val tab = Tab(request)
            net.browser.send(tab)
            advanceTimeBy(100); runCurrent()
            assertTrue(tab.head.startsWith("HTTP/1.1 $status "), "$request: ${tab.head}")
            assertTrue(tab.closed)
        }
        assertEquals(0, fetched)
    }

    @Test
    fun aPhoneThatGivesNoPortSaysSoInsteadOfHanging() = world { net ->
        val controller = away(net)
        val said = mutableListOf<com.stepanok.bulava.state.AppController.Notice.Kind>()
        net.life.launch { controller.notices.collect { said += it.kind } }
        runCurrent()
        val url = "http://MacBook-Pro.local:47292${key}index.html"
        net.answer = { op, _ -> if (op == "file.open") """{"url":"$url","title":"t","scope":"site","path":"${key}index.html"}""" else "" }
        net.noPort = true
        controller.openLink(url); advanceTimeBy(100); runCurrent()
        controller.openFile("lnk:1"); advanceTimeBy(100); runCurrent()
        val failed = com.stepanok.bulava.state.AppController.Notice.Kind.PageFailed
        assertEquals(listOf(failed, failed), said)
        assertTrue(net.opened.isEmpty(), "the address at home is not offered: it leads nowhere from here")
        // It is only that try: the next one may find a port.
        net.noPort = false
        controller.openLink(url); advanceTimeBy(100); runCurrent()
        assertEquals(listOf("http://127.0.0.1:4711${key}index.html"), net.opened)
    }

    @Test
    fun atHomeAndElsewhereLinksOpenAsTheyAre() = world { net ->
        net.capabilities = "\"home\",\"files.away\""
        net.answers["10.0.0.2"] = 10
        net.client()
        val controller = com.stepanok.bulava.state.AppController(net, net.life) { currentTime + 1_000_000 }
        advanceTimeBy(2_000); runCurrent()
        val url = "http://MacBook-Pro.local:47292${key}index.html"
        controller.openLink(url)
        net.answer = { op, _ -> if (op == "file.open") """{"url":"$url","title":"t","scope":"site","path":"${key}index.html"}""" else "" }
        controller.openFile("lnk:1"); advanceTimeBy(100); runCurrent()
        assertEquals(listOf(url, url), net.opened)
        assertTrue(net.doors.isEmpty(), "nothing listens on the phone for it")

        for (other in listOf("https://bulava.app/", "http://example.com:80${key}x", "http://localhost.evil.com:1${key}x", "http://192.168.1.5/admin"))
            assertNull(com.stepanok.bulava.link.FileDoor.sharedPath(other), other)
        assertEquals("${key}a.md?raw=1", com.stepanok.bulava.link.FileDoor.sharedPath("http://[fe80::1]:47292${key}a.md?raw=1"))
    }

    @Test
    fun aMacWithoutItIsAskedForNothingNew() = world { net ->
        net.answers[relay] = 50
        net.client()
        val controller = com.stepanok.bulava.state.AppController(net, net.life) { currentTime + 1_000_000 }
        advanceTimeBy(2_000); runCurrent()
        controller.openLink("http://192.168.1.20:47292${key}a.html"); runCurrent()
        assertEquals(listOf("http://192.168.1.20:47292${key}a.html"), net.opened)
        assertTrue(net.doors.isEmpty())
    }

    @Test
    fun piecesFollowWhatTheNetworkCarries() = runTest {
        val home = com.stepanok.bulava.state.PieceSize(256 * 1024, away = false) { currentTime }
        assertEquals(256 * 1024, home.size)
        val piece = com.stepanok.bulava.state.PieceSize(512 * 1024, away = true) { currentTime }
        assertEquals(32 * 1024, piece.size)
        repeat(6) { piece.timed { delay(200) } }
        assertEquals(512 * 1024, piece.size, "a fast network is used as one")
        repeat(9) { piece.timed { delay(9_000) } }
        assertEquals(16 * 1024, piece.size)
        piece.timed { delay(2_000) }
        assertEquals(16 * 1024, piece.size, "two seconds a piece is what it settles on")
    }

    @OptIn(ExperimentalEncodingApi::class)
    @Test
    fun theCodeAloneIsEnoughToPairFromAnotherNetwork() = world { net ->
        val code = Base64.UrlSafe.encode("""{"v":1,"n":"Mac","k":"pin","p":47291,"h":["10.0.0.2"],"t":"T","r":"$relay"}""".encodeToByteArray())
        net.answers[relay] = 200
        val link = LinkClient(net, net.life) { currentTime }
        link.pair(assertNotNull(link.parse("https://bulava.app/pair#$code")))
        advanceTimeBy(2_000); runCurrent()
        assertEquals(true, away(link.state.value))
        assertEquals(RemoteAddress(relay, 443), net.stored().remote)
        assertNull(net.stored().lastHost)
        assertEquals(RemoteAddress("localhost", 8443), com.stepanok.bulava.link.PairingCode(r = "localhost:8443").remote)
    }
}
