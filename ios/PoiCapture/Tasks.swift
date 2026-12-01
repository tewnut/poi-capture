import Foundation
import Shared
import SwiftUI
import UniformTypeIdentifiers

/**
 * The Reviewer's site tasks on this phone ("Việc cần làm", as Android's FieldTaskStore): imported from the Reviewer's
 * export (poi-tasks/1), kept in Documents/tasks.json with the shared rules (SiteTasks). A Place capture finished within
 * 25 m of an open task does it (the place carries taskId); a ride discarded or deleted unsent opens its tasks again.
 */
final class TaskStore: ObservableObject {
    /** A Place capture finished this close to an open task does it (shared SiteTasks.NEAR_M). */
    static let nearM = 25.0

    @Published private(set) var tasks: [SiteTask] = []

    private let url: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("tasks.json")

    init() { tasks = SiteTasks.shared.decode(text: try? String(contentsOf: url, encoding: .utf8)) }

    private func save(_ t: [SiteTask]) {
        tasks = t
        try? SiteTasks.shared.encode(tasks: t).write(to: url, atomically: true, encoding: .utf8)
    }

    var openTasks: [SiteTask] { tasks.filter { $0.state == "open" } }
    var closedTasks: [SiteTask] { tasks.filter { $0.state != "open" } }

    /** Import an exported tasks file: how many tasks it holds, nil when it is not one. */
    func importFile(_ text: String) -> Int? {
        guard let new = SiteTasks.shared.parse(text: text) else { return nil }
        save(SiteTasks.shared.merge(old: tasks, new: new))
        return new.count
    }

    /** Done / skipped / open again; [by] = "<place> in <session>" for a Place capture, "contributor" by hand. */
    func set(_ id: String, _ state: String, by: String?) {
        let now = ISO8601DateFormatter().string(from: Date())
        save(SiteTasks.shared.set(tasks: tasks, id: id, state: state, nowIso: state == "open" ? nil : now, by: by))
    }

    func nearestOpen(lat: Double, lon: Double, withinM: Double = TaskStore.nearM) -> SiteTask? {
        SiteTasks.shared.nearestOpen(tasks: tasks, lat: lat, lon: lon, withinM: withinM)
    }

    func distanceM(_ t: SiteTask, lat: Double, lon: Double) -> Double { SiteTasks.shared.distanceM(t: t, lat: lat, lon: lon) }

    /** The ride is gone (discarded, or deleted unsent): what a Place capture of it did is to do again. */
    func reopenBy(_ sessionId: String) { save(SiteTasks.shared.reopenBy(tasks: tasks, sessionId: sessionId)) }

    func clear() {
        save([])
        try? FileManager.default.removeItem(at: url)
    }
}

/** Settings → Việc cần làm: import the Reviewer's export, see what to do (nearest first), done / skip / do again. */
struct TasksView: View {
    @EnvironmentObject var tasks: TaskStore
    @EnvironmentObject var location: LocationService
    @State private var importing = false
    @State private var message: String?
    @State private var confirmClear = false

    var body: some View {
        List {
            Section(footer: Text(String(format: NSLocalizedString("A Place capture finished within %d m of a task completes it.", comment: ""),
                                        Int(TaskStore.nearM)))) {
                Text("Places the reviewer wants checked on site. Export them from Quét Phố Reviewer (Tasks → Export), send the file to this phone and import it here.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button { importing = true } label: { Label("Import tasks file", systemImage: "square.and.arrow.down") }
                if let message { Text(message).font(.footnote) }
            }
            if tasks.tasks.isEmpty {
                Text("No tasks on this phone.").foregroundStyle(.secondary)
            } else {
                Section(header: Text(String(format: NSLocalizedString("%d to do · %d done or skipped", comment: ""),
                                            tasks.openTasks.count, tasks.closedTasks.count))) {
                    ForEach(sortedOpen, id: \.id) { t in
                        row(t)
                            .swipeActions(edge: .trailing) {
                                Button("Done") { tasks.set(t.id, "done", by: "contributor") }.tint(.green)
                                Button("Skip") { tasks.set(t.id, "skipped", by: "contributor") }.tint(.gray)
                            }
                    }
                }
                if !tasks.closedTasks.isEmpty {
                    Section {
                        ForEach(tasks.closedTasks, id: \.id) { t in
                            row(t).foregroundStyle(.secondary)
                                .swipeActions(edge: .trailing) { Button("To do again") { tasks.set(t.id, "open", by: nil) }.tint(.blue) }
                        }
                    }
                }
                Section {
                    Button("Remove all", role: .destructive) { confirmClear = true }
                }
            }
        }
        .navigationTitle("Tasks")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json, UTType(filenameExtension: "geojson") ?? .json, .data]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let text = try? String(contentsOf: url, encoding: .utf8), let n = tasks.importFile(text) {
                message = String(format: NSLocalizedString("%d tasks imported", comment: ""), n)
            } else {
                message = NSLocalizedString("This is not a tasks file. In Quét Phố Reviewer, open Tasks and press Export.", comment: "")
            }
        }
        .alert("Remove all tasks?", isPresented: $confirmClear) {
            Button("Remove all", role: .destructive) { tasks.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The task list leaves this phone. Your rides and photos stay.")
        }
    }

    /** Nearest first when the phone has a position. */
    private var sortedOpen: [SiteTask] {
        guard let f = location.fix else { return tasks.openTasks }
        return tasks.openTasks.sorted {
            tasks.distanceM($0, lat: f.coordinate.latitude, lon: f.coordinate.longitude)
                < tasks.distanceM($1, lat: f.coordinate.latitude, lon: f.coordinate.longitude)
        }
    }

    private func row(_ t: SiteTask) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(t.name.isEmpty ? NSLocalizedString("Unnamed place", comment: "") : t.name).font(.headline)
                Spacer()
                Text(NSLocalizedString(t.type == "verify_removal" ? "Is it gone?" : "Visit", comment: ""))
                    .font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(t.type == "verify_removal" ? Color.orange.opacity(0.2) : Color.blue.opacity(0.15), in: Capsule())
            }
            if !t.why.isEmpty { Text(t.why).font(.subheadline).foregroundStyle(.secondary) }
            HStack {
                if let f = location.fix {
                    Text(String(format: NSLocalizedString("%d m away", comment: ""),
                                Int(tasks.distanceM(t, lat: f.coordinate.latitude, lon: f.coordinate.longitude).rounded())))
                }
                if t.state != "open" { Text(NSLocalizedString(t.state == "done" ? "done" : "skipped", comment: "")) }
                Spacer()
                Link(NSLocalizedString("Directions", comment: ""),
                     destination: URL(string: "http://maps.apple.com/?daddr=\(t.lat),\(t.lon)&dirflg=w")!)
            }
            .font(.caption)
            Text(NSLocalizedString(t.type == "verify_removal"
                                   ? "Start a Place capture there. If the place is gone, photograph what is there now and set the status to Closed."
                                   : "Start a Place capture there: photograph the sign, the hours and the business plate.", comment: ""))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
