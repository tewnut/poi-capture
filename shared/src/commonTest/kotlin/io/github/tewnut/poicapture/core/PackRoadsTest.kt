package io.github.tewnut.poicapture.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Offline road packs as the iPhone reads them (tools/roadpack format), on the JVM and the iOS simulator. */
class PackRoadsTest {
    @Test fun cellPiecesDecodeAndKeepTheirPieces() {
        // two pieces of one way, delta-coded microdegrees
        val cell = """{"w":[[123,0,"Hàng Bông","","residential","",[21030000,105850000,100,200,50,-20]],
                            [123,1,"Hàng Bông","","residential","",[21030150,105850180,10,10]]]}"""
        val ways = RideRoads.parsePackCell(cell)!!
        assertEquals(listOf("123:0", "123:1"), ways.map { it.key })
        fun near(a: LatLon, lat: Double, lon: Double) = kotlin.math.abs(a.lat - lat) < 1e-9 && kotlin.math.abs(a.lon - lon) < 1e-9
        assertTrue(near(ways[0].geometry[1], 21.0301, 105.8502))
        assertTrue(near(ways[0].geometry[2], 21.03015, 105.85018))
        assertEquals("Hàng Bông", ways[0].label)
        assertEquals(emptyList(), RideRoads.parsePackCell(""))           // covered, no road
        assertNull(RideRoads.parsePackCell("not json"))

        val ride = SweepRide("shops", false, 30.0, 60.0)
        assertEquals(2, ride.cellLoadedPack("21170,4206", cell, "pack:ha-noi@2026-11-08"))
        assertEquals(listOf("pack:ha-noi@2026-11-08"), ride.roadSources)
        assertEquals(2, ride.waysLoaded)                                   // pieces do not overwrite each other
    }

    private fun header(extra: String) = """{"magic":"road-capture-roadpack","format":2,"id":"hue","name":"Huế","cellSize":0.005,
        "skip":"${RideRoads.SKIP_AREA}","version":"2026-11-08","bbox":[16.0,107.0,16.8,108.0]$extra}"""

    @Test fun headerChecksAndCoverage() {
        val p = PackInfo.parse(header(""","coverage":[[3300,21400,21402,21410,21410]]"""))!!
        assertEquals("pack:hue@2026-11-08", p.source)
        assertTrue(p.covers("21401,3300"))
        assertTrue(p.covers("21410,3300"))
        assertFalse(p.covers("21405,3300"))
        assertFalse(p.covers("21401,3301"))
        assertEquals("cells/21401_3300.json", p.entryName("21401,3300"))
        // format 1: the box
        val box = PackInfo.parse(header(""))!!
        assertTrue(box.covers(RideRoads.cellOf(16.4, 107.5)))
        assertFalse(box.covers(RideRoads.cellOf(21.0, 105.8)))
        assertNotNull(PackInfo.problem(header("").replace("0.005", "0.01")))
        assertNotNull(PackInfo.problem(header("").replace("road-capture-roadpack", "x")))
        assertNull(PackInfo.parse("""{"magic":"road-capture-roadpack","format":3}"""))
    }

    @Test fun catalogueSuggestAndUpdates() {
        val body = """{"format":2,"packs":[
            {"id":"ha-noi","name":"Hà Nội","version":"2026-11-08","bytes":7400000,"sha256":"ab","url":"ha-noi.zip","bbox":[20.5,105.2,21.4,106.1],
             "outline":[[[20.5,105.2],[21.4,105.2],[21.4,106.1],[20.5,106.1]]]},
            {"id":"vung","name":"Box","version":"2026-11-08","bytes":1,"sha256":"cd","url":"https://cdn.example/p/vung.zip","bbox":[20.0,105.0,22.0,107.0]}]}"""
        val list = PackCatalog.parse(body, "https://github.com/o/r/releases/download/roadpacks/index.json")
        assertEquals("https://github.com/o/r/releases/download/roadpacks/ha-noi.zip", list[0].url)
        assertEquals("https://cdn.example/p/vung.zip", list[1].url)
        assertEquals("ha-noi", PackCatalog.suggest(list, 21.03, 105.85)?.id)          // in the outline
        assertEquals("vung", PackCatalog.suggest(list, 21.9, 106.9)?.id)              // only the box
        assertEquals(listOf("ha-noi"), PackCatalog.updates(mapOf("ha-noi" to "2026-10-03", "vung" to "2026-11-08"), list).map { it.id })
        assertEquals("https://h.example/x/y.zip", PackCatalog.resolve("https://h.example/a/index.json", "/x/y.zip"))
        assertEquals("notPublished", PackCatalog.error(504, "https://github.com/o/r/releases/download/roadpacks/index.json"))
        assertEquals("http", PackCatalog.error(404, "https://cdn.example/index.json"))
    }
}
