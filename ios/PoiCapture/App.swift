import AVFoundation
import CoreLocation
import ImageIO
import Shared
import SwiftUI

// Quét Phố (POI Capture) for iPhone: street rides ("Quét đường": photos taken by themselves while riding, for shops,
// house numbers or traffic signs) and Place capture (stop at each shop, photograph it). Same rules and export as the
// Android app: a GPS fix at most 5 s old to start, sessions named "{street} {yyyy-MM-dd HHhmm}", sent as a
// poi-capture/3 zip by the share sheet or uploaded to the team's server.

@main
struct PoiCaptureApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = SessionStore()
    @StateObject private var profile = Profile()
    @StateObject private var location = LocationService()
    @StateObject private var uploader = Uploader()
    @StateObject private var tasks = TaskStore()

    var body: some Scene {
        WindowGroup {
            RootView().environmentObject(store).environmentObject(profile).environmentObject(location).environmentObject(uploader)
                .environmentObject(tasks)
                .onAppear { uploader.store = store; uploader.kick() }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var profile: Profile
    @EnvironmentObject var location: LocationService
    @EnvironmentObject var uploader: Uploader
    @State private var cameraOk = AVCaptureDevice.authorizationStatus(for: .video) == .authorized

    var body: some View {
        Group {
            if !profile.onboarded { OnboardingView() }
            else if !location.allowed || !location.precise || !cameraOk { AccessGateView(cameraOk: $cameraOk) }
            else { HomeView() }
        }
        .onAppear { if location.allowed { location.start() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            cameraOk = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            uploader.kick()
        }
    }
}

// ---------------------------------------------------------------- first run, then the access gate

/**
 * First run (as Android's onboarding, without the road-pack and 360 steps): what the app does, the upload server
 * (scan the setup QR the project lead hands out, or skip and share files), an optional contributor ID, the language.
 * No personal data is asked. Then the access gate asks for precise location and the camera.
 */
struct OnboardingView: View {
    @EnvironmentObject var profile: Profile
    @EnvironmentObject var uploader: Uploader
    @State private var scanning = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("Ride along a street: the phone photographs the shops by itself.", systemImage: "car.side")
                    Label("Or stop at each place and photograph it.", systemImage: "camera")
                    Label("Your rides go to the team's server, which puts the places on the map.", systemImage: "map")
                }
                .font(.subheadline)
                Section(header: Text("Upload server"), footer: Text("Ask your project lead for a setup QR code. Without one, rides are shared as files.")) {
                    Button { openScanner() } label: { Label("Scan the setup QR code", systemImage: "qrcode.viewfinder") }
                    if uploader.configured {
                        Text(uploader.tokenName.isEmpty ? NSLocalizedString("Set up from the QR code", comment: "")
                             : String(format: NSLocalizedString("Set up as “%@”", comment: ""), uploader.tokenName)).foregroundStyle(.green)
                    }
                    if let m = message { Text(m).font(.footnote).foregroundStyle(.orange) }
                }
                Section(header: Text("Contributor ID (optional)"), footer: Text("The ID your team gave you, sent with each ride. No email or name is asked.")) {
                    TextField("e.g. HN-042", text: $profile.contributorId).textInputAutocapitalization(.characters).autocorrectionDisabled()
                }
                Section(header: Text("Language")) {
                    Button("Change in iPhone Settings") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
                }
            }
            .navigationTitle("Quét Phố")
            .safeAreaInset(edge: .bottom) {
                Button { profile.onboarded = true } label: {
                    Text(NSLocalizedString(uploader.configured ? "Continue" : "Continue without a server", comment: "")).font(.title3.bold()).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent).tint(.green).padding()
            }
            .sheet(isPresented: $scanning) {
                QRScannerView { text in
                    scanning = false
                    switch uploader.apply(setup: text) {
                    case nil: message = nil
                    case .some("noToken"): message = NSLocalizedString("This QR code has no access token. Ask for a new setup QR code.", comment: "")
                    default: message = NSLocalizedString("This is not a setup QR code: no http:// or https:// server address.", comment: "")
                    }
                }
                .ignoresSafeArea()
            }
        }
    }

    /** The scanner needs the camera, which the access gate only asks for after this page. */
    private func openScanner() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: scanning = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async {
                    if ok { scanning = true } else { message = NSLocalizedString("The camera is off for this app: allow it in iPhone Settings to scan.", comment: "") }
                }
            }
        default: message = NSLocalizedString("The camera is off for this app: allow it in iPhone Settings to scan.", comment: "")
        }
    }
}

/** GPS is a must: precise location, the camera, then the app opens. */
struct AccessGateView: View {
    @EnvironmentObject var location: LocationService
    @Binding var cameraOk: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("GPS is needed").font(.largeTitle.bold())
            Text("Every photo needs a precise GPS position, so the app opens once all of these are on.").foregroundStyle(.secondary)
            Label { Text("Precise location") } icon: { Image(systemName: location.allowed && location.precise ? "checkmark.circle.fill" : "location.circle") }
            Label { Text("Camera") } icon: { Image(systemName: cameraOk ? "checkmark.circle.fill" : "camera.circle") }
            Spacer()
            Button {
                if location.authorization == .notDetermined { location.request() }
                else if !cameraOk && AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { cameraOk = ok } }
                } else if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            } label: {
                Text(location.authorization == .notDetermined || AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined ? "Allow" : "Open app settings")
                    .bold().frame(maxWidth: .infinity).padding()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(24)
    }
}

// ---------------------------------------------------------------- home: the rides

/** What covers the list: the new-ride setup, then the capture screen of the kind picked. */
enum HomeScreen: Identifiable {
    case setup
    case place(CaptureSession)
    case ride(CaptureSession)

    var id: String {
        switch self {
        case .setup: return "setup"
        case .place(let s): return "place-" + s.id
        case .ride(let s): return "ride-" + s.id
        }
    }
}

struct HomeView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var uploader: Uploader
    @EnvironmentObject var tasks: TaskStore
    @State private var screen: HomeScreen?
    @State private var summary: SummaryItem?
    @State private var sharing: URL?
    @State private var sharingId: String?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if store.sessions.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "camera.viewfinder").font(.system(size: 56)).foregroundStyle(.green)
                        Text("No rides yet").font(.title2.bold())
                        Text("Ride along a street or stop at a few shops. Your recordings show up here, ready to send.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                    }.padding(32)
                } else {
                    List {
                        ForEach(store.sessions) { s in
                            SessionRow(s: s) { send(s) }
                        }
                        .onDelete { idx in
                            idx.map { store.sessions[$0] }.forEach { s in
                                // deleted before it was sent: the tasks its Place capture did are to do again
                                if s.exportedMs == nil && uploader.record(s.id).status != "done" { tasks.reopenBy(s.id) }
                                store.delete(s.id)
                                uploader.forget(s.id)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Rides")
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { NavigationLink { SettingsView() } label: { Image(systemName: "gearshape.fill") } } }
            .safeAreaInset(edge: .bottom) {
                Button { screen = .setup } label: {
                    Label("New Capture", systemImage: "plus").font(.title3.bold()).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent).tint(.green).padding()
            }
            .fullScreenCover(item: $screen) { sc in
                switch sc {
                case .setup:
                    NewRideView(onStart: { s in screen = s.isRide ? .ride(s) : .place(s) }, onCancel: { screen = nil })
                case .place(let s):
                    CaptureView(session: s) {
                        screen = nil
                        if store.load(s.id) != nil { uploader.rideEnded(s.id); showSummary(s.id) }
                    }
                case .ride(let s):
                    if s.isCam360 {
                        Camera360CaptureView(session: s, store: store) { saved in screen = nil; if saved { showSummary(s.id) } }
                    } else {
                        SweepCaptureView(session: s, store: store) { saved in screen = nil; if saved { showSummary(s.id) } }
                    }
                }
            }
            .sheet(item: $summary) { it in
                RideSummaryView(id: it.id) { s in summary = nil; DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { send(s) } }
            }
            .sheet(isPresented: Binding(get: { sharing != nil }, set: { if !$0 { sharing = nil } })) {
                if let u = sharing { ShareSheet(items: [u]) { done in if done, let id = sharingId { store.markExported(id) } } }
            }
            .alert(error ?? "", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK") {} }
        }
    }

    /** After the capture screen has gone (a sheet cannot open while a full-screen cover is closing). */
    private func showSummary(_ id: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { summary = SummaryItem(id: id) }
    }

    private func send(_ s: CaptureSession) {
        do { sharing = try store.exportZip(s).url; sharingId = s.id } catch { self.error = error.localizedDescription }
    }
}

/** One ride in the list: its name, what it holds, whether it was sent or uploaded, and Send / Upload. */
private struct SessionRow: View {
    let s: CaptureSession
    let send: () -> Void
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var uploader: Uploader

    var body: some View {
        let r = uploader.record(s.id)
        VStack(alignment: .leading, spacing: 6) {
            Text(s.name ?? store.name(for: s, fallback: NSLocalizedString("No street name", comment: ""))).font(.headline)
            if s.isCam360 {
                Text(String(format: NSLocalizedString("Camera 360 · %.1f km", comment: ""), (s.distanceM ?? 0) / 1000))
                    .font(.subheadline).foregroundStyle(.secondary)
            } else if s.isSweep {
                Text(String(format: NSLocalizedString("%@ · %d photos · %.1f km", comment: ""), targetLabel, s.photoCount ?? 0,
                            (s.distanceM ?? 0) / 1000))
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                Text("\(s.places.count) places · \(s.photos.count) photos").font(.subheadline).foregroundStyle(.secondary)
            }
            HStack {
                Text(statusText(r)).font(.caption.bold()).foregroundStyle(statusColor(r)).lineLimit(2)
                Spacer()
                if uploader.configured && r.status != "done" && r.status != "uploading" && s.sendable {
                    Button("Upload") { uploader.enqueue(s.id, manual: true) }.buttonStyle(.bordered)
                }
                Button("Send") { send() }.buttonStyle(.borderedProminent).disabled(!s.sendable)
            }
        }
        .padding(.vertical, 4)
    }

    private var targetLabel: String {
        switch s.target {
        case "addresses": return NSLocalizedString("Addresses", comment: "")
        case "signs": return NSLocalizedString("Signs", comment: "")
        default: return NSLocalizedString("Places", comment: "")
        }
    }

    private func statusText(_ r: Uploader.Record) -> String {
        if r.status == "done" {
            let f = DateFormatter()
            f.dateStyle = .short
            f.timeStyle = .short
            let when = Date(timeIntervalSince1970: Double(r.uploadedMs ?? nowMs()) / 1000)
            return String(format: NSLocalizedString("Uploaded %@", comment: ""), f.string(from: when))
        }
        if s.isRide && s.endedMs == nil { return NSLocalizedString("Not finished", comment: "") }
        let line = uploader.line(s.id, exists: true)
        switch line {
        case .noToken, .notSent: return s.exportedMs == nil ? NSLocalizedString("Not sent", comment: "") : NSLocalizedString("Sent", comment: "")
        default: return UploadLineText.text(line)
        }
    }

    private func statusColor(_ r: Uploader.Record) -> Color {
        switch uploader.line(s.id, exists: true) {
        case .sent: return .green
        case .failed: return .red
        case .sending, .waiting, .wifi: return .blue
        default: return s.exportedMs == nil ? .orange : .green
        }
    }
}

/** Identifies the ride a summary sheet is about. */
struct SummaryItem: Identifiable { let id: String }

/** Words for an upload line (list rows and the ride summary). */
enum UploadLineText {
    static func text(_ l: Uploader.Line) -> String {
        switch l {
        case .noToken: return NSLocalizedString("No upload server: share the file, or scan the setup QR in Settings", comment: "")
        case .notSent: return NSLocalizedString("Not sent", comment: "")
        case .waiting: return NSLocalizedString("Waiting to upload", comment: "")
        case .wifi: return NSLocalizedString("Waiting for Wi-Fi to upload", comment: "")
        case .sending(let p): return String(format: NSLocalizedString("Uploading %d%%", comment: ""), p)
        case .sent: return NSLocalizedString("On the server", comment: "")
        case .failed(let e, let auth, let noSpace):
            if auth { return NSLocalizedString("The server refused the access key: scan a new setup QR in Settings", comment: "") }
            if noSpace { return NSLocalizedString("Not enough free space on the iPhone to prepare the upload", comment: "") }
            return String(format: NSLocalizedString("Upload failed: %@", comment: ""), e ?? "")
        }
    }
}

/**
 * After a ride is saved (as Android's RideSummary): what was recorded, and its upload as it goes, with what to do
 * when it cannot go (set up the server, a new access key, Wi-Fi, try again) and the file to share instead.
 */
struct RideSummaryView: View {
    let id: String
    let share: (CaptureSession) -> Void
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var uploader: Uploader
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // removed from the phone once on the server: the summary keeps saying "sent"; cut per street at upload: its parts
        let parts = store.sessions.filter { $0.parentId == id }
        let s = store.sessions.first { $0.id == id } ?? combined(parts)
        let line = uploader.line(ride: id, parts: parts.map { $0.id }, exists: s != nil)
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
                Text("Ride saved").font(.title2.bold())
                if let s {
                    HStack(spacing: 28) {
                        if s.isRide {
                            stat("\(s.photoCount ?? 0)", NSLocalizedString("photos", comment: ""))
                            stat(String(format: "%.1f km", (s.distanceM ?? 0) / 1000), NSLocalizedString("ridden", comment: ""))
                        } else {
                            stat("\(s.places.count)", NSLocalizedString("places", comment: ""))
                            stat("\(s.photos.count)", NSLocalizedString("photos", comment: ""))
                        }
                        stat("\(minutes(s))", NSLocalizedString("minutes", comment: ""))
                    }
                }
                VStack(spacing: 8) {
                    if case .sending(let p) = line { ProgressView(value: Double(p), total: 100) }
                    Text(UploadLineText.text(line)).font(.subheadline.bold()).multilineTextAlignment(.center).foregroundStyle(color(line))
                }
                actions(line, s)
                Spacer()
            }
            .padding(24)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private func actions(_ line: Uploader.Line, _ s: CaptureSession?) -> some View {
        switch line {
        case .noToken:
            NavigationLink { UploadSettingsView() } label: { Text("Set up the upload server").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
            if let s { Button("Share the file") { share(s) }.buttonStyle(.bordered) }
        case .failed(_, true, _):
            NavigationLink { UploadSettingsView() } label: { Text("Open upload settings").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
        case .failed, .notSent:
            Button { uploader.enqueue(id, manual: true) } label: { Text("Try again").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
        case .wifi:
            Button { uploader.enqueue(id, manual: true) } label: { Text("Send now on mobile data").frame(maxWidth: .infinity) }.buttonStyle(.bordered)
        default:
            EmptyView()
        }
    }

    private func color(_ l: Uploader.Line) -> Color {
        switch l {
        case .sent: return .green
        case .failed: return .red
        case .noToken, .notSent: return .orange
        default: return .blue
        }
    }

    /** The parts of a ride cut per street, summed as one ride for the summary. */
    private func combined(_ parts: [CaptureSession]) -> CaptureSession? {
        guard var r = parts.first else { return nil }
        r.photoCount = parts.reduce(0) { $0 + ($1.photoCount ?? 0) }
        r.distanceM = parts.reduce(0.0) { $0 + ($1.distanceM ?? 0) }
        r.startedMs = parts.compactMap { $0.startedMs }.min()
        r.endedMs = parts.compactMap { $0.endedMs }.max()
        return r
    }

    private func minutes(_ s: CaptureSession) -> Int {
        guard let a = s.startedMs else { return 0 }
        return Int(max(0, (s.endedMs ?? nowMs()) - a) / 60_000)
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack { Text(value).font(.title.bold()); Text(label).font(.caption).foregroundStyle(.secondary) }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let completed: (Bool) -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let c = UIActivityViewController(activityItems: items, applicationActivities: nil)
        c.completionWithItemsHandler = { _, done, _, _ in completed(done) }
        return c
    }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}

struct SettingsView: View {
    @EnvironmentObject var profile: Profile
    @EnvironmentObject var uploader: Uploader
    @EnvironmentObject var tasks: TaskStore
    var body: some View {
        Form {
            Section(header: Text("Contributor ID (optional)"), footer: Text("The ID your team gave you, sent with each ride. No email or name is asked.")) {
                TextField("e.g. HN-042", text: $profile.contributorId).textInputAutocapitalization(.characters).autocorrectionDisabled()
            }
            Section(header: Text("Upload server")) {
                NavigationLink {
                    UploadSettingsView()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Upload server")
                        Text(uploader.configured ? (uploader.endpoint ?? "") : NSLocalizedString("Not set up", comment: ""))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Section(header: Text("Offline road data")) {
                NavigationLink { RoadPacksView() } label: {
                    LabeledContent(NSLocalizedString("Offline road data", comment: ""),
                                   value: RoadPackStore.shared.installed.isEmpty ? NSLocalizedString("None", comment: "")
                                       : RoadPackStore.shared.installed.map { $0.name }.joined(separator: ", "))
                }
            }
            Section(header: Text("Tasks")) {
                NavigationLink { TasksView() } label: {
                    LabeledContent(NSLocalizedString("Tasks", comment: ""),
                                   value: tasks.tasks.isEmpty ? NSLocalizedString("None", comment: "")
                                       : String(format: NSLocalizedString("%d to do", comment: ""), tasks.openTasks.count))
                }
            }
            Section(header: Text("Language")) {
                Button("Change in iPhone Settings") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
            }
            Section(header: Text("This iPhone")) {
                LabeledContent("LiDAR distance", value: CameraService.hasLiDAR ? NSLocalizedString("Yes", comment: "") : NSLocalizedString("No", comment: ""))
                LabeledContent("Model", value: DeviceInfo.model)
            }
        }
        .navigationTitle("Settings")
    }
}
