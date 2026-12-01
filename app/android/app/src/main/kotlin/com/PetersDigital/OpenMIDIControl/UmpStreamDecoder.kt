// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

internal fun interface UmpStreamReceiver {
    fun receive(word0: Int, word1: Int, word2: Int, word3: Int, timestampNs: Long)
}

/**
 * Frames network-byte-order UMP from a single, ordered port stream.
 * Create a new decoder when opening a port so partial packets cannot survive reconnect.
 */
internal class UmpStreamDecoder(
    private val onSysEx7: SysEx7Receiver? = null,
    private val onStream: UmpStreamReceiver? = null,
    private val monotonicNowNs: () -> Long = System::nanoTime,
) {
    private var word = 0
    private var byteCount = 0
    private var packetWords = 0
    private var wordsRead = 0
    private var firstWord = 0
    private var secondWord = 0
    private var thirdWord = 0
    private var packetTimestamp = 0L
    private val sysExGroups = onSysEx7?.let { arrayOfNulls<SysEx7Assembler>(16) }

    fun read(
        bytes: ByteArray,
        offset: Int,
        count: Int,
        timestamp: Long,
        onChannelVoice: (word0: Int, word1: Int, timestamp: Long) -> Unit
    ) {
        if (offset < 0 || count < 0 || offset > bytes.size - count) {
            sysExGroups?.forEach { it?.interrupt() }
            wordsRead = 0
            byteCount = 0
            word = 0
            return
        }

        for (index in offset until offset + count) {
            if (wordsRead == 0 && byteCount == 0) {
                packetTimestamp = timestamp
            }
            word = (word shl 8) or (bytes[index].toInt() and 0xFF)
            byteCount++
            if (byteCount < 4) continue

            val completedWord = word
            when (wordsRead) {
                0 -> {
                    firstWord = word
                    secondWord = 0
                    packetWords = WORD_COUNTS[word ushr 28]
                }
                1 -> secondWord = word
                2 -> thirdWord = word
            }
            wordsRead++
            word = 0
            byteCount = 0
            if (wordsRead == packetWords) {
                wordsRead = 0
                val type = firstWord ushr 28
                val group = (firstWord ushr 24) and 0xf
                if (sysExGroups != null && onSysEx7 != null) {
                    when (type) {
                        0x3 -> {
                            val assembly = sysExGroups[group] ?: SysEx7Assembler().also { sysExGroups[group] = it }
                            assembly.readUmp(group, firstWord, secondWord, packetTimestamp, monotonicNowNs(), onSysEx7)
                        }
                        0x1 -> if (((firstWord ushr 16) and 0xff) < 0xf8) sysExGroups[group]?.interrupt()
                        0x2, 0x4, 0x5, 0xd -> sysExGroups[group]?.interrupt()
                    }
                }
                if (type == 0x2 || type == 0x4) {
                    onChannelVoice(firstWord, secondWord, packetTimestamp)
                }
                if (type == 0xf) {
                    onStream?.receive(firstWord, secondWord, thirdWord, completedWord, packetTimestamp)
                }
            }
        }
    }

    private companion object {
        // M2-104, Table 4. Reserved types also have a defined packet length.
        val WORD_COUNTS = intArrayOf(1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4)
    }
}
