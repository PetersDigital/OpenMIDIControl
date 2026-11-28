// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HuiHeartbeatTest {
    @Test
    fun repliesToTheCapturedByteStreamAndUmpForms() {
        assertArrayEquals(bytes(0x90, 0, 0x7f), HuiHeartbeat.replyFor(0x20900000, 0, ump = false))
        assertArrayEquals(bytes(0x20, 0x90, 0, 0x7f), HuiHeartbeat.replyFor(0x20900000, 0, ump = true))
        assertArrayEquals(bytes(0x90, 0, 0x7f), HuiHeartbeat.replyFor(0x20800040, 0, ump = false))
        assertArrayEquals(bytes(0x20, 0x90, 0, 0x7f), HuiHeartbeat.replyFor(0x20800040, 0, ump = true))
        assertArrayEquals(
            bytes(0x40, 0x90, 0, 0, 0xff, 0xff, 0, 0),
            HuiHeartbeat.replyFor(0x40800000, 0x80000000.toInt(), ump = true)
        )
    }

    @Test
    fun ignoresOrdinaryReleasesEchoesAndOtherGroups() {
        assertNull(HuiHeartbeat.replyFor(0x20800000, 0, ump = true))
        assertNull(HuiHeartbeat.replyFor(0x20800041, 0, ump = false))
        assertNull(HuiHeartbeat.replyFor(0x20800140, 0, ump = false))
        assertNull(HuiHeartbeat.replyFor(0x20810040, 0, ump = false))
        assertNull(HuiHeartbeat.replyFor(0x21800040, 0, ump = true))
        assertNull(HuiHeartbeat.replyFor(0x2090007f, 0, ump = false))
        assertNull(HuiHeartbeat.replyFor(0x20900100, 0, ump = false))
        assertNull(HuiHeartbeat.replyFor(0x20910000, 0, ump = false))
        assertNull(HuiHeartbeat.replyFor(0x21900000, 0, ump = true))
        assertNull(HuiHeartbeat.replyFor(0x40800000, 0, ump = true))
        assertNull(HuiHeartbeat.replyFor(0x40800000, 0x80000001.toInt(), ump = true))
        assertNull(HuiHeartbeat.replyFor(0x40800000, 0x80000000.toInt(), ump = false))
    }

    @Test
    fun repliesExpireAtTheMonotonicBudget() {
        val arrivalNs = 100_000_000L
        assertTrue(HuiHeartbeat.canReply(arrivalNs, arrivalNs + 49_999_999L))
        assertFalse(HuiHeartbeat.canReply(arrivalNs, arrivalNs + 50_000_000L))
        assertFalse(HuiHeartbeat.canReply(arrivalNs, arrivalNs - 1))
    }

    private fun bytes(vararg data: Int) = ByteArray(data.size) { data[it].toByte() }
}
