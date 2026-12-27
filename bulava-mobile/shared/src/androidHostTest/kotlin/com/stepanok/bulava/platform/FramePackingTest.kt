package com.stepanok.bulava.platform

import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class FramePackingTest {
    private val text = "Те саме слово, the same words again. ".repeat(200)

    @Test
    fun whatIsPackedComesBack() {
        val packed = FramePacking.pack(text)
        assertTrue(packed.size < text.length / 10)
        assertEquals(text, FramePacking.unpack(packed))
    }

    /** Written by the Mac's own packing (`NSData.compressed(using: .zlib)`). */
    @Test
    fun whatTheMacPackedIsRead() {
        val fromTheMac = Base64.getDecoder().decode("cyrNSSxLVHAapUapoUYBAA==")
        assertEquals("Bulava ".repeat(100), FramePacking.unpack(fromTheMac))
    }

    @Test
    fun rubbishAndBombsAreRefused() {
        assertNull(FramePacking.unpack("no such stream".encodeToByteArray()))
        assertNull(FramePacking.unpack(FramePacking.pack(" ".repeat(20_000_000))))
        val packed = FramePacking.pack(text)
        assertNull(FramePacking.unpack(packed.copyOf(packed.size / 2)))
    }
}
