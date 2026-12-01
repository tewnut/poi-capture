import CryptoKit
import Foundation
import Shared
import SwiftUI

/**
 * Offline road data on the iPhone (the Android app's RoadSource / RoadPacks): one pack per province, from the catalogue
 * the Android app uses (tools/roadpack, GitHub release "roadpacks"). A pack is kept as its ZIP and read in place
 * (ZipReader); while riding, a cell a pack covers is answered from it (even a cell without road: no network needed),
 * the others from Overpass. Downloads are checked against the catalogue's SHA-256 and opened before they replace a pack.
 */
final class RoadPackStore: ObservableObject {
    static let shared = RoadPackStore()
    static let defaultIndex = "https://github.com/tewnut/poi-capture/releases/download/roadpacks/index.json"

    struct Installed: Identifiable {
        let id: String
        let name: String
        let version: String
        let bytes: Int64
    }

    @Published private(set) var installed: [Installed] = []
    @Published private(set) var catalogue: [PackEntry] = []
    @Published private(set) var downloading: Set<String> = []
    @Published private(set) var fetching = false
    @Published var message: String?

    private var open: [String: (info: PackInfo, zip: ZipReader)] = [:]
    private let lock = NSLock()
    private let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("roadpacks")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private var indexURL: String { UserDefaults.standard.string(forKey: "roadpacks.index") ?? Self.defaultIndex }
    private var cacheFile: URL { dir.appendingPathComponent("index-cache.json") }

    private init() {
        reloadInstalled()
        // the last catalogue fetched: the pack to suggest is known offline too
        if let d = try? Data(contentsOf: cacheFile), let o = jsonObject(String(decoding: d, as: UTF8.self)),
           let url = o["url"] as? String, let body = o["body"] as? String {
            catalogue = PackCatalog.shared.parse(body: body, baseUrl: url)
        }
    }

    private func reloadInstalled() {
        var opened: [String: (info: PackInfo, zip: ZipReader)] = [:]
        var list: [Installed] = []
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            where f.pathExtension == "zip" {
            guard let zip = try? ZipReader(url: f), let header = zip.text("pack.json"), let info = PackInfo.companion.parse(packJson: header) else { continue }
            opened[info.id] = (info, zip)
            let size = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
            list.append(Installed(id: info.id, name: info.name, version: info.version, bytes: size))
        }
        lock.lock(); open = opened; lock.unlock()
        let sorted = list.sorted { $0.name < $1.name }
        if Thread.isMainThread { installed = sorted } else { DispatchQueue.main.async { self.installed = sorted } }
    }

    // ---------------------------------------------------------------- riding

    /**
     * The road data of a cell ("x,y") from an installed pack: its JSON ("" when the pack covers the cell and it has
     * no road) and the source ("pack:<id>@<version>"); nil when no pack covers the cell (then: Overpass).
     */
    func cell(_ cell: String) -> (json: String, source: String)? {
        lock.lock()
        let packs = Array(open.values)
        lock.unlock()
        guard let p = packs.first(where: { $0.info.covers(cell: cell) }) else { return nil }
        let name = p.info.entryName(cell: cell)
        if !p.zip.contains(name) { return ("", p.info.source) }
        guard let text = p.zip.text(name) else { return nil }       // unreadable: ask Overpass
        return (text, p.info.source)
    }

    /** A pack covers this position (no network needed for its road names). */
    func covers(lat: Double, lon: Double) -> Bool { cell(RideRoads.shared.cellOf(lat: lat, lon: lon)) != nil }

    // ---------------------------------------------------------------- catalogue

    func suggest(lat: Double, lon: Double) -> PackEntry? { PackCatalog.shared.suggest(list: catalogue, lat: lat, lon: lon) }

    var updates: [PackEntry] {
        PackCatalog.shared.updates(installed: Dictionary(uniqueKeysWithValues: installed.map { ($0.id, $0.version) }), catalogue: catalogue)
    }

    @MainActor
    func refreshCatalogue() async {
        guard !fetching, let url = URL(string: indexURL) else { return }
        fetching = true
        defer { fetching = false }
        do {
            var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            r.setValue(DeviceInfo.appVersion.isEmpty ? "Quet Pho" : "Quet Pho/\(DeviceInfo.appVersion)", forHTTPHeaderField: "User-Agent")
            let (data, resp) = try await URLSession.shared.data(for: r)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                message = PackCatalog.shared.error(code: Int32(code), url: indexURL) == "notPublished"
                    ? NSLocalizedString("The road data catalogue is not published yet.", comment: "")
                    : String(format: NSLocalizedString("The road data catalogue answered HTTP %d", comment: ""), code)
                return
            }
            let body = String(decoding: data, as: UTF8.self)
            let list = PackCatalog.shared.parse(body: body, baseUrl: indexURL)
            if list.isEmpty { message = NSLocalizedString("The road data catalogue is empty or unreadable.", comment: ""); return }
            catalogue = list
            message = nil
            if let cache = try? JSONSerialization.data(withJSONObject: ["url": indexURL, "body": body]) { try? cache.write(to: cacheFile, options: .atomic) }
        } catch {
            message = String(format: NSLocalizedString("Could not load the road data catalogue: %@", comment: ""), error.localizedDescription)
        }
    }

    // ---------------------------------------------------------------- download, install, delete

    @MainActor
    func download(_ e: PackEntry) async {
        guard !downloading.contains(e.id), let url = URL(string: e.url) else { return }
        downloading.insert(e.id)
        defer { downloading.remove(e.id) }
        do {
            let (got, resp) = try await URLSession.shared.download(from: url)
            // into our own folder at once (the system's temporary file may go)
            let tmp = dir.appendingPathComponent(".\(e.id).part")
            try? FileManager.default.removeItem(at: tmp)
            try FileManager.default.moveItem(at: got, to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard (200...299).contains(code) else {
                message = String(format: NSLocalizedString("Download of %@ failed: HTTP %d", comment: ""), e.name, code)
                return
            }
            let id = e.id, sha = e.sha256.lowercased()
            let problem: String? = await Task.detached { () -> String? in
                if !sha.isEmpty {
                    guard let data = try? Data(contentsOf: tmp, options: .alwaysMapped) else { return "unreadable" }
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    if digest != sha { return "checksum" }
                }
                return RoadPackStore.shared.install(tmp, expectedId: id)
            }.value
            if let problem {
                message = problem == "checksum"
                    ? String(format: NSLocalizedString("The download of %@ is damaged (checksum): try again.", comment: ""), e.name)
                    : String(format: NSLocalizedString("%@ is not usable: %@", comment: ""), e.name, problem)
            } else {
                message = String(format: NSLocalizedString("%@ road data installed", comment: ""), e.name)
            }
        } catch {
            message = String(format: NSLocalizedString("Download of %@ failed: %@", comment: ""), e.name, error.localizedDescription)
        }
    }

    /** Open [file] as a pack and put it in place of the one with its id; nil when installed, else why not. */
    func install(_ file: URL, expectedId: String?) -> String? {
        guard let zip = try? ZipReader(url: file), let header = zip.text("pack.json") else { return "not a ZIP with pack.json" }
        if let p = PackInfo.companion.problem(packJson: header) { return p }
        guard let info = PackInfo.companion.parse(packJson: header) else { return "unreadable pack.json" }
        if let expectedId, info.id != expectedId { return "the file is pack \(info.id), not \(expectedId)" }
        let dest = dir.appendingPathComponent("\(info.id).zip")
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                _ = try FileManager.default.replaceItemAt(dest, withItemAt: file)
            } else {
                try FileManager.default.moveItem(at: file, to: dest)
            }
        } catch {
            return error.localizedDescription
        }
        reloadInstalled()
        return nil
    }

    func delete(_ id: String) {
        lock.lock(); open.removeValue(forKey: id); lock.unlock()
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(id).zip"))
        reloadInstalled()
    }
}

/** Settings → Dữ liệu đường offline: the province's pack (suggested where the phone is), the others, updates, delete. */
struct RoadPacksView: View {
    @ObservedObject private var packs = RoadPackStore.shared
    @EnvironmentObject var location: LocationService
    @State private var confirmDelete: RoadPackStore.Installed?

    var body: some View {
        List {
            Section(footer: Text("Road names while riding come from these packs, without network; elsewhere from OpenStreetMap online. Data © OpenStreetMap contributors (ODbL).")) {
                if let m = packs.message { Text(m).font(.footnote) }
                if let s = suggested, !packs.installed.contains(where: { $0.id == s.id }) {
                    row(s, suggested: true)
                }
            }
            if !packs.installed.isEmpty {
                Section(header: Text("On this iPhone")) {
                    ForEach(packs.installed) { p in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(p.name).font(.headline)
                                Text("\(p.version) · \(ByteCountFormatter.string(fromByteCount: p.bytes, countStyle: .file))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let u = packs.updates.first(where: { $0.id == p.id }) {
                                Button(packs.downloading.contains(p.id) ? NSLocalizedString("Downloading…", comment: "") : NSLocalizedString("Update", comment: "")) {
                                    Task { await packs.download(u) }
                                }
                                .buttonStyle(.bordered).disabled(packs.downloading.contains(p.id))
                            }
                        }
                        .swipeActions { Button(NSLocalizedString("Delete", comment: ""), role: .destructive) { confirmDelete = p } }
                    }
                    if packs.updates.count > 1 {
                        Button("Update all") { Task { for u in packs.updates { await packs.download(u) } } }
                    }
                }
            }
            Section(header: Text("Other provinces")) {
                if packs.catalogue.isEmpty {
                    Text(packs.fetching ? NSLocalizedString("Loading the list…", comment: "") : NSLocalizedString("The list is not loaded.", comment: ""))
                        .foregroundStyle(.secondary)
                }
                ForEach(packs.catalogue.filter { e in !packs.installed.contains(where: { $0.id == e.id }) && e.id != suggested?.id }, id: \.id) { e in
                    row(e, suggested: false)
                }
            }
        }
        .navigationTitle("Offline road data")
        .refreshable { await packs.refreshCatalogue() }
        .task { await packs.refreshCatalogue() }
        .alert(String(format: NSLocalizedString("Delete %@?", comment: ""), confirmDelete?.name ?? ""),
               isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button(NSLocalizedString("Delete", comment: ""), role: .destructive) { if let p = confirmDelete { packs.delete(p.id) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Road names come from OpenStreetMap online again there.")
        }
    }

    private var suggested: PackEntry? {
        guard let f = location.fix else { return nil }
        return packs.suggest(lat: f.coordinate.latitude, lon: f.coordinate.longitude)
    }

    private func row(_ e: PackEntry, suggested: Bool) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(e.name).font(.headline)
                Text("\(suggested ? NSLocalizedString("Where you are", comment: "") + " · " : "")\(e.version) · \(ByteCountFormatter.string(fromByteCount: e.bytes, countStyle: .file))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(packs.downloading.contains(e.id) ? NSLocalizedString("Downloading…", comment: "") : NSLocalizedString("Download", comment: "")) {
                Task { await packs.download(e) }
            }
            .buttonStyle(.borderedProminent).disabled(packs.downloading.contains(e.id))
        }
    }
}
