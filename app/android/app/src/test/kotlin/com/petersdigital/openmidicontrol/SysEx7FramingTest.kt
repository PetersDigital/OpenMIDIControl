// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SysEx7FramingTest {
    private data class Frame(val group: Int, val payload: ByteArray, val timestampNs: Long)

    private val frames = mutableListOf<Frame>()
    private val receiver = SysEx7Receiver { group, payload, timestamp ->
        frames.add(Frame(group, payload, timestamp))
    }
    private val voice = mutableListOf<Int>()
    private val receiveVoice: (Int, Int, Long) -> Unit = { first, _, _ -> voice.add(first) }
    private var now = 0L

    @Test
    fun byteStreamCarriesFragmentsAndRunningStatusPastRealtime() {
        val stream = Midi1StreamDecoder(receiver) { now }
        stream.feed("00 f0 7e 7f f8", timestamp = 10, offset = 1)
        stream.feed("06 01 f7 90 00", timestamp = 20)
        stream.feed("f8 00 01 7f", timestamp = 30)

        assertArrayEquals(hex("7e 7f 06 01"), frames.single().payload)
        assertEquals(10L, frames.single().timestampNs)
        assertEquals(listOf(0x20900000, 0x2090017f), voice)
    }

    @Test
    fun byteStreamReplaysCubaseFamilyMessagesAndDisplayAcrossCallbacks() {
        val stream = Midi1StreamDecoder(receiver)
        // Galaxy byte-stream capture, Cubase 16 MCU, second LCD row.
        stream.feed("f0 00 00 66 14 1a 00 f7 f0 00 00 66 15 1a 00 f7 e0 40 64")
        stream.feed("f0 00 00 66 14 12 38 41 75 64 69 30 31 20 41 75 64 69")
        stream.feed("30 32 20 41 75 64")
        stream.feed("69 30 33 20 41 75 64 69 30 34 20 41")
        stream.feed("75 64 69 30 35 20 41 75 64 69 30 36")
        stream.feed("20 41 75 64 69 30 37 20 41 75 64 69")
        stream.feed("30 38 20 f7")

        assertEquals(3, frames.size)
        assertArrayEquals(hex("00 00 66 14 1a 00"), frames[0].payload)
        assertArrayEquals(hex("00 00 66 15 1a 00"), frames[1].payload)
        val display = "Audi01 Audi02 Audi03 Audi04 Audi05 Audi06 Audi07 Audi08 "
        assertArrayEquals(hex("00 00 66 14 12 38") + display.toByteArray(), frames[2].payload)
        assertEquals(listOf(0x20e04064), voice)
    }

    @Test
    fun byteStreamRecoversFromStatusInterruptTimeoutAndInvalidSlice() {
        val stream = Midi1StreamDecoder(receiver) { now }
        stream.feed("f0 01 02 b0 0c 41 f7")
        stream.feed("f0 03", timestamp = 50)
        now = 500_000_000
        stream.feed("04 f7", timestamp = 50)
        stream.feed("f0 05")
        stream.read(byteArrayOf(1), Int.MAX_VALUE, 1, 0, receiveVoice)
        stream.feed("06 f7 f0 07 f7")

        assertEquals(listOf(0x20b00c41), voice)
        assertArrayEquals(hex("07"), frames.single().payload)
    }

    @Test
    fun exactPayloadLimitWorksAndOversizedFrameIsDiscardedOnBothTransports() {
        val byteStream = Midi1StreamDecoder(receiver)
        val umpStream = UmpStreamDecoder(receiver)
        for (size in listOf(512, 513)) {
            val bytes = hex("f0") + ByteArray(size) { 0x22 } + hex("f7")
            byteStream.read(bytes, 0, bytes.size, 0, receiveVoice)
            // Start contributes six bytes, then 84 Continues and a two- or three-byte End.
            umpStream.feed("30162222 22222222")
            repeat(84) { umpStream.feed("30262222 22222222") }
            umpStream.feed(if (size == 512) "30322222 00000000" else "30332222 22000000")
        }
        byteStream.feed("f0 33 f7")
        umpStream.feed("30013300 00000000")

        assertEquals(listOf(512, 512, 1, 1), frames.map { it.payload.size })
        assertArrayEquals(ByteArray(512) { 0x22 }, frames[0].payload)
        assertArrayEquals(frames[0].payload, frames[1].payload)
        assertArrayEquals(hex("33"), frames.last().payload)
    }

    @Test
    fun umpReplaysCubaseDisplayPacketsWithASplitWord() {
        val stream = UmpStreamDecoder(receiver)
        // Cubase 16 Windows MIDI Services capture, first LCD row.
        stream.feed("30 16 00 00 66", timestamp = 42)
        stream.feed("14 12 00 30265061 6e202020 30262020 20202020 30262020 20204c65")
        stream.feed("30266674 2d526967 30266874 20202020 30262020 20202020")
        stream.feed("30262020 20202020 30262020 20506167 3026653a 30312f30 30323220 00000000")

        val display = "Pan             Left-Right                   Page:01/02 "
        assertArrayEquals(hex("00 00 66 14 12 00") + display.toByteArray(), frames.single().payload)
        assertEquals(42L, frames.single().timestampNs)
    }

    @Test
    fun umpAllowsShortFragmentsAndIndependentGroupsAroundVoiceAndRealtime() {
        val stream = UmpStreamDecoder(receiver)
        stream.feed("31110100 00000000 32160203 04050607")
        stream.feed("11f80000 20903c7f 31210400 00000000 32310800 00000000")
        stream.feed("31310900 00000000")

        assertEquals(listOf(2, 1), frames.map { it.group })
        assertArrayEquals(hex("02 03 04 05 06 07 08"), frames[0].payload)
        assertArrayEquals(hex("01 04 09"), frames[1].payload)
        assertEquals(listOf(0x20903c7f), voice)
    }

    @Test
    fun umpRejectsInvalidGroupsLocallyAndContinuesAfterInterruptAndTimeout() {
        val stream = UmpStreamDecoder(receiver) { now }
        stream.feed("30311100 00000000 31110100 00000000 30110200 00000000")
        stream.feed("30270000 00000000 30310300 00000000 31310400 00000000")
        stream.feed("30110500 00000000 20b00c41 30310600 00000000")
        stream.feed("30110700 00000000 30110800 00000000 30310900 00000000")
        stream.feed("30110a00 00000000")
        now = 500_000_000
        stream.feed("30310b00 00000000 30018000 00000000 30010c00 7f7f7f7f")

        assertEquals(3, frames.size)
        assertArrayEquals(hex("01 04"), frames[0].payload)
        assertArrayEquals(hex("08 09"), frames[1].payload)
        assertArrayEquals(hex("0c"), frames[2].payload)
        assertEquals(listOf(0x20b00c41), voice)
    }

    @Test
    fun aNewDecoderNeverCompletesFragmentsFromTheClosedPort() {
        Midi1StreamDecoder(receiver).feed("f0 01")
        Midi1StreamDecoder(receiver).feed("02 f7")
        UmpStreamDecoder(receiver).feed("30110300 00000000")
        UmpStreamDecoder(receiver).feed("30310400 00000000")
        assertTrue(frames.isEmpty())
    }

    @Test
    fun invalidSliceDropsBothPartialUmpPacketAndOpenAssembly() {
        val stream = UmpStreamDecoder(receiver)
        stream.feed("30110100 00000000 30 21")
        stream.read(byteArrayOf(1), 0, Int.MAX_VALUE, 0, receiveVoice)
        stream.feed("30310200 00000000 30010300 00000000 40800000 80000000")

        assertArrayEquals(hex("03"), frames.single().payload)
        assertEquals(listOf(0x40800000), voice)
    }

    private fun Midi1StreamDecoder.feed(bytes: String, timestamp: Long = 0L, offset: Int = 0) {
        val data = hex(bytes)
        read(data, offset, data.size - offset, timestamp, receiveVoice)
    }

    private fun UmpStreamDecoder.feed(bytes: String, timestamp: Long = 0L) {
        val data = hex(bytes)
        read(data, 0, data.size, timestamp, receiveVoice)
    }

    private fun hex(bytes: String): ByteArray =
        bytes.replace(" ", "").chunked(2).map { it.toInt(16).toByte() }.toByteArray()
}
