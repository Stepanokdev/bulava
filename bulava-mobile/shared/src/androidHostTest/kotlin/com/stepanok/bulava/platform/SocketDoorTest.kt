package com.stepanok.bulava.platform

import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class SocketDoorTest {
    @Test
    fun itCarriesBytesBothWaysAndKeepsItsPort() = runBlocking {
        val door = assertNotNull(SocketDoor.open(0))
        val taken = async { door.accept() }
        val browser = Socket("127.0.0.1", door.port)
        browser.getOutputStream().write("GET".encodeToByteArray())
        val connection = assertNotNull(taken.await())
        assertEquals("GET", connection.read()?.decodeToString())
        assertTrue(connection.write("page".encodeToByteArray()))
        connection.close()
        assertEquals("page", browser.getInputStream().readBytes().decodeToString())
        val next = async { door.accept() }
        door.close()
        assertNull(next.await(), "shut, and whoever waited is told")
        assertEquals(door.port, assertNotNull(SocketDoor.open(door.port)).also { it.close() }.port)
    }

    @Test
    fun nothingOutsideThisPhoneReachesIt() = runBlocking {
        val door = assertNotNull(SocketDoor.open(0))
        val outside = NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }.filter { it is java.net.Inet4Address }
        for (address in outside) {
            assertTrue(runCatching { Socket().use { it.connect(InetSocketAddress(address, door.port), 500) } }.isFailure, "$address")
        }
        door.close()
    }
}
