package io.github.tewnut.poicapture.core

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

/**
 * One line of text the iPhone read on a photo (Apple Vision): its text, its height in pixels (bigger = more prominent
 * on the sign) and its box [left, top, right, bottom] in photo pixels when known. The shared twin of the Android app's
 * `TextLine` (core/SignText.kt).
 */
class SignLine(val text: String, val heightPx: Int, val box: IntArray? = null) {
    fun withText(t: String) = SignLine(t, heightPx, box)
}

/** What the phone could read on the photos of a place: hints for the agent, shown read-only to the contributor. */
class SignHints(val lines: List<SignLine>, val name: String?, val phones: List<String>, val houseNumber: String?,
                val category: String?) {
    val empty: Boolean get() = lines.isEmpty()

    /** The `ocr` of a photo item / `read` of a place in the export: the fields of Android's SignReading.toJson. */
    fun toJson(engine: String = "apple-vision"): String = buildJsonObject {
        put("engine", engine)
        put("text", lines.joinToString("\n") { it.text })
        put("lines", buildJsonArray {
            lines.forEach { l ->
                add(buildJsonObject {
                    put("text", l.text)
                    put("heightPx", l.heightPx)
                    l.box?.let { b -> put("box", JsonArray(b.map { JsonPrimitive(it) })) }
                })
            }
        })
        put("name", name?.let { JsonPrimitive(it) } ?: JsonNull)
        put("phones", JsonArray(phones.map { JsonPrimitive(it) }))
        put("houseNumber", houseNumber?.let { JsonPrimitive(it) } ?: JsonNull)
        put("category", category?.let { JsonPrimitive(it) } ?: JsonNull)
    }.toString()

    /** "Read on the sign" line: name · phone · category id ("" when nothing was read). */
    fun summary(): String = listOfNotNull(name, phones.firstOrNull(), category).joinToString(" · ")
}

/**
 * Rules over the text read on Vietnamese shop signs, for the iPhone's Place capture: the same rules as the Android
 * app's SignText (IosParityTest holds the two to the same answers). Matching works on folded text (no diacritics,
 * lowercase), so it still works when the reader drops a tone mark ("pho" matches "phở").
 */
object SignRead {
    private const val ACCENTED = "àáâãäåạảấầẩẫậắằẳẵặăāçèéêëẹẻẽếềểễệìíîïịỉĩòóôõöọỏốồổỗộớờởỡợơùúûüụủũứừửữựưýÿỳỵỷỹñđ"
    private const val PLAIN = "aaaaaaaaaaaaaaaaaaaaceeeeeeeeeeeeiiiiiiioooooooooooooooooouuuuuuuuuuuuuyyyyyynd"

    /** Lowercase, without diacritics, đ → d (Android: NFD and removing the marks). */
    fun fold(s: String): String {
        val sb = StringBuilder(s.length)
        for (c in s.lowercase()) {
            if (c in '̀'..'ͯ') continue                  // a combining mark (decomposed text)
            val i = ACCENTED.indexOf(c)
            sb.append(if (i >= 0) PLAIN[i] else c)
        }
        return sb.toString()
    }

    // 0/+84 then 9–10 digits, with spaces, dots or dashes between groups; hotlines 1800 / 1900
    private val PHONE = Regex("(?<![\\d])(?:\\+?84|0)(?:[\\s.\\-]?\\d){8,10}(?![\\d])|(?<![\\d])1[89]00(?:[\\s.\\-]?\\d){4,6}(?![\\d])")

    /** Vietnamese phone numbers in the text, digits only (+84 → 0), most likely first, without duplicates. */
    fun phones(text: String): List<String> = PHONE.findAll(text).map { m ->
        val d = m.value.filter { it.isDigit() }
        if (d.startsWith("84") && m.value.trim().let { it.startsWith("+") || it.startsWith("84") }) "0" + d.drop(2) else d
    }.filter { p ->
        (p.startsWith("0") && (p.length == 10 || (p.length == 11 && p.startsWith("02")))) || p.startsWith("1800") || p.startsWith("1900")
    }.distinct().toList()

    private const val STREET = "(?:pho|duong|ngo|ngach|hem|kiet|p\\.|d\\.|đ\\.|q\\.|to|khu|thon|xom|ql|tl)"
    private val HOUSE_KEYWORD = Regex("(?:^|\\b)(?:so nha|so|sn|dia chi|dc|d/c|add|address)[:.\\s]+(\\d{1,4}[a-z]?(?:/\\d{1,4}[a-z]?){0,3})\\b")
    private val HOUSE_BEFORE_STREET = Regex("(?:^|\\s)(\\d{1,4}[a-z]?(?:/\\d{1,4}[a-z]?){0,3})\\s*,?\\s+$STREET\\b")
    private val HOUSE_LINE_START = Regex("^\\s*(\\d{1,4}[a-z]?(?:/\\d{1,4}[a-z]?){0,3})\\s+[a-z]{2,}\\s+[a-z]{2,}")

    /** House number ("12", "12A", "45/3", "102/7B") written next to "Số", "SN", "ĐC" or before a street word. */
    fun houseNumber(text: String): String? {
        for (line in text.lines()) {
            val f = fold(line)
            if (PHONE.containsMatchIn(line) && !f.contains("dc") && !f.contains("dia chi") && !f.contains("so ")) continue
            HOUSE_KEYWORD.find(f)?.let { return it.groupValues[1].uppercase() }
            HOUSE_BEFORE_STREET.find(f)?.let { return it.groupValues[1].uppercase() }
            HOUSE_LINE_START.find(f)?.let { return it.groupValues[1].uppercase() }
        }
        return null
    }

    /** Category keywords (folded) per stable category id, as on Android; the first category with a keyword wins. */
    val CATEGORY_KEYWORDS: List<Pair<String, List<String>>> = listOf(
        "pharmacy" to listOf("nha thuoc", "quay thuoc", "pharmacy", "duoc pham", "thuoc tay"),
        "cafe" to listOf("ca phe", "cafe", "caphe", "coffee", "cofe"),
        "drinks" to listOf("tra sua", "milk tea", "tra chanh", "nuoc mia", "sinh to", "nuoc ep", "bubble tea"),
        "restaurant" to listOf("pho", "bun", "com", "banh mi", "lau", "nuong", "quan an", "mi quang", "hu tieu", "chao", "mien",
            "banh cuon", "xoi", "oc", "ga ran", "bit tet", "an vat", "nha hang", "restaurant", "quan nhau", "bia hoi", "kitchen", "food"),
        "grocery" to listOf("tap hoa", "bach hoa", "minimart", "mini mart", "sieu thi", "cua hang tien loi", "mart"),
        "vehicle_repair" to listOf("sua xe", "rua xe", "va lop", "va xe", "thay nhot", "phu tung", "garage", "gara"),
        "phone_shop" to listOf("dien thoai", "mobile", "phu kien", "sua dien thoai", "sim so", "smartphone"),
        "beauty" to listOf("salon", "cat toc", "toc", "nail", "spa", "my pham", "lam dep", "barber", "goi dau", "massage"),
        "fashion" to listOf("thoi trang", "fashion", "quan ao", "giay dep", "shop", "boutique", "may do", "tui xach"),
        "hotel" to listOf("khach san", "nha nghi", "hotel", "homestay", "motel", "hostel"),
        "bank" to listOf("ngan hang", "bank", "atm"),
        "education" to listOf("trung tam", "tieng anh", "english", "hoc", "truong", "mam non", "academy"),
        "health" to listOf("phong kham", "nha khoa", "benh vien", "clinic", "dental", "xet nghiem"),
        "electronics" to listOf("dien may", "dien tu", "dien lanh", "may tinh", "laptop", "camera"),
        "hardware" to listOf("vat lieu", "kim khi", "son ", "gach", "thiet bi ve sinh", "dien nuoc"),
    )

    fun category(text: String): String? {
        val f = " " + fold(text).replace(Regex("[^a-z0-9]+"), " ") + " "
        return CATEGORY_KEYWORDS.firstOrNull { (_, kws) -> kws.any { k -> f.contains(" ${k.trim()} ") } }?.first
    }

    private val SPONSORS = listOf("coca cola", "cocacola", "pepsi", "heineken", "tiger", "bia ha noi", "bia saigon", "sabeco",
        "habeco", "larue", "333", "viettel", "vinaphone", "mobifone", "vietnamobile", "sting", "redbull", "red bull", "number 1",
        "nescafe", "g7", "trung nguyen", "omo", "unilever", "momo", "zalopay", "vnpay", "grab", "shopeefood", "be ", "gojek",
        "hotline", "dien thoai", "dt", "tel", "dc", "dia chi", "address")

    private val NOTICE = Regex("\\b(?:cho thue|sang nhuong|sang quan|can ban|ban nha|for rent|for lease|lien he|lh|giay phep|dkkd)\\b")

    /** Text read across its line (a box much taller than wide is text running down a wall, read sideways). */
    private fun upright(l: SignLine): Boolean = l.box?.let { b -> (b[3] - b[1]) <= 1.5 * (b[2] - b[0]) } ?: true

    /** The shop's name: the tallest upright line with letters that is not a phone / address / sponsor / notice. */
    fun name(lines: List<SignLine>): String? = lines
        .filter { l ->
            val f = fold(l.text).replace(Regex("[^a-z0-9/]+"), " ").trim()
            f.count { it.isLetter() } >= 3 &&
                upright(l) && !NOTICE.containsMatchIn(f) &&
                !PHONE.containsMatchIn(l.text) &&
                SPONSORS.none { s -> f == s.trim() || f.startsWith(s) } &&
                HOUSE_KEYWORD.find(f) == null && HOUSE_BEFORE_STREET.find(f) == null && HOUSE_LINE_START.find(f) == null
        }
        .maxByOrNull { it.heightPx }
        ?.text?.trim()?.replace(Regex("\\s+"), " ")

    fun read(lines: List<SignLine>): SignHints {
        val clean = lines.map { it.withText(it.text.trim()) }.filter { it.text.isNotEmpty() }
        val text = clean.joinToString("\n") { it.text }
        return SignHints(clean, name(clean), phones(text), houseNumber(text), category(text))
    }

    /** Several photos of one place: name from the most prominent reading, phones merged, first category / house. */
    fun merge(readings: List<SignHints>): SignHints? {
        val r = readings.filter { !it.empty }
        if (r.isEmpty()) return null
        val all = r.flatMap { it.lines }
        return SignHints(all, name(all), r.flatMap { it.phones }.distinct(), r.firstNotNullOfOrNull { it.houseNumber },
            r.firstNotNullOfOrNull { it.category })
    }
}
