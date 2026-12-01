import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/**
 * Camera 360 on the iPhone (docs/camera360.md, as the Android app): an external 360° camera (GoPro MAX, Insta360…)
 * films the street, the phone records only where it was (GPS track, IMU; its camera stays off). A sync QR code
 * ("QPSYNC1 <ride id> <epoch ms>", redrawn every 100 ms) is shown to the camera after the first fix, at the end and on
 * "Đồng bộ lại"; each showing is kept in session.camera360.syncs. The camera's files go to the PC by hand
 * (camera360.py). Ricoh Theta control (its Wi-Fi) is Android only.
 */
struct Camera360CaptureView: View {
    @EnvironmentObject var uploader: Uploader
    @StateObject private var rec: RideRecorder
    let onClose: (Bool) -> Void
    @State private var showing: SyncShow?
    @State private var confirmEnd = false
    @State private var confirmDiscard = false

    struct SyncShow: Identifiable {
        let when: String              // start | end | manual
        let fromMs: Int64
        var id: String { when + String(fromMs) }
    }

    init(session: CaptureSession, store: SessionStore, onClose: @escaping (Bool) -> Void) {
        _rec = StateObject(wrappedValue: RideRecorder(sessionId: session.id, target: "camera360", hand: false, store: store))
        self.onClose = onClose
    }

    var body: some View {
        VStack(spacing: 18) {
            Text("Camera 360").font(.title2.bold())
            Text(gpsText).font(.headline).foregroundStyle(rec.gpsFresh ? (rec.gpsGood ? .green : .orange) : .red)
            if rec.started {
                Text(rec.running ? "● Recording" : "Ⅱ Paused").font(.headline).foregroundStyle(rec.running ? .red : .secondary)
                HStack(spacing: 28) {
                    stat(rec.speedKmh.map { "\($0)" } ?? "–", NSLocalizedString("km/h", comment: ""))
                    stat(String(format: "%.1f", rec.distanceM / 1000), NSLocalizedString("km", comment: ""))
                }
                if let r = rec.roadName { Text(r).font(.subheadline).foregroundStyle(.secondary) }
            } else {
                Text("Waiting for GPS… The ride starts by itself, then the sync code is shown.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                Label("The 360 camera records (video or time-lapse); the phone records only where you ride.", systemImage: "video.circle")
                Label("The phone may go in a pocket: its camera stays off.", systemImage: "iphone")
                Label("After the ride, copy the camera's files to the processing PC.", systemImage: "externaldrive")
            }
            .font(.footnote).foregroundStyle(.secondary)
            Spacer()
            Button { showing = SyncShow(when: "manual", fromMs: nowMs()) } label: {
                Label("Sync again", systemImage: "qrcode").frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.bordered).disabled(!rec.started)
            Button { if rec.started { showing = SyncShow(when: "end", fromMs: nowMs()) } else { confirmEnd = true } } label: {
                Text("End").font(.title3.bold()).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent).tint(.red)
        }
        .padding(24)
        .onAppear {
            uploader.recording = true
            rec.open()
            rec.start()
            if rec.started && rec.syncCount == 0 { showing = SyncShow(when: "start", fromMs: nowMs()) }
        }
        .onDisappear { uploader.recording = false }
        .onReceive(rec.$gpsFresh) { fresh in
            guard fresh, !rec.started else { return }
            rec.start()
            if rec.started { showing = SyncShow(when: "start", fromMs: nowMs()) }   // right after the ride starts
        }
        .fullScreenCover(item: $showing) { s in
            SyncQRView(sessionId: rec.sessionId) {
                rec.addSync(fromMs: s.fromMs, toMs: nowMs(), when: s.when)
                showing = nil
                if s.when == "end" { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { confirmEnd = true } }
            }
        }
        .confirmationDialog("End this ride?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End and save") {
                let id = rec.sessionId
                let saved = rec.finish(discard: false)
                if saved { uploader.recording = false; uploader.rideEnded(id) }
                onClose(saved)
            }
            Button("Keep recording", role: .cancel) {}
            Button("Discard ride", role: .destructive) { confirmDiscard = true }
        }
        .alert("Discard this ride?", isPresented: $confirmDiscard) {
            Button("Discard ride", role: .destructive) { rec.finish(discard: true); onClose(false) }
            Button("Keep recording", role: .cancel) {}
        } message: {
            Text("It is deleted from the phone and never sent. This cannot be undone.")
        }
    }

    private var gpsText: String {
        guard let a = rec.accuracyM else { return NSLocalizedString("● Waiting for GPS…", comment: "") }
        return String(format: NSLocalizedString(rec.gpsGood ? "● GPS ±%d m" : "● Weak GPS ±%d m", comment: ""), a)
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack { Text(value).font(.system(size: 40, weight: .bold, design: .rounded)); Text(label).font(.caption).foregroundStyle(.secondary) }
    }
}

/** The full-screen sync code: black on white, full brightness, redrawn every 100 ms with the phone's clock. */
struct SyncQRView: View {
    let sessionId: String
    let done: () -> Void
    @State private var now = Date()
    @State private var brightness: CGFloat = 0.5
    private let tick = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()
    private static let context = CIContext()

    var body: some View {
        VStack(spacing: 24) {
            Text("Hold this code in front of the 360 camera for 2–3 seconds")
                .font(.title3.bold()).multilineTextAlignment(.center)
            if let img = Self.qr("QPSYNC1 \(sessionId) \(Int64(now.timeIntervalSince1970 * 1000))") {
                Image(uiImage: img).interpolation(.none).resizable().scaledToFit()
                    .padding(28).background(Color.white)      // the quiet zone
            }
            Button { done() } label: { Text("Done").bold().frame(maxWidth: .infinity).padding(.vertical, 8) }
                .buttonStyle(.borderedProminent).tint(.black)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.white.ignoresSafeArea())
        .foregroundStyle(.black)
        .environment(\.colorScheme, .light)
        .onReceive(tick) { now = $0 }
        .onAppear {
            brightness = UIScreen.main.brightness
            UIScreen.main.brightness = 1
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIScreen.main.brightness = brightness
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    /** The QR code, ECC M, one pixel per module (scaled up without smoothing by the view). */
    static func qr(_ text: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage, let cg = context.createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
