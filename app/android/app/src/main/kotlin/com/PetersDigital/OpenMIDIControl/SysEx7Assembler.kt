// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

internal fun interface SysEx7Receiver {
    fun receive(group: Int, payload: ByteArray, timestampNs: Long)
}

/** One bounded assembly for a MIDI byte stream or a UMP group. */
internal class SysEx7Assembler {
    private val payload = ByteArray(MAX_SYSEX7_PAYLOAD)
    private var size = 0
    private var open = false
    private var startedAtNs = 0L
    private var lastFragmentNs = 0L

    var droppedFrames = 0L
        private set

    fun begin(timestampNs: Long, nowNs: Long) {
        interrupt()
        open = true
        startedAtNs = timestampNs
        lastFragmentNs = nowNs
    }

    fun expire(nowNs: Long) {
        if (open && nowNs - lastFragmentNs >= 500_000_000L) interrupt()
    }

    fun interrupt() {
        if (open) reject()
    }

    fun reject() {
        size = 0
        open = false
        droppedFrames++
    }

    fun append(value: Int, nowNs: Long): Boolean {
        if (!open) return false
        if (size == payload.size || value !in 0..0x7f) {
            reject()
            return false
        }
        payload[size++] = value.toByte()
        lastFragmentNs = nowNs
        return true
    }

    fun readUmp(
        group: Int,
        first: Int,
        second: Int,
        timestampNs: Long,
        nowNs: Long,
        receiver: SysEx7Receiver,
    ) {
        expire(nowNs)
        val status = (first ushr 20) and 0xf
        val count = (first ushr 16) and 0xf
        if (status > 3 || count > 6) {
            reject()
            return
        }
        if (status <= 1) {
            begin(timestampNs, nowNs)
        } else if (!open) {
            reject()
            return
        }
        lastFragmentNs = nowNs
        for (index in 0 until count) {
            val value = if (index < 2) first ushr (8 * (1 - index)) else second ushr (8 * (5 - index))
            if (!append(value and 0xff, nowNs)) return
        }
        if (status == 0 || status == 3) finish(group, receiver)
    }

    fun finish(group: Int, receiver: SysEx7Receiver) {
        if (!open) return
        val bytes = payload.copyOf(size)
        size = 0
        open = false
        receiver.receive(group, bytes, startedAtNs)
    }
}
