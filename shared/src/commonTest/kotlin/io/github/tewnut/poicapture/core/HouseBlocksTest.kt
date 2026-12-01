package io.github.tewnut.poicapture.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotEquals
import kotlin.test.assertTrue

/** House numbers read on the iPhone (Apple Vision: lines without blocks), grouped and written as Android does. */
class HouseBlocksTest {
    @Test fun stackedLinesFormABlockFarLinesDoNot() {
        val lines = HouseNumbers.groupBlocks(listOf(
            HouseNumbers.Line("102", intArrayOf(100, 400, 160, 440)),             // a door plate: the number...
            HouseNumbers.Line("Hàng Bông", intArrayOf(90, 445, 200, 470)),         // ...its street just under it
            HouseNumbers.Line("PHỞ THÌN", intArrayOf(600, 100, 1100, 220)),        // the shop sign, far above and aside
            HouseNumbers.Line("no box")))
        assertEquals(lines[0].block, lines[1].block)
        assertNotEquals(lines[0].block, lines[2].block)
        assertNotEquals(lines[2].block, lines[3].block)
        // lines that already have blocks (ML Kit) are kept as they are
        val ml = listOf(HouseNumbers.Line("1", intArrayOf(0, 0, 10, 10), 7), HouseNumbers.Line("2", intArrayOf(0, 12, 10, 22), 9))
        assertEquals(listOf(7, 9), HouseNumbers.groupBlocks(ml).map { it.block })
    }

    @Test fun platesAsTheAndroidAppWritesThem() {
        val lines = HouseNumbers.groupBlocks(listOf(
            // a door plate as it is painted: the number, its ward line under it ("Phường ..." is an address line)
            HouseNumbers.Line("102", intArrayOf(100, 400, 160, 440)), HouseNumbers.Line("Phường Hàng Bông", intArrayOf(90, 445, 230, 470)),
            HouseNumbers.Line("ĐT 0912 345 678", intArrayOf(600, 300, 900, 330))))
        val hints = HouseNumbers.read(lines, 1000, "Hàng Bông")
        val json = HouseNumbers.platesJson(hints)
        assertTrue(json.startsWith("""{"plates":["""), json)
        assertTrue(json.contains(""""platesDropped":["""), json)
        assertTrue(json.contains(""""text":"102""""), json)
        assertTrue(json.contains(""""src":"plate""""), json)
        assertEquals("102", HouseNumbers.bestNumber(hints))
    }
}
