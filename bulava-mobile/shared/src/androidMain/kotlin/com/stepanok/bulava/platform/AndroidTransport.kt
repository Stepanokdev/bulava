package com.stepanok.bulava.platform

import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString
import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.concurrent.TimeUnit
import java.util.zip.DataFormatException
import java.util.zip.Deflater
import java.util.zip.Inflater
import javax.net.ssl.SSLContext
import javax.net.ssl.X509TrustManager

/**
 * A WebSocket over TLS that trusts exactly one key: the one whose fingerprint the QR code carried.
 * No certificate authority is consulted, and none could vouch for a Mac on a home network anyway.
 * The fingerprint is checked during the TLS handshake, so nothing — not even the hello — is sent
 * to a machine that is not that Mac.
 */
class AndroidTransport : LinkTransport {
    @Volatile private var socket: WebSocket? = null
    @Volatile private var closedByUs = false
    @Volatile private var open = false

    override fun open(url: String, pin: String, listener: TransportListener) {
        // At home the Mac is dialled by its address; a name is the relay's.
        val away = url.replaceFirst("wss:", "https:").toHttpUrlOrNull()?.host?.let { h -> h.any { it in 'g'..'z' } && !h.endsWith(".local") } ?: false
        val trust = PinnedTrustManager(pin)
        val tls = SSLContext.getInstance("TLSv1.3").apply { init(null, arrayOf(trust), null) }
        val client = OkHttpClient.Builder()
            .sslSocketFactory(tls.socketFactory, trust)
            // The name on the certificate means nothing here — the key is the identity.
            .hostnameVerifier { _, _ -> true }
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(0, TimeUnit.SECONDS)
            // A mobile network that is busy with something large answers late, and is not dead for it.
            .pingInterval(if (away) 45 else 20, TimeUnit.SECONDS)
            .build()
        socket = client.newWebSocket(Request.Builder().url(url).build(), object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                open = true
                listener.onOpen()
            }
            override fun onMessage(webSocket: WebSocket, text: String) = listener.onText(text)
            override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                val text = FramePacking.unpack(bytes.toByteArray())
                if (text != null) listener.onText(text) else webSocket.cancel()
            }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
            }
            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                listener.onClosed(if (closedByUs || code == 1000) null else "closed $code")
                client.dispatcher.executorService.shutdown()
            }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                listener.onClosed(t.message ?: t::class.simpleName ?: "failure")
                client.dispatcher.executorService.shutdown()
            }
        })
    }

    override fun send(text: String): Boolean = socket?.send(text) ?: false

    override fun sendPacked(text: String): Boolean = socket?.send(FramePacking.pack(text).toByteString()) ?: false

    override fun close() {
        closedByUs = true
        // One that never opened has nobody to say goodbye to; it is simply dropped.
        if (open) socket?.close(1000, null) else socket?.cancel()
    }
}

/** Raw DEFLATE of a frame's UTF-8, as the Mac packs it (`LinkPacking.swift`). */
object FramePacking {
    private const val LIMIT = 4 * 1024 * 1024

    fun pack(text: String): ByteArray {
        val deflater = Deflater(Deflater.DEFAULT_COMPRESSION, true)
        try {
            deflater.setInput(text.encodeToByteArray())
            deflater.finish()
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(16 * 1024)
            while (!deflater.finished()) out.write(buffer, 0, deflater.deflate(buffer))
            return out.toByteArray()
        } finally { deflater.end() }
    }

    /** Null when it is not one, or is larger than any frame may be. */
    fun unpack(bytes: ByteArray): String? {
        val inflater = Inflater(true)
        try {
            // Java's raw mode wants a byte past the end.
            inflater.setInput(bytes + 0)
            val out = ByteArrayOutputStream()
            val buffer = ByteArray(16 * 1024)
            while (!inflater.finished()) {
                val n = inflater.inflate(buffer)
                if (n == 0 && (inflater.needsInput() || inflater.needsDictionary())) return null
                out.write(buffer, 0, n)
                if (out.size() > LIMIT) return null
            }
            return out.toByteArray().decodeToString()
        } catch (_: DataFormatException) {
            return null
        } finally { inflater.end() }
    }
}

class PinnedTrustManager(private val pin: String) : X509TrustManager {
    override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String) {
        val leaf = chain.firstOrNull() ?: throw CertificateException("no certificate")
        if (fingerprint(leaf.publicKey.encoded) != pin) throw CertificateException("not the Mac this phone was paired with")
    }

    override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String) =
        throw CertificateException("client certificates are not used")

    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()

    companion object {
        /** SHA-256 of the SubjectPublicKeyInfo, base64url without padding — as the Mac computes it. */
        fun fingerprint(spki: ByteArray): String =
            Base64.getUrlEncoder().withoutPadding().encodeToString(MessageDigest.getInstance("SHA-256").digest(spki))
    }
}
