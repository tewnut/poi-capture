import Foundation
import Shared

/**
 * Cuts a street ride into one ride per street (and after a stop of more than 3 minutes) when it is uploaded, as the
 * Android app's SessionSplit does, with the same shared rule (RideSplit): each street is then a ride of its own on the
 * server, reviewed on its own.
 *
 * Part k is the ride "<ride id>-k" (parentId, part, parts), named like any ride ("Trường Sa 2026-11-19 09h32"). Its
 * photos are moved into it (no copy); the track, the IMU and camera-frame logs are cut at the middle of the time
 * between two parts; the loaded roads are copied. The ride's folder goes once every part is written (each part's
 * session.json last, so a half-written part is never listed). Run off the main thread; then SessionStore.reload().
 */
enum RideSplitter {
    /** The parts' ids, or [] when the ride stays whole (one street, not a finished street ride, already a part). */
    static func split(store: SessionStore, sessionId: String, noStreet: String) -> [String] {
        guard let s = store.load(sessionId), s.isSweep, s.parentId == nil, s.endedMs != nil,
              let doc = store.sweepDoc(sessionId) else { return [] }
        let photos: [(line: String, o: [String: Any])] = LineFile.lines(store.itemsURL(sessionId)).compactMap { line in
            guard let o = jsonObject(line), (o["kind"] as? String ?? "photo") == "photo", o["id"] is String else { return nil }
            return (line, o)
        }
        let rides = photos.map { p in
            RideSplit.Photo(street: p.o["roadName"] as? String, tMs: (p.o["tMs"] as? NSNumber).map { KotlinLong(value: $0.int64Value) })
        }
        // RideSplit.GAP_MS (3 min) and MIN_PHOTOS (12)
        let ranges = RideSplit.shared.parts(photos: rides, gapMs: 180_000, minPhotos: 12)
        guard ranges.count >= 2 else { return [] }

        func num(_ o: [String: Any], _ key: String) -> Int64? { (o[key] as? NSNumber)?.int64Value }
        func mid(_ a: [String: Any], _ b: [String: Any], _ key: String) -> Int64? {
            guard let x = num(a, key), let y = num(b, key), x > 0, y > 0 else { return nil }
            return x + (y - x) / 2
        }
        let first = ranges.map { Int($0.first) }, last = ranges.map { Int($0.last) }
        let wallCuts = (1..<ranges.count).map { k in mid(photos[last[k - 1]].o, photos[first[k]].o, "tMs") }
        let nanoCuts = (1..<ranges.count).map { k in mid(photos[last[k - 1]].o, photos[first[k]].o, "elapsedNanos") }

        let fm = FileManager.default
        var ids: [String] = []
        for k in 0..<ranges.count {
            let id = "\(sessionId)-\(k + 1)"
            ids.append(id)
            let wallLo = k == 0 ? Int64.min : (wallCuts[k - 1] ?? Int64.min)
            let wallHi = k == ranges.count - 1 ? Int64.max : (wallCuts[k] ?? Int64.max)
            let nanoLo = k == 0 ? Int64.min : (nanoCuts[k - 1] ?? Int64.min)
            let nanoHi = k == ranges.count - 1 ? Int64.max : (nanoCuts[k] ?? Int64.max)
            let mine = Array(photos[first[k]...last[k]])
            try? fm.createDirectory(at: store.dir(id).appendingPathComponent("photos"), withIntermediateDirectories: true)

            write(mine.map { $0.line }, to: store.itemsURL(id))
            let track = cutLines(store.trackURL(sessionId), to: store.trackURL(id)) { line in
                (jsonObject(line)?["t"] as? NSNumber).map { $0.int64Value }.flatMap { $0 > 0 ? ($0 >= wallLo && $0 < wallHi) : nil }
            }
            cutCsv(store.imuURL(sessionId), to: store.imuURL(id), col: 1, lo: nanoLo, hi: nanoHi)       // sensor,elapsedNanos,...
            cutCsv(store.framesURL(sessionId), to: store.framesURL(id), col: 0, lo: nanoLo, hi: nanoHi) // elapsedNanos,...
            if fm.fileExists(atPath: store.waysURL(sessionId).path) {
                try? fm.removeItem(at: store.waysURL(id))
                try? fm.copyItem(at: store.waysURL(sessionId), to: store.waysURL(id))
            }
            for p in mine {
                guard let pid = p.o["id"] as? String else { continue }
                let from = store.photoURL(sessionId, pid), to = store.photoURL(id, pid)
                if fm.fileExists(atPath: from.path) && !fm.fileExists(atPath: to.path) { try? fm.moveItem(at: from, to: to) }
            }

            // its name: the street it was cut on, else the streets of its photos; its times from its photos
            let range = ranges[k]
            let startMs = num(mine[0].o, "tMs") ?? s.startedMs ?? s.createdMs
            let endMs = num(mine[mine.count - 1].o, "tMs") ?? s.endedMs ?? startMs
            let street = RideSplit.shared.street(photos: rides, range: range, minPhotos: 12)
            let streets = street.map { [$0] } ?? mine.compactMap { $0.o["roadName"] as? String }
            let name = SessionNaming.shared.name(streets: streets, stamp: SessionStore.stamp(startMs), fallback: noStreet, nearby: nil)
            let trackLines = LineFile.lines(store.trackURL(id))
            var d = SweepExport.shared.withJson(session: doc, key: "id", json: quoted(id))
            d = SweepExport.shared.withJson(session: d, key: "name", json: quoted(name))
            d = SweepExport.shared.withTime(session: d, key: "startedAt", ms: startMs)
            d = SweepExport.shared.withTime(session: d, key: "endedAt", ms: endMs)
            d = SweepExport.shared.withTime(session: d, key: "exportedAt", ms: 0)
            d = SweepExport.shared.withJson(session: d, key: "counts", json: "{\"photos\":\(mine.count),\"videos\":0,\"trackPoints\":\(track)}")
            d = SweepExport.shared.withJson(session: d, key: "parentId", json: quoted(sessionId))
            d = SweepExport.shared.withJson(session: d, key: "part", json: "\(k + 1)")
            d = SweepExport.shared.withJson(session: d, key: "parts", json: "\(ranges.count)")
            store.saveSweepDoc(id, d)

            var rec = s
            rec.id = id
            rec.name = name
            rec.startedMs = startMs
            rec.endedMs = endMs
            rec.exportedMs = nil
            rec.uploadedMs = nil
            rec.photoCount = mine.count
            rec.distanceM = SweepExport.shared.distanceM(lines: trackLines, maxAccuracyM: 30)
            rec.parentId = sessionId
            rec.part = k + 1
            if let data = try? JSONEncoder().encode(rec) {      // last: a part is listed only once it is complete
                try? data.write(to: store.dir(id).appendingPathComponent("session.json"), options: .atomic)
            }
        }
        try? fm.removeItem(at: store.dir(sessionId))
        return ids
    }

    private static func quoted(_ s: String) -> String {
        (try? JSONSerialization.data(withJSONObject: s, options: .fragmentsAllowed)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    private static func write(_ lines: [String], to url: URL) {
        try? (lines.map { $0 + "\n" }.joined()).write(to: url, atomically: true, encoding: .utf8)
    }

    /** Copy the lines of [from] that [keep] (nil: not a record, e.g. a header: kept); returns the records kept. */
    @discardableResult
    private static func cutLines(_ from: URL, to: URL, keep: (String) -> Bool?) -> Int {
        guard let text = try? String(contentsOf: from, encoding: .utf8) else { return 0 }
        var out = "", n = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) {
            switch keep(line) {
            case nil: out += line + "\n"
            case true?: out += line + "\n"; n += 1
            case false?: break
            }
        }
        try? out.write(to: to, atomically: true, encoding: .utf8)
        return n
    }

    /** A CSV log cut by the time in column [col]; lines without a number there (the header) are kept. */
    private static func cutCsv(_ from: URL, to: URL, col: Int, lo: Int64, hi: Int64) {
        cutLines(from, to: to) { line in
            let cells = line.split(separator: ",", omittingEmptySubsequences: false)
            guard col < cells.count, let v = Int64(cells[col].trimmingCharacters(in: .whitespaces)) else { return nil }
            return v >= lo && v < hi
        }
    }
}
