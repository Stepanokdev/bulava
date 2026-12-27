package com.stepanok.bulava.link

import com.stepanok.bulava.platform.LinkTransport
import com.stepanok.bulava.platform.PlatformServices
import com.stepanok.bulava.platform.TransportListener
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlin.concurrent.Volatile
import kotlin.coroutines.resume
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi
import kotlin.random.Random

/** The Mac this phone is paired with, as remembered between launches. */
@Serializable
data class PairedMac(
    val desktopID: String,
    val name: String,
    val pin: String,
    val hosts: List<String>,
    val port: Int,
    val credential: Credential,
    val lastHost: String? = null,
    /** The Mac's interface language, from its last welcome: the phone speaks it too (22.10). */
    val language: String? = null,
    /**
     * Where the Mac is reached from another network, learnt from the code or from the Mac itself.
     * Null from a pairing made before there was such a way, until the first meeting at home.
     */
    val remote: RemoteAddress? = null,
    /** What the Mac last said about other networks: "on", "off" or "ask". Null while it never has. */
    val remoteState: String? = null,
)

/** Why the Mac cannot be reached, as far as the phone could find out. */
sealed interface Unreached {
    /** Not known yet, or nothing special: the Mac did not answer. */
    data object Silent : Unreached
    data object NoInternet : Unreached
    /** There is internet, and the server that joins the two does not answer. */
    data object RelayDown : Unreached
    /** The server is there and the Mac is not: asleep, off, without internet. [sinceMs] when known. */
    data class MacGone(val sinceMs: Long?) : Unreached
    /** The Mac is reached at home only: it was turned off there, or ([asked]) nobody has allowed it yet. */
    data class HomeOnly(val asked: Boolean) : Unreached
    /** The Mac has never spoken of other networks: its Bulava is older than that, or not met since. */
    data object OlderMac : Unreached
}

sealed interface LinkState {
    /** Nothing paired. [notice] says why, when the pairing was taken away. */
    data class Unpaired(val notice: String? = null) : LinkState
    data class Pairing(val macName: String) : LinkState
    /** [homeOnly]: the code named no way from another network. */
    data class PairingFailed(
        val macName: String, val code: String, val message: String,
        val homeOnly: Boolean = false, val why: Unreached = Unreached.Silent,
    ) : LinkState
    data class Connecting(val macName: String) : LinkState
    /** [away] when the way there is through the relay and not the home network. */
    data class Connected(val desktop: Desktop, val capabilities: Set<String>, val away: Boolean = false) : LinkState
    /** Paired, and the Mac cannot be reached right now. Retried by itself. */
    data class Offline(val macName: String, val lastSeenMs: Long?, val retrying: Boolean, val why: Unreached = Unreached.Silent) : LinkState
    /**
     * Paired, and one side is too old for the other. Retrying will not help; an update will.
     * [code] says which side: `protocol_too_old` — this phone, `protocol_too_new` — the Mac.
     * [desktopVersion] is the Mac's Bulava, [phoneApps] the newest phone app, when the Mac said.
     */
    data class Incompatible(
        val macName: String,
        val code: String,
        val message: String,
        val desktopVersion: String? = null,
        val phoneApps: PhoneApps? = null,
    ) : LinkState
}

sealed interface CallResult {
    data class Ok(val result: JsonElement?) : CallResult
    data class Failed(val error: LinkError) : CallResult
}

/**
 * The phone's end of the link: finds the Mac, proves who it is, keeps the connection up and turns
 * requests into answers.
 *
 * All state lives on the scope's thread (the main thread in the app); transport callbacks arrive
 * on whatever thread the platform uses and are handed over through a channel.
 */
class LinkClient(
    private val platform: PlatformServices,
    private val scope: CoroutineScope,
    private val now: () -> Long,
) {
    private val _state = MutableStateFlow<LinkState>(LinkState.Unpaired())
    val state: StateFlow<LinkState> = _state

    private val _events = MutableSharedFlow<Incoming>(extraBufferCapacity = 256)
    val events: SharedFlow<Incoming> = _events

    var paired: PairedMac? = loadPaired()
        private set

    private val _language = MutableStateFlow(paired?.language)
    /** The paired Mac's language, kept through Offline and a cold start; null when unpaired. */
    val language: StateFlow<String?> = _language

    private var live: Connection? = null
    private var loop: Job? = null
    private val pending = mutableMapOf<String, CompletableDeferred<Incoming>>()
    private var lastSeenMs: Long? = null
    private var wake = Channel<Unit>(Channel.CONFLATED)
    private var homeward: Job? = null
    private var probing: Job? = null
    private var beating: Job? = null
    /** When anything at all last came from the Mac: the surest sign that the connection is alive. */
    private var heardMs = 0L
    /** What the last failed attempt found out; kept on screen while the next one is under way. */
    private var why: Unreached? = null

    val isConnected: Boolean get() = _state.value is LinkState.Connected

    init {
        paired?.let { _state.value = LinkState.Connecting(it.name) }
        platform.watchNetwork { scope.launch { networkChanged() } }
    }

    // MARK: Pairing

    /**
     * Reads what the QR code (or a pasted pairing link) carries. Accepts the whole link or just the
     * part after `#`.
     */
    fun parse(text: String): PairingCode? = parsePairing(text)

    fun pair(code: PairingCode) {
        stop()
        _state.value = LinkState.Pairing(code.n)
        loop = scope.launch {
            val hello = hello(pairing = Hello.Pairing(code.t))
            when (val outcome = attempt(routes(code.h, code.p, code.remote), code.k, hello)) {
                is Attempt.Reply -> {
                    val reply = outcome.reply
                    val credential = reply.credential
                    if (reply.type == "welcome" && credential != null) {
                        val mac = PairedMac(
                            desktopID = reply.desktop?.id ?: code.id.ifEmpty { code.k.take(22) }, name = reply.desktop?.name ?: code.n,
                            pin = code.k, hosts = code.h, port = code.p, credential = credential,
                            lastHost = outcome.route.host.takeUnless { outcome.route.away }, remote = code.remote,
                        )
                        savePaired(mac)
                        adopt(outcome.connection, reply, mac, outcome.route.away)
                        runLoop()
                    } else {
                        outcome.connection.close()
                        _state.value = LinkState.PairingFailed(code.n, reply.code ?: "refused", reply.message ?: "")
                    }
                }
                Attempt.Unreachable -> _state.value = LinkState.PairingFailed(
                    code.n, ErrorCodes.OFFLINE, "", homeOnly = code.remote == null,
                    why = if (code.remote == null) Unreached.Silent else whyUnreached(code.remote, code.k),
                )
            }
        }
    }

    /** Back to the scanner after a failed pairing. */
    fun cancelPairing() {
        stop()
        _state.value = paired?.let { LinkState.Offline(it.name, lastSeenMs, retrying = false) } ?: LinkState.Unpaired()
    }

    // MARK: Staying connected

    /** Starts (or restarts) the loop that keeps a paired phone connected. */
    fun connect() {
        val mac = paired ?: return
        if (loop?.isActive == true) {
            nudge()
            return
        }
        _state.value = LinkState.Connecting(mac.name)
        loop = scope.launch { runLoop() }
    }

    /** Try now instead of waiting out the pause — the app came to the front, the network changed. */
    fun nudge() {
        wake.trySend(Unit)
    }

    /**
     * The phone moved: out of the door, onto another Wi-Fi, back from a tunnel. The old connection
     * may be dead without a word, so it is asked; and with none, there is no reason to wait.
     */
    fun networkChanged() {
        if (live == null) nudge() else checkAlive()
        goHome(HOME_AFTER_CHANGE)
    }

    /** Closes a connection that no longer answers, so that the loop makes a new one. */
    fun checkAlive() {
        val connection = live ?: return
        if (probing?.isActive == true) return
        probing = scope.launch {
            val asked = now()
            // Any answer will do, "no such thing" from an older Mac included; and so will anything
            // else that arrives meanwhile, when the answer is waiting behind something large.
            val reply = ask("ping", JsonObject(emptyMap()), if (connection.away) PROBE_TIMEOUT_AWAY else PROBE_TIMEOUT)
            if (reply is CallResult.Failed && reply.error.code == ErrorCodes.TIMEOUT && heardMs < asked && live === connection) {
                connection.close("silent")
            }
        }
    }

    /**
     * What the Mac said about being reached from outside. Kept as it is said: a Mac that turned it
     * off is not dialled that way any more.
     */
    fun learn(remote: Remote?) {
        val mac = paired ?: return
        if (remote == null) return
        // Allowed, and not registered there yet: the address from the code still holds.
        val address = remote.address ?: mac.remote.takeIf { remote.state == "on" }
        if (address != mac.remote || remote.state != mac.remoteState) savePaired(mac.copy(remote = address, remoteState = remote.state))
    }

    /** Finds out why nothing answered, to say that and not just "out of reach". */
    @OptIn(ExperimentalEncodingApi::class)
    private suspend fun whyUnreached(remote: RemoteAddress?, pin: String, state: String? = null): Unreached {
        if (remote == null) return when (state) {
            "off", "ask" -> Unreached.HomeOnly(asked = state == "ask")
            // At home without internet everything works, so this is not the place to blame it.
            else -> Unreached.OlderMac
        }
        // The Mac's name there is its route and the server's own name.
        val answer = withTimeoutOrNull(STATUS_TIMEOUT) {
            platform.ask("https://${remote.host.substringAfter('.')}/v1/status", mapOf("X-Bulava-Pin" to pin))
        }
        if (answer?.status == ASK_LESS) return Unreached.Silent
        // Whatever else is said, the server did not say it: the proxy before it answers 404 while it is down.
        val said = answer?.takeIf { it.status == 200 }
            ?.let { runCatching { LinkJson.decodeFromString(RelayStatus.serializer(), it.body) }.getOrNull() }
            ?: return if (platform.hasInternet()) Unreached.RelayDown else Unreached.NoInternet
        return if (said.online) Unreached.Silent else Unreached.MacGone(said.lastSeenMs)
    }

    @Serializable
    private data class RelayStatus(val online: Boolean, val lastSeenMs: Long? = null)

    fun stop() {
        homeward?.cancel()
        homeward = null
        probing?.cancel()
        probing = null
        beating?.cancel()
        beating = null
        loop?.cancel()
        loop = null
        live?.close()
        live = null
        failPending(LinkError(ErrorCodes.OFFLINE, ""))
    }

    /** Forget the Mac on this phone. Tells the Mac too, when it can hear. */
    suspend fun forget() {
        if (isConnected) call("device.forget", JsonObject(emptyMap()), 3_000)
        stop()
        platform.secure.remove(KEY)
        paired = null
        _language.value = null
        _state.value = LinkState.Unpaired()
    }

    private suspend fun runLoop() {
        var failures = 0
        while (true) {
            val connection = live
            if (connection != null) {
                val reason = connection.closed.await()
                // Closed because a better way took its place: that one is waited on next.
                if (live != null && live !== connection) continue
                live = null
                failPending(LinkError(ErrorCodes.OFFLINE, ""))
                if (reason == Connection.REVOKED) return
                failures = 0
            }
            val mac = paired ?: return
            _state.value = if (lastSeenMs == null && why == null) LinkState.Connecting(mac.name)
            else LinkState.Offline(mac.name, lastSeenMs, retrying = true, why = why ?: Unreached.Silent)

            val hello = hello(credential = mac.credential)
            var outcome = attempt(routes(mac.homeHosts, mac.port, mac.remote), mac.pin, hello)
            if (outcome == Attempt.Unreachable) {
                val found = discover(mac.desktopID)
                if (found.isNotEmpty()) {
                    val hostsFound = found.map { it.substringBeforeLast(':') }
                    val port = found.first().substringAfterLast(':').toIntOrNull() ?: mac.port
                    outcome = attempt(routes(hostsFound, port, null), mac.pin, hello)
                    if (outcome is Attempt.Reply) {
                        savePaired(mac.copy(hosts = (hostsFound + mac.hosts).distinct().take(6), port = port))
                    }
                }
            }
            when (outcome) {
                is Attempt.Reply -> {
                    val reply = outcome.reply
                    if (reply.type == "welcome") {
                        remember(outcome.route)
                        adopt(outcome.connection, reply, paired ?: mac, outcome.route.away)
                        continue
                    }
                    outcome.connection.close()
                    when (reply.code) {
                        ErrorCodes.REVOKED, ErrorCodes.UNAUTHORIZED -> {
                            platform.secure.remove(KEY)
                            paired = null
                            _language.value = null
                            _state.value = LinkState.Unpaired(reply.message)
                            return
                        }
                        ErrorCodes.PROTOCOL_TOO_OLD, ErrorCodes.PROTOCOL_TOO_NEW -> {
                            _state.value = LinkState.Incompatible(
                                mac.name, reply.code, reply.message ?: "", reply.desktopVersion, reply.phoneApps,
                            )
                            waitForNudge(60_000)
                            continue
                        }
                        else -> { failures++; why = Unreached.Silent }
                    }
                }
                Attempt.Unreachable -> {
                    failures++
                    why = paired?.let { whyUnreached(it.remote, it.pin, it.remoteState) }
                }
            }
            _state.value = LinkState.Offline(mac.name, lastSeenMs, retrying = true, why = why ?: Unreached.Silent)
            waitForNudge(BACKOFF[minOf(failures, BACKOFF.size) - 1])
        }
    }

    private suspend fun waitForNudge(ms: Long) {
        // Drain an old nudge first: it was about the attempt that just happened.
        wake.tryReceive()
        withTimeoutOrNull(ms) { wake.receive() }
    }

    private val PairedMac.homeHosts get() = listOfNotNull(lastHost) + hosts.filter { it != lastHost }

    /** The address that answered at home, tried first next time. The relay's is no such address. */
    private fun remember(route: Route) {
        if (route.away) return
        paired?.let { if (it.lastHost != route.host) savePaired(it.copy(lastHost = route.host)) }
    }

    /**
     * Connected from outside while the Mac may be right here — the phone came home, or the home
     * network answered a moment too late. Looks for it quietly and moves over, with nothing on
     * screen changing: the direct way is faster and does not depend on anybody's server.
     */
    private fun goHome(after: Long) {
        homeward?.cancel()
        homeward = scope.launch {
            delay(after)
            val from = live ?: return@launch
            val mac = paired ?: return@launch
            if ((_state.value as? LinkState.Connected)?.away != true) return@launch
            val hello = hello(credential = mac.credential)
            var found: List<String> = emptyList()
            var port = mac.port
            var outcome = attempt(routes(mac.homeHosts, port, null), mac.pin, hello)
            if (outcome == Attempt.Unreachable) {
                found = discover(mac.desktopID)
                if (found.isEmpty()) return@launch
                port = found.first().substringAfterLast(':').toIntOrNull() ?: port
                found = found.map { it.substringBeforeLast(':') }
                outcome = attempt(routes(found, port, null), mac.pin, hello)
            }
            if (outcome !is Attempt.Reply) return@launch
            val connection = outcome.connection
            var moved = false
            try {
                if (outcome.reply.type != "welcome") return@launch
                // An answer on its way back over the old connection is not cut off.
                val quiet = withTimeoutOrNull(15_000) { while (pending.isNotEmpty()) delay(100); true } ?: false
                if (!quiet || live !== from || connection.closed.isCompleted) return@launch
                moved = true
                if (found.isNotEmpty()) paired?.let { savePaired(it.copy(hosts = (found + it.hosts).distinct().take(6), port = port)) }
                remember(outcome.route)
                adopt(connection, outcome.reply, paired ?: mac, away = false)
                from.close()
            } finally {
                if (!moved) connection.close()
            }
        }
    }

    private fun adopt(connection: Connection, reply: HandshakeReply, mac: PairedMac, away: Boolean) {
        live = connection
        why = null
        lastSeenMs = now()
        heardMs = now()
        connection.away = away
        connection.packs = away && "frames.packed" in reply.capabilities
        val desktop = reply.desktop ?: Desktop(id = mac.desktopID, name = mac.name)
        if (reply.desktop != null && desktop.language.isNotBlank() && paired?.language != desktop.language) {
            paired?.let { savePaired(it.copy(language = desktop.language)) }
        }
        _state.value = LinkState.Connected(desktop, reply.capabilities.toSet(), away)
        connection.onText = { text ->
            // What an older connection still had on its way says how things were, not how they are.
            if (live == null || live === connection) handle(text)
        }
        scope.launch { connection.pump() }
        beating?.cancel()
        if (away) {
            goHome(HOME_AFTER_ADOPTION)
            keepAsking()
        }
    }

    /**
     * Neither end is told when the long way between them breaks, and one nobody uses is closed by
     * whatever stands in the middle, sooner or later. At home the socket itself finds out.
     */
    private fun keepAsking() {
        val connection = live
        beating = scope.launch {
            while (live === connection) {
                delay(QUIET_FOR / 2)
                if (now() - heardMs >= QUIET_FOR) checkAlive()
            }
        }
    }

    private fun handle(text: String) {
        val frame = runCatching { LinkJson.decodeFromString(Incoming.serializer(), text) }.getOrNull() ?: return
        lastSeenMs = now()
        heardMs = now()
        when (frame.type) {
            "response" -> frame.id?.let { pending.remove(it)?.complete(frame) }
            "event" -> {
                if (frame.event == "revoked") {
                    val message = frame.data?.let { runCatching { LinkJson.decodeFromJsonElement<LinkError>(it) }.getOrNull() }
                    platform.secure.remove(KEY)
                    paired = null
                    _language.value = null
                    live?.close(Connection.REVOKED)
                    _state.value = LinkState.Unpaired(message?.message)
                } else if (frame.event == "remote") {
                    // Said right before the Mac closes this way in, so that the phone knows why.
                    learn(frame.data?.let { runCatching { LinkJson.decodeFromJsonElement<Remote>(it) }.getOrNull() })
                } else {
                    _events.tryEmit(frame)
                }
            }
        }
    }

    // MARK: Requests

    /** The way there is through the relay: everything takes longer, and data may cost money. */
    val isAway: Boolean get() = live?.away == true

    /** Waits until the Mac is there, or [withinMs] pass. */
    suspend fun waitConnected(withinMs: Long): Boolean =
        isConnected || withTimeoutOrNull(withinMs) { state.first { it is LinkState.Connected } } != null

    /**
     * Asks the Mac for something. [timeoutMs] is what is reasonable at home; on a slow network an
     * answer that is still on its way is not a Mac that does not answer.
     */
    suspend fun call(op: String, args: JsonObject = JsonObject(emptyMap()), timeoutMs: Long = 20_000): CallResult =
        ask(op, args, if (isAway) maxOf(timeoutMs, AWAY_TIMEOUT) else timeoutMs)

    private suspend fun ask(op: String, args: JsonObject, timeoutMs: Long): CallResult {
        val connection = live ?: return CallResult.Failed(LinkError(ErrorCodes.OFFLINE, ""))
        val id = randomID()
        val waiter = CompletableDeferred<Incoming>()
        pending[id] = waiter
        val frame = LinkJson.encodeToString(Request.serializer(), Request(id = id, op = op, args = args))
        if (!connection.send(frame)) {
            pending.remove(id)
            return CallResult.Failed(LinkError(ErrorCodes.OFFLINE, ""))
        }
        val reply = withTimeoutOrNull(timeoutMs) { waiter.await() }
        pending.remove(id)
        return when {
            reply == null -> CallResult.Failed(LinkError(ErrorCodes.TIMEOUT, ""))
            reply.type == "failed" -> CallResult.Failed(reply.error ?: LinkError(ErrorCodes.OFFLINE, ""))
            reply.ok == true -> CallResult.Ok(reply.result)
            else -> CallResult.Failed(reply.error ?: LinkError())
        }
    }

    private fun failPending(error: LinkError) {
        val waiting = pending.values.toList()
        pending.clear()
        waiting.forEach { it.complete(Incoming(type = "failed", error = error)) }
    }

    // MARK: Attempts

    private sealed interface Attempt {
        data class Reply(val reply: HandshakeReply, val connection: Connection, val route: Route) : Attempt
        data object Unreachable : Attempt
    }

    /** One way to the Mac: an address at home, or its route at the relay. [after] is its head start for the others. */
    private data class Route(val host: String, val port: Int, val away: Boolean, val after: Long)

    /**
     * Every way there is, in the order worth trying. At home the first address answers in a few
     * milliseconds, long before the relay is even dialled; away, none of them answers at all, and
     * the relay must not wait for each to give up.
     */
    private fun routes(hosts: List<String>, port: Int, remote: RemoteAddress?): List<Route> =
        hosts.distinct().mapIndexed { i, host -> Route(host, port, away = false, after = i * NEXT_HOST_AFTER) } +
            listOfNotNull(remote?.let { Route(it.host, it.port, away = true, after = if (hosts.isEmpty()) 0 else RELAY_AFTER) })

    /**
     * Dials the routes side by side and says hello on the first that opens, and on no other: a
     * pairing code works once, and the Mac must not see one phone twice. Whatever else was being
     * dialled is dropped.
     */
    private suspend fun attempt(routes: List<Route>, pin: String, hello: Hello): Attempt = coroutineScope {
        val opened = Channel<Pair<Route, Connection>?>(Channel.UNLIMITED)
        val dialled = mutableListOf<Connection>()
        var kept: Connection? = null
        val dialling = routes.map { route ->
            launch {
                delay(route.after)
                val connection = Connection(platform.transport())
                dialled += connection
                connection.open("wss://${if (route.host.contains(':')) "[${route.host}]" else route.host}:${route.port}/link", pin)
                val answered = withTimeoutOrNull(if (route.away) RELAY_OPEN_TIMEOUT else OPEN_TIMEOUT) { connection.opened.await() } ?: false
                if (!answered) connection.close()
                opened.send(if (answered) route to connection else null)
            }
        }
        try {
            repeat(routes.size) {
                val (route, connection) = opened.receive() ?: return@repeat
                connection.send(LinkJson.encodeToString(Hello.serializer(), hello))
                val first = withTimeoutOrNull(if (route.away) RELAY_HELLO_TIMEOUT else HELLO_TIMEOUT) { connection.firstText.await() }
                val reply = first?.let { runCatching { LinkJson.decodeFromString(HandshakeReply.serializer(), it) }.getOrNull() }
                if (reply != null && (reply.type == "welcome" || reply.type == "refused")) {
                    kept = connection
                    return@coroutineScope Attempt.Reply(reply, connection, route)
                }
                connection.close()
            }
            Attempt.Unreachable
        } finally {
            dialling.forEach { it.cancel() }
            dialled.forEach { if (it !== kept) it.close() }
        }
    }

    private suspend fun discover(desktopID: String): List<String> =
        withTimeoutOrNull(4_000) {
            suspendCancellableCoroutine { continuation ->
                platform.discover(desktopID) { found -> if (continuation.isActive) continuation.resume(found) }
            }
        } ?: emptyList()

    private fun hello(pairing: Hello.Pairing? = null, credential: Credential? = null) = Hello(
        app = ClientApp(
            platform = platform.platformName, version = platform.appVersion(),
            deviceName = platform.deviceName(), osVersion = platform.osVersion(),
        ),
        pairing = pairing,
        credential = credential,
    )

    // MARK: Storage

    private fun loadPaired(): PairedMac? =
        platform.secure.get(KEY)?.let { runCatching { LinkJson.decodeFromString(PairedMac.serializer(), it) }.getOrNull() }

    private fun savePaired(mac: PairedMac) {
        paired = mac
        _language.value = mac.language
        platform.secure.put(KEY, LinkJson.encodeToString(PairedMac.serializer(), mac))
    }

    companion object {
        /** Where the pairing is kept in [PlatformServices.secure]. */
        const val PAIRED_KEY = "bulava.link.paired"
        private const val KEY = PAIRED_KEY
        private const val OPEN_TIMEOUT = 5_000L
        private const val HELLO_TIMEOUT = 8_000L
        /** On Edge a TLS handshake alone is a few seconds. */
        private const val RELAY_OPEN_TIMEOUT = 20_000L
        private const val RELAY_HELLO_TIMEOUT = 20_000L
        private const val STATUS_TIMEOUT = 10_000L
        private const val ASK_LESS = 429
        private const val NEXT_HOST_AFTER = 250L
        private const val RELAY_AFTER = 400L
        private const val PROBE_TIMEOUT = 8_000L
        private const val HOME_AFTER_ADOPTION = 5_000L
        private const val PROBE_TIMEOUT_AWAY = 15_000L
        private const val AWAY_TIMEOUT = 60_000L
        private const val QUIET_FOR = 30_000L
        /** A new network takes a moment to hand out an address. */
        private const val HOME_AFTER_CHANGE = 2_000L
        private val BACKOFF = listOf(1_000L, 2_000L, 4_000L, 8_000L, 15_000L, 30_000L)

        @OptIn(ExperimentalEncodingApi::class)
        fun parsePairing(text: String): PairingCode? {
            val fragment = text.trim().substringAfter('#', text.trim())
            return runCatching {
                val bytes = Base64.UrlSafe.withPadding(Base64.PaddingOption.ABSENT_OPTIONAL).decode(fragment)
                LinkJson.decodeFromString(PairingCode.serializer(), bytes.decodeToString())
            }.getOrNull()?.takeIf { it.k.isNotEmpty() && it.t.isNotEmpty() && ((it.p > 0 && it.h.isNotEmpty()) || it.remote != null) }
        }

        fun randomID(): String {
            val bytes = Random.nextBytes(16)
            return bytes.joinToString("") { (it.toInt() and 0xFF).toString(16).padStart(2, '0') }
        }
    }
}

/** One socket, from opening to closing, with its callbacks turned into things to await. */
private class Connection(private val transport: LinkTransport) {
    val opened = CompletableDeferred<Boolean>()
    val firstText = CompletableDeferred<String>()
    val closed = CompletableDeferred<String?>()

    @Volatile
    var onText: ((String) -> Unit)? = null

    /** Through the relay; and whether the Mac there reads packed frames and wants to know what arrived. */
    var away = false
    var packs = false
    private var received = 0

    private val inbox = Channel<String>(Channel.UNLIMITED)

    fun open(url: String, pin: String) {
        transport.open(url, pin, object : TransportListener {
            override fun onOpen() { opened.complete(true) }
            override fun onText(text: String) {
                if (!firstText.isCompleted) firstText.complete(text) else inbox.trySend(text)
            }
            override fun onClosed(failure: String?) {
                opened.complete(false)
                inbox.close()
                closed.complete(failure)
            }
        })
    }

    fun send(text: String): Boolean =
        !closed.isCompleted && if (packs && text.length >= WORTH_PACKING) transport.sendPacked(text) else transport.send(text)

    fun close(reason: String? = null) {
        closed.complete(reason)
        transport.close()
    }

    /** Hands frames after the handshake to [onText], on the collector's thread. */
    suspend fun pump() {
        for (text in inbox) {
            onText?.invoke(text)
            // The Mac holds its next picture of things until it hears this one was taken in, so
            // that a slow phone is shown the newest and not everything in between.
            received++
            if (packs) send("""{"type":"ack","count":$received}""")
        }
    }

    companion object {
        private const val WORTH_PACKING = 512
        const val REVOKED = "revoked"
    }
}
