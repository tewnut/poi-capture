package io.github.tewnut.poicapture.core

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** The iPhone's sign reading rules (the Android SignTextTest cases, on the JVM and the iOS simulator). */
class SignReadTest {
    @Test fun fold() {
        assertEquals("pho bo gia truyen", SignRead.fold("PHỞ BÒ GIA TRUYỀN"))
        assertEquals("duong le loi", SignRead.fold("Đường Lê Lợi"))
        assertEquals("cafe", SignRead.fold("Café"))
        // decomposed text (a base letter + combining marks) folds the same
        assertEquals("pho", SignRead.fold("phở"))
    }

    @Test fun phones() {
        assertEquals(listOf("0912345678"), SignRead.phones("ĐT: 0912 345 678"))
        assertEquals(listOf("0912345678"), SignRead.phones("Hotline 0912.345.678 - 0912-345-678"))
        assertEquals(listOf("0912345678"), SignRead.phones("+84 912 345 678"))
        assertEquals(listOf("02438251234"), SignRead.phones("Tel 024 3825 1234"))
        assertEquals(listOf("19001234"), SignRead.phones("Tổng đài 1900 1234"))
        assertTrue(SignRead.phones("Số 12 Phố Huế, năm 2024").isEmpty())
        assertTrue(SignRead.phones("12345678901234").isEmpty())
    }

    @Test fun houseNumbers() {
        assertEquals("12", SignRead.houseNumber("Số 12 Phố Huế"))
        assertEquals("45/3", SignRead.houseNumber("ĐC: 45/3 Đường Lê Lợi, Q.1"))
        assertEquals("102B", SignRead.houseNumber("102b Hàng Bông"))
        assertEquals("7", SignRead.houseNumber("SN 7, ngõ 12"))
        assertNull(SignRead.houseNumber("PHỞ THÌN\nĐT 0912345678"))
    }

    @Test fun categoriesSurviveLostDiacritics() {
        assertEquals("restaurant", SignRead.category("PHỞ BÒ GIA TRUYỀN"))
        assertEquals("restaurant", SignRead.category("PHO BO GIA TRUYEN"))
        assertEquals("cafe", SignRead.category("Cafe Giảng"))
        assertEquals("pharmacy", SignRead.category("NHÀ THUỐC LONG CHÂU"))
        assertEquals("grocery", SignRead.category("Tạp Hoá Minh Anh"))
        assertEquals("vehicle_repair", SignRead.category("SỬA XE - VÁ LỐP"))
        assertNull(SignRead.category("Minh Anh"))
        assertNull(SignRead.category("Bunny house"))
    }

    @Test fun nameIsTheTallestLineThatIsNotASponsorOrContact() {
        val r = SignRead.read(listOf(
            SignLine("Coca-Cola", 220), SignLine("PHỞ THÌN", 180), SignLine("Gia truyền từ 1955", 60),
            SignLine("ĐT: 0912 345 678", 90), SignLine("Số 13 Lò Đúc", 100)))
        assertEquals("PHỞ THÌN", r.name)
        assertEquals(listOf("0912345678"), r.phones)
        assertEquals("13", r.houseNumber)
        assertEquals("restaurant", r.category)
        assertEquals("PHỞ THÌN · 0912345678 · restaurant", r.summary())
        val json = r.toJson()
        assertTrue(json.contains("\"engine\":\"apple-vision\""))
        assertTrue(json.contains("\"houseNumber\":\"13\""))
    }

    @Test fun nameSkipsSidewaysTextAndForRentNotices() {
        val norman = listOf(
            SignLine("IIHETLIIIII", 562, intArrayOf(128, 1554, 200, 2116)),
            SignLine("SHUTTERS.BUINDS.SHADE.", 270, intArrayOf(210, 1086, 952, 1356)),
            SignLine("NORMAN", 36, intArrayOf(1176, 2016, 1272, 2052)))
        assertEquals("SHUTTERS.BUINDS.SHADE.", SignRead.name(norman))
        val phucLong = listOf(
            SignLine("U CHO THUẾ", 122, intArrayOf(-2, 726, 220, 848)),
            SignLine("PHUC LONG", 84, intArrayOf(708, 1320, 1022, 1404)),
            SignLine("LH: 098599936", 66))
        assertEquals("PHUC LONG", SignRead.name(phucLong))
    }

    @Test fun mergesThePhotosOfAPlace() {
        val front = SignRead.read(listOf(SignLine("TẠP HOÁ MINH ANH", 150)))
        val info = SignRead.read(listOf(SignLine("Mở cửa 6h - 22h", 40), SignLine("ĐT 0987 654 321", 50)))
        val m = SignRead.merge(listOf(front, SignRead.read(emptyList()), info))!!
        assertEquals("TẠP HOÁ MINH ANH", m.name)
        assertEquals(listOf("0987654321"), m.phones)
        assertEquals("grocery", m.category)
        assertNull(SignRead.merge(listOf(SignRead.read(emptyList()))))
    }

    @Test fun placeManifestCarriesWhatWasRead() {
        val hints = SignRead.read(listOf(SignLine("PHỞ THÌN", 180), SignLine("ĐT: 0912 345 678", 90)))
        val photo = PlacePhoto(id = "p1", tMs = 1000, placeId = "q1", lat = 21.0, lon = 105.8, accuracyM = 5.0, fixMs = 900, ocr = hints)
        val place = PlaceSession.place(PlaceRecord(id = "q1", createdMs = 900, lat = 21.0, lon = 105.8), listOf(photo))
        val item = PlaceSession.item(photo)
        assertTrue(item["ocr"].toString().contains("PHỞ THÌN"))
        val read = place["read"].toString()
        assertTrue(read.contains("\"name\":\"PHỞ THÌN\""))
        assertTrue(!read.contains("\"lines\""))
        val none = PlaceSession.place(PlaceRecord(id = "q2", createdMs = 900), emptyList())
        assertEquals("null", none["read"].toString())
    }
}
