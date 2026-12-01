// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

internal object HuiHeader {
    fun encodeTap(zone: Int, port: Int, ump: Boolean): ByteArray? {
        if (zone !in 0x0d..0x0e || port !in 0..7) return null
        val size = if (ump) 4 else 3
        val bytes = ByteArray(size * 4)
        putCc(bytes, 0, ump, 0x0f, zone)
        putCc(bytes, size, ump, 0x2f, port or 0x40)
        putCc(bytes, size * 2, ump, 0x0f, zone)
        putCc(bytes, size * 3, ump, 0x2f, port)
        return bytes
    }

    fun encodeFaderTouch(strip: Int, touched: Boolean, ump: Boolean): ByteArray? {
        if (strip !in 0..7) return null
        val size = if (ump) 4 else 3
        val bytes = ByteArray(size * 2)
        putCc(bytes, 0, ump, 0x0f, strip)
        putCc(bytes, size, ump, 0x2f, if (touched) 0x40 else 0x00)
        return bytes
    }

    fun encodeFaderMove(strip: Int, value: Int, ump: Boolean): ByteArray? {
        if (strip !in 0..7 || value !in 0..16383) return null
        val size = if (ump) 4 else 3
        val bytes = ByteArray(size * 2)
        putCc(bytes, 0, ump, strip, value ushr 7)
        putCc(bytes, size, ump, 0x20 + strip, value and 0x7f)
        return bytes
    }

    private fun putCc(bytes: ByteArray, offset: Int, ump: Boolean, number: Int, value: Int) {
        if (ump) {
            MidiChannelVoiceEncoding.writeWord(0x20b00000 or (number shl 8) or value, bytes, offset)
        } else {
            bytes[offset] = 0xb0.toByte()
            bytes[offset + 1] = number.toByte()
            bytes[offset + 2] = value.toByte()
        }
    }
}
