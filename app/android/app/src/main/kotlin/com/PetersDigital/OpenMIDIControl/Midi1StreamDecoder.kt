// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

/** Frames one MIDI 1.0 byte stream for the lifetime of an open input. */
internal class Midi1StreamDecoder(
    private val onSysEx7: SysEx7Receiver? = null,
    private val monotonicNowNs: () -> Long = System::nanoTime,
) {
    private val sysEx = onSysEx7?.let { SysEx7Assembler() }
    private var status = 0
    private var data1 = -1

    fun read(
        bytes: ByteArray,
        offset: Int,
        count: Int,
        timestampNs: Long,
        onChannelVoice: (word0: Int, word1: Int, timestampNs: Long) -> Unit,
    ) {
        if (offset < 0 || count < 0 || offset > bytes.size - count) {
            sysEx?.interrupt()
            status = 0
            data1 = -1
            return
        }

        val arrivalNs = if (sysEx != null) monotonicNowNs() else 0L
        sysEx?.expire(arrivalNs)
        for (index in offset until offset + count) {
            val value = bytes[index].toInt() and 0xff
            // The current voice route ignores real-time messages. They leave all framing intact.
            if (value >= 0xf8) continue
            if (value >= 0x80) {
                when {
                    value == 0xf7 && status == 0xf0 && sysEx != null && onSysEx7 != null ->
                        sysEx.finish(0, onSysEx7)
                    value == 0xf0 -> sysEx?.begin(timestampNs, arrivalNs)
                    else -> sysEx?.interrupt()
                }
                status = if (value == 0xf0 || value < 0xf0) value else 0
                data1 = -1
                continue
            }
            when (status ushr 4) {
                0xf -> sysEx?.append(value, arrivalNs)
                0x8, 0x9, 0xa, 0xb, 0xe -> {
                    if (data1 < 0) {
                        data1 = value
                    } else {
                        onChannelVoice(0x20000000 or (status shl 16) or (data1 shl 8) or value, 0, timestampNs)
                        data1 = -1
                    }
                }
                0xc, 0xd -> onChannelVoice(0x20000000 or (status shl 16) or (value shl 8), 0, timestampNs)
            }
        }
    }
}
