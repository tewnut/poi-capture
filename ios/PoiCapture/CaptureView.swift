import AVFoundation
import AVKit
import CoreLocation
import SwiftUI
import Shared

/**
 * Place capture: camera full screen. Every photo needs a GPS-grade fix from the last 5 s (else "GPS lost" and the
 * shutter waits). Photos go to the current place; "Next place" starts the next one. "End" saves the session with
 * its name "{street} [yymmdd]" (street from reverse geocoding of the photos).
 */
struct CaptureView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var location: LocationService
    @EnvironmentObject var tasks: TaskStore
    @StateObject private var camera = CameraService()
    @State var session: CaptureSession
    let onClose: () -> Void

    init(session: CaptureSession, onClose: @escaping () -> Void) {
        _session = State(initialValue: session)
        self.onClose = onClose
    }

    @State private var placeId: String?
    @State private var busy = false
    @State private var flash = false
    @State private var confirmEnd = false
    @State private var note: String?
    /** The place "Pin & status…" is open on. */
    @State private var details: PlaceRec?
    private let geocoder = CLGeocoder()

    var body: some View {
        let fresh = location.freshFix
        // GPS lost after a first fix: photos go on with the last one, marked stale (as Android)
        let usable = fresh ?? location.lastGoodFix
        ZStack {
            // the volume buttons (and Camera Control) shoot too, as Android's volume keys (iOS 17.2+)
            CameraPreview(session: camera.session, onShutter: { if (location.freshFix ?? location.lastGoodFix) != nil && !busy && camera.ready { shoot() } })
                .ignoresSafeArea()
            if flash { Color.white.opacity(0.5).ignoresSafeArea() }

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(fresh.map { String(format: NSLocalizedString("GPS ±%d m", comment: ""), Int($0.horizontalAccuracy.rounded())) }
                             ?? NSLocalizedString("Waiting for GPS…", comment: ""))
                            .font(.headline).foregroundStyle(.white).shadow(radius: 3)
                        if fresh == nil, let last = location.lastGoodFix {
                            Text(String(format: NSLocalizedString("GPS lost: photos use the last position (%d s old)", comment: ""),
                                        Int(location.now.timeIntervalSince(last.timestamp))))
                                .font(.subheadline.bold()).padding(8)
                                .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 10)).foregroundStyle(.white)
                        }
                        Text(String(format: NSLocalizedString("Place %d · %d photos", comment: ""), max(session.places.count, 1), currentPhotos))
                            .font(.subheadline).foregroundStyle(.white).shadow(radius: 3)
                        if let t = nearTask {
                            Text(String(format: NSLocalizedString("Task here: %@", comment: ""), t.name.isEmpty ? t.why : t.name))
                                .font(.subheadline.bold()).padding(8)
                                .background(Color.blue.opacity(0.8), in: RoundedRectangle(cornerRadius: 10)).foregroundStyle(.white)
                        }
                        if let r = readLine {
                            Text(r.text).font(.subheadline.bold()).padding(8)
                                .background(r.found ? Color.black.opacity(0.6) : Color.orange, in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(.white)
                        }
                        if let note { Text(note).font(.subheadline.bold()).padding(8).background(.orange, in: RoundedRectangle(cornerRadius: 10)).foregroundStyle(.white) }
                    }
                    Spacer()
                    Button("End") { if session.photos.isEmpty { discard() } else { confirmEnd = true } }
                        .buttonStyle(.bordered).tint(.white)
                }
                Spacer()
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Button { if let p = detailsPlace { details = p } } label: { Text("Pin & status…").padding(.horizontal, 6) }
                            .buttonStyle(.bordered).tint(.white).disabled(detailsPlace == nil)
                        Button { donePlace() } label: { Text("Next place").bold().padding(.horizontal, 6) }
                            .buttonStyle(.borderedProminent).tint(.blue).disabled(currentPhotos == 0)
                    }
                    Spacer()
                    Button { shoot() } label: {
                        Circle().strokeBorder(.white, lineWidth: 5).background(Circle().fill(.white.opacity(usable == nil ? 0.3 : 0.9)))
                            .frame(width: 78, height: 78)
                    }
                    .disabled(usable == nil || busy || !camera.ready)
                    .accessibilityLabel(Text("Shoot"))
                }
            }
            .padding(20)

            if camera.ready && usable == nil { gpsLost }
            if !camera.ready {
                Text(camera.failed == nil ? "Opening the camera…" : "Camera can't open").bold().padding(14)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.white)
            }
        }
        .onAppear { camera.start(); location.start(); UIDevice.current.beginGeneratingDeviceOrientationNotifications(); UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { camera.stop(); UIApplication.shared.isIdleTimerDisabled = false }
        .sheet(item: $details) { p in
            PlaceDetailsView(place: p, photoCount: session.photos.filter { $0.placeId == p.id }.count, read: read(of: p.id)?.text) { saved in
                if let i = session.places.firstIndex(where: { $0.id == saved.id }) {
                    session.places[i] = saved
                    store.save(session)
                }
            }
        }
        .confirmationDialog("End this session?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End and save") { end() }
            Button("Keep recording", role: .cancel) {}
        }
    }

    private var currentPhotos: Int { session.photos.filter { $0.placeId == placeId }.count }

    /** An open task from the Reviewer within 25 m of here. */
    private var nearTask: SiteTask? {
        guard let f = location.freshFix else { return nil }
        return tasks.nearestOpen(lat: f.coordinate.latitude, lon: f.coordinate.longitude)
    }

    /**
     * A place is finished (Next place, End): the open task within 25 m of it is done by it, both linked (place
     * taskId, task doneBy "<place> in <session>"), as Android's CaptureService does.
     */
    private func finishPlace(_ id: String) {
        guard let i = session.places.firstIndex(where: { $0.id == id }), session.places[i].taskId == nil else { return }
        let p = session.places[i]
        guard let lat = p.pinLat ?? p.lat, let lon = p.pinLon ?? p.lon, let t = tasks.nearestOpen(lat: lat, lon: lon) else { return }
        session.places[i].taskId = t.id
        session.places[i].taskType = t.type
        store.save(session)
        tasks.set(t.id, "done", by: "\(id) in \(session.id)")
    }

    /** "Pin & status…" is about the place being shot, else the last one finished. */
    private var detailsPlace: PlaceRec? {
        if let id = placeId { return session.places.first { $0.id == id } }
        return session.places.last
    }

    /** What was read on the current place's photos (Android "Đọc được: …"), or that nothing could be read yet. */
    private var readLine: (text: String, found: Bool)? {
        guard let id = placeId else { return nil }
        return read(of: id)
    }

    private func read(of id: String) -> (text: String, found: Bool)? {
        let readings = session.photos.filter { $0.placeId == id }.compactMap { $0.hints }
        guard !readings.isEmpty else { return nil }
        if let m = SignRead.shared.merge(readings: readings) {
            let parts = [m.name, m.phones.first, SignCategory.label(m.category)].compactMap { $0 }.filter { !$0.isEmpty }
            if !parts.isEmpty {
                return (String(format: NSLocalizedString("Read on the sign: %@", comment: ""), parts.joined(separator: " · ")), true)
            }
        }
        return (NSLocalizedString("No text read on this place's photos yet. Shoot the sign closer and straighter.", comment: ""), false)
    }

    /** GPS lost (or not yet): nothing is recorded until it is back. */
    private var gpsLost: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("GPS lost: recording on hold").font(.title3.bold()).foregroundStyle(.red)
            Text("Every photo needs a GPS position from the last 5 seconds. Nothing is recorded until the GPS is back.")
            Text("• Move to open sky, away from tall buildings, trees and roofs.")
            Text("• Keep the phone's Location on, with precise location for this app.")
            Text("Recording carries on by itself as soon as the GPS is back.").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(20).background(.white, in: RoundedRectangle(cornerRadius: 20)).padding(24)
    }

    private func shoot() {
        let stale = location.freshFix == nil
        guard let fix = location.freshFix ?? location.lastGoodFix, !busy else { return }
        let ageS = (Date().timeIntervalSince(fix.timestamp) * 10).rounded() / 10
        busy = true
        let o = UIDevice.current.orientation
        let portrait = !(o == .landscapeLeft || o == .landscapeRight)
        let bearing = location.cameraBearing
        let pid = placeId ?? newPlace(at: fix)
        camera.shoot(portrait: portrait, landscapeLeft: o == .landscapeLeft) { shot in
            busy = false
            guard let shot else { note = NSLocalizedString("Couldn't take the photo", comment: ""); return }
            let id = uid("p_")
            try? FileManager.default.createDirectory(at: store.dir(session.id).appendingPathComponent("photos"), withIntermediateDirectories: true)
            try? shot.jpeg.write(to: store.photoURL(session.id, id))
            let t = nowMs()
            session.photos.append(PhotoRecord(id: id, tMs: t, placeId: pid, lat: fix.coordinate.latitude, lon: fix.coordinate.longitude,
                                              accuracyM: fix.horizontalAccuracy, fixMs: Int64(fix.timestamp.timeIntervalSince1970 * 1000),
                                              altitudeM: fix.verticalAccuracy > 0 ? fix.altitude : nil, cameraBearing: bearing,
                                              distanceM: shot.distanceM, widthPx: shot.widthPx, heightPx: shot.heightPx, hFovDeg: shot.hFovDeg,
                                              orientation: shot.orientation, exposureS: shot.exposureS, iso: shot.iso, roadName: nil,
                                              gpsStale: stale ? true : nil, gpsAgeS: stale ? ageS : nil))
            store.save(session)
            note = nil
            SignReader.read(jpeg: shot.jpeg, widthPx: shot.widthPx, heightPx: shot.heightPx) { lines in
                guard let i = session.photos.firstIndex(where: { $0.id == id }) else { return }
                session.photos[i].ocrLines = lines
                store.save(session)
            }
            withAnimation(.easeOut(duration: 0.12)) { flash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { flash = false }
            nameStreet(photoId: id, at: fix)
        }
    }

    private func newPlace(at fix: CLLocation) -> String {
        let id = uid("q_")
        session.places.append(PlaceRec(id: id, createdMs: nowMs(), lat: fix.coordinate.latitude, lon: fix.coordinate.longitude,
                                       accuracyM: fix.horizontalAccuracy))
        placeId = id
        return id
    }

    private func donePlace() {
        if let id = placeId { finishPlace(id) }
        placeId = nil
        note = String(format: NSLocalizedString("Place %d saved", comment: ""), session.places.count)
    }

    /** The street of a photo, from the system's reverse geocoding (needs network; skipped when offline). */
    private func nameStreet(photoId: String, at fix: CLLocation) {
        if session.photos.filter({ $0.roadName != nil }).count > 20 { return }   // enough to name the session
        geocoder.reverseGeocodeLocation(fix) { marks, _ in
            guard let street = marks?.first?.thoroughfare, let i = session.photos.firstIndex(where: { $0.id == photoId }) else { return }
            session.photos[i].roadName = street
            store.save(session)
        }
    }

    private func end() {
        if let id = placeId { finishPlace(id) }
        session.endedMs = nowMs()
        session.name = store.name(for: session, fallback: NSLocalizedString("No street name", comment: ""))
        store.save(session)
        onClose()
    }

    private func discard() {
        tasks.reopenBy(session.id)
        store.delete(session.id)
        onClose()
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    /** A hardware shutter press (volume buttons, Camera Control) while this preview is on screen; nil: ignored. */
    var onShutter: (() -> Void)? = nil

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.layer.session = session
        v.layer.videoGravity = .resizeAspectFill
        if #available(iOS 17.2, *), let shutter = onShutter {
            // one photo per press, when the button is let go; the system no longer changes the volume meanwhile
            let i = AVCaptureEventInteraction { event in if event.phase == .ended { shutter() } }
            v.addInteraction(i)
        }
        return v
    }
    func updateUIView(_ v: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        override var layer: AVCaptureVideoPreviewLayer { super.layer as! AVCaptureVideoPreviewLayer }
    }
}
