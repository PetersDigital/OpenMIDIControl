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

    private fun bytes(vararg ints: Int) = ByteArray(ints.size) { ints[it].toByte() }
}
