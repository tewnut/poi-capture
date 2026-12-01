import Foundation
import Network
import Shared
import UIKit

/**
 * Sending rides to the team's server (server/README.md), as the Android app does (capture/UploadWork.kt):
 * - the server address and the access token come from the setup QR (`<endpoint>#token=…&name=…`) or are typed; the
 *   token lives in the Keychain (this device only), never in an export;
 * - each ride's zip (the same zip as Send) goes straight to R2 ("Direct uploads": the server hands out presigned
 *   part URLs, 4 parts at once, each part's ETag kept so a restart sends only what is missing, then the server joins
 *   them); a server without direct uploads (a plain tus server: 404 / 501) gets a tus 1.0 upload (POST, then PATCH
 *   in 8 MiB chunks, resumed from HEAD's Upload-Offset);
 * - the same metadata keys as Android (shared SweepExport.uploadMetadata), `X-Client` naming the app and the phone;
 * - automatically after a ride ends (on Wi-Fi only, unless the rider asked otherwise), never while recording, with
 *   retries; uploaded = sent, and the ride is removed from the phone once the server holds every byte (an option).
 * The parts go by a background URLSession (PartUploads): they keep going when the app leaves the screen or the phone
 * locks. Building the zip and joining the parts need the app running: a ride whose zip is not built yet starts the
 * next time the app is open, and the parts sent while it slept are joined at the next opening (or while it still runs
 * in the background).
 */
final class Uploader: ObservableObject {
    static let defaultURL = "https://poi-uploader.4hum.ai/files/"

    struct Record: Codable {
        var status = "none"           // none | queued | uploading | done | failed
        var error: String?
        var size: Int64 = 0
        var sent: Int64 = 0
        var direct: String?           // shared DirectState JSON, once the server opened a direct upload
        var tusUrl: String?           // a tus upload's address (fallback)
        var uploadedMs: Int64?
        var manual = false
        var attempts = 0
        var metadata: [String: String]?
        var location: String?
        /** Why it failed when the rider has to act: "auth" (a new access key) or "noSpace" (free some room). */
        var problem: String?
    }

    /** Not enough free space to build the ride's zip (ride + 5 % + 64 MiB, Android UploadRules.roomNeeded). */
    struct NoSpace: Error, LocalizedError {
        var errorDescription: String? { NSLocalizedString("Not enough free space on the iPhone to prepare the upload", comment: "") }
    }

    struct HttpError: Error, LocalizedError {
        let code: Int
        let what: String
        var errorDescription: String? { "\(what): HTTP \(code)" }
        /** 401 / 403: the token; 413: too large; 400 / 405: the server does not do this. */
        var permanent: Bool { [400, 401, 403, 405, 413].contains(code) }
    }

    private struct Recording: Error {}

    @Published var url: String { didSet { UserDefaults.standard.set(url, forKey: "upload.url") } }
    @Published var token: String { didSet { Keychain.set("token", token) } }
    @Published var tokenName: String { didSet { UserDefaults.standard.set(tokenName, forKey: "upload.tokenName") } }
    @Published var auto: Bool { didSet { UserDefaults.standard.set(auto, forKey: "upload.auto") } }
    @Published var wifiOnly: Bool { didSet { UserDefaults.standard.set(wifiOnly, forKey: "upload.wifiOnly") } }
    @Published var removeAfter: Bool { didSet { UserDefaults.standard.set(removeAfter, forKey: "upload.removeAfter") } }
    @Published private(set) var records: [String: Record] = [:]
    @Published private(set) var onWifi = false
    @Published private(set) var online = false

    /** A ride is being recorded: no upload meanwhile (its camera, GPS and disk come first). */
    var recording = false { didSet { if !recording { kick() } } }

    weak var store: SessionStore?
    private var working = false
    private let monitor = NWPathMonitor()
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        let d = UserDefaults.standard
        url = d.string(forKey: "upload.url") ?? Self.defaultURL
        token = Keychain.get("token") ?? ""
        tokenName = d.string(forKey: "upload.tokenName") ?? ""
        auto = d.object(forKey: "upload.auto") as? Bool ?? true
        wifiOnly = d.object(forKey: "upload.wifiOnly") as? Bool ?? true
        removeAfter = d.object(forKey: "upload.removeAfter") as? Bool ?? true
        if let data = d.data(forKey: "upload.records"), let r = try? JSONDecoder().decode([String: Record].self, from: data) { records = r }
        // an upload cut off when the app was closed goes on
        for (id, r) in records where r.status == "uploading" { records[id]?.status = "queued" }
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.online = path.status == .satisfied
                self?.onWifi = path.status == .satisfied && !path.isExpensive
                self?.kick()
            }
        }
        monitor.start(queue: DispatchQueue(label: "upload.network"))
        NotificationCenter.default.addObserver(forName: PartUploads.changed, object: nil, queue: .main) { [weak self] _ in self?.kick() }
        // going to the background: the running pass hands the remaining parts to iOS (partWindow), in the time iOS gives
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.kick()
        }
    }

    var configured: Bool { Cloud.shared.configured(url: url, token: token) }
    var endpoint: String? { Cloud.shared.endpoint(typed: url) }

    private var client: String {
        Cloud.shared.clientHeader(version: DeviceInfo.appVersion, system: DeviceInfo.systemVersion, model: DeviceInfo.model)
    }

    func record(_ id: String) -> Record { records[id] ?? Record() }

    private func save(_ id: String, _ change: (inout Record) -> Void) {
        var r = records[id] ?? Record()
        change(&r)
        records[id] = r
        if let data = try? JSONEncoder().encode(records) { UserDefaults.standard.set(data, forKey: "upload.records") }
    }

    /** Apply a setup QR / link. Returns nil when it was used, else what is wrong ("notHttp" | "noToken"). */
    func apply(setup text: String) -> String? {
        let s = Cloud.shared.parseSetup(text: text)
        if let p = s.problem { return p }
        url = s.endpoint
        token = s.token
        tokenName = s.name ?? ""
        retryAuthFailed()
        kick()
        return nil
    }

    // ---------------------------------------------------------------- queue

    /** Queue a session's upload. [manual]: the rider tapped Upload, so any network will do. */
    func enqueue(_ id: String, manual: Bool) {
        guard configured, record(id).status != "done" else { return }
        save(id) { $0.status = "queued"; $0.error = nil; $0.problem = nil; $0.manual = manual || $0.manual; if manual { $0.attempts = 0 } }
        kick()
    }

    /** A ride ended: upload it when the rider asked for automatic uploads. */
    func rideEnded(_ id: String) {
        if configured && auto { enqueue(id, manual: false) }
    }

    /** The session is deleted: forget its upload (what is on the server stays). */
    func forget(_ id: String) {
        PartUploads.shared.cancel(id)
        records.removeValue(forKey: id)
        if let data = try? JSONEncoder().encode(records) { UserDefaults.standard.set(data, forKey: "upload.records") }
        try? FileManager.default.removeItem(at: zipURL(id))
    }

    private func zipURL(_ id: String) -> URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("uploads")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("\(id).zip")
    }

    private func allowed(_ r: Record) -> Bool { online && (r.manual || !wifiOnly || onWifi) }

    /** Start the worker when there is something to send and nothing stops it. */
    func kick() {
        guard !working, !recording, configured, store != nil else { return }
        guard records.contains(where: { $0.value.status == "queued" && allowed($0.value) }) else { return }
        working = true
        beginBackground()
        Task { await self.work() }
    }

    private func work() async {
        while true {
            let next: String? = await MainActor.run {
                if self.recording { return nil }
                return self.records.first(where: { $0.value.status == "queued" && self.allowed($0.value) })?.key
            }
            guard let id = next else { break }
            await upload(id)
        }
        await MainActor.run {
            self.working = false
            self.endBackground()
        }
    }

    private func beginBackground() {
        if bgTask != .invalid { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "upload") { [weak self] in self?.endBackground() }
    }

    private func endBackground() {
        if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
    }

    // ---------------------------------------------------------------- one upload

    private func upload(_ id: String) async {
        let rec = await MainActor.run { self.record(id) }
        let endpoint: String? = await MainActor.run { self.endpoint }
        guard let store = self.store, let endpoint else { return }
        guard let session = store.load(id) else { await MainActor.run { self.forget(id) }; return }
        // a street ride over several streets is cut into one ride per street before anything is sent (not once an
        // upload of it has started: that one goes on as it is); each part is then uploaded on its own
        if rec.direct == nil && rec.tusUrl == nil && !FileManager.default.fileExists(atPath: zipURL(id).path)
            && session.isSweep && session.parentId == nil {
            let parts = RideSplitter.split(store: store, sessionId: id, noStreet: NSLocalizedString("No street name", comment: ""))
            if !parts.isEmpty {
                await MainActor.run {
                    store.reload()
                    self.forget(id)
                    for p in parts { self.enqueue(p, manual: rec.manual) }
                }
                return
            }
        }
        await MainActor.run { self.save(id) { $0.status = "uploading" } }
        do {
            let zip = zipURL(id)
            var size = (try? FileManager.default.attributesOfItem(atPath: zip.path)[.size] as? NSNumber)?.int64Value ?? -1
            var meta = rec.metadata
            // the zip of an earlier attempt goes on as it is; otherwise build it (the same zip as Send)
            if size < 0 || meta == nil || size != rec.size {
                let need = store.bytes(id) + store.bytes(id) / 20 + (64 << 20)
                let room = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                if let free = room?.volumeAvailableCapacityForImportantUsage, free < need { throw NoSpace() }
                let ex = try store.exportZip(session, to: zip)
                size = (try? FileManager.default.attributesOfItem(atPath: zip.path)[.size] as? NSNumber)?.int64Value ?? 0
                let m = SweepExport.shared.uploadMetadata(manifest: ex.manifest, fileName: ex.fileName, trackLines: ex.trackLines)
                meta = m
                let s = size
                await MainActor.run { self.save(id) { $0.size = s; $0.sent = 0; $0.direct = nil; $0.tusUrl = nil; $0.metadata = m } }
            }
            let metadata = meta ?? [:]
            let current = await MainActor.run { self.record(id) }
            var location: String
            if current.tusUrl == nil, let d = try await direct(id, endpoint: endpoint, zip: zip, size: size, metadata: metadata, saved: current.direct) {
                location = d
            } else {
                location = try await tus(id, endpoint: endpoint, zip: zip, size: size, metadata: metadata)
            }
            if let u = URL(string: location, relativeTo: URL(string: endpoint)) { location = u.absoluteString }
            let loc = location
            let total = size
            await MainActor.run {
                self.save(id) { $0.status = "done"; $0.error = nil; $0.problem = nil; $0.sent = total; $0.uploadedMs = nowMs(); $0.location = loc; $0.direct = nil }
                store.markUploaded(id)
            }
            try? FileManager.default.removeItem(at: zip)
            // free the phone: only once the server says it holds every byte, and never while recording
            let remove = await MainActor.run { self.removeAfter && !self.recording }
            if remove, (try? await offset(loc)) == total {
                await MainActor.run {
                    store.delete(id)
                    self.forget(id)
                }
            }
        } catch is Recording {
            await MainActor.run { self.save(id) { $0.status = "queued" } }
        } catch {
            let http = error as? HttpError
            let msg = error.localizedDescription
            // what the rider has to fix (a new access key, room on the phone): trying again won't do
            let problem: String? = (http?.code == 401 || http?.code == 403) ? "auth" : (error is NoSpace ? "noSpace" : nil)
            let permanent = http?.permanent == true || problem != nil
            await MainActor.run {
                self.save(id) { r in
                    if http?.code == 404 || http?.code == 409 { r.direct = nil; r.tusUrl = nil; PartUploads.shared.cancel(id) }   // the server forgot it: start again
                    r.attempts += 1
                    r.error = msg
                    r.problem = problem
                    r.status = (permanent || r.attempts >= 6) ? "failed" : "queued"
                }
            }
            if !permanent {
                let attempts = await MainActor.run { self.record(id).attempts }
                if attempts < 6 {
                    let wait = min(600.0, 30.0 * pow(2.0, Double(attempts - 1)))
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                }
            }
        }
    }

    private func checkRecording() async throws {
        if await MainActor.run(body: { self.recording }) { throw Recording() }
    }

    // ---------------------------------------------------------------- HTTP

    private func request(_ url: URL, _ method: String, auth: Bool = true, timeout: TimeInterval = 30) -> URLRequest {
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        r.httpMethod = method
        if auth {
            r.setValue("1.0.0", forHTTPHeaderField: "Tus-Resumable")
            if let a = Cloud.shared.authHeader(token: token) { r.setValue(a, forHTTPHeaderField: "Authorization") }
            r.setValue(client, forHTTPHeaderField: "X-Client")
        }
        return r
    }

    private func postJson(_ endpoint: String, _ path: String, _ body: String, _ what: String) async throws -> (Int, Data) {
        guard let s = Cloud.shared.directUrl(endpoint: endpoint, path: path), let u = URL(string: s) else { throw HttpError(code: 400, what: what) }
        var r = request(u, "POST")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.httpBody = Data(body.utf8)
        let (data, resp) = try await URLSession.shared.data(for: r)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private func readPart(_ zip: URL, offset: Int64, length: Int64) throws -> Data {
        let h = try FileHandle(forReadingFrom: zip)
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(offset))
        let d = h.readData(ofLength: Int(length))
        if Int64(d.count) != length { throw CocoaError(.fileReadCorruptFile) }
        return d
    }

    /**
     * A direct upload; returns the upload's address at the tus endpoint, or nil when the server has no direct
     * uploads (then tus is used).
     */
    private func direct(_ id: String, endpoint: String, zip: URL, size: Int64, metadata: [String: String], saved: String?) async throws -> String? {
        var state: DirectState
        var urls: [Int32: String] = [:]
        if let s = saved, let d = Direct.shared.state(json: s), d.size == size {
            state = d
        } else {
            let (code, data) = try await postJson(endpoint, "", Direct.shared.createBody(size: size, metadata: metadata), "direct")
            if code == 404 || code == 501 { return nil }
            guard (200...299).contains(code) else { throw HttpError(code: code, what: "direct") }
            let body = String(data: data, encoding: .utf8) ?? ""
            guard let d = Direct.shared.parseCreate(body: body) else { throw HttpError(code: 502, what: "direct") }
            state = d
            for u in Direct.shared.parseUrls(body: body) { urls[u.part] = u.url }
            let j = d.toJson()
            await MainActor.run { self.save(id) { $0.direct = j; $0.sent = 0 } }
        }
        // the parts go by the background session (PartUploads): 4 at a time on screen; once the app is in the
        // background as many as there is room for, so iOS can send them all while the app sleeps
        let bg = PartUploads.shared
        var tries: [Int32: Int] = [:]
        while true {
            for (n, r) in bg.take(id, state.id) {
                if let e = r.etag { state = state.withEtag(part: n, etag: e); tries[n] = nil; continue }
                if r.code == 404 { bg.cancel(id); throw HttpError(code: 404, what: "part") }   // R2 forgot the upload: start again
                if r.code == 403 { urls[n] = nil }                                             // the URL expired: ask again
                tries[n, default: 0] += 1
                if tries[n, default: 0] > 4 { throw HttpError(code: r.code, what: "part") }
            }
            let j = state.toJson()
            let sent = state.sent
            await MainActor.run { self.save(id) { $0.direct = j; $0.sent = sent } }
            if state.done { break }
            try await checkRecording()
            let flying = bg.inFlight(id, state.id)
            let pending = state.pending.map { $0.int32Value }.filter { !flying.contains($0) }
            let partSize = state.partSize
            let window = await MainActor.run { self.partWindow(partSize: partSize) }
            let next = Array(pending.prefix(max(0, window - flying.count)))
            let missing = next.filter { urls[$0] == nil }
            if !missing.isEmpty {
                let ask = Array(pending.filter { urls[$0] == nil }.prefix(200)).map { KotlinInt(value: $0) }
                let (code, data) = try await postJson(endpoint, "/\(state.id)/urls", Direct.shared.urlsBody(parts: ask), "direct urls")
                guard (200...299).contains(code) else { throw HttpError(code: code, what: "direct urls") }
                for u in Direct.shared.parseUrls(body: String(data: data, encoding: .utf8) ?? "") { urls[u.part] = u.url }
            }
            for n in next {
                guard let us = urls[n], let u = URL(string: us) else { continue }
                let data = try readPart(zip, offset: state.start(part: n), length: state.length(part: n))
                try bg.send(id, state.id, part: n, url: u, data: data)
            }
            // look again in a moment (a part landing also posts PartUploads.changed, which kicks a new pass)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        let (code, _) = try await postJson(endpoint, "/\(state.id)/complete", state.completeBody(), "direct complete")
        guard (200...299).contains(code) else { throw HttpError(code: code, what: "direct complete") }
        return state.location
    }

    /**
     * How many parts may be on their way at once: 4 while the app is on screen; in the background as many as free
     * space allows (each part is a file until it is sent), so iOS goes on without the app.
     */
    private func partWindow(partSize: Int64) -> Int {
        guard UIApplication.shared.applicationState == .background else { return 4 }
        let room = try? FileManager.default.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let free = room?.volumeAvailableCapacityForImportantUsage ?? 0
        let fit = partSize > 0 ? Int(max(0, free - (256 << 20)) / partSize) : 4
        return min(200, max(4, fit))
    }

    /** A tus 1.0 upload (POST, then PATCH in 8 MiB chunks), resumed from the server's offset. */
    private func tus(_ id: String, endpoint: String, zip: URL, size: Int64, metadata: [String: String]) async throws -> String {
        guard let base = URL(string: endpoint) else { throw HttpError(code: 400, what: "tus") }
        var location = await MainActor.run { self.record(id).tusUrl }
        if location == nil {
            var r = request(base, "POST")
            r.setValue(String(size), forHTTPHeaderField: "Upload-Length")
            r.setValue(Cloud.shared.tusMetadata(meta: metadata), forHTTPHeaderField: "Upload-Metadata")
            let (_, resp) = try await URLSession.shared.data(for: r)
            let http = resp as? HTTPURLResponse
            guard let h = http, (200...299).contains(h.statusCode), let loc = h.value(forHTTPHeaderField: "Location"),
                  let u = URL(string: loc, relativeTo: base) else { throw HttpError(code: http?.statusCode ?? 0, what: "tus create") }
            let s = u.absoluteString
            location = s
            await MainActor.run { self.save(id) { $0.tusUrl = s } }
        }
        guard let loc = location else { throw HttpError(code: 400, what: "tus") }
        var at = try await offset(loc) ?? 0
        while at < size {
            try await checkRecording()
            guard let u = URL(string: loc) else { throw HttpError(code: 400, what: "tus") }
            let n = min(Int64(8 << 20), size - at)
            let data = try readPart(zip, offset: at, length: n)
            var r = request(u, "PATCH", timeout: 120)
            r.setValue(String(at), forHTTPHeaderField: "Upload-Offset")
            r.setValue("application/offset+octet-stream", forHTTPHeaderField: "Content-Type")
            let (_, resp) = try await URLSession.shared.upload(for: r, from: data)
            let h = resp as? HTTPURLResponse
            guard let h, (200...299).contains(h.statusCode) else { throw HttpError(code: h?.statusCode ?? 0, what: "PATCH") }
            at = Int64(h.value(forHTTPHeaderField: "Upload-Offset") ?? "") ?? (at + n)
            let sent = at
            await MainActor.run { self.save(id) { $0.sent = sent } }
        }
        return loc
    }

    /** HEAD: the server's offset for an upload; nil when it does not know it (any more). */
    private func offset(_ location: String) async throws -> Int64? {
        guard let u = URL(string: location) else { return nil }
        let (_, resp) = try await URLSession.shared.data(for: request(u, "HEAD"))
        guard let h = resp as? HTTPURLResponse else { return nil }
        if h.statusCode == 404 || h.statusCode == 410 { return nil }
        guard (200...299).contains(h.statusCode) else { throw HttpError(code: h.statusCode, what: "HEAD") }
        return Int64(h.value(forHTTPHeaderField: "Upload-Offset") ?? "")
    }

    /** The access key works again (a good connection test, a new setup QR): rides refused for it are queued again. */
    func retryAuthFailed() {
        for (id, r) in records where r.status == "failed" && r.problem == "auth" { enqueue(id, manual: r.manual) }
    }

    // ---------------------------------------------------------------- the state a ride summary shows

    enum Line: Equatable { case noToken, notSent, waiting, wifi, sending(Int), sent, failed(String?, auth: Bool, noSpace: Bool) }

    /**
     * The upload of one ride as the summary and the list show it (Android RideUpload.of): sent when the server has it
     * or the ride was removed from the phone after it; a queued upload with an error counts as failed (it tries again
     * by itself, Try again sends now).
     */
    func line(_ id: String, exists: Bool) -> Line {
        let r = record(id)
        if !exists || r.status == "done" { return .sent }
        if !configured { return .noToken }
        let pct = r.size > 0 ? Int(min(100, max(0, r.sent * 100 / r.size))) : 0
        switch r.status {
        case "uploading": return .sending(pct)
        case "failed": return .failed(r.error, auth: r.problem == "auth", noSpace: r.problem == "noSpace")
        case "queued":
            if r.error != nil { return .failed(r.error, auth: r.problem == "auth", noSpace: r.problem == "noSpace") }
            if !r.manual && wifiOnly && !onWifi { return .wifi }
            return .waiting
        default: return .notSent
        }
    }

    /**
     * A ride cut into parts at upload (or not): its parts' lines as one, the least advanced first (Android
     * RideUpload.of): a failure, then sending (bytes over the parts), Wi-Fi, waiting, not sent; sent only when all are.
     */
    func line(ride id: String, parts: [String], exists: Bool) -> Line {
        if parts.isEmpty { return line(id, exists: exists) }
        let lines = parts.map { line($0, exists: true) }
        if let f = lines.first(where: { if case .failed = $0 { return true }; return false }) { return f }
        if lines.contains(where: { if case .sending = $0 { return true }; return false }) {
            let recs = parts.map { record($0) }.filter { $0.size > 0 }
            let total = recs.reduce(Int64(0)) { $0 + $1.size }
            let done = recs.reduce(Int64(0)) { $0 + ($1.status == "done" ? $1.size : min($1.sent, $1.size)) }
            return .sending(total > 0 ? Int(done * 100 / total) : 0)
        }
        for k in [Line.wifi, .waiting, .noToken, .notSent] where lines.contains(k) { return k }
        return .sent
    }

    // ---------------------------------------------------------------- connection test (Settings)

    /** GET /me with the token: who it is and whether it may send rides, in words for the settings page. */
    func test() async -> String {
        guard let e = endpoint, let me = Cloud.shared.meUrl(endpoint: e), let u = URL(string: me) else {
            return NSLocalizedString("Enter an address starting with http:// or https://", comment: "")
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: request(u, "GET", timeout: 15))
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 { return String(format: NSLocalizedString("The server refused the token (HTTP %d)", comment: ""), code) }
            guard (200...299).contains(code) else { return String(format: NSLocalizedString("The server answered HTTP %d", comment: ""), code) }
            guard let who = Cloud.shared.parseMe(body: String(data: data, encoding: .utf8)) else {
                return NSLocalizedString("This address answers, but it is not a Quét Phố server", comment: "")
            }
            if !who.canUpload { return NSLocalizedString("This token cannot send rides: ask for one with Send rides", comment: "") }
            await MainActor.run { self.retryAuthFailed() }
            return String(format: NSLocalizedString("Connected as %@", comment: ""), who.name)
        } catch {
            return String(format: NSLocalizedString("Could not reach the server: %@", comment: ""), error.localizedDescription)
        }
    }
}
