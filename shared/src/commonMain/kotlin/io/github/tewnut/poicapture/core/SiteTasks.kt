package io.github.tewnut.poicapture.core

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put

/**
 * Work to do on site for the iPhone app, from the Reviewer's task export (GeoJSON, schema poi-tasks/1): visit a place
 * or check whether it is gone. The shared twin of the Android app's FieldTask / FieldTasks (core/FieldTasks.kt);
 * IosParityTest holds the two to the same answers.
 */
data class SiteTask(
    val id: String, val type: String, val name: String, val why: String, val lat: Double, val lon: Double,
    val place: String?, val session: String?,
    val state: String = OPEN, val doneAt: String? = null, val doneBy: String? = null,   // doneBy: "<place> in <session>" or "contributor"
) {
    val open: Boolean get() = state == OPEN
    val removalCheck: Boolean get() = type == "verify_removal"

    companion object {
        const val OPEN = "open"
        const val DONE = "done"
        const val SKIPPED = "skipped"
    }
}

object SiteTasks {
    const val SCHEMA = "poi-tasks/1"
    /** A Place capture finished this close to an open task does it. */
    const val NEAR_M = 25.0

    /** The tasks of an exported file; null when it is not one (not JSON, not GeoJSON, another schema, no task). */
    fun parse(text: String): List<SiteTask>? {
        val o = runCatching { Json.parseToJsonElement(text).jsonObject }.getOrNull() ?: return null
        if (o.str("type") != "FeatureCollection") return null
        val schema = o.str("schema").orEmpty()
        if (schema.isNotEmpty() && schema != SCHEMA) return null
        val feats = (o["features"] as? JsonArray) ?: JsonArray(emptyList())
        val out = mutableListOf<SiteTask>()
        feats.forEachIndexed { i, el ->
            val f = el as? JsonObject ?: return@forEachIndexed
            val g = f["geometry"] as? JsonObject ?: return@forEachIndexed
            if (g.str("type") != "Point") return@forEachIndexed
            val c = g["coordinates"] as? JsonArray ?: return@forEachIndexed
            val lon = (c.getOrNull(0) as? JsonPrimitive)?.doubleOrNull ?: return@forEachIndexed
            val lat = (c.getOrNull(1) as? JsonPrimitive)?.doubleOrNull ?: return@forEachIndexed
            if (lat.isNaN() || lon.isNaN() || lat !in -90.0..90.0 || lon !in -180.0..180.0) return@forEachIndexed
            val p = f["properties"] as? JsonObject ?: JsonObject(emptyMap())
            val type = p.str("type").takeIf { it == "visit" || it == "verify_removal" || it == "removal" } ?: return@forEachIndexed
            out += SiteTask(
                id = p.str("id").orEmpty().ifEmpty { "task-$i" }.take(200),
                type = if (type == "removal") "verify_removal" else type,
                name = p.str("name").orEmpty().take(200), why = p.str("why").orEmpty().take(500), lat = lat, lon = lon,
                place = p.str("place")?.takeIf { it.isNotEmpty() && it != "null" }, session = p.str("session")?.takeIf { it.isNotEmpty() },
            )
        }
        if (out.isEmpty() && feats.isNotEmpty()) return null
        return out.distinctBy { it.id }
    }

    /** A new export replaces the list; a task already done or skipped on this phone keeps that state. */
    fun merge(old: List<SiteTask>, new: List<SiteTask>): List<SiteTask> {
        val byId = old.associateBy { it.id }
        return new.map { n -> byId[n.id]?.takeIf { !it.open }?.let { n.copy(state = it.state, doneAt = it.doneAt, doneBy = it.doneBy) } ?: n }
    }

    /** The ride [sessionId] is gone: the tasks a Place capture of it did are open again (by hand or skipped stay). */
    fun reopenBy(tasks: List<SiteTask>, sessionId: String): List<SiteTask> = tasks.map {
        if (it.state == SiteTask.DONE && it.doneBy?.endsWith(" in $sessionId") == true)
            it.copy(state = SiteTask.OPEN, doneAt = null, doneBy = null) else it
    }

    /** The open task closest to (lat, lon), within [withinM]. */
    fun nearestOpen(tasks: List<SiteTask>, lat: Double, lon: Double, withinM: Double = NEAR_M): SiteTask? =
        tasks.filter { it.open }.map { it to Geo.distanceM(LatLon(it.lat, it.lon), LatLon(lat, lon)) }
            .filter { it.second <= withinM }.minByOrNull { it.second }?.first

    /** Distance in metres from (lat, lon) to the task. */
    fun distanceM(t: SiteTask, lat: Double, lon: Double): Double = Geo.distanceM(LatLon(t.lat, t.lon), LatLon(lat, lon))

    /** Mark one task done / skipped / open again. */
    fun set(tasks: List<SiteTask>, id: String, state: String, nowIso: String?, by: String?): List<SiteTask> = tasks.map {
        if (it.id != id) it else if (state == SiteTask.OPEN) it.copy(state = state, doneAt = null, doneBy = null)
        else it.copy(state = state, doneAt = nowIso, doneBy = by)
    }

    /** The phone's list as stored (tasks.json): the same fields as Android's FieldTasks.toJson, one array. */
    fun encode(tasks: List<SiteTask>): String = buildJsonArray {
        tasks.forEach { t ->
            add(buildJsonObject {
                put("id", t.id); put("type", t.type); put("name", t.name); put("why", t.why)
                put("lat", t.lat); put("lon", t.lon)
                put("place", t.place?.let { JsonPrimitive(it) } ?: JsonNull); put("session", t.session?.let { JsonPrimitive(it) } ?: JsonNull)
                put("state", t.state)
                put("doneAt", t.doneAt?.let { JsonPrimitive(it) } ?: JsonNull); put("doneBy", t.doneBy?.let { JsonPrimitive(it) } ?: JsonNull)
            })
        }
    }.toString()

    /** The stored list; empty when missing or broken. */
    fun decode(text: String?): List<SiteTask> = runCatching {
        Json.parseToJsonElement(text ?: return emptyList()).jsonArray.mapNotNull { el ->
            val o = el as? JsonObject ?: return@mapNotNull null
            val lat = (o["lat"] as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null
            val lon = (o["lon"] as? JsonPrimitive)?.doubleOrNull ?: return@mapNotNull null
            SiteTask(o.str("id") ?: return@mapNotNull null, o.str("type") ?: return@mapNotNull null, o.str("name").orEmpty(),
                o.str("why").orEmpty(), lat, lon, o.str("place")?.takeIf { it.isNotEmpty() }, o.str("session")?.takeIf { it.isNotEmpty() },
                o.str("state") ?: SiteTask.OPEN, o.str("doneAt"), o.str("doneBy"))
        }
    }.getOrDefault(emptyList())

    private fun JsonObject.str(k: String): String? = (this[k] as? JsonPrimitive)?.takeIf { it !is JsonNull }?.contentOrNull
}
