// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

internal const val MAX_SYSEX7_PAYLOAD = 512

internal object SysEx7Encoder {
    /** Encodes a complete frame as a single contiguous write. */
    fun encode(payload: ByteArray, group: Int, ump: Boolean): ByteArray? {
        if (payload.size > MAX_SYSEX7_PAYLOAD || payload.any { it < 0 }) return null
        if (group !in 0..15 || (!ump && group != 0)) return null

        if (!ump) {
            return ByteArray(payload.size + 2).also {
                it[0] = 0xf0.toByte()
                payload.copyInto(it, destinationOffset = 1)
                it[it.lastIndex] = 0xf7.toByte()
            }
        }

        val packetCount = maxOf(1, (payload.size + 5) / 6)
        val packets = ByteArray(packetCount * 8)
        for (index in 0 until packetCount) {
            val offset = index * 6
            val count = minOf(6, payload.size - offset)
            val status = when {
                packetCount == 1 -> 0
                index == 0 -> 1
                index == packetCount - 1 -> 3
                else -> 2
            }
            val packetOffset = index * 8
            packets[packetOffset] = (0x30 or group).toByte()
            packets[packetOffset + 1] = ((status shl 4) or count).toByte()
            payload.copyInto(packets, packetOffset + 2, offset, offset + count)
        }
        return packets
    }
}
