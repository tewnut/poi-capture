import Foundation
import UIKit

/**
 * The parts of a direct upload (the presigned R2 PUTs, the bulk of every ride) sent by a background URLSession, so
 * they go on when the app leaves the screen, the phone locks or iOS suspends the app: iOS sends the files itself and
 * wakes the app when they are done. Each part is first written to its own file (a background upload is always from a
 * file). What each finished part answered (its ETag, or the HTTP code it failed with) is kept on disk, keyed by
 * session and upload, and read by the Uploader, which joins the parts on the server once all have landed.
 *
 * A singleton, created at launch by the app delegate: when iOS relaunches the app in the background to report
 * finished uploads, the session with the same identifier must exist before any screen does.
 */
final class PartUploads: NSObject, URLSessionDataDelegate {
    static let shared = PartUploads()
    static let changed = Notification.Name("PartUploads.changed")
    private static let identifier = "vn.vmaps.quetpho.parts"

    /** What one part answered: an ETag (sent), or the HTTP code it failed with (-1: no answer). */
    struct Result: Codable { var etag: String?; var code: Int }

    /** Given by the app delegate when iOS woke the app for this session's events; called once they are handled. */
    var backgroundCompletion: (() -> Void)?

    private let lock = NSLock()
    private var results: [String: [Int32: Result]] = [:]       // "<session>|<upload>" -> part -> result
    private var flying: [String: Set<Int32>] = [:]              // "<session>|<upload>" -> parts being sent
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        c.allowsCellularAccess = true                           // the Uploader decides when to send at all
        c.timeoutIntervalForResource = 6 * 3600                 // presigned URLs last 6 h
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    private let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("upload-parts")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private let resultsURL: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("part-results.json")

    private override init() {
        super.init()
        try? FileManager.default.createDirectory(at: resultsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: resultsURL), let r = try? JSONDecoder().decode([String: [String: Result]].self, from: d) {
            results = r.mapValues { m in Dictionary(uniqueKeysWithValues: m.compactMap { k, v in Int32(k).map { ($0, v) } }) }
        }
        // parts still on their way since an earlier run of the app
        session.getAllTasks { tasks in
            self.lock.lock()
            for t in tasks { if let (key, part) = Self.parse(t.taskDescription) { self.flying[key, default: []].insert(part) } }
            self.lock.unlock()
        }
    }

    /** Wake-up from iOS: the session exists from here on and its events are delivered. */
    func activate() { _ = session }

    private static func key(_ sessionId: String, _ uploadId: String) -> String { sessionId + "|" + uploadId }

    private static func parse(_ desc: String?) -> (String, Int32)? {
        guard let d = desc, let bar = d.lastIndex(of: "#"), let n = Int32(d[d.index(after: bar)...]) else { return nil }
        return (String(d[..<bar]), n)
    }

    private func partFile(_ key: String, _ part: Int32) -> URL {
        let safe = key.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }
        return dir.appendingPathComponent(String(safe) + "-\(part).part")
    }

    // ---------------------------------------------------------------- the Uploader's side

    /** The parts of this upload being sent now. */
    func inFlight(_ sessionId: String, _ uploadId: String) -> Set<Int32> {
        lock.lock(); defer { lock.unlock() }
        return flying[Self.key(sessionId, uploadId)] ?? []
    }

    /** Takes the answers of finished parts (each is handed over once). */
    func take(_ sessionId: String, _ uploadId: String) -> [Int32: Result] {
        lock.lock()
        let k = Self.key(sessionId, uploadId)
        let r = results.removeValue(forKey: k) ?? [:]
        persist()
        lock.unlock()
        return r
    }

    /** Send one part: [data] is written to its file, then PUT to [url] by iOS. */
    func send(_ sessionId: String, _ uploadId: String, part: Int32, url: URL, data: Data) throws {
        let k = Self.key(sessionId, uploadId)
        let file = partFile(k, part)
        try data.write(to: file, options: .atomic)
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
        r.httpMethod = "PUT"
        let t = session.uploadTask(with: r, fromFile: file)
        t.taskDescription = k + "#\(part)"
        lock.lock(); flying[k, default: []].insert(part); lock.unlock()
        t.resume()
    }

    /** Drop everything of a session's uploads (deleted, or the server forgot the upload). */
    func cancel(_ sessionId: String) {
        session.getAllTasks { tasks in
            for t in tasks where t.taskDescription?.hasPrefix(sessionId + "|") == true { t.cancel() }
        }
        lock.lock()
        for k in results.keys where k.hasPrefix(sessionId + "|") { results.removeValue(forKey: k) }
        for k in flying.keys where k.hasPrefix(sessionId + "|") { flying.removeValue(forKey: k) }
        persist()
        lock.unlock()
        let prefix = String(sessionId.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }) + "_"
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            where f.lastPathComponent.hasPrefix(prefix) { try? FileManager.default.removeItem(at: f) }
    }

    /** Called with the lock held. */
    private func persist() {
        let out = results.mapValues { m in Dictionary(uniqueKeysWithValues: m.map { (String($0.key), $0.value) }) }
        if let d = try? JSONEncoder().encode(out) { try? d.write(to: resultsURL, options: .atomic) }
    }

    // ---------------------------------------------------------------- URLSession

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let (k, part) = Self.parse(task.taskDescription) else { return }
        let http = task.response as? HTTPURLResponse
        let code = error == nil ? (http?.statusCode ?? -1) : -1
        let etag = (200...299).contains(code) ? http?.value(forHTTPHeaderField: "ETag") : nil
        lock.lock()
        flying[k]?.remove(part)
        // a cancelled task (session deleted) leaves no answer
        if (error as? URLError)?.code != .cancelled {
            results[k, default: [:]][part] = Result(etag: (etag?.isEmpty == false) ? etag : nil, code: code)
            persist()
        }
        lock.unlock()
        try? FileManager.default.removeItem(at: partFile(k, part))
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.changed, object: nil)
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

/** iOS hands background upload events to the app delegate (SwiftUI has no other way in). */
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        PartUploads.shared.activate()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        PartUploads.shared.backgroundCompletion = completionHandler
        PartUploads.shared.activate()
    }
}
