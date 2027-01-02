package com.stepanok.bulava.state

import com.stepanok.bulava.link.Action
import com.stepanok.bulava.link.Attention
import com.stepanok.bulava.link.AutomationForm
import com.stepanok.bulava.link.AutomationNext
import com.stepanok.bulava.link.AutomationPage
import com.stepanok.bulava.link.AutomationSave
import com.stepanok.bulava.link.AutomationSaved
import com.stepanok.bulava.link.AutomationWhen
import com.stepanok.bulava.link.Automations
import com.stepanok.bulava.link.CallResult
import com.stepanok.bulava.link.ChatDelta
import com.stepanok.bulava.link.ChatGone
import com.stepanok.bulava.link.FileDoor
import com.stepanok.bulava.link.FileOpen
import com.stepanok.bulava.link.ChatState
import com.stepanok.bulava.link.Entry
import com.stepanok.bulava.link.ErrorCodes
import com.stepanok.bulava.link.FileChunk
import com.stepanok.bulava.link.FileRef
import com.stepanok.bulava.link.Finished
import com.stepanok.bulava.link.HistoryPage
import com.stepanok.bulava.link.Home
import com.stepanok.bulava.link.LinkClient
import com.stepanok.bulava.link.LinkError
import com.stepanok.bulava.link.LinkJson
import com.stepanok.bulava.link.LinkState
import com.stepanok.bulava.link.DecisionSent
import com.stepanok.bulava.link.Report
import com.stepanok.bulava.link.TakenBack
import com.stepanok.bulava.link.UploadStarted
import com.stepanok.bulava.platform.NotificationButton
import com.stepanok.bulava.platform.PhoneNotification
import com.stepanok.bulava.platform.PickedFile
import com.stepanok.bulava.platform.PlatformServices
import com.stepanok.bulava.resources.Res
import com.stepanok.bulava.resources.file_offline_body
import com.stepanok.bulava.resources.status_offline
import org.jetbrains.compose.resources.getString
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.yield
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi
import kotlin.uuid.ExperimentalUuidApi
import kotlin.uuid.Uuid

/** What the composer holds for one chat. Survives the app being closed. */
@Serializable
data class Draft(val text: String = "", val attachments: List<FileRef> = emptyList()) {
    val isEmpty: Boolean get() = text.isBlank() && attachments.isEmpty()
}

/** A message the phone is sending, or failed to send. Shown in the thread until the Mac has it. */
@Serializable
data class Outgoing(
    val entryID: String,
    val productID: String,
    val chatID: String,
    val text: String,
    val attachments: List<FileRef>,
    val atMs: Long,
    val failed: Boolean = false,
    val reason: String? = null,
    /** Written in Busy Chat: the Mac hands it to a working agent after its next step. */
    val busy: Boolean = false,
)

/**
 * What is ticked on a report's questions, kept on the phone — across a closed app too — until the
 * Mac has it. [sending] is set from the first press of "Send" until the Mac answers: a retry after
 * a lost connection carries the same id, so the answer lands once.
 */
@Serializable
data class DecisionDraft(
    val choices: Map<String, String> = emptyMap(),
    val comments: Map<String, String> = emptyMap(),
    val general: String = "",
    /** The questions it answers, as read, and the answer it corrects. */
    val revision: String = "",
    val basedOn: String? = null,
    val sending: String? = null,
) {
    val isEmpty: Boolean get() = choices.isEmpty() && comments.values.all { it.isBlank() } && general.isBlank()

    /** The same answer, whatever else differs: what is ticked and what is written. */
    fun answersLike(other: DecisionDraft): Boolean =
        choices == other.choices && comments.filterValues { it.isNotBlank() } == other.comments.filterValues { it.isNotBlank() } &&
            general.trim() == other.general.trim()
}

/** An answer already sent, as a draft of these questions: what no longer fits them is left out. */
fun com.stepanok.bulava.link.DecisionSent.asDraft(decisions: com.stepanok.bulava.link.Decisions): DecisionDraft {
    val items = decisions.items.associateBy { it.id }
    return DecisionDraft(
        choices = choices.filter { (id, choice) -> items[id]?.options?.contains(choice) == true },
        comments = comments.filter { (id, text) -> id in items && text.isNotBlank() },
        general = general,
    )
}

/** What became of an answer to a report's questions. */
sealed interface Decided {
    data class Sent(val sent: DecisionSent?) : Decided
    /** No connection: it is kept, marked as on its way, and goes by itself once there is one. */
    data object Waiting : Decided
    /** The questions changed, or another device answered meanwhile: read the report again. */
    data class ReadAgain(val message: String) : Decided
    data class Refused(val message: String) : Decided
}

/** An open chat as the phone holds it: the Mac's state plus older messages it scrolled back to. */
data class ChatView(
    val state: ChatState,
    val entries: List<Entry>,
    val loadingEarlier: Boolean = false,
)

/**
 * The phone's model of the app. Holds only what the Mac sent and what the person typed; it
 * decides nothing about the work itself.
 */
@OptIn(ExperimentalUuidApi::class, ExperimentalEncodingApi::class)
class AppController(
    val platform: PlatformServices,
    private val scope: CoroutineScope,
    private val now: () -> Long,
) {
    val link = LinkClient(platform, scope, now)

    private val _home = MutableStateFlow(loadCachedHome())
    /** The last thing the Mac said about products and chats. Kept while offline, and labelled so. */
    val home: StateFlow<Home?> = _home

    private val _homeCount = MutableStateFlow(0)
    /** How many times the Mac has sent the home list — for waiting on the next one. */
    val homeCount: StateFlow<Int> = _homeCount

    private val _chats = MutableStateFlow<Map<String, ChatView>>(emptyMap())
    val chats: StateFlow<Map<String, ChatView>> = _chats

    private val _drafts = MutableStateFlow(load(DRAFTS, MapSerializer(String.serializer(), Draft.serializer())) ?: emptyMap())
    val drafts: StateFlow<Map<String, Draft>> = _drafts

    private val _outbox = MutableStateFlow(load(OUTBOX, ListSerializer(Outgoing.serializer())) ?: emptyList())
    val outbox: StateFlow<List<Outgoing>> = _outbox

    private val _decisions = MutableStateFlow(load(DECISIONS, MapSerializer(String.serializer(), DecisionDraft.serializer())) ?: emptyMap())
    /** Answers to reports' questions not yet with the Mac, by the report's `ref`. */
    val decisions: StateFlow<Map<String, DecisionDraft>> = _decisions

    private val _notices = MutableSharedFlow<Notice>(extraBufferCapacity = 16)
    /** One-line things to say at the bottom of the screen. */
    val notices: SharedFlow<Notice> = _notices

    data class Notice(val kind: Kind, val code: String? = null, val message: String? = null) {
        enum class Kind { Stale, Failed, Offline, NotOnPhone, TooLarge, Copied, PdfFailed, PageFailed, DecisionsSent }
    }

    /**
     * A notification was tapped. It names its chat or product, or — a push from the relay, which
     * carries nothing of the work — only [about]: "attention", "finished" or "done".
     */
    data class OpenRequest(val productID: String?, val chatID: String?, val about: String? = null)

    /** Where a tapped notification leads. */
    sealed interface Destination {
        data class Chat(val productID: String?, val chatID: String) : Destination
        /** A product's details: where a report that came in with no chat of its own is. */
        data class Details(val productID: String, val name: String) : Destination
        /** The Mac's setup, which the settings here show. */
        data object Settings : Destination
        /** An automation's page: a run of it asks to start, and has no chat yet. */
        data class AutomationPage(val id: String) : Destination
    }

    /**
     * Asks to start the demo: the code [DEMO_LINK], scanned in the app or opened from the Camera.
     * It is the code App Review is given, so that "Scan the code" leads somewhere without a Mac on
     * the reviewer's network — a real pairing code lasts five minutes and needs that Mac.
     */
    private val _demoRequests = MutableSharedFlow<Unit>(replay = 1, extraBufferCapacity = 1)
    val demoRequests: SharedFlow<Unit> = _demoRequests

    /** The demo asked for has started; a screen that comes back later does not start it again. */
    @OptIn(ExperimentalCoroutinesApi::class)
    fun demoStarted() = _demoRequests.resetReplayCache()

    private val _openRequests = MutableSharedFlow<OpenRequest>(replay = 1, extraBufferCapacity = 4)
    val openRequests: SharedFlow<OpenRequest> = _openRequests

    fun openFromNotification(productID: String?, chatID: String?, about: String? = null) {
        _openRequests.tryEmit(OpenRequest(productID, chatID, about))
    }

    /**
     * Where [request] leads. A chat it names is opened as it is. A push that says only what
     * happened leads to the newest thing of that kind the Mac lists — read after the Mac has said
     * what it lists now, because what this phone kept from before the push need not have it yet.
     * Null is nothing to open: a task that stopped before it started asks in a dialog that comes up
     * by itself, and a Mac that cannot be reached has nothing to say where.
     */
    suspend fun destination(request: OpenRequest): Destination? {
        request.chatID?.let { return Destination.Chat(request.productID, it) }
        if (request.about == READINESS) return Destination.Settings
        request.about?.takeIf { it.startsWith(AUTOMATION) }?.let { return Destination.AutomationPage(it.removePrefix(AUTOMATION)) }
        request.productID?.let { id ->
            val home = _home.value?.takeIf { h -> h.products.any { it.id == id } } ?: freshHome()
            return home?.products?.firstOrNull { it.id == id }?.let { Destination.Details(it.id, it.name) }
        }
        val about = request.about ?: return null
        return freshHome()?.let { newest(about, it) }
    }

    /**
     * The Mac's list as it is now. On a live link a round trip is enough — the lists it sent before
     * answering have been read by then; otherwise the one sent once the link is back.
     */
    private suspend fun freshHome(waitMs: Long = 20_000): Home? {
        val before = _homeCount.value
        if (link.state.value is LinkState.Connected && homeSinceConnect &&
            link.call("home.subscribe", timeoutMs = 5_000) is CallResult.Ok) {
            yield() // the events before the answer are handled on the same thread, ahead of this
            return _home.value
        }
        return withTimeoutOrNull(waitMs) { _homeCount.first { it > before }; _home.value }
    }

    /**
     * A link from outside the app: the site's "open in Bulava" button with a pairing code, or a tap
     * on the Lock Screen's activity — `bulava://open?product=…&chat=…` — which opens that chat.
     */
    fun handleLink(url: String): Boolean {
        if (url.trim() == DEMO_LINK) {
            _demoRequests.tryEmit(Unit)
            return true
        }
        if (url.startsWith("bulava://open")) {
            val query = url.substringAfter('?', "").split('&').mapNotNull { part ->
                part.split('=', limit = 2).takeIf { it.size == 2 }?.let { it[0] to it[1] }
            }.toMap()
            openFromNotification(query["product"]?.takeIf { it.isNotBlank() }, query["chat"]?.takeIf { it.isNotBlank() })
            return true
        }
        val code = link.parse(url) ?: return false
        link.pair(code)
        return true
    }

    private val _uploading = MutableStateFlow<Set<String>>(emptySet())
    val uploading: StateFlow<Set<String>> = _uploading

    private val openChats = mutableSetOf<String>()
    private var notified: Set<String> = load(NOTIFIED, ListSerializer(String.serializer()))?.toSet() ?: emptySet()
    private var baselined = notified.isNotEmpty()
    /** Finished work already told about; null until the first list from this Mac sets the line. */
    private var notifiedDone: Set<String>? = load(NOTIFIED_DONE, ListSerializer(String.serializer()))?.toSet()
    /** Chats whose answer came in and was already told about, the same way. */
    private var notifiedAnswered: Set<String>? = load(NOTIFIED_ANSWERED, ListSerializer(String.serializer()))?.toSet()
    /** Whether the Mac has sent the home list since this connection opened. */
    private var homeSinceConnect = false

    /** The chat on screen, so a request about it is not also announced as a notification. */
    var foregroundChatID: String? = null

    /**
     * Whether the app is on screen. The Mac is told, so it wakes an iPhone through the push relay
     * only when the app is not already listening.
     */
    var inForeground: Boolean = true
        set(value) {
            val changed = field != value
            field = value
            if (changed) tellPresence()
            if (value && awakeForPage) {
                awakeForPage = false
                platform.keepLinkAlive(platform.prefs.get(KEEP_ALIVE) != "off", link.paired?.name ?: "")
            }
        }

    private fun tellPresence() {
        if (!link.isConnected || !can("push")) return
        val foreground = inForeground
        scope.launch { link.call("presence.set", args("foreground" to foreground)) }
    }

    /**
     * The token Apple gave this iPhone for waking it. Kept, and handed to the Mac on every
     * connection, so a Mac that forgot it (or a new pairing) learns it again. Nothing else is
     * done with it on the phone.
     */
    fun setPushToken(token: String, environment: String) {
        val known = platform.prefs.get(PUSH_TOKEN) == token && platform.prefs.get(PUSH_ENV) == environment
        platform.prefs.put(PUSH_TOKEN, token)
        platform.prefs.put(PUSH_ENV, environment)
        if (!known && link.isConnected) scope.launch { registerPush() }
    }

    /**
     * With the token go the key this phone's Lock Screen reads the names of the work with, and the
     * pushes it has words for — so a Mac sends "the answer is in" only to a phone that can say it.
     */
    private suspend fun registerPush() {
        val token = platform.prefs.get(PUSH_TOKEN) ?: return
        if (!can("push")) return
        link.call("push.register", args(
            "token" to token, "environment" to (platform.prefs.get(PUSH_ENV) ?: "production"),
            "seal" to platform.liveKey(),
            "kinds" to JsonArray(PUSH_KINDS.map { JsonPrimitive(it) }),
        ))
    }

    /**
     * An iPhone's Live Activity tokens, from iOS: [kind] "start" lets the Mac begin an activity
     * with a push while the app is closed, "update" belongs to the activity running now. An empty
     * [token] means that activity ended. Kept, and handed to the Mac on every connection.
     */
    fun setActivityToken(kind: String, token: String, environment: String) {
        val key = if (kind == "start") ACTIVITY_START else ACTIVITY_UPDATE
        val known = platform.prefs.get(key).orEmpty() == token
        if (token.isEmpty()) platform.prefs.remove(key) else platform.prefs.put(key, token)
        platform.prefs.put(PUSH_ENV_ACTIVITY, environment)
        if (!known && link.isConnected) scope.launch { registerActivity(kind) }
    }

    private suspend fun registerActivity(kind: String) {
        if (!can("liveActivity")) return
        val key = if (kind == "start") ACTIVITY_START else ACTIVITY_UPDATE
        link.call("activity.register", args(
            "kind" to kind, "token" to platform.prefs.get(key).orEmpty(),
            "environment" to (platform.prefs.get(PUSH_ENV_ACTIVITY) ?: "production"),
        ))
    }

    /** Voice notes the Mac transcribes into this phone's composers. */
    val dictation = Dictation(this, scope, now)

    init {
        scope.launch { link.events.collect { handleEvent(it.event, it.data) } }
        scope.launch {
            link.state.collect { state ->
                when (state) {
                    is LinkState.Connected -> onConnected()
                    is LinkState.Unpaired -> {
                        _home.value = null
                        _chats.value = emptyMap()
                        platform.prefs.remove(HOME)
                        platform.keepLinkAlive(false, "")
                    }
                    else -> Unit
                }
            }
        }
        link.connect()
    }

    private suspend fun onConnected() {
        homeSinceConnect = false
        platform.keepLinkAlive(platform.prefs.get(KEEP_ALIVE) != "off", link.paired?.name ?: "")
        link.call("home.subscribe")
        // Over a copy: each call waits for the Mac, and meanwhile the chat on screen can change — a
        // tapped notification brings its chat up just as the link comes back. One opened meanwhile
        // asks for itself (`openChat`); one closed meanwhile is not asked for.
        for (id in openChats.toList()) if (id in openChats) link.call("chat.open", args("chatID" to id))
        registerPush()
        if (platform.prefs.get(ACTIVITY_START) != null) registerActivity("start")
        if (platform.prefs.get(ACTIVITY_UPDATE) != null) registerActivity("update")
        tellPresence()
        retryOutbox()
        retryDecisions()
    }

    // MARK: Events from the Mac

    private fun handleEvent(event: String?, data: JsonElement?) {
        data ?: return
        when (event) {
            "home" -> decode<Home>(data)?.let { link.learn(it.remote); adoptHome(it) }
            "chat" -> decode<ChatState>(data)?.let { adoptChat(it) }
            "chat.delta" -> decode<ChatDelta>(data)?.let { applyDelta(it) }
            "chat.gone" -> decode<ChatGone>(data)?.let { gone ->
                openChats.remove(gone.id)
                _chats.update { it - gone.id }
            }
        }
    }

    private fun adoptHome(home: Home) {
        _home.value = home
        _homeCount.value += 1
        homeSinceConnect = true
        platform.prefs.put(HOME, LinkJson.encodeToString(Home.serializer(), home))
        // A different Mac — a new pairing — starts from its own line, not from the last Mac's.
        if (platform.prefs.get(NOTIFIED_FOR) != home.desktop.id) {
            platform.prefs.put(NOTIFIED_FOR, home.desktop.id)
            baselined = false
            notifiedDone = null
            notifiedAnswered = null
        }
        announce(home)
        announceFinished(home)
        announceAnswered(home)
        platform.notifier.clearWakeUps()
        if (can("liveActivity")) platform.showSummary(home.summary, home.live, home.desktop.name)
        // The widgets keep the newest week they were given; a Mac that sends none leaves it alone.
        home.week?.let { week ->
            if (week != weekShown) {
                weekShown = week
                platform.showWeek(week)
            }
        }
    }

    /** The week last handed to the widgets, so an unchanged home does not rewrite it. */
    private var weekShown: com.stepanok.bulava.link.Week? = null

    /**
     * Whether this phone should say it itself: not about the chat on screen, and not from the
     * background of an iPhone, where the Mac's push through the relay already says it — twice
     * would be two banners for one piece of work.
     */
    private fun tellsItself(chatID: String?): Boolean {
        if (inForeground) return chatID == null || chatID != foregroundChatID
        return !platform.relayWakes
    }

    /**
     * Posts a notification for every request that is new since the last home, and takes back the
     * ones that were answered — on the Mac or here. The very first home after pairing is taken as
     * the starting line rather than announced all at once.
     *
     * A request's own buttons come with it, as long as they do something at once: "Trust and
     * send" can be pressed on the notification, once the phone is unlocked.
     */
    private fun announce(home: Home) {
        val current = home.attention.associateBy { it.id }
        if (!baselined) {
            baselined = true
            notified = current.keys
            save(NOTIFIED, ListSerializer(String.serializer()), notified.toList())
            return
        }
        for ((id, item) in current) {
            if (id in notified) continue
            val onScreen = inForeground && item.chatID != null && item.chatID == foregroundChatID
            if (!onScreen) {
                val product = home.products.firstOrNull { it.id == item.productID }?.name
                val title = listOfNotNull(product, item.title.takeIf { it.isNotBlank() }).distinct().joinToString(" · ")
                val buttons = if (can("actions")) NotificationButtons.from(item.actions) else emptyList()
                // A tap leads where a tap on the relay's push about it would (`place`).
                platform.notifier.post(PhoneNotification(
                    id, title.ifBlank { home.desktop.name }, item.body, buttons = buttons,
                ).leadingTo(place(item, home)))
            }
        }
        for (id in notified - current.keys) platform.notifier.cancel(id)
        notified = current.keys
        save(NOTIFIED, ListSerializer(String.serializer()), notified.toList())
    }

    /**
     * A report that came in is told — it is what the director was waiting for — and taken back
     * once it has been read on the Mac. Tapping it opens its chat, where the report is, or — one
     * with no chat of its own — its product's details. What was already finished when the phone
     * first heard from this Mac is the starting line.
     */
    private fun announceFinished(home: Home) {
        if (!can("finished")) return
        val current = home.finished.associateBy { it.id }
        val seen = notifiedDone
        if (seen != null) {
            for ((id, item) in current) {
                if (id in seen || !tellsItself(item.chatID)) continue
                val product = home.products.firstOrNull { it.id == item.productID }?.name
                val title = listOfNotNull(product, item.title.takeIf { it.isNotBlank() }).distinct().joinToString(" · ")
                platform.notifier.post(PhoneNotification(
                    id, title.ifBlank { home.desktop.name }, item.body, finished = true,
                ).leadingTo(place(item, home)))
            }
            for (id in seen - current.keys) platform.notifier.cancel(id)
        }
        notifiedDone = current.keys
        save(NOTIFIED_DONE, ListSerializer(String.serializer()), current.keys.toList())
    }

    /**
     * A chat whose answer is in — the Mac says so once the answer has stayed in, so the moment
     * between Claude and Codex's review is not taken for the end. Told with the chat's name and
     * the Mac's words for it; a tap opens the chat. The first list from this Mac is the line.
     */
    private fun announceAnswered(home: Home) {
        val live = home.live ?: return
        val answered = live.ended.filter { it.outcome == "done" && it.chatID != null }
        // One answer is one piece of work: the same chat answering again later is news again.
        val keys = answered.associate { "answered:${it.chatID}:${it.sinceMs ?: 0}" to it }
        val seen = notifiedAnswered
        if (seen != null) {
            for ((id, line) in keys) {
                if (id in seen || !tellsItself(line.chatID)) continue
                val title = listOf(line.product, line.title).filter { it.isNotBlank() }.distinct().joinToString(" · ")
                platform.notifier.post(PhoneNotification(
                    id, title.ifBlank { home.desktop.name }, line.label ?: "", line.productID, line.chatID, finished = true,
                ))
            }
        }
        // Remembered past the stretch that ended them: a list that moved on is not a reason to tell again.
        val kept = ((seen ?: emptySet()) + keys.keys).toList().takeLast(64)
        notifiedAnswered = kept.toSet()
        save(NOTIFIED_ANSWERED, ListSerializer(String.serializer()), kept)
    }

    /** What pressing a button on a notification came to. */
    enum class Reply { Done, Unreachable, Stale, Failed }

    /**
     * A button pressed on a notification, perhaps with the app closed: reach the Mac, wait for the
     * list it hands this connection (it knows a button only by that list), and press it. The
     * notification goes once the Mac has done it; otherwise the answer says why, and the request
     * stays where it was.
     */
    suspend fun respondFromNotification(notificationID: String, actionID: String, text: String?): Pair<Reply, String?> {
        val before = homeCount.value
        link.connect()
        val connected = withTimeoutOrNull(18_000) { link.state.first { it is LinkState.Connected } } != null
        if (!connected) return Reply.Unreachable to null
        if (!homeSinceConnect) withTimeoutOrNull(8_000) { homeCount.first { it > before } }
        val r = link.call("action.invoke", buildJsonObject {
            put("id", actionID)
            if (text != null) put("input", buildJsonObject { put("text", text) })
        }, 60_000)
        return when (r) {
            is CallResult.Ok -> {
                platform.notifier.cancel(notificationID)
                Reply.Done to null
            }
            is CallResult.Failed -> when (r.error.code) {
                ErrorCodes.STALE, ErrorCodes.NOT_FOUND -> Reply.Stale to null
                ErrorCodes.OFFLINE, ErrorCodes.TIMEOUT -> Reply.Unreachable to null
                else -> Reply.Failed to r.error.message.ifBlank { null }
            }
        }
    }

    private fun adoptChat(state: ChatState) {
        _chats.update { all -> all + (state.id to ChatMerge.snapshot(all[state.id], state)) }
        settleOutbox(state.id, state.entries)
    }

    private fun applyDelta(delta: ChatDelta) {
        _chats.update { all ->
            val view = all[delta.id] ?: return@update all
            all + (delta.id to ChatMerge.delta(view, delta))
        }
        settleOutbox(delta.id, delta.upserts)
    }

    /**
     * Whether the Mac this phone is talking to offers [capability]. An older Mac lacks some; what
     * it lacks is hidden rather than offered and refused. While offline the last answer holds.
     */
    // MARK: Busy Chat

    private val _busyChat = MutableStateFlow(platform.prefs.get(BUSY_CHAT) == "on")
    /** The experimental switch in Settings: the chat shows its Busy face. Off by default. */
    val busyChat: StateFlow<Boolean> = _busyChat

    fun setBusyChat(on: Boolean) {
        platform.prefs.put(BUSY_CHAT, if (on) "on" else "off")
        _busyChat.value = on
    }

    /**
     * Whether phones may reach the Mac from other networks: "on", "off", or "ask" while nobody has
     * said. Null when there is nothing to choose — an older Mac, or none connected.
     */
    fun awayAccess(home: Home?, link: LinkState): String? =
        home?.remote?.state?.takeIf { link is LinkState.Connected && "remote" in link.capabilities && it in setOf("on", "off", "ask") }

    /** The same switch as in the Mac's phone panel. */
    fun setAwayAccess(on: Boolean) {
        scope.launch {
            when (val result = link.call("remote.set", buildJsonObject { put("on", on) })) {
                is CallResult.Failed -> _notices.emit(noticeFor(result.error))
                // Shown at once; the Mac's own picture follows with the address.
                is CallResult.Ok -> _home.value = _home.value?.let { it.copy(remote = com.stepanok.bulava.link.Remote(if (on) "on" else "off", it.remote?.host, it.remote?.port)) }
            }
        }
    }

    /** The switch on, and a Mac that offers it. */
    val busyChatActive: Boolean get() = _busyChat.value && can("chat.busy")

    fun can(capability: String): Boolean {
        (link.state.value as? LinkState.Connected)?.let { lastCapabilities = it.capabilities }
        return lastCapabilities?.contains(capability) ?: true
    }

    private var lastCapabilities: Set<String>? = null

    // MARK: Chats

    fun openChat(chatID: String) {
        openChats += chatID
        if (link.isConnected) scope.launch { link.call("chat.open", args("chatID" to chatID)) }
    }

    fun closeChat(chatID: String) {
        openChats -= chatID
        if (link.isConnected) scope.launch { link.call("chat.close", args("chatID" to chatID)) }
    }

    fun loadEarlier(chatID: String) {
        val view = _chats.value[chatID] ?: return
        if (view.loadingEarlier || !view.state.hasEarlier) return
        _chats.update { it + (chatID to view.copy(loadingEarlier = true)) }
        scope.launch {
            val before = view.entries.firstOrNull()?.id
            val page = result<HistoryPage>(link.call("chat.history", args("chatID" to chatID, "before" to before, "limit" to 40)))
            _chats.update { all ->
                val current = all[chatID] ?: return@update all
                if (page == null) return@update all + (chatID to current.copy(loadingEarlier = false))
                val known = current.entries.map { it.id }.toSet()
                val older = page.entries.filter { it.id !in known }
                all + (chatID to current.copy(
                    entries = older + current.entries, loadingEarlier = false,
                    state = current.state.copy(hasEarlier = page.hasEarlier),
                ))
            }
        }
    }

    /** The phone's clock, as this controller reads it — for a timer on screen. */
    fun nowMs(): Long = now()

    /** A chat id for a conversation that does not exist yet. It comes into being with its first message. */
    fun newChatID(): String = Uuid.random().toString().uppercase()

    fun rename(chatID: String, title: String) = fire("chat.rename", args("chatID" to chatID, "title" to title))
    fun setArchived(chatID: String, archived: Boolean) = fire("chat.archive", args("chatID" to chatID, "archived" to archived))
    fun setPinned(chatID: String, pinned: Boolean) = fire("chat.pin", args("chatID" to chatID, "pinned" to pinned))
    fun stop(chatID: String) = fire("chat.stop", args("chatID" to chatID))
    fun retry(entryID: String) = fire("entry.retry", args("entryID" to entryID))
    /**
     * A choice in the run control. With [chatID] — from a Mac that keeps model and depth per chat,
     * which says so by sending the chat its own `composer` — it is that chat's; without, the Mac's
     * default, as an older Mac takes every choice.
     */
    fun setOption(group: String, value: String, chatID: String? = null) =
        fire("settings.set", args("group" to group, "value" to value, "chat" to chatID))
    fun renameProduct(productID: String, name: String) = fire("product.rename", args("productID" to productID, "name" to name))
    fun setProductPinned(productID: String, pinned: Boolean) = fire("product.pin", args("productID" to productID, "pinned" to pinned))
    fun removeProduct(productID: String) = fire("product.remove", args("productID" to productID))

    private fun fire(op: String, args: JsonObject) {
        scope.launch { report(link.call(op, args)) }
    }

    // MARK: Drafts

    fun draft(key: String): Draft = _drafts.value[key] ?: Draft()

    fun setDraft(key: String, draft: Draft) {
        _drafts.update { if (draft.isEmpty) it - key else it + (key to draft) }
        save(DRAFTS, MapSerializer(String.serializer(), Draft.serializer()), _drafts.value)
    }

    // MARK: Sending

    /**
     * Sends the draft of [chatID]. The composer empties at once and the message shows in the
     * thread as "sending"; if the Mac never confirms, it stays there marked "not sent" with the
     * words intact. A retry carries the same entry id, so a reply lost on the way back cannot make
     * the message arrive twice.
     */
    fun send(productID: String, chatID: String) {
        val draft = draft(chatID)
        if (draft.isEmpty) return
        val outgoing = Outgoing(
            entryID = Uuid.random().toString().uppercase(), productID = productID, chatID = chatID,
            text = draft.text.trim(), attachments = draft.attachments, atMs = now(),
            // Fixed as he presses Send: switching the face afterwards changes nothing about it.
            busy = busyChatActive,
        )
        setDraft(chatID, Draft())
        _outbox.update { it + outgoing }
        persistOutbox()
        scope.launch { deliver(outgoing) }
    }

    fun resend(entryID: String) {
        val item = _outbox.value.firstOrNull { it.entryID == entryID } ?: return
        replaceOutgoing(item.copy(failed = false, reason = null))
        scope.launch { deliver(item) }
    }

    /** Takes a message that never reached the Mac back into the composer. */
    fun discardOutgoing(entryID: String) {
        val item = _outbox.value.firstOrNull { it.entryID == entryID } ?: return
        _outbox.update { list -> list.filter { it.entryID != entryID } }
        persistOutbox()
        val current = draft(item.chatID)
        setDraft(item.chatID, Draft(
            text = listOf(item.text, current.text).filter { it.isNotBlank() }.joinToString("\n"),
            attachments = item.attachments + current.attachments,
        ))
    }

    private suspend fun deliver(item: Outgoing) {
        val result = link.call("chat.send", buildJsonObject {
            put("productID", item.productID)
            put("chatID", item.chatID)
            put("entryID", item.entryID)
            put("text", item.text)
            put("attachments", JsonArray(item.attachments.mapNotNull { it.ref }.map { JsonPrimitive(it) }))
            // Only to a Mac that knows it: an older one would refuse nothing, and read nothing.
            if (can("chat.busy")) put("busy", item.busy)
        })
        when (result) {
            is CallResult.Ok -> {
                if (item.chatID !in openChats) openChat(item.chatID)
            }
            is CallResult.Failed -> {
                val lost = result.error.code == ErrorCodes.OFFLINE || result.error.code == ErrorCodes.TIMEOUT
                if (lost && now() - item.atMs < KEEP_TRYING_MS) {
                    // The way broke under it, and whether the Mac has it is not known. It is sent
                    // again by itself — the same message, which the Mac takes once — as soon as
                    // there is a way (`retryOutbox`), or now when only the answer was late.
                    if (result.error.code == ErrorCodes.TIMEOUT) scope.launch { retryOne(item.entryID) }
                    return
                }
                replaceOutgoing(item.copy(failed = true, reason = result.error.code))
                report(result)
            }
        }
    }

    private suspend fun retryOne(entryID: String) {
        link.checkAlive()
        delay(2_000)
        if (!link.isConnected) return // `retryOutbox` has it from here.
        _outbox.value.firstOrNull { it.entryID == entryID && !it.failed }?.let { deliver(it) }
    }

    private suspend fun retryOutbox() {
        for (item in _outbox.value) {
            // Only the ones that were in flight when the link dropped. A message marked "not sent"
            // waits for the person to press "send again" — it might no longer be what they want.
            if (item.failed) continue
            if (now() - item.atMs < KEEP_TRYING_MS) deliver(item)
            else replaceOutgoing(item.copy(failed = true, reason = ErrorCodes.OFFLINE))
        }
    }

    /** The Mac has the message: the local copy goes, and the real one takes its place. */
    private fun settleOutbox(chatID: String, entries: List<Entry>) {
        val arrived = entries.map { it.id }.toSet()
        if (_outbox.value.none { it.chatID == chatID && it.entryID in arrived }) return
        _outbox.update { list -> list.filterNot { it.chatID == chatID && it.entryID in arrived } }
        persistOutbox()
    }

    private fun replaceOutgoing(item: Outgoing) {
        _outbox.update { list -> list.map { if (it.entryID == item.entryID) item else it } }
        persistOutbox()
    }

    private fun persistOutbox() = save(OUTBOX, ListSerializer(Outgoing.serializer()), _outbox.value)

    // MARK: Attachments

    /** Uploads a picked file to the Mac and adds it to the draft of [chatID]. */
    fun attach(chatID: String, file: PickedFile) {
        val token = Uuid.random().toString()
        _uploading.update { it + token }
        scope.launch {
            val ref = upload(file)
            _uploading.update { it - token }
            if (ref != null) {
                val d = draft(chatID)
                setDraft(chatID, d.copy(attachments = d.attachments + ref))
            }
        }
    }

    fun removeAttachment(chatID: String, ref: FileRef) {
        val d = draft(chatID)
        setDraft(chatID, d.copy(attachments = d.attachments.filterNot { it == ref }))
    }

    private suspend fun upload(file: PickedFile): FileRef? {
        val (ref, error) = uploadBytes(file.name, file.kind, file.bytes)
        if (error != null) _notices.emit(noticeFor(error))
        return ref
    }

    /**
     * Sends [bytes] to the Mac in chunks: the file's ref, or why it did not get there. Said nowhere —
     * a photo's failure is a line at the bottom of the screen, a voice note's is on the note.
     */
    internal suspend fun uploadBytes(name: String, kind: String, bytes: ByteArray): Pair<FileRef?, LinkError?> {
        val begun = link.call("upload.begin", args("name" to name, "kind" to kind, "size" to bytes.size))
        val started = result<UploadStarted>(begun) ?: return null to failure(begun)
        val id = started.uploadID
        val step = PieceSize(started.chunkSize.coerceIn(PieceSize.SMALLEST, PieceSize.LARGEST), link.isAway, now)
        var offset = 0
        while (true) {
            val r = if (offset < bytes.size) {
                val end = minOf(bytes.size, offset + step.size)
                val chunk = Base64.encode(bytes, offset, end)
                step.timed { link.call("upload.chunk", args("uploadID" to id, "offset" to offset, "data" to chunk)) }
                    .also { if (it is CallResult.Ok) offset = end }
            } else {
                val done = link.call("upload.finish", args("uploadID" to id))
                result<FileRef>(done)?.let { return it to null }
                done
            }
            if (r !is CallResult.Failed) continue
            // The way broke, not the file: when there is one again, on from what the Mac has.
            offset = resumeUpload(id, r.error, bytes.size) ?: run {
                link.call("upload.cancel", args("uploadID" to id))
                return null to r.error
            }
        }
    }

    /** Where to go on with an upload the connection dropped under, or null when there is nothing to go on with. */
    private suspend fun resumeUpload(id: String, error: LinkError, size: Int): Int? {
        if (error.code != ErrorCodes.OFFLINE && error.code != ErrorCodes.TIMEOUT) return null
        if (!can("upload.resume")) return null
        val until = now() + KEEP_TRYING_MS
        while (now() < until) {
            if (!link.waitConnected(until - now())) return null
            when (val r = link.call("upload.status", args("uploadID" to id))) {
                is CallResult.Ok -> {
                    val received = result<com.stepanok.bulava.link.UploadProgress>(r)?.received ?: return null
                    return if (received < 0) size else received.toInt().coerceIn(0, size)
                }
                is CallResult.Failed ->
                    if (r.error.code != ErrorCodes.OFFLINE && r.error.code != ErrorCodes.TIMEOUT) return null
            }
            delay(500)
        }
        return null
    }

    private fun failure(r: CallResult): LinkError = (r as? CallResult.Failed)?.error ?: LinkError(ErrorCodes.OFFLINE, "")

    /** Reads a file the Mac mentioned, all of it, chunk by chunk. */
    suspend fun readFile(ref: String, limit: Long = 40L * 1024 * 1024): ByteArray? {
        var offset = 0L
        val pieces = mutableListOf<ByteArray>()
        val step = PieceSize(PieceSize.LARGEST, link.isAway, now)
        var drops = 0
        while (true) {
            val r = step.timed { link.call("file.read", args("ref" to ref, "offset" to offset, "length" to step.size)) }
            if (r is CallResult.Failed) {
                val lost = r.error.code == ErrorCodes.OFFLINE || r.error.code == ErrorCodes.TIMEOUT ||
                    // A new connection knows a file once the chat it is in has been sent again.
                    (drops > 0 && r.error.code == ErrorCodes.NOT_FOUND)
                if (!lost || ++drops > 5 || !link.waitConnected(60_000)) return null
                delay(1_500)
                continue
            }
            val chunk = result<FileChunk>(r) ?: return null
            if (chunk.total > limit) return null
            val bytes = Base64.decode(chunk.data)
            pieces += bytes
            offset += bytes.size
            if (bytes.isEmpty() || offset >= chunk.total) break
        }
        val out = ByteArray(pieces.sumOf { it.size })
        var at = 0
        for (piece in pieces) { piece.copyInto(out, at); at += piece.size }
        return out
    }

    // MARK: Buttons from the Mac

    /** Presses a button the Mac sent. [input] is what the person typed, when it asked for text. */
    fun invoke(action: Action, input: String? = null) {
        if (action.kind != "invoke") return
        scope.launch {
            val a = buildJsonObject {
                put("id", action.id)
                if (input != null) put("input", buildJsonObject { put("text", input) })
            }
            report(link.call("action.invoke", a))
        }
    }

    /** Presses a button and waits for the Mac's answer, for screens that reload after it. */
    suspend fun invokeNow(action: Action, input: String? = null): Boolean {
        if (action.kind != "invoke") return false
        val a = buildJsonObject {
            put("id", action.id)
            if (input != null) put("input", buildJsonObject { put("text", input) })
        }
        val r = link.call("action.invoke", a, 120_000)
        report(r)
        return r is CallResult.Ok
    }

    fun takeBack(chatID: String, entryID: String) {
        scope.launch {
            val back = result<TakenBack>(link.call("entry.takeBack", args("entryID" to entryID), 30_000)) ?: return@launch
            val current = draft(chatID)
            setDraft(chatID, Draft(
                text = listOf(back.text, current.text).filter { it.isNotBlank() }.joinToString("\n"),
                attachments = back.attachments + current.attachments,
            ))
        }
    }

    fun answer(entryID: String, selections: List<List<String>>, text: String) {
        scope.launch {
            val a = buildJsonObject {
                put("entryID", entryID)
                put("selections", JsonArray(selections.map { s -> JsonArray(s.map { JsonPrimitive(it) }) }))
                put("text", text)
            }
            report(link.call("question.answer", a))
        }
    }

    private val commandCache = mutableMapOf<String, Pair<Long, List<com.stepanok.bulava.link.Option>>>()

    /** The slash commands this product's folders offer, as the Mac's composer lists them. */
    suspend fun commands(productID: String): List<com.stepanok.bulava.link.Option> {
        commandCache[productID]?.let { (at, list) -> if (now() - at < 60_000) return list }
        val list = result<List<com.stepanok.bulava.link.Option>>(link.call("commands.list", args("productID" to productID)))
            ?: return commandCache[productID]?.second.orEmpty()
        commandCache[productID] = now() to list
        return list
    }

    suspend fun context(productID: String, chatID: String?): com.stepanok.bulava.link.Context? =
        result(link.call("context.get", args("productID" to productID, "chatID" to chatID), 60_000))

    suspend fun diff(ref: String): String? =
        result<com.stepanok.bulava.link.Diff>(link.call("context.diff", args("ref" to ref), 30_000))?.text

    suspend fun skills(productID: String?, full: Boolean): com.stepanok.bulava.link.Skills? =
        result(link.call("skills.get", args("productID" to productID, "full" to full), if (full) 300_000 else 120_000))

    // MARK: Automations

    /** What came of something asked of an automation: done, or why not in the Mac's words. */
    sealed interface Asked<out T> {
        data class Done<T>(val value: T) : Asked<T>
        /** [code] tells a brief changed meanwhile (`ErrorCodes.CONFLICT`) from the rest. */
        data class Refused(val code: String, val message: String) : Asked<Nothing>
    }

    private inline fun <reified T> asked(r: CallResult): Asked<T> =
        result<T>(r)?.let { Asked.Done(it) } ?: failure(r).let { Asked.Refused(it.code, it.message) }

    /** Something done on the Mac with no answer but "done". */
    private suspend fun did(op: String, a: JsonObject): Asked<Unit> = when (val r = link.call(op, a, 30_000)) {
        is CallResult.Ok -> Asked.Done(Unit)
        is CallResult.Failed -> Asked.Refused(r.error.code, r.error.message)
    }

    suspend fun automations(): Asked<Automations> = asked(link.call("automations.get", args(), 30_000))

    /** [seen] on a second reading: the first one arrived, so the failures listed there are no news any more. */
    suspend fun automation(id: String, seen: Boolean): Asked<AutomationPage> =
        asked(link.call("automation.get", args("id" to id, "seen" to seen), 30_000))

    suspend fun setAutomation(id: String, on: Boolean): Asked<Unit> = did("automation.set", args("id" to id, "on" to on))

    /** [requestID] is one press: sent again after a lost answer, it starts nothing twice. */
    suspend fun runAutomation(id: String, requestID: String): Asked<Unit> =
        did("automation.run", args("id" to id, "requestID" to requestID))

    suspend fun deleteAutomation(id: String): Asked<Unit> = did("automation.delete", args("id" to id))

    /** The form of an existing one, or an empty one aimed at [productID]. */
    suspend fun automationForm(id: String?, productID: String?): Asked<AutomationForm> =
        asked(link.call("automation.form", args("id" to id, "productID" to productID), 60_000))

    /** "Next: tomorrow 09:00 · …" for a schedule being set; null while it cannot be said. */
    suspend fun automationNext(whenIt: AutomationWhen): String? =
        result<AutomationNext>(link.call("automation.next", args("when" to encode(whenIt))))?.line

    suspend fun saveAutomation(save: AutomationSave): Asked<AutomationSaved> =
        asked(link.call("automation.save", LinkJson.encodeToJsonElement(AutomationSave.serializer(), save) as JsonObject, 60_000))

    private fun encode(w: AutomationWhen): JsonElement = LinkJson.encodeToJsonElement(AutomationWhen.serializer(), w)

    /** Says why something asked of an automation was not done, as any other refusal is said. */
    fun sayRefused(refused: Asked.Refused) = say(noticeFor(LinkError(refused.code, refused.message)))

    suspend fun openReport(target: String): Report? = result(link.call("report.open", args("target" to target), 30_000))

    /**
     * A file the Mac was asked to open for this phone: it shares it on its home Wi-Fi and says where,
     * and the phone's browser shows it — a site with its own files beside it, a note as a page. Why
     * it could not (a Mac switched off sharing, a file gone) comes back as a notice in its words.
     */
    fun openFile(ref: String) {
        scope.launch {
            val answer = link.call("file.open", args("ref" to ref), 30_000)
            val opened = result<FileOpen>(answer)
            when {
                opened == null -> report(answer)
                opened.path != null && throughLink() -> openThroughLink(opened.path)
                opened.url.isNotBlank() -> platform.openUrl(opened.url)
                else -> report(answer)
            }
        }
    }

    /** A link in a text. One the Mac made for its home network leads nowhere from another one, except over the link. */
    fun openLink(url: String) {
        val path = FileDoor.sharedPath(url)
        if (path != null && throughLink()) scope.launch { openThroughLink(path) } else platform.openUrl(url)
    }

    private val files = FileDoor(platform, link, scope, now) { name ->
        getString(Res.string.status_offline, name) to getString(Res.string.file_offline_body)
    }

    private fun throughLink() = (link.isAway || !link.isConnected) && can("files.away")

    private suspend fun openThroughLink(path: String) {
        // The home address would only hang here: better to say so.
        val address = files.address(path) ?: return say(Notice(Notice.Kind.PageFailed))
        if (platform.openPage(address) && platform.prefs.get(KEEP_ALIVE) == "off") {
            // The browser covers the app, which feeds it: kept awake until he is back.
            awakeForPage = true
            platform.keepLinkAlive(true, link.paired?.name ?: "")
        }
    }

    private var awakeForPage = false

    // MARK: Decisions

    fun decisionDraft(ref: String): DecisionDraft = _decisions.value[ref] ?: DecisionDraft()

    /**
     * Keeps [draft] for [ref]. An empty one is forgotten — unless [keepEmpty]: over an answer already
     * sent, nothing ticked is a change of its own, not a return to what was sent.
     */
    fun setDecisionDraft(ref: String, draft: DecisionDraft, keepEmpty: Boolean = false) {
        _decisions.update { if (draft.isEmpty && draft.sending == null && !keepEmpty) it - ref else it + (ref to draft) }
        save(DECISIONS, MapSerializer(String.serializer(), DecisionDraft.serializer()), _decisions.value)
    }

    /**
     * Sends what is ticked on [ref] as his answer to the questions of [revision], correcting
     * [basedOn] — the answer the report showed as the last one sent. The Mac writes it into the
     * report's chat as his message, as if pressed beside the report there.
     */
    suspend fun decide(ref: String, revision: String, basedOn: String?): Decided {
        val draft = decisionDraft(ref)
        if (draft.isEmpty) return Decided.Refused("")
        val sending = draft.copy(revision = revision, basedOn = basedOn,
            sending = draft.sending ?: Uuid.random().toString().uppercase())
        setDecisionDraft(ref, sending)
        return deliverDecision(ref, sending)
    }

    private suspend fun deliverDecision(ref: String, draft: DecisionDraft): Decided {
        val id = draft.sending ?: return Decided.Refused("")
        val answer = link.call("report.decide", buildJsonObject {
            put("ref", ref)
            put("revision", draft.revision)
            draft.basedOn?.let { put("basedOn", it) }
            put("submissionID", id)
            put("choices", JsonObject(draft.choices.mapValues { JsonPrimitive(it.value) }))
            put("comments", JsonObject(draft.comments.filterValues { it.isNotBlank() }.mapValues { JsonPrimitive(it.value) }))
            put("general", draft.general)
        }, 30_000)
        return when (answer) {
            is CallResult.Ok -> {
                setDecisionDraft(ref, DecisionDraft())
                Decided.Sent(answer.result?.let { decode<DecisionSent>(it) })
            }
            is CallResult.Failed -> when (answer.error.code) {
                // Not refused — not heard. It stays on its way, under the same id.
                ErrorCodes.OFFLINE, ErrorCodes.TIMEOUT -> Decided.Waiting
                ErrorCodes.DECISIONS_CHANGED, ErrorCodes.DECISIONS_CONFLICT -> {
                    setDecisionDraft(ref, draft.copy(sending = null))
                    Decided.ReadAgain(answer.error.message)
                }
                else -> {
                    setDecisionDraft(ref, draft.copy(sending = null))
                    Decided.Refused(answer.error.message)
                }
            }
        }
    }

    /** Answers that were on their way when the link dropped go again, under their own ids. */
    private suspend fun retryDecisions() {
        for ((ref, draft) in _decisions.value) {
            if (draft.sending == null) continue
            when (val outcome = deliverDecision(ref, draft)) {
                is Decided.Sent -> _notices.emit(Notice(Notice.Kind.DecisionsSent))
                is Decided.ReadAgain -> _notices.emit(Notice(Notice.Kind.Failed, message = outcome.message))
                is Decided.Refused -> _notices.emit(Notice(Notice.Kind.Failed, message = outcome.message))
                Decided.Waiting -> Unit
            }
        }
    }

    // MARK: Pairing

    fun forget() {
        scope.launch {
            link.forget()
            files.close()
            dictation.clear()
            _drafts.value = emptyMap()
            _outbox.value = emptyList()
            _decisions.value = emptyMap()
            for (key in listOf(DRAFTS, OUTBOX, NOTIFIED, NOTIFIED_FOR, NOTIFIED_DONE, HOME, DECISIONS)) platform.prefs.remove(key)
            notified = emptySet()
            notifiedDone = null
            baselined = false
            // A forgotten Mac's week does not stay on the Home Screen.
            weekShown = null
            platform.showWeek(null)
        }
    }

    // MARK: Helpers

    private suspend fun report(result: CallResult) {
        val error = (result as? CallResult.Failed)?.error ?: return
        _notices.emit(noticeFor(error))
    }

    private fun noticeFor(error: LinkError): Notice = when (error.code) {
        ErrorCodes.STALE -> Notice(Notice.Kind.Stale, error.code, error.message)
        ErrorCodes.OFFLINE, ErrorCodes.TIMEOUT -> Notice(Notice.Kind.Offline, error.code, error.message)
        ErrorCodes.NOT_ON_PHONE -> Notice(Notice.Kind.NotOnPhone, error.code, error.message)
        ErrorCodes.TOO_LARGE -> Notice(Notice.Kind.TooLarge, error.code, error.message)
        else -> Notice(Notice.Kind.Failed, error.code, error.message)
    }

    fun say(notice: Notice) { _notices.tryEmit(notice) }

    private inline fun <reified T> decode(data: JsonElement): T? =
        runCatching { LinkJson.decodeFromJsonElement(kotlinx.serialization.serializer<T>(), data) }.getOrNull()

    private inline fun <reified T> result(r: CallResult): T? =
        (r as? CallResult.Ok)?.result?.let { decode<T>(it) }

    private fun <T> load(key: String, serializer: KSerializer<T>): T? =
        platform.prefs.get(key)?.let { runCatching { LinkJson.decodeFromString(serializer, it) }.getOrNull() }

    private fun <T> save(key: String, serializer: KSerializer<T>, value: T) {
        platform.prefs.put(key, LinkJson.encodeToString(serializer, value))
    }

    private fun loadCachedHome(): Home? = load(HOME, Home.serializer())

    companion object {
        /** How long something under way is carried over a break in the connection before he is asked. */
        private const val KEEP_TRYING_MS = 10 * 60_000L

        /**
         * The newest thing a push of kind [about] is about: a question or request in its chat, the
         * Mac's setup in the settings, a report in its chat or its product's details, a chat whose
         * answer came in. A request of a task that did not start has no place: its dialog comes up.
         */
        fun newest(about: String, home: Home): Destination? = when (about) {
            "attention" -> home.attention.maxByOrNull { it.atMs }?.let { place(it, home) }
            "finished" -> home.finished.maxByOrNull { it.atMs }?.let { place(it, home) }
            "done" -> home.live?.ended?.firstOrNull { it.outcome == "done" && it.chatID != null }
                ?.let { Destination.Chat(it.productID, it.chatID!!) }
            else -> null
        }

        /**
         * Where a request leads — for a notification about it, the phone's own or the relay's: its
         * chat; the settings for the Mac's setup; nothing for a task that did not start, whose
         * dialog comes up by itself; its product's details for anything else with no chat.
         */
        fun place(item: Attention, home: Home): Destination? = when {
            item.chatID != null -> Destination.Chat(item.productID, item.chatID)
            item.kind == READINESS -> Destination.Settings
            item.automationID != null -> Destination.AutomationPage(item.automationID)
            item.kind == "ask" -> null
            else -> details(item.productID, home)
        }

        /** Where a report that came in leads: its chat, or its product's details. */
        fun place(item: Finished, home: Home): Destination? =
            item.chatID?.let { Destination.Chat(item.productID, it) } ?: details(item.productID, home)

        private fun details(productID: String, home: Home) =
            home.products.firstOrNull { it.id == productID }?.let { Destination.Details(it.id, it.name) }

        /** The kind of a request about the Mac's setup, and the `about` of a notification about it. */
        const val READINESS = "readiness"

        /** The `about` of a notification about an automation, before its id. */
        const val AUTOMATION = "automation:"

        /** The demo's code: the same every time, needs no Mac, and pairs with nothing. */
        const val DEMO_LINK = "bulava://demo"

        private const val DRAFTS = "bulava.drafts"
        private const val OUTBOX = "bulava.outbox"
        private const val DECISIONS = "bulava.decisions"
        private const val NOTIFIED = "bulava.notified"
        private const val NOTIFIED_FOR = "bulava.notified.desktop"
        private const val HOME = "bulava.home"
        private const val PUSH_TOKEN = "bulava.push.token"
        private const val PUSH_ENV = "bulava.push.environment"
        private const val NOTIFIED_DONE = "bulava.notified.done"
        private const val NOTIFIED_ANSWERED = "bulava.notified.answered"
        /** The pushes this phone has words for — `push.register` tells the Mac. */
        val PUSH_KINDS = listOf("attention", "finished", "done")
        private const val ACTIVITY_START = "bulava.activity.start"
        private const val ACTIVITY_UPDATE = "bulava.activity.update"
        private const val PUSH_ENV_ACTIVITY = "bulava.activity.environment"
        /** "off" when the person turned off staying connected in the background. */
        const val KEEP_ALIVE = "bulava.background"
        const val BUSY_CHAT = "bulava.busyChat"
        /** "on" while the limits at the foot of the drawer are folded to one line. */
        const val LIMITS_FOLDED = "bulava.limits.folded"

        fun args(vararg pairs: Pair<String, Any?>): JsonObject = buildJsonObject {
            for ((k, v) in pairs) when (v) {
                null -> Unit
                is String -> put(k, v)
                is Int -> put(k, v)
                is Long -> put(k, v)
                is Boolean -> put(k, v)
                is JsonElement -> put(k, v)
                else -> put(k, v.toString())
            }
        }
    }
}

/** Which of a request's buttons can be pressed on its notification. Pure, so it can be tested. */
object NotificationButtons {
    /**
     * The ones that do something on the Mac at once. A button that first asks "are you sure?", one
     * the Mac greyed out, one that opens something or can only be done at the Mac is left for the
     * app, where it can be shown properly. At most two: a notification is not a form.
     */
    fun from(actions: List<Action>): List<NotificationButton> =
        // A button that opens one of the Mac's sheets — «Commit as me…», with the author and every
        // file it takes — is not a line of text on a lock screen: it stays in the app.
        actions.filter {
            it.kind == "invoke" && it.confirm == null && it.disabledReason == null && it.label.isNotBlank() &&
                it.input?.isSheet != true
        }
            .take(2)
            .map { a ->
                NotificationButton(
                    id = a.id, label = a.label, destructive = a.style == "destructive",
                    inputPlaceholder = a.input?.let { i -> i.placeholder.ifBlank { a.label } },
                )
            }
}

/** How what the Mac sends is folded into what the phone already holds. Pure, so it can be tested. */
object ChatMerge {
    /**
     * A whole chat window. Messages the phone loaded from further back stay, as long as they are
     * older than the window and not in it.
     */
    fun snapshot(previous: ChatView?, state: ChatState): ChatView {
        val older = previous?.entries.orEmpty()
        val firstAt = state.entries.firstOrNull()?.atMs ?: Long.MAX_VALUE
        val keep = older.filter { old -> old.atMs < firstAt && state.entries.none { it.id == old.id } }
        return ChatView(state, keep + state.entries)
    }

    /** What changed: gone entries leave, changed and new ones take their place, in the Mac's order. */
    fun delta(view: ChatView, delta: ChatDelta): ChatView {
        val byID = view.entries.associateBy { it.id }.toMutableMap()
        delta.removed.forEach { byID.remove(it) }
        delta.upserts.forEach { byID[it.id] = it }
        val order = (delta.order ?: emptyList()).withIndex().associate { it.value to it.index }
        val merged = byID.values.sortedWith(compareBy<Entry> { it.atMs }.thenBy { order[it.id] ?: -1 })
        val h = delta.header
        val state = view.state.copy(
            title = h.title, archived = h.archived, status = h.status, activity = h.activity,
            degradation = h.degradation, queueCount = h.queueCount, busy = h.busy,
            hasEarlier = h.hasEarlier, actions = h.actions, composer = h.composer, closed = h.closed,
            run = h.run, place = h.place,
        )
        return view.copy(state = state, entries = merged)
    }
}

/**
 * This notification, with what a tap on it hands back: the chat, the product for its details, or
 * `about` for the settings — `AppController.destination` reads the same fields.
 */
internal fun PhoneNotification.leadingTo(to: AppController.Destination?): PhoneNotification = when (to) {
    is AppController.Destination.Chat -> copy(productID = to.productID, chatID = to.chatID, about = null)
    is AppController.Destination.Details -> copy(productID = to.productID, chatID = null, about = null)
    AppController.Destination.Settings -> copy(productID = null, chatID = null, about = AppController.READINESS)
    is AppController.Destination.AutomationPage -> copy(productID = null, chatID = null, about = AppController.AUTOMATION + to.id)
    null -> copy(productID = null, chatID = null, about = null)
}
