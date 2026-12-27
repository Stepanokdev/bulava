package com.stepanok.bulava.link

import com.stepanok.bulava.platform.LocalConnection
import com.stepanok.bulava.platform.LocalDoor
import com.stepanok.bulava.platform.PlatformServices
import com.stepanok.bulava.state.PieceSize
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.io.encoding.Base64
import kotlin.io.encoding.ExperimentalEncodingApi

/**
 * What the Mac shares, for this phone's browser, when the Mac is on another network.
 *
 * At home the browser asks the Mac itself. Away there is only the link, so the browser asks this:
 * a listener on the phone's own loopback address that passes each request to the Mac (`share.fetch`)
 * and the answer back, a piece at a time — a video is watched and wound without ever being whole in
 * memory. What may be read is the Mac's decision, the same as at home; the key in the address is
 * what another app on this phone would lack.
 */
@OptIn(ExperimentalEncodingApi::class)
class FileDoor(
    private val platform: PlatformServices,
    private val link: LinkClient,
    private val scope: CoroutineScope,
    private val now: () -> Long,
    /** What the page says when the Mac cannot be reached: a title and a line under it. */
    private val unreachable: suspend (macName: String) -> Pair<String, String>,
) {
    private var door: LocalDoor? = null
    private var port = 0
    private var listening: Job? = null
    private val opening = Mutex()
    private val step = PieceSize(PieceSize.LARGEST, away = true, now)
    /** Few at once: pieces share the one connection with everything else the phone shows. */
    private val turns = Semaphore(3)

    /** Where the browser opens [path] (`/s/<key>/…`), or null where the phone gave no port. */
    suspend fun address(path: String): String? = opening.withLock {
        if (door == null) {
            val opened = open() ?: return@withLock null
            listening = scope.launch { listen(opened) }
        }
        "http://$HOST:$port$path"
    }

    fun close() {
        listening?.cancel()
        listening = null
        door?.close()
        door = null
    }

    /** The port it had, when it can: a page already open keeps asking there. */
    private suspend fun open(): LocalDoor? =
        (platform.openLocalDoor(port) ?: if (port != 0) platform.openLocalDoor(0) else null)?.also {
            door = it
            port = it.port
        }

    private suspend fun listen(first: LocalDoor) {
        var current: LocalDoor = first
        var idle = 0
        while (true) {
            val connection = current.accept()
            if (connection != null) {
                idle = 0
                scope.launch { try { serve(connection) } finally { connection.close() } }
                continue
            }
            // iOS takes listening sockets away from an app it put to sleep.
            current.close()
            door = null
            if (++idle > 3) return
            delay(300)
            current = open() ?: return
        }
    }

    // MARK: One request

    internal class Asked(val method: String, val target: String, val headers: Map<String, String>)

    private suspend fun serve(connection: LocalConnection) {
        val head = withTimeoutOrNull(10_000) { readHead(connection) } ?: return
        val asked = parse(head) ?: return refuse(connection, 400, "Bad Request")
        // Another name pointed at this phone is a page trying to read through it.
        if (asked.headers["host"] != "$HOST:$port") return refuse(connection, 421, "Misdirected Request")
        if (asked.method != "GET") return refuse(connection, 405, "Method Not Allowed")

        var offset = 0L
        var version: String? = null
        var drops = 0
        while (true) {
            val r = turns.withPermit {
                step.timed {
                    link.call("share.fetch", buildJsonObject {
                        put("target", asked.target)
                        put("method", asked.method)
                        asked.headers["referer"]?.removePrefix("http://$HOST:$port")?.takeIf { it.startsWith("/") }?.let { put("from", it) }
                        asked.headers["range"]?.let { put("range", it) }
                        asked.headers["accept"]?.let { put("accept", it) }
                        put("gzip", asked.headers["accept-encoding"]?.contains("gzip") == true)
                        put("offset", offset)
                        put("length", step.size)
                    }, 30_000)
                }
            }
            if (r is CallResult.Failed) {
                val lost = r.error.code == ErrorCodes.OFFLINE || r.error.code == ErrorCodes.TIMEOUT
                // On from the same place once there is a way again. Before the first byte the page is
                // still blank, and saying why is better than leaving it so.
                if (lost && ++drops <= 5 && link.waitConnected(if (version == null) 12_000 else 120_000)) {
                    delay(500)
                    continue
                }
                if (version == null) {
                    val (title, body) = if (lost) unreachable(link.paired?.name.orEmpty()) else r.error.message to ""
                    connection.write(page(503, "Service Unavailable", title, body))
                }
                return
            }
            drops = 0
            val piece = (r as CallResult.Ok).result
                ?.let { runCatching { LinkJson.decodeFromJsonElement<ShareFetched>(it) }.getOrNull() } ?: return
            // The file changed under the reader: a short answer is an error, a mixed one is a lie.
            if (version != null && version != piece.version) return
            val bytes = Base64.decode(piece.data)
            val out = if (version == null) head(piece) + bytes else bytes
            version = piece.version
            if (!connection.write(out)) return
            offset += bytes.size
            if (bytes.isEmpty() || offset >= piece.total) return
        }
    }

    private suspend fun readHead(connection: LocalConnection): String? {
        var all = ByteArray(0)
        while (all.size < 16 * 1024) {
            all += connection.read() ?: return null
            val text = all.decodeToString()
            val end = text.indexOf("\r\n\r\n")
            if (end >= 0) return text.substring(0, end)
        }
        return null
    }

    private suspend fun refuse(connection: LocalConnection, status: Int, reason: String) {
        connection.write(page(status, reason, reason, ""))
    }

    companion object {
        const val HOST = "127.0.0.1"
        private val SHARED = Regex("^http://([^/?#]+):\\d+(/s/[A-Za-z0-9_-]{22}/.*)$")

        /** The path of a link the Mac made for its home network (`phone-link`), or null for any other address. */
        fun sharedPath(url: String): String? {
            val (host, path) = SHARED.find(url.trim())?.destructured ?: return null
            val home = host.endsWith(".local", ignoreCase = true) || host.startsWith("[") ||
                host.split('.').let { p -> p.size == 4 && p.all { it.toIntOrNull() in 0..255 } }
            return path.takeIf { home }
        }

        internal fun parse(head: String): Asked? {
            val lines = head.split("\r\n")
            val first = lines.first().split(' ')
            if (first.size != 3 || !first[1].startsWith("/") || !first[2].startsWith("HTTP/1.")) return null
            val headers = mutableMapOf<String, String>()
            for (line in lines.drop(1)) {
                val colon = line.indexOf(':')
                if (colon <= 0) return null
                val name = line.substring(0, colon).trim().lowercase()
                if (name == "host" && name in headers) return null
                headers[name] = line.substring(colon + 1).trim()
            }
            return Asked(first[0], first[1], headers)
        }

        private fun head(piece: ShareFetched): ByteArray = buildString {
            append("HTTP/1.1 ${piece.status} ${REASONS[piece.status] ?: "Status"}\r\n")
            for (h in piece.headers) if (h.size == 2) append("${clean(h[0])}: ${clean(h[1])}\r\n")
            append("\r\n")
        }.encodeToByteArray()

        private fun clean(value: String) = value.filter { it >= ' ' }

        private val REASONS = mapOf(200 to "OK", 206 to "Partial Content", 302 to "Found", 400 to "Bad Request", 404 to "Not Found",
            405 to "Method Not Allowed", 416 to "Range Not Satisfiable", 421 to "Misdirected Request")

        private fun escape(text: String) = text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

        /** The Mac's own short page (`ShareHTTP.page`), for when the Mac cannot send it. */
        private fun page(status: Int, reason: String, title: String, body: String): ByteArray {
            val html = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">""" +
                "<title>Bulava</title><style>:root{color-scheme:dark light}body{margin:0;min-height:100vh;display:grid;place-items:center;" +
                "background:#08080a;color:#f4f4f6;font:16px/1.5 -apple-system,system-ui,sans-serif;padding:24px;box-sizing:border-box}" +
                "@media (prefers-color-scheme: light){body{background:#f6f6f3;color:#17181a}}p{max-width:28em;text-align:center}" +
                "b{display:block;font-size:13px;letter-spacing:.14em;text-transform:uppercase;opacity:.6;margin-bottom:8px}</style></head>" +
                "<body><p><b>Bulava</b>${escape(title)}${if (body.isEmpty()) "" else "<br>" + escape(body)}</p></body></html>"
            val bytes = html.encodeToByteArray()
            return ("HTTP/1.1 $status $reason\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: ${bytes.size}\r\n" +
                "Cache-Control: no-store\r\nConnection: close\r\n\r\n").encodeToByteArray() + bytes
        }
    }
}
