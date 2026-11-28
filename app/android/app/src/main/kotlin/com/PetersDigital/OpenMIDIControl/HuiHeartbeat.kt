// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

internal object HuiHeartbeat {
    private const val REPLY_DEADLINE_NS = 50_000_000L
    private val byteReply = byteArrayOf(0x90.toByte(), 0, 0x7f)
    private val midi1UmpReply = byteArrayOf(0x20, 0x90.toByte(), 0, 0x7f)
    private val midi2UmpReply = byteArrayOf(0x40, 0x90.toByte(), 0, 0, 0xff.toByte(), 0xff.toByte(), 0, 0)

    // The selected HUI route uses group 0. Match before Note On/zero normalization.
    fun replyFor(word0: Int, word1: Int, ump: Boolean): ByteArray? =
        when {
            // MIDI 2.0 release velocity 0x8000 downscales to MIDI 1.0 velocity 0x40.
            (word0 == 0x20900000 || word0 == 0x20800040) && word1 == 0 ->
                if (ump) midi1UmpReply else byteReply
            ump && word0 == 0x40800000 && word1 == 0x80000000.toInt() -> midi2UmpReply
            else -> null
        }

    fun canReply(arrivalNs: Long, nowNs: Long): Boolean =
        nowNs - arrivalNs in 0 until REPLY_DEADLINE_NS
}
