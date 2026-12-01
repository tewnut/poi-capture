package io.github.tewnut.poicapture.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The iPhone's site tasks (the Reviewer's poi-tasks/1 export), on the JVM and the iOS simulator. */
class SiteTasksTest {
    private val file = """{"type":"FeatureCollection","schema":"poi-tasks/1","features":[
        {"type":"Feature","geometry":{"type":"Point","coordinates":[105.85,21.03]},"properties":{"id":"t1","type":"visit","name":"Phở Thìn","why":"name unreadable","place":"p_1","session":"s_9"}},
        {"type":"Feature","geometry":{"type":"Point","coordinates":[105.851,21.031]},"properties":{"id":"t2","type":"removal","name":"Old shop","why":"gone?"}},
        {"type":"Feature","geometry":{"type":"Point","coordinates":[200,21]},"properties":{"id":"bad","type":"visit"}},
        {"type":"Feature","geometry":{"type":"Point","coordinates":[105.85,21.03]},"properties":{"id":"t3","type":"other"}},
        {"type":"Feature","geometry":{"type":"Point","coordinates":[105.85,21.03]},"properties":{"id":"t1","type":"visit","name":"dup"}}]}"""

    @Test fun parse() {
        val t = SiteTasks.parse(file)!!
        assertEquals(listOf("t1", "t2"), t.map { it.id })
        assertEquals("verify_removal", t[1].type)
        assertTrue(t[1].removalCheck)
        assertEquals("p_1", t[0].place)
        assertNull(t[1].place)
        assertNull(SiteTasks.parse("not json"))
        assertNull(SiteTasks.parse("""{"type":"FeatureCollection","schema":"other/1","features":[]}"""))
        assertEquals(emptyList(), SiteTasks.parse("""{"type":"FeatureCollection","features":[]}"""))
    }

    @Test fun nearestMergeReopenAndStore() {
        val t = SiteTasks.parse(file)!!
        assertEquals("t1", SiteTasks.nearestOpen(t, 21.0301, 105.8501)?.id)        // ~15 m
        assertNull(SiteTasks.nearestOpen(t, 21.04, 105.86))                        // > 1 km
        val done = SiteTasks.set(t, "t1", SiteTask.DONE, "2026-12-01T10:00:00Z", "q_1 in s_5")
        assertNull(SiteTasks.nearestOpen(done, 21.03, 105.85, 50.0)?.takeIf { it.id == "t1" })
        // a new export keeps what this phone did
        assertEquals(SiteTask.DONE, SiteTasks.merge(done, SiteTasks.parse(file)!!).first { it.id == "t1" }.state)
        // the ride is discarded: its tasks are open again; others stay
        assertEquals(SiteTask.OPEN, SiteTasks.reopenBy(done, "s_5").first { it.id == "t1" }.state)
        assertEquals(SiteTask.DONE, SiteTasks.reopenBy(done, "s_6").first { it.id == "t1" }.state)
        // stored and read back
        val back = SiteTasks.decode(SiteTasks.encode(done))
        assertEquals(done, back)
        assertEquals(emptyList(), SiteTasks.decode("broken"))
        assertEquals(emptyList(), SiteTasks.decode(null))
    }

    @Test fun placeExportCarriesTheTask() {
        val place = PlaceSession.place(PlaceRecord(id = "q1", createdMs = 1, lat = 21.03, lon = 105.85, taskId = "t1", taskType = "visit"), emptyList())
        assertEquals("\"t1\"", place["taskId"].toString())
        assertEquals("\"visit\"", place["taskType"].toString())
        assertNull(PlaceSession.place(PlaceRecord(id = "q2", createdMs = 1), emptyList())["taskId"])
    }

    @Test fun stalePhotoSaysHowOldItsFixIs() {
        val fresh = PlaceSession.item(PlacePhoto(id = "p1", tMs = 1000, placeId = "q1", lat = 21.0, lon = 105.8, accuracyM = 5.0, fixMs = 900))
        assertNull(fresh["gpsStale"])
        val stale = PlaceSession.item(PlacePhoto(id = "p2", tMs = 9000, placeId = "q1", lat = 21.0, lon = 105.8, accuracyM = 5.0,
            fixMs = 900, gpsStale = true, gpsAgeS = 8.14))
        assertEquals("true", stale["gpsStale"].toString())
        assertEquals("8.1", stale["gpsAgeS"].toString())
    }
}
