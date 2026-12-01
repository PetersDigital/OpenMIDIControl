// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SysEx7EncoderTest {
    @Test
    fun writesLegacyDelimitersAndUsesCompleteUmpForShortPayload() {
        val inquiry = bytes(0x7e, 0x7f, 0x06, 0x01)
        assertArrayEquals(bytes(0xf0, 0x7e, 0x7f, 0x06, 0x01, 0xf7), SysEx7Encoder.encode(inquiry, 0, false))
        assertArrayEquals(bytes(0x34, 0x04, 0x7e, 0x7f, 0x06, 0x01, 0, 0), SysEx7Encoder.encode(inquiry, 4, true))
        assertArrayEquals(bytes(0x30, 0, 0, 0, 0, 0, 0, 0), SysEx7Encoder.encode(byteArrayOf(), 0, true))
    }

    @Test
    fun emitsOrderedStartContinueAndEndWithExactCounts() {
        for (length in listOf(12, 13)) {
            val payload = ByteArray(length) { it.toByte() }
            val end = if (length == 12) bytes(0x36, 0x36, 6, 7, 8, 9, 10, 11)
                else bytes(0x36, 0x26, 6, 7, 8, 9, 10, 11, 0x36, 0x31, 12, 0, 0, 0, 0, 0)
            val expected = bytes(0x36, 0x16, 0, 1, 2, 3, 4, 5) + end
            assertArrayEquals(expected, SysEx7Encoder.encode(payload, 6, true))
        }
    }

    @Test
    fun maximumPayloadRoundTripsOnBothTransports() {
        val payload = ByteArray(512) { (it and 0x7f).toByte() }
        val frames = mutableListOf<ByteArray>()
        val groups = mutableListOf<Int>()
        val receiver = SysEx7Receiver { group, frame, _ ->
            frames.add(frame)
            groups.add(group)
        }
        val legacy = checkNotNull(SysEx7Encoder.encode(payload, 0, false))
        val ump = checkNotNull(SysEx7Encoder.encode(payload, 15, true))
        Midi1StreamDecoder(receiver).read(legacy, 0, legacy.size, 1) { _, _, _ -> error("Unexpected voice") }
        UmpStreamDecoder(receiver).read(ump, 0, ump.size, 2) { _, _, _ -> error("Unexpected voice") }

        assertEquals(514, legacy.size)
        assertEquals(688, ump.size)
        assertEquals(listOf(0, 15), groups)
        assertArrayEquals(payload, frames[0])
        assertArrayEquals(payload, frames[1])
    }

    @Test
    fun rejectsHighDataBitsOversizeAndInvalidGroups() {
        assertNull(SysEx7Encoder.encode(bytes(0x80), 0, false))
        assertNull(SysEx7Encoder.encode(ByteArray(513), 0, true))
        assertNull(SysEx7Encoder.encode(bytes(0x01), 1, false))
        assertNull(SysEx7Encoder.encode(bytes(0x01), 16, true))
    }

    private fun bytes(vararg values: Int) = ByteArray(values.size) { values[it].toByte() }
}
