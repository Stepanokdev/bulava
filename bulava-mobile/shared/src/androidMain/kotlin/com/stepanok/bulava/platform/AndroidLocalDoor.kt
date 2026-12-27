package com.stepanok.bulava.platform

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.withContext
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket

/** Browsers hold several connections open, and a paused video holds its own: these wait on threads apart. */
private val waiting = Dispatchers.IO.limitedParallelism(48)

/** Listens on the loopback address alone: nothing outside this phone can reach it. */
class SocketDoor private constructor(private val server: ServerSocket) : LocalDoor {
    override val port: Int = server.localPort

    override suspend fun accept(): LocalConnection? = withContext(waiting) {
        runCatching { Connection(server.accept()) }.getOrNull()
    }

    override fun close() { runCatching { server.close() } }

    private class Connection(private val socket: Socket) : LocalConnection {
        private val buffer = ByteArray(8 * 1024)
        override suspend fun read(): ByteArray? = withContext(waiting) {
            runCatching { socket.getInputStream().read(buffer) }.getOrDefault(-1).takeIf { it > 0 }?.let { buffer.copyOf(it) }
        }
        override suspend fun write(bytes: ByteArray): Boolean = withContext(waiting) {
            runCatching { socket.getOutputStream().write(bytes) }.isSuccess
        }
        override fun close() { runCatching { socket.close() } }
    }

    companion object {
        suspend fun open(port: Int): SocketDoor? = withContext(Dispatchers.IO) {
            val server = ServerSocket()
            runCatching {
                server.reuseAddress = true
                server.bind(InetSocketAddress(InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)), port), 32)
                SocketDoor(server)
            }.onFailure { server.close() }.getOrNull()
        }
    }
}
