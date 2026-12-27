package com.stepanok.bulava.platform

import kotlinx.cinterop.ExperimentalForeignApi
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.alloc
import kotlinx.cinterop.convert
import kotlinx.cinterop.memScoped
import kotlinx.cinterop.ptr
import kotlinx.cinterop.reinterpret
import kotlinx.cinterop.sizeOf
import kotlinx.cinterop.usePinned
import kotlinx.cinterop.value
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.IO
import kotlinx.coroutines.withContext
import platform.posix.AF_INET
import platform.posix.EINTR
import platform.posix.POLLIN
import platform.posix.SHUT_RDWR
import platform.posix.SOCK_STREAM
import platform.posix.SOL_SOCKET
import platform.posix.SO_NOSIGPIPE
import platform.posix.SO_REUSEADDR
import platform.posix.accept
import platform.posix.bind
import platform.posix.close
import platform.posix.errno
import platform.posix.getsockname
import platform.posix.listen
import platform.posix.poll
import platform.posix.pollfd
import platform.posix.recv
import platform.posix.send
import platform.posix.setsockopt
import platform.posix.shutdown
import platform.posix.sockaddr_in
import platform.posix.socket
import platform.posix.socklen_tVar
import kotlin.concurrent.Volatile

private val waiting = Dispatchers.IO.limitedParallelism(48)

/** Listens on the loopback address alone: nothing outside this phone can reach it. */
@OptIn(ExperimentalForeignApi::class)
class SocketDoor private constructor(private val fd: Int, override val port: Int) : LocalDoor {
    @Volatile private var closed = false

    override suspend fun accept(): LocalConnection? = withContext(waiting) {
        var taken: LocalConnection? = null
        // Asked in turns: closing a socket does not wake a thread that waits on it.
        while (!closed) {
            val ready = memScoped {
                val p = alloc<pollfd>()
                p.fd = fd
                p.events = POLLIN.convert()
                poll(p.ptr, 1u, 500)
            }
            if (ready == 0 || (ready < 0 && errno == EINTR)) continue
            val client = if (ready > 0) accept(fd, null, null) else -1
            if (client >= 0) taken = Connection(client)
            break
        }
        // Only here, so that the number is never closed under a thread that still uses it.
        if (taken == null) close(fd)
        taken
    }

    override fun close() { closed = true }

    private class Connection(private val fd: Int) : LocalConnection {
        init { option(fd, SO_NOSIGPIPE) }

        override suspend fun read(): ByteArray? = withContext(waiting) {
            val buffer = ByteArray(8 * 1024)
            val n = buffer.usePinned { recv(fd, it.addressOf(0), buffer.size.convert(), 0) }.toInt()
            if (n > 0) buffer.copyOf(n) else null
        }

        override suspend fun write(bytes: ByteArray): Boolean = withContext(waiting) {
            var sent = 0
            while (sent < bytes.size) {
                val n = bytes.usePinned { send(fd, it.addressOf(sent), (bytes.size - sent).convert(), 0) }.toInt()
                if (n <= 0) return@withContext false
                sent += n
            }
            true
        }

        override fun close() {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    companion object {
        private fun option(fd: Int, name: Int) = memScoped {
            val on = alloc<kotlinx.cinterop.IntVar>()
            on.value = 1
            setsockopt(fd, SOL_SOCKET, name, on.ptr, sizeOf<kotlinx.cinterop.IntVar>().convert())
        }

        suspend fun open(port: Int): SocketDoor? = withContext(Dispatchers.IO) {
            val fd = socket(AF_INET, SOCK_STREAM, 0)
            if (fd < 0) return@withContext null
            option(fd, SO_REUSEADDR)
            val got = memScoped {
                val address = alloc<sockaddr_in>()
                address.sin_len = sizeOf<sockaddr_in>().convert()
                address.sin_family = AF_INET.convert()
                address.sin_port = swap(port).convert()
                address.sin_addr.s_addr = 0x0100007Fu // 127.0.0.1, in network order
                val length = alloc<socklen_tVar>()
                length.value = sizeOf<sockaddr_in>().convert()
                if (bind(fd, address.ptr.reinterpret(), length.value) != 0 || listen(fd, 32) != 0 ||
                    getsockname(fd, address.ptr.reinterpret(), length.ptr) != 0) 0 else swap(address.sin_port.toInt())
            }
            if (got == 0) { close(fd); null } else SocketDoor(fd, got)
        }

        private fun swap(port: Int) = ((port and 0xFF) shl 8) or ((port shr 8) and 0xFF)
    }
}
