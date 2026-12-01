package io.github.tewnut.poicapture.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The sign detector's shared parts as both apps use them: the `signs` hint, the live name, the boosted spacing. */
class SignSharedTest {
    private val classes = SignBoxes.classes("# id\tcode\tgroup\tlabel\n0\tP.102\tprohibitory\tCấm đi ngược chiều\n1\t\tinfo\tBiển chỉ dẫn\n")

    @Test fun signsHintAndLiveName() {
        val boxes = listOf(SignBox(0.1234f, 0.2f, 0.3f, 0.4567f, 0.8766f, 0), SignBox(0.5f, 0.5f, 0.6f, 0.6f, 0.31f, 1))
        assertEquals("""[{"code":"P.102","group":"prohibitory","label":"Cấm đi ngược chiều","score":0.877,"box":[0.123,0.2,0.3,0.457]},""" +
            """{"code":"","group":"info","label":"Biển chỉ dẫn","score":0.31,"box":[0.5,0.5,0.6,0.6]}]""", SignBoxes.signsJson(boxes, classes))
        assertEquals("P.102 Cấm đi ngược chiều", SignBoxes.seenName(boxes, classes))
        assertNull(SignBoxes.seenName(listOf(boxes[1]), classes))          // under SEEN
        assertEquals("[]", SignBoxes.signsJson(emptyList(), classes))
    }

    /** Rows below the objectness threshold do not change the result: the iPhone passes only the rows above it. */
    @Test fun decodeOfTheRowsAboveTheThresholdIsTheSame() {
        val stride = 5 + 2
        fun row(cx: Float, cy: Float, w: Float, h: Float, obj: Float, p0: Float, p1: Float) = floatArrayOf(cx, cy, w, h, obj, p0, p1)
        val rows = listOf(row(100f, 100f, 40f, 40f, 0.9f, 0.9f, 0.1f), row(102f, 101f, 40f, 40f, 0.8f, 0.8f, 0.2f),
            row(300f, 200f, 20f, 30f, 0.1f, 0.9f, 0.1f), row(500f, 300f, 30f, 30f, 0.6f, 0.2f, 0.7f))
        val all = rows.reduce { a, b -> a + b }
        val kept = rows.filter { it[4] >= SignBoxes.KEEP }.reduce { a, b -> a + b }
        val a = SignBoxes.decode(all, stride, 0.5f, 1280, 720)
        assertEquals(a, SignBoxes.decode(kept, stride, 0.5f, 1280, 720))
        assertEquals(2, a.size)                                             // the two overlapping rows are one sign
    }

    @Test fun boostMakesSignsPhotosDenserAndEdgeShotsRestartTheSpacing() {
        fun ride(boosted: Boolean): Int {
            val t = SweepShotTimer("signs", hand = false)
            val boost = SignBoost()
            t.boost = boost
            var shots = 0
            var ns = 1_000_000_000L
            t.start(ns)
            repeat(300) {                                    // 30 s at 10 fps, 8 m/s
                ns += 100_000_000L
                if (boosted && it % 3 == 0) boost.onFrame(ns, listOf(SignBox(0.4f, 0.4f, 0.45f, 0.45f, 0.9f, 0)))
                if (t.onFrame(ns, Double.NaN, 10.0, 0.1, 0.0, 8.0, true, false, 8.0, 0.1, ns / 1_000_000)) { t.shot(); shots++ }
            }
            return shots
        }
        val plain = ride(false)
        val boosted = ride(true)
        assertTrue(boosted > plain * 2, "boosted $boosted vs plain $plain")

        val t = SweepShotTimer("signs", hand = false)
        t.boost = SignBoost()
        t.start(0)
        t.onFrame(100_000_000L, Double.NaN, 10.0, 0.1, 0.0, 8.0, true, false, 8.0, 0.1, 100)
        assertEquals("distance", t.used)
        t.boost!!.onFrame(150_000_000L, listOf(SignBox(0.0f, 0.3f, 0.06f, 0.4f, 0.9f, 0)))   // at the left edge: an edge shot
        t.onFrame(200_000_000L, Double.NaN, 10.0, 0.1, 0.0, 8.0, true, false, 8.0, 0.1, 200)
        assertEquals("distance-boost", t.used)
        t.signShot()
        assertFalse(t.progress > 0.0)
    }
}
