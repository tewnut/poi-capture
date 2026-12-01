import CoreLocation
import MapKit
import SwiftUI

/**
 * "Pin & status…" of a place (Android PoiSheet): put the pin on the right building when the GPS position is off
 * (move the map under the fixed pin; satellite view to see the roofs), say whether the place is new, already on the
 * map, closed or moved, and leave a note for the system. What the phone read on the photos is shown read-only.
 */
struct PlaceDetailsView: View {
    @State var place: PlaceRec
    let photoCount: Int
    let read: String?
    let onSave: (PlaceRec) -> Void
    @Environment(\.dismiss) private var dismiss
    /** Where the map's centre is once the contributor moved it (nil: not moved). */
    @State private var moved: CLLocationCoordinate2D?

    private static let statuses: [(String, String)] = [("new", "New"), ("exists", "Already on the map"), ("closed", "Closed"), ("moved", "Moved")]

    init(place: PlaceRec, photoCount: Int, read: String?, onSave: @escaping (PlaceRec) -> Void) {
        _place = State(initialValue: place)
        self.photoCount = photoCount
        self.read = read
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(footer: Text(pinNote).foregroundStyle(moved != nil || place.pinLat != nil ? .green : .secondary)) {
                    if let start {
                        ZStack {
                            CenterPinMap(start: start, moved: $moved)
                            Image(systemName: "mappin").font(.system(size: 34, weight: .bold)).foregroundStyle(.red)
                                .offset(y: -17).allowsHitTesting(false)
                        }
                        .frame(height: 260)
                        .listRowInsets(EdgeInsets())
                    } else {
                        Text("No position for this place yet.").foregroundStyle(.secondary)
                    }
                    if place.pinLat != nil || moved != nil {
                        Button("Use the GPS position") { place.pinLat = nil; place.pinLon = nil; moved = nil }
                    }
                }
                Section(header: Text("Status")) {
                    Picker("Status", selection: $place.status) {
                        ForEach(Self.statuses, id: \.0) { s in Text(NSLocalizedString(s.1, comment: "")).tag(s.0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section(header: Text("Note for the system")) {
                    TextField("e.g. sign hidden by a tree, shop has no sign", text: Binding(get: { place.note ?? "" }, set: { place.note = $0 }),
                              axis: .vertical)
                }
                Section {
                    LabeledContent(NSLocalizedString("Photos", comment: ""), value: "\(photoCount)")
                    if let read { Text(read).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Pin & status")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var p = place
                        if let m = moved { p.pinLat = m.latitude; p.pinLon = m.longitude }
                        p.note = (p.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if p.note?.isEmpty == true { p.note = nil }
                        onSave(p)
                        dismiss()
                    }
                    .bold()
                }
            }
        }
    }

    /** Where the map opens: the pin already set, else the place's GPS position. */
    private var start: CLLocationCoordinate2D? {
        if let a = place.pinLat, let o = place.pinLon { return CLLocationCoordinate2D(latitude: a, longitude: o) }
        if let a = place.lat, let o = place.lon { return CLLocationCoordinate2D(latitude: a, longitude: o) }
        return nil
    }

    private var pinNote: String {
        if moved != nil || place.pinLat != nil { return NSLocalizedString("Pin is on the building ✓", comment: "") }
        return NSLocalizedString("Move the map so the pin is on the right building", comment: "")
    }
}

/** A satellite map that opens on [start]; when the contributor pans it, [moved] follows its centre. */
struct CenterPinMap: UIViewRepresentable {
    let start: CLLocationCoordinate2D
    @Binding var moved: CLLocationCoordinate2D?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> MKMapView {
        let m = MKMapView()
        m.mapType = .hybrid
        m.showsUserLocation = true
        m.pointOfInterestFilter = .excludingAll
        m.setRegion(MKCoordinateRegion(center: start, latitudinalMeters: 60, longitudinalMeters: 60), animated: false)
        m.delegate = context.coordinator
        // our own recognizers, next to the map's: a pan or pinch by the contributor marks the map as moved
        for g in [UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.touched(_:))),
                  UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.touched(_:)))] as [UIGestureRecognizer] {
            g.delegate = context.coordinator
            m.addGestureRecognizer(g)
        }
        return m
    }

    func updateUIView(_ m: MKMapView, context: Context) {
        context.coordinator.parent = self
        // "Use the GPS position": back to the start
        if moved == nil && context.coordinator.userMoved {
            context.coordinator.userMoved = false
            m.setCenter(start, animated: true)
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var parent: CenterPinMap
        var userMoved = false
        init(_ p: CenterPinMap) { parent = p }

        /** Only a pan or pinch by the contributor counts (not the map settling or "Use the GPS position"). */
        @objc func touched(_ g: UIGestureRecognizer) {
            if g.state == .began { userMoved = true }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        func mapView(_ m: MKMapView, regionDidChangeAnimated animated: Bool) {
            guard userMoved else { return }
            let c = m.centerCoordinate
            DispatchQueue.main.async { self.parent.moved = c }
        }
    }
}
