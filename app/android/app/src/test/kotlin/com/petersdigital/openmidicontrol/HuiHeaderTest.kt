// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertNull
import org.junit.Test

class HuiHeaderTest {
    @Test
    fun playAndStopIncludeZoneSelectionBeforeBothEdges() {
        assertArrayEquals(
            bytes(0xb0, 0x0f, 0x0e, 0xb0, 0x2f, 0x44, 0xb0, 0x0f, 0x0e, 0xb0, 0x2f, 0x04),
            HuiHeader.encodeTap(0x0e, 4, ump = false)
        )
        assertArrayEquals(
            bytes(0x20, 0xb0, 0x0f, 0x0e, 0x20, 0xb0, 0x2f, 0x43, 0x20, 0xb0, 0x0f, 0x0e, 0x20, 0xb0, 0x2f, 3),
            HuiHeader.encodeTap(0x0e, 3, ump = true)
        )
    }

    @Test
    fun rejectsInvalidHeaderAddresses() {
        assertNull(HuiHeader.encodeTap(0x1d, 0, ump = false))
        assertNull(HuiHeader.encodeTap(0x0e, -1, ump = true))
        assertNull(HuiHeader.encodeTap(0x0e, 8, ump = true))
    }

    @Test
    fun encodesFaderTouchAndMoveForEightStrips() {
        assertArrayEquals(
            bytes(0xb0, 0x0f, 0x07, 0xb0, 0x2f, 0x40),
            HuiHeader.encodeFaderTouch(7, touched = true, ump = false)
        )
        assertArrayEquals(
            bytes(0x20, 0xb0, 0x0f, 0x07, 0x20, 0xb0, 0x2f, 0x00),
            HuiHeader.encodeFaderTouch(7, touched = false, ump = true)
        )
        assertArrayEquals(
            bytes(0xb0, 0x07, 79, 0xb0, 0x27, 10),
            HuiHeader.encodeFaderMove(7, 10122, ump = false)
        )
        assertArrayEquals(
            bytes(0x20, 0xb0, 0x00, 0x64, 0x20, 0xb0, 0x20, 0x67),
            HuiHeader.encodeFaderMove(0, 0x3267, ump = true)
        )
        assertNull(HuiHeader.encodeFaderTouch(8, touched = true, ump = false))
        assertNull(HuiHeader.encodeFaderMove(-1, 0, ump = false))
        assertNull(HuiHeader.encodeFaderMove(0, 16384, ump = true))
    }

    private fun bytes(vararg ints: Int) = ByteArray(ints.size) { ints[it].toByte() }
}
