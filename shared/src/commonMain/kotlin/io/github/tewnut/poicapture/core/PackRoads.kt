package io.github.tewnut.poicapture.core

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull

/**
 * Offline road packs for the iPhone app (tools/roadpack; the Android app's RoadSource / RoadPack): the catalogue of
 * packs (index.json: one per province), the pack to suggest where the phone is, and a pack's header (pack.json: which
 * cells it covers). Reading the ZIP, downloading and storing are the app's; the cells go to SweepRide.cellLoadedPack.
 * IosParityTest holds these to the Android answers.
 */
class PackEntry(
    val id: String, val name: String, val version: String, val bytes: Long, val sha256: String, val url: String,
    val south: Double, val west: Double, val north: Double, val east: Double, val outline: List<List<LatLon>> = emptyList(),
) {
    /** In the province (its outline) when the catalogue has one, else in the box. */
    fun covers(lat: Double, lon: Double): Boolean =
        if (outline.isNotEmpty()) Onboarding.inRings(lat, lon, outline) else lat in south..north && lon in west..east
}

object PackCatalog {
    /** The packs of an index.json; their urls resolved against [baseUrl] (the index's own address). Empty when unreadable. */
    fun parse(body: String, baseUrl: String): List<PackEntry> {
        val packs = runCatching { Json.parseToJsonElement(body).jsonObject["packs"] as? JsonArray }.getOrNull() ?: return emptyList()
        return packs.mapNotNull { el ->
            val o = el as? JsonObject ?: return@mapNotNull null
            val b = o["bbox"] as? JsonArray ?: return@mapNotNull null
            fun d(i: Int) = (b.getOrNull(i) as? JsonPrimitive)?.doubleOrNull
            val south = d(0) ?: return@mapNotNull null
            val west = d(1) ?: return@mapNotNull null
            val north = d(2) ?: return@mapNotNull null
            val east = d(3) ?: return@mapNotNull null
            val rings = (o["outline"] as? JsonArray)?.mapNotNull { r ->
                (r as? JsonArray)?.mapNotNull { p ->
                    val q = p as? JsonArray ?: return@mapNotNull null
                    val la = (q.getOrNull(0) as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null
                    val lo = (q.getOrNull(1) as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null
                    LatLon(la, lo)
                }
            } ?: emptyList()
            val id = o.str("id") ?: return@mapNotNull null
            val url = o.str("url") ?: return@mapNotNull null
            PackEntry(id, o.str("name").orEmpty(), o.str("version").orEmpty(), (o["bytes"] as? JsonPrimitive)?.longOrNull ?: 0L,
                o.str("sha256").orEmpty(), resolve(baseUrl, url), south, west, north, east, rings)
        }
    }

    /** [rel] against [base] as a browser does: absolute stays, "/x" from the host, else next to the base's last "/". */
    fun resolve(base: String, rel: String): String {
        if (Regex("^[a-zA-Z][a-zA-Z0-9+.-]*:").containsMatchIn(rel)) return rel
        val scheme = base.indexOf("://")
        if (rel.startsWith("//") && scheme > 0) return base.substring(0, scheme + 1) + rel
        if (rel.startsWith("/") && scheme > 0) {
            val hostEnd = base.indexOf('/', scheme + 3).let { if (it < 0) base.length else it }
            return base.substring(0, hostEnd) + rel
        }
        val cut = base.substringBefore('?').substringBefore('#')
        val dir = if (cut.lastIndexOf('/') > scheme + 2) cut.substring(0, cut.lastIndexOf('/') + 1) else "$cut/"
        return dir + rel
    }

    /** The pack to suggest at a position: the province whose outline holds it, else the smallest box covering it. */
    fun suggest(list: List<PackEntry>, lat: Double, lon: Double): PackEntry? =
        Onboarding.locate(list, lat, lon, { it.outline }) { Onboarding.Box(it.south, it.west, it.north, it.east) }

    /** The installed packs (id → version) the catalogue has a newer version of. */
    fun updates(installed: Map<String, String>, catalogue: List<PackEntry>): List<PackEntry> =
        catalogue.filter { e -> installed[e.id]?.let { it != e.version && e.version.isNotBlank() } == true }

    /**
     * What an HTTP error on the catalogue means: "notPublished" when GitHub's release download answers 504 (the
     * catalogue was never published there), else "http".
     */
    fun error(code: Int, url: String): String =
        if (code == 504 && url.contains("github.com/") && url.contains("/releases/download/")) "notPublished" else "http"

    private fun JsonObject.str(k: String): String? = (this[k] as? JsonPrimitive)?.takeIf { it !is JsonNull }?.contentOrNull
}

/** A pack's header (pack.json): who it is and which cells it covers. */
class PackInfo private constructor(
    val id: String, val name: String, val version: String, val attribution: String,
    val south: Double, val west: Double, val north: Double, val east: Double,
    private val coverage: Map<Int, IntArray>?,
) {
    /** session.road.sources: "pack:<id>@<version>". */
    val source: String get() = "pack:$id@$version"

    /** The pack answers for this cell ("x,y"): its listed cells (format 2), else any cell touching its box. */
    fun covers(cell: String): Boolean {
        val xy = cell.split(',')
        val x = xy.getOrNull(0)?.trim()?.toIntOrNull() ?: return false
        val y = xy.getOrNull(1)?.trim()?.toIntOrNull() ?: return false
        val cov = coverage ?: run {
            val cs = y * RideRoads.CELL_DEG; val cn = (y + 1) * RideRoads.CELL_DEG
            val cw = x * RideRoads.CELL_DEG; val ce = (x + 1) * RideRoads.CELL_DEG
            return !(cn <= south || cs >= north || ce <= west || cw >= east)
        }
        val r = cov[y] ?: return false
        var i = 0
        while (i + 1 < r.size) { if (x in r[i]..r[i + 1]) return true; i += 2 }
        return false
    }

    /** The ZIP entry holding a cell: "cells/<x>_<y>.json". */
    fun entryName(cell: String): String = "cells/" + cell.replace(',', '_') + ".json"

    companion object {
        const val MAGIC = "road-capture-roadpack"
        const val FORMAT = 2

        /** Why a pack.json is not usable here (null: it is). */
        fun problem(packJson: String): String? {
            val o = runCatching { Json.parseToJsonElement(packJson).jsonObject }.getOrNull() ?: return "not JSON"
            if ((o["magic"] as? JsonPrimitive)?.contentOrNull != MAGIC) return "not a road data pack"
            val f = (o["format"] as? JsonPrimitive)?.intOrNull ?: 0
            if (f !in 1..FORMAT) return "pack format $f not supported (max $FORMAT)"
            if ((o["cellSize"] as? JsonPrimitive)?.doubleOrNull != RideRoads.CELL_DEG) return "the pack's cell size differs from the app's"
            if ((o["skip"] as? JsonPrimitive)?.contentOrNull != RideRoads.SKIP_AREA) return "the pack uses a different road filter than the app"
            if ((o["id"] as? JsonPrimitive)?.contentOrNull.isNullOrBlank()) return "no id"
            if ((o["bbox"] as? JsonArray)?.size != 4) return "no bbox"
            return null
        }

        /** The header of a usable pack, null otherwise ([problem] says why). */
        fun parse(packJson: String): PackInfo? {
            if (problem(packJson) != null) return null
            val o = Json.parseToJsonElement(packJson).jsonObject
            fun s(k: String) = (o[k] as? JsonPrimitive)?.takeIf { it !is JsonNull }?.contentOrNull.orEmpty()
            val b = o["bbox"] as JsonArray
            fun d(i: Int) = (b[i] as? JsonPrimitive)?.doubleOrNull ?: 0.0
            val coverage = (o["coverage"] as? JsonArray)?.let { rows ->
                HashMap<Int, IntArray>(rows.size * 2).also { m ->
                    for (row in rows) {
                        val r = row as? JsonArray ?: continue
                        val y = (r.getOrNull(0) as? JsonPrimitive)?.intOrNull ?: continue
                        m[y] = IntArray(r.size - 1) { k -> (r[k + 1] as? JsonPrimitive)?.intOrNull ?: 0 }
                    }
                }
            }
            val id = s("id")
            return PackInfo(id, s("name").ifEmpty { id }, s("version"), s("attribution"), d(0), d(1), d(2), d(3), coverage)
        }
    }
}
