// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

private class TestIncomingEventsSink : MidiParser.IncomingEventsSink {
    val events = mutableListOf<Long>()

    override fun trySend(packedEvent: Long): Boolean {
        events.add(packedEvent)
        return true
    }
}

class MidiParserTest {

    @Test
    fun testUmpCarriesSplitMt4AndPreservesRawWords() {
        val decoder = UmpStreamDecoder()
        val events = mutableListOf<Triple<Int, Int, Long>>()
        val receive: (Int, Int, Long) -> Unit = { first, second, timestamp ->
            events.add(Triple(first, second, timestamp))
        }
        val first = byteArrayOf(0, 0x43, 0xE8.toByte(), 0, 0, 0x80.toByte())
        decoder.read(first, 1, 5, 100L, receive)
        assertTrue(events.isEmpty())

        val rest = byteArrayOf(0, 0, 1, 0x43, 0xE8.toByte(), 0, 0, 0, 0, 0, 0)
        decoder.read(rest, 0, rest.size, 200L, receive)
        assertEquals(
            listOf(Triple(0x43E80000, 0x80000001.toInt(), 100L), Triple(0x43E80000, 0, 200L)),
            events
        )
    }

    @Test
    fun testUmpStreamDeliversFourWordsAndKeepsFollowingVoiceAligned() {
        val streamPackets = mutableListOf<List<Long>>()
        val decoder = UmpStreamDecoder(onStream = UmpStreamReceiver { first, second, third, fourth, time ->
            streamPackets.add(listOf(
                first.toLong() and 0xffffffffL, second.toLong() and 0xffffffffL,
                third.toLong() and 0xffffffffL, fourth.toLong() and 0xffffffffL, time,
            ))
        })
        val voices = mutableListOf<Int>()
        val receive: (Int, Int, Long) -> Unit = { first, _, _ -> voices.add(first) }
        val bytes = java.nio.ByteBuffer.allocate(20)
            .putInt(0xf0034142.toInt()).putInt(0x43444546).putInt(0x4748494a)
            .putInt(0x4b4c4d4e).putInt(0x20b04a40).array()

        decoder.read(bytes, 0, 11, 100L, receive)
        assertTrue(streamPackets.isEmpty())
        decoder.read(bytes, 11, bytes.size - 11, 200L, receive)
        assertEquals(
            listOf(0xf0034142L, 0x43444546L, 0x4748494aL, 0x4b4c4d4eL, 100L),
            streamPackets.single(),
        )
        assertEquals(listOf(0x20b04a40), voices)
    }

    @Test
    fun testUmpSkipsWholeUnsupportedPacketsUsingTheirDefinedSizes() {
        val decoder = UmpStreamDecoder()
        val continuation = byteArrayOf(0x20, 0xB0.toByte(), 0x4A, 0x40)
        val payload = byteArrayOf(0xA0.toByte(), 0, 0, 0) + continuation +
            byteArrayOf(0xC0.toByte(), 0, 0, 0) + continuation + continuation +
            byteArrayOf(0xF0.toByte(), 0, 0, 0) + continuation + continuation + continuation +
            continuation
        val words = mutableListOf<Int>()
        decoder.read(payload, Int.MAX_VALUE, 3, 0L) { _, _, _ -> error("Invalid bounds") }
        decoder.read(payload, 0, payload.size, 200L) { first, _, _ -> words.add(first) }
        assertEquals(listOf(0x20B04A40), words)
    }

    @Test
    fun testUmpHeuristicValidation() = runBlocking {
        val sink = TestIncomingEventsSink()
        // 8 bytes: Legacy CC (3 bytes) + Clock (1 byte) + Padding (4 bytes)
        // [0xB0, 0x0A, 0x7F, 0xF8, 0x00, 0x00, 0x00, 0x00]
        val payload = byteArrayOf(0xB0.toByte(), 0x0A.toByte(), 0x7F.toByte(), 0xF8.toByte(), 0x00, 0x00, 0x00, 0x00)

        // Process it. The heuristic inside processMidiPayload checks MT=1 or MT=2.
        // The first byte 0xB0 means MT=0xB. This should not be parsed as UMP.
        // It should fallback to legacy byte stream parsing.
        // Input: 12345ms in nanos
        MidiParser.processMidiPayload(payload, 0, 8, 12345_000_000L, false, sink, 0L, LongArray(128), false)

        val packed = sink.events.single()

        // Unpack: upper 32 bits = UMP, lower 32 bits = timestamp
        val parsedUmp = (packed shr 32) and 0xFFFFFFFFL
        val parsedTimestamp = packed and 0xFFFFFFFFL

        // As a legacy CC message, it should inject Group 0, reconstruct the 32-bit UMP equivalent:
        // MT=2, Group=0, Status=0xB0, Data1=0x0A, Data2=0x7F
        val expectedUmp = (0x2L shl 28) or (0x0L shl 24) or (0xB0L shl 16) or (0x0AL shl 8) or 0x7FL
        assertEquals(expectedUmp, parsedUmp)
        assertEquals(12345L, parsedTimestamp)
    }

    @Test
    fun testLegacyByteStreamParsingAndFallback() = runBlocking {
        val sink = TestIncomingEventsSink()
        // 3 bytes: Standard CC
        val payload = byteArrayOf(0xB0.toByte(), 0x0A.toByte(), 0x7F.toByte())

        MidiParser.processMidiPayload(payload, 0, 3, 1111_000_000L, false, sink, 0L, LongArray(128), false)

        val packed = sink.events.single()
        val parsedUmp = (packed shr 32) and 0xFFFFFFFFL
        val parsedTimestamp = packed and 0xFFFFFFFFL
        val expectedUmp = (0x2L shl 28) or (0x0L shl 24) or (0xB0L shl 16) or (0x0AL shl 8) or 0x7FL
        assertEquals(expectedUmp, parsedUmp)
        assertEquals(1111L, parsedTimestamp)
    }

    @Test
    fun testUmp32BitReconstructionAndGroupPreservation() = runBlocking {
        val sink = TestIncomingEventsSink()
        // 4 bytes: Valid UMP MT=2, Group=3, Status=0xB1, CC=10, Val=127
        val payload = byteArrayOf(0x23.toByte(), 0xB1.toByte(), 0x0A.toByte(), 0x7F.toByte())

        MidiParser.processMidiPayload(payload, 0, 4, 2222_000_000L, false, sink, 0L, LongArray(128), false)

        val packed = sink.events.single()
        val parsedUmp = (packed shr 32) and 0xFFFFFFFFL
        val parsedTimestamp = packed and 0xFFFFFFFFL
        val expectedUmp = (0x2L shl 28) or (0x3L shl 24) or (0xB1L shl 16) or (0x0AL shl 8) or 0x7FL
        assertEquals(expectedUmp, parsedUmp)
        assertEquals(2222L, parsedTimestamp)
    }

    @Test
    fun testMultiWordUmpSkipsUnsupportedPacketsWithoutDesync() = runBlocking {
        val sink = TestIncomingEventsSink()
        // First packet: MT=4 (2-word message) with payload ignored
        // Second packet: MT=2 CC message should still be parsed correctly after skip.
        val payload = byteArrayOf(
            0x40.toByte(), 0x00.toByte(), 0x00.toByte(), 0x00.toByte(),
            0x00.toByte(), 0x00.toByte(), 0x00.toByte(), 0x00.toByte(),
            0x20.toByte(), 0xB0.toByte(), 0x0A.toByte(), 0x7F.toByte()
        )

        MidiParser.processMidiPayload(payload, 0, payload.size, 3333_000_000L, false, sink, 0L, LongArray(128), false)

        val packed = sink.events.single()
        val parsedUmp = (packed shr 32) and 0xFFFFFFFFL
        val parsedTimestamp = packed and 0xFFFFFFFFL
        val expectedUmp = (0x2L shl 28) or (0x0L shl 24) or (0xB0L shl 16) or (0x0AL shl 8) or 0x7FL
        assertEquals(expectedUmp, parsedUmp)
        assertEquals(3333L, parsedTimestamp)
    }

    @Test
    fun testRealTimeSpamFilter() = runBlocking {
        val sink = TestIncomingEventsSink()
        // 4 bytes: UMP MT=1, Group=0, Status=0xF8 (Timing Clock), 0x00, 0x00
        val clockPayload = byteArrayOf(0x10.toByte(), 0xF8.toByte(), 0x00, 0x00)
        // 4 bytes: UMP MT=1, Group=0, Status=0xFE (Active Sensing), 0x00, 0x00
        val activeSensingPayload = byteArrayOf(0x10.toByte(), 0xFE.toByte(), 0x00, 0x00)

        MidiParser.processMidiPayload(clockPayload, 0, 4, 3333L, false, sink, 0L, LongArray(128), false)
        MidiParser.processMidiPayload(activeSensingPayload, 0, 4, 3334L, false, sink, 0L, LongArray(128), false)

        assertTrue("Sink should be empty after dropping spam messages", sink.events.isEmpty())
    }

    @Test
    fun testBidirectionalEchoSuppression() = runBlocking {
        val sink = TestIncomingEventsSink()
        // UMP CC (MT=2, Group=0, Status=0xB0, CC=10, Val=127)
        val payload = byteArrayOf(0x20.toByte(), 0xB0.toByte(), 0x0A.toByte(), 0x7F.toByte())

        // Index for Status 0xB0, CC 0x0A: (((0xB0 ushr 4) - 8) shl 11) or ((0xB0 and 0x0F) shl 7) or 0x0A
        // = (3 << 11) | 0 | 10 = 6144 + 10 = 6154
        val index = 6154
        val lastSentTime = LongArray(16384).apply { this[index] = 1000L }
        val suppressionWindowNs = 500L

        // Attempt to receive Virtual MIDI at time 1200 (within suppression window 1000 + 500 = 1500)
        MidiParser.processMidiPayload(payload, 0, 4, 1200L, true, sink, suppressionWindowNs, lastSentTime, false)

        assertTrue("Sink should be empty due to bidirectional echo suppression", sink.events.isEmpty())

        // Attempt to receive Virtual MIDI at time 1600 (outside suppression window)
        // Input: 1600ms in nanos
        MidiParser.processMidiPayload(payload, 0, 4, 1600_000_000L, true, sink, suppressionWindowNs, lastSentTime, false)
        val packed = sink.events.single()
        val parsedTimestamp = packed and 0xFFFFFFFFL
        assertEquals(1600L, parsedTimestamp)
    }
    @Test
    fun pitchBendRateLimitsPerChannelAndDeduplicatesTheFullValue() {
        val history = MidiSendHistory(suppressionWindowNs = 75, rateLimitNs = 8)
        val status = 0xE3

        assertTrue(history.shouldSend(status, 0, 64, false, 100))
        assertFalse(history.shouldSend(status, 1, 64, false, 104))
        assertTrue(history.shouldSend(0xE4, 1, 64, false, 104))
        assertTrue(history.shouldSend(status, 1, 64, false, 109))
        assertTrue(history.shouldSend(status, 0, 64, false, 118))
        assertFalse(history.shouldSend(status, 0, 64, false, 127))
        assertTrue(history.shouldSend(status, 0, 64, true, 128))
        history.clear()
        assertTrue(history.shouldSend(status, 0, 64, false, 129))
    }

    @Test
    fun pitchBendEchoSuppressionUsesTheChannelAcrossDifferentLsbs() {
        val sink = TestIncomingEventsSink()
        val window = 75_000_000L
        val history = MidiSendHistory(suppressionWindowNs = window, rateLimitNs = 8_333_333L)
        val now = 100_000_000L
        assertTrue(history.shouldSend(0xE3, 1, 64, false, now))

        val sameChannel = 0x20E30240
        val otherChannel = 0x20E40240
        MidiParser.processSingleUmp(sameChannel, now + 1, true, sink, window, history.lastSentTime)
        MidiParser.processSingleUmp(otherChannel, now + 1, true, sink, window, history.lastSentTime)
        MidiParser.processSingleUmp(sameChannel, now + window, true, sink, window, history.lastSentTime)

        assertEquals(
            listOf(otherChannel, sameChannel),
            sink.events.map { (it ushr 32).toInt() },
        )
    }

    @Test
    fun transportCommandsAllowImmediateFeedbackOnTheirAddress() {
        val sink = TestIncomingEventsSink()
        val window = 75_000_000L
        val history = MidiSendHistory(suppressionWindowNs = window, rateLimitNs = 8_333_333L)
        val now = 100_000_000L
        assertTrue(history.shouldSend(0xB2, 10, 127, true, now))
        assertTrue(history.shouldSend(0x93, 60, 127, true, now))
        assertTrue(history.shouldSend(0x83, 60, 0, true, now))
        assertTrue(history.shouldSend(0xB2, 11, 127, true, now))

        assertTrue(history.shouldSend(0xB2, 10, 127, true, now + 1, acceptFeedback = true))
        assertTrue(history.shouldSend(0x93, 60, 127, true, now + 1, acceptFeedback = true))
        for (ump in listOf(0x20B20A00, 0x20933C7F, 0x20833C00, 0x20B20B7F)) {
            MidiParser.processSingleUmp(ump, now + 2, true, sink, window, history.lastSentTime)
        }

        assertEquals(
            listOf(0x20B20A00, 0x20933C7F, 0x20833C00),
            sink.events.map { (it ushr 32).toInt() },
        )
    }

    @Test
    fun testBatchingLoopBounds() = runBlocking {
        // Exceed max size. If capacity is 2000 items,
        // simulating a flood where the buffer has more than the batch array can hold
        val buffer = MidiParser.IncomingEventsBuffer(200, null)

        // Push 150 packed events (each packed as Long: UMP|timestamp)
        for (i in 0 until 150) {
            val ump = i.toLong()
            val timestamp = i.toLong() * 10
            val packed = (ump shl 32) or (timestamp and 0xFFFFFFFFL)
            buffer.trySend(packed)
        }

        val batch = LongArray(2000)

        // Drain it into the provided reusable buffer.
        buffer.drainToBatch(batch)

        // Batch v2 uses a three-slot header and three slots per event.
        assertEquals(2000, batch.size)
        assertEquals(-2L, batch[0])
        assertEquals(150L, batch[2])

        // The buffer should be empty now
        assertTrue(buffer.isEmpty())
    }

    @Test
    fun testRingBufferWrapAround() = runBlocking {
        val buffer = MidiParser.IncomingEventsBuffer(2048, null)

        // 1. Fill almost to the end
        for (i in 0 until 2000) {
            assertTrue(buffer.trySend(i.toLong()))
        }
        buffer.drainToBatch(LongArray(6003)) // Clears it, head/tail now at 2000

        // 2. Push 100 more events to trigger wrap-around
        // Tail is at 2000, next 48 will be at 2000-2047, then wrap to 0-51
        for (i in 0 until 100) {
            assertTrue("Should successfully send event $i during wrap-around", buffer.trySend(9999L + i))
        }

        val drainResult = LongArray(303)
        buffer.drainToBatch(drainResult)
        assertEquals(100L, drainResult[2])
        assertTrue("Buffer should be empty after wrap-around drain", buffer.isEmpty())
    }

    @Test
    fun testVersionedBatchPreservesBothWordsAndFullTimestamp() {
        val buffer = MidiParser.IncomingEventsBuffer(4)
        val timestamp = 12_345_678_901L
        for (value in intArrayOf(0, 0xFFFFFFFF.toInt())) {
            MidiParser.processChannelVoice(0x40E00000, value, timestamp, false, buffer, 0, LongArray(0))
        }

        val batch = LongArray(9)
        buffer.drainToBatch(batch, generation = 42L)
        assertTrue(longArrayOf(-2, 42, 2, 0x40E00000, 0, timestamp, 0x40E00000, 0xFFFFFFFF, timestamp)
            .contentEquals(batch))
    }

    @Test
    fun testChannelPressureForwardsLegacyAndUmp() {
        val buffer = MidiParser.IncomingEventsBuffer(4)
        MidiParser.processMidiPayload(
            msg = byteArrayOf(0xD0.toByte(), 0x2A),
            offset = 0,
            count = 2,
            timestamp = 100L,
            isVirtual = false,
            incomingEventsSink = buffer,
            suppressionWindowNs = 0L,
            lastSentTime = LongArray(0),
            isUmpTransport = false,
        )
        MidiParser.processChannelVoice(0x20D02A00, 0, 200L, false, buffer, 0L, LongArray(0))
        val batch = LongArray(9)
        buffer.drainToBatch(batch, generation = 1L)
        assertEquals(2L, batch[2])
        assertEquals(0x20D02A00L, batch[3])
        assertEquals(0x20D02A00L, batch[6])
    }
}
