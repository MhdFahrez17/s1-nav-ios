import AVFoundation
import SwiftUI
import MapKit
import UniformTypeIdentifiers

struct ContentView: View {
    var body: some View {
        TabView {
            NavigationTab()
                .tabItem { Label("Navigasi", systemImage: "location.north.line") }
            SettingsView()
                .tabItem { Label("Pengaturan band", systemImage: "applewatch") }
            BLEView()
                .tabItem { Label("BLE langsung", systemImage: "antenna.radiowaves.left.and.right") }
            WatchAppsView()
                .tabItem { Label("Aplikasi watch", systemImage: "square.grid.2x2") }
        }
        .tint(.cyan)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Tab Navigasi

struct NavigationTab: View {
    @EnvironmentObject var nav: NavigationManager
    @EnvironmentObject var ble: BLEManager
    @State private var mode: TransportMode = .mobil
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var followUser = true
    @State private var sheetHeight: CGFloat = 300
    @AppStorage("mapStyle") private var mapStyleRaw = "hybrid"
    @State private var satelliteSnapshot: UIImage?
    @State private var snapshotStatus = ""
    @State private var watchSendStatus = ""
    @State private var suppressTurnNotif = true
    @FocusState private var searchFocused: Bool

    private let categories: [(String, String)] = [
        ("Restoran", "fork.knife"), ("Kafe", "cup.and.saucer.fill"),
        ("SPBU", "fuelpump.fill"), ("Masjid", "moon.stars.fill"),
        ("ATM", "banknote.fill"), ("Apotek", "cross.case.fill"),
    ]

    var body: some View {
        ZStack(alignment: .top) {
            mapView.ignoresSafeArea(edges: .top)
            VStack(spacing: 8) {
                searchBar
                if searchFocused && !nav.searchSuggestions.isEmpty {
                    suggestionsCard
                } else if !nav.isNavigating {
                    categoryChips
                }
                if let step = nav.currentStep, nav.isNavigating {
                    turnBanner(step)
                }
                Spacer()
                bottomSheet
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        .preferredColorScheme(.light)
        .onAppear {
            nav.startLocationUpdates()
            if followUser { recenter() }
        }
        .onChange(of: nav.userLocation?.latitude) { _, _ in
            if followUser { recenter() }
        }
    }

    private var mapView: some View {
        MapReader { proxy in
            Map(position: $camera) {
                ForEach(nav.searchResults) { place in
                    Annotation(place.name, coordinate: place.coordinate) {
                        Button { nav.selectMapCoordinate(place.coordinate,
                                                         suggestedName: place.name) } label: {
                            Image(systemName: "mappin.circle.fill")
                                .font(.title2).foregroundStyle(.red)
                                .background(.white, in: Circle())
                        }
                    }
                }
                if let polyline = nav.routePolyline {
                    MapPolyline(polyline).stroke(.white, lineWidth: 10)
                    MapPolyline(polyline).stroke(Color(red: 0.1, green: 0.45, blue: 0.95), lineWidth: 6)
                }
                if let destination = nav.destinationCoordinate {
                    Marker(nav.destinationName ?? "Tujuan",
                           systemImage: "flag.fill", coordinate: destination)
                        .tint(.red)
                }
                if let pin = nav.selectedPlace, pin.source == "pin" {
                    Annotation(pin.name, coordinate: pin.coordinate) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.red)
                            .shadow(color: .black.opacity(0.3), radius: 3, y: 2)
                    }
                }
                if let loc = nav.userLocation {
                    Annotation("Lokasimu", coordinate: loc) {
                        Button { nav.selectOwnLocation() } label: {
                            ZStack {
                                Circle().fill(.blue.opacity(0.2)).frame(width: 46, height: 46)
                                Image(systemName: "location.north.fill")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(7)
                                    .background(.blue, in: Circle())
                                    .overlay(Circle().stroke(.white, lineWidth: 2.5))
                                    .shadow(radius: 3)
                                    .rotationEffect(.degrees(nav.userHeading ?? 0))
                            }
                        }
                    }
                } else {
                    UserAnnotation()
                }
            }
            .mapStyle(currentMapStyle)
            .mapControls { MapCompass(); MapScaleView() }
            // Long-press di mana saja = jatuhkan pin + reverse geocode.
            .gesture(
                LongPressGesture(minimumDuration: 0.45)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .onEnded { value in
                        if case .second(true, let drag?) = value,
                           let coordinate = proxy.convert(drag.location, from: .local) {
                            followUser = false
                            nav.selectMapCoordinate(coordinate)
                        }
                    }
            )
            // Tap POI / titik mana saja: pin + reverse geocode nama
            // tempatnya (MapFeature selection butuh iOS 18).
            .simultaneousGesture(
                SpatialTapGesture()
                    .onEnded { value in
                        if let coordinate = proxy.convert(value.location, from: .local) {
                            followUser = false
                            nav.selectMapCoordinate(coordinate)
                        }
                    }
            )
        }
        .overlay(alignment: .trailing) {
            VStack(spacing: 10) {
                roundButton(followUser ? "location.fill" : "location",
                            tint: followUser ? .blue : .gray) {
                    followUser.toggle()
                    if followUser { recenter() }
                }
                roundButton(mapStyleIcon, tint: .blue) { cycleMapStyle() }
                roundButton("map", tint: .gray) {
                    followUser = false
                    fitRoute()
                }
                .disabled(nav.routePolyline == nil)
            }
            .padding(.trailing, 12)
            .padding(.bottom, sheetHeight + 16)
        }
    }


    private var currentMapStyle: MapStyle {
        switch mapStyleRaw {
        case "satellite": return .imagery(elevation: .flat)
        case "standard": return .standard(elevation: .flat, pointsOfInterest: .all)
        default: return .hybrid(elevation: .flat, pointsOfInterest: .all)
        }
    }
    private var mapStyleIcon: String {
        mapStyleRaw == "standard" ? "map.fill" : "globe.asia.australia.fill"
    }
    private var mapStyleLabel: String {
        switch mapStyleRaw {
        case "satellite": return "Satelit"
        case "standard": return "Peta biasa"
        default: return "Satelit + label jalan"
        }
    }
    private func cycleMapStyle() {
        // hybrid (satelit+label) -> satellite murni -> standard -> hybrid
        switch mapStyleRaw {
        case "hybrid": mapStyleRaw = "satellite"
        case "satellite": mapStyleRaw = "standard"
        default: mapStyleRaw = "hybrid"
        }
        followUser = true
        recenter()
    }
    /// Snapshot satelit asli (MapKit) terpusat di posisi GPS sekarang,
    /// panah posisi digambar di tengah. Ini gambar yang nanti dikirim
    /// ke watch begitu jalur gambar interconnect terbukti.
    private func captureSatelliteSnapshot() {
        guard let loc = nav.userLocation else {
            snapshotStatus = "Posisi GPS belum ketemu bro."
            return
        }
        snapshotStatus = "Mengambil gambar satelit posisimu…"
        let options = MKMapSnapshotter.Options()
        options.region = MKCoordinateRegion(center: loc, latitudinalMeters: 600, longitudinalMeters: 600)
        options.size = CGSize(width: 466, height: 466)
        options.mapType = .hybrid
        options.showsBuildings = false
        MKMapSnapshotter(options: options).start { snapshot, error in
            DispatchQueue.main.async {
                guard let snapshot, error == nil else {
                    snapshotStatus = "Gagal ambil satelit: \(error?.localizedDescription ?? "tidak diketahui")"
                    return
                }
                let img = snapshot.image
                let renderer = UIGraphicsImageRenderer(size: img.size)
                satelliteSnapshot = renderer.image { ctx in
                    img.draw(at: .zero)
                    let c = snapshot.point(for: loc)
                    let r: CGFloat = 26
                    ctx.cgContext.setFillColor(UIColor.systemBlue.withAlphaComponent(0.25).cgColor)
                    ctx.cgContext.fillEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
                    ctx.cgContext.setFillColor(UIColor.systemBlue.cgColor)
                    ctx.cgContext.setStrokeColor(UIColor.white.cgColor)
                    ctx.cgContext.setLineWidth(4)
                    let d: CGFloat = 13
                    ctx.cgContext.fillEllipse(in: CGRect(x: c.x - d, y: c.y - d, width: d * 2, height: d * 2))
                    ctx.cgContext.strokeEllipse(in: CGRect(x: c.x - d, y: c.y - d, width: d * 2, height: d * 2))
                }
                let kb = (satelliteSnapshot?.jpegData(compressionQuality: 0.6)?.count ?? 0) / 1024
                snapshotStatus = "Satelit posisimu siap (\(kb) KB JPEG) di iPhone. Di watch petanya vektor bergerak, bukan kirim gambar."
            }
        }
    }
    /// Kirim posisi + jalan + belokan ASLI ke watch: launch Maps
    /// dengan parameter di URI + notifikasi posisi. Bukan demo.
    private func sendPositionToWatch() {
        guard let loc = nav.userLocation else {
            watchSendStatus = "Posisi GPS belum ketemu bro."
            return
        }
        let step = nav.currentStep
        let street = step?.instruction ?? nav.currentStreet ?? "Posisi kamu sekarang"
        let dist = Int((nav.distanceToManeuver ?? step?.distanceMeters ?? 0).rounded())
        let turn: String
        switch step?.maneuver {
        case .left, .slightLeft, .sharpLeft: turn = "left"
        case .right, .slightRight, .sharpRight: turn = "right"
        case .uTurnLeft, .uTurnRight: turn = "uturn"
        default: turn = "straight"
        }
        let eta = Int((nav.remainingTravelTime / 60).rounded())
        let remain = String(format: "%.1f", nav.remainingDistance / 1000)
        let heading = Int(nav.userHeading ?? 0)
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "live", value: "1"),
            URLQueryItem(name: "lat", value: String(format: "%.6f", loc.latitude)),
            URLQueryItem(name: "lon", value: String(format: "%.6f", loc.longitude)),
            URLQueryItem(name: "street", value: String(street.prefix(40))),
            URLQueryItem(name: "dist", value: String(dist)),
            URLQueryItem(name: "turn", value: turn),
            URLQueryItem(name: "eta", value: String(eta)),
            URLQueryItem(name: "remain", value: remain),
            URLQueryItem(name: "heading", value: String(heading)),
        ]
        // 0.2.50 FIX: query launch DULU dibuang (_ = comps) jadi
        // parameter live/jalan asli tidak pernah sampai watch;
        // watch tetap demo. Sekarang diteruskan ke launch 20/4.
        let query = comps.percentEncodedQuery ?? ""
        // Maps BERGERAK di watch: launch + stream frame JSON 20/8.
        // TANPA notifikasi pesan (Fahrez: bukan kirim gambar/pesan).
        nav.resetWatchDenah()
        let ok = ble.startMapsLiveStream(query: query) { [weak nav] in
            guard let nav, let l = nav.userLocation else { return nil }
            let st = nav.currentStep
            let turnNow: String
            switch st?.maneuver {
            case .left, .slightLeft, .sharpLeft: turnNow = "left"
            case .right, .slightRight, .sharpRight: turnNow = "right"
            case .uTurnLeft, .uTurnRight: turnNow = "uturn"
            default: turnNow = "straight"
            }
            // Frame 0.2.49: semua numerik (bukan string; "4,2" locale
            // bisa bikin parseFloat watch salah) + alias distM/etaMin/
            // remainKm. Watch v18 unwrap byte-array/nested + guard NaN.
            let distM = max(0, Int((nav.distanceToManeuver ?? st?.distanceMeters ?? 0).rounded()))
            let etaMin = max(0, Int((nav.remainingTravelTime / 60).rounded()))
            let remainKm = max(0, (nav.remainingDistance / 1000 * 10).rounded() / 10)
            let headingDeg = Int(nav.userHeading ?? 0)
            var obj: [String: Any] = [
                "live": 1,
                "lat": (l.latitude * 1_000_000).rounded() / 1_000_000,
                "lon": (l.longitude * 1_000_000).rounded() / 1_000_000,
                "street": String((st?.instruction ?? nav.currentStreet ?? "Posisi kamu").prefix(40)),
                "dist": distM, "distM": distM,
                "turn": turnNow,
                "eta": etaMin, "etaMin": etaMin,
                "remain": remainKm, "remainKm": remainKm,
                "heading": headingDeg,
                "speed": 3,
            ]
            // Denah jalan OSM + garis rute + marker tujuan/belokan.
            for (k, v) in nav.watchDenahFields(user: l) { obj[k] = v }
            return try? JSONSerialization.data(withJSONObject: obj)
        }
        watchSendStatus = ok
            ? "Maps bergerak di watch: streaming posisi live. Cek watch, harusnya peta jalan + LIVE."
            : "Watch belum connect/auth atau Maps belum terinstall. Connect dulu di tab BLE, install Maps v20 di tab Aplikasi watch."
    }
    private var satelliteSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Tampilan: \(mapStyleLabel)", systemImage: "globe.asia.australia.fill")
                    .font(.subheadline.bold()).foregroundStyle(.black)
                Spacer()
                Button("Ganti") { cycleMapStyle() }.font(.subheadline)
            }
            Text("Tombol globe di kanan peta juga buat ganti Satelit+label / Satelit / Peta biasa. Titik biru = kamu.")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button { captureSatelliteSnapshot() } label: {
                    Label("Foto satelit posisiku", systemImage: "camera.fill")
                }.buttonStyle(.bordered)
                Button { sendPositionToWatch() } label: {
                    Label("Maps bergerak di watch", systemImage: "applewatch")
                }.buttonStyle(.borderedProminent).tint(.blue)
            }
            if let img = satelliteSnapshot {
                Image(uiImage: img).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(Circle().stroke(.white, lineWidth: 2).frame(width: 18, height: 18))
            }
            if !snapshotStatus.isEmpty {
                Text(snapshotStatus).font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Tahan notif belokan saat Maps live", isOn: $suppressTurnNotif)
                .font(.caption)
                .onChange(of: suppressTurnNotif) { _, v in ble.suppressTurnNotifDuringMaps = v }
            if !watchSendStatus.isEmpty {
                Text(watchSendStatus).font(.caption.bold()).foregroundStyle(.blue)
            }
        }
        .padding(12)
        .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    private func roundButton(_ icon: String, tint: Color,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 46, height: 46)
                .background(.white, in: Circle())
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.gray)
            TextField(text: $nav.searchText,
                      prompt: Text("Cari di sini…").foregroundColor(.gray)) {
                Text("Cari di sini…")
            }
                .foregroundStyle(.black)
                .autocorrectionDisabled()
                .focused($searchFocused)
                .submitLabel(.search)
                .onSubmit {
                    searchFocused = false
                    Task { await nav.search() }
                }
                .onChange(of: nav.searchText) { _, _ in
                    if searchFocused { nav.updateSearchSuggestions() }
                }
            if nav.isSearching {
                ProgressView()
            } else if !nav.searchText.isEmpty {
                Button {
                    nav.searchText = ""
                    nav.searchResults = []
                    nav.searchSuggestions = []
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.gray)
                }
            }
            Circle()
                .fill(ble.isAuthenticated ? Color.green : Color.gray.opacity(0.4))
                .frame(width: 12, height: 12)
                .overlay(Image(systemName: "applewatch")
                    .font(.system(size: 7)).foregroundStyle(.white))
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
        .background(.white, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .environment(\.colorScheme, .light)
    }

    private var suggestionsCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(nav.searchSuggestions) { place in
                Button { pick(place) } label: {
                    placeRow(place)
                }
                Divider().padding(.leading, 44)
            }
        }
        .padding(.vertical, 6)
        .background(.white, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .environment(\.colorScheme, .light)
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(categories, id: \.0) { name, icon in
                    Button {
                        searchFocused = false
                        Task { await nav.search(queryOverride: name) }
                    } label: {
                        Label(name, systemImage: icon)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.white, in: Capsule())
                            .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var bottomSheet: some View {
        VStack(spacing: 10) {
            Capsule().fill(.gray.opacity(0.4)).frame(width: 40, height: 5)
                .onTapGesture {
                    withAnimation { sheetHeight = sheetHeight > 320 ? 220 : 460 }
                }
            Picker("Mode", selection: $mode) {
                ForEach(TransportMode.allCases) { m in Text(m.rawValue).tag(m) }
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { _, newMode in
                if let destination = nav.destinationCoordinate, !nav.isNavigating {
                    let place = PlaceResult(id: "mode", name: nav.destinationName ?? "Tujuan",
                                            address: "", city: nil,
                                            latitude: destination.latitude,
                                            longitude: destination.longitude, source: "mode")
                    Task {
                        await nav.calculateRoute(to: place, mode: newMode)
                        fitRoute()
                    }
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let watchStatus = nav.watchNotificationStatus {
                        Label(watchStatus, systemImage: "applewatch.radiowaves.left.and.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(red: 0.05, green: 0.4, blue: 0.25))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.green.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 12))
                    }
                    if let place = nav.selectedPlace {
                        selectedPlaceCard(place)
                    }
                    if !nav.routeOptions.isEmpty {
                        routeSection
                    }
                    if !nav.searchResults.isEmpty && nav.routeOptions.isEmpty {
                        ForEach(nav.searchResults) { place in
                            Button { pick(place) } label: { placeRow(place) }
                            Divider().padding(.leading, 44)
                        }
                    }
                    if nav.routeOptions.isEmpty && nav.searchResults.isEmpty {
                        Text(nav.statusMessage)
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text(locationStatus)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    satelliteSection
                    if !nav.steps.isEmpty {
                        stepsSection
                    }
                    Button(nav.isApproachTestRunning
                           ? "Batalkan tes pendekatan"
                           : "<< KIRI Tes notif watch 300-20 m") {
                        nav.runApproachTest()
                    }
                    .font(.subheadline)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(14)
        .frame(height: sheetHeight)
        .background(.white, in: RoundedRectangle(cornerRadius: 24))
        .shadow(color: .black.opacity(0.2), radius: 10, y: -2)
        .environment(\.colorScheme, .light)
        .padding(.bottom, 4)
    }

    private func selectedPlaceCard(_ place: PlaceResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name)
                        .font(.headline).foregroundStyle(.black)
                    Text(place.address)
                        .font(.subheadline).foregroundStyle(.gray)
                    if let distance = nav.distanceToUser(place), place.source != "own" {
                        Text("\(formatDistance(distance)) dari lokasimu")
                            .font(.caption.bold()).foregroundStyle(.green)
                    }
                }
                Spacer()
                Button { nav.clearSelectedPlace() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.gray).font(.title3)
                }
            }
            if place.source != "own" {
                Button {
                    pick(place)
                } label: {
                    Label("Rute ke sini", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent).tint(.blue)
                .disabled(nav.isResolvingPlace)
            }
        }
        .padding(12)
        .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    private var routeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(nav.destinationName ?? "Tujuan").font(.headline).foregroundStyle(.black)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Array(nav.routeOptions.enumerated()), id: \.offset) { idx, option in
                        Button {
                            nav.selectRoute(idx)
                            fitRoute()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(Int(option.time / 60)) mnt")
                                    .font(.title3.bold())
                                    .foregroundStyle(idx == nav.selectedRouteIndex ? .blue : .black)
                                Text("\(formatDistance(option.distance)) · \(option.summary)")
                                    .font(.caption).foregroundStyle(.secondary)
                                if idx == 0 {
                                    Text("Tercepat").font(.caption2.bold()).foregroundStyle(.green)
                                }
                            }
                            .padding(12)
                            .background(idx == nav.selectedRouteIndex
                                        ? Color.blue.opacity(0.1) : Color.gray.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14)
                                .stroke(idx == nav.selectedRouteIndex ? .blue : .clear, lineWidth: 2))
                        }
                    }
                }
            }
            Text("Sisa \(formatDistance(nav.remainingDistance)) · tiba \(nav.arrivalTimeText) · ETA termasuk lalu lintas untuk mode Mobil")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if nav.isNavigating {
                    Button("Berhenti", role: .destructive) { nav.stopNavigation() }
                        .buttonStyle(.borderedProminent).tint(.red)
                    if nav.isSimulating {
                        Button("Maju langkah") { nav.advanceStep() }
                            .buttonStyle(.bordered)
                    }
                } else {
                    Button {
                        followUser = true
                        recenter()
                        nav.startNavigation(simulate: false)
                    } label: {
                        Label("Mulai", systemImage: "location.north.fill")
                            .font(.headline)
                            .padding(.horizontal, 10)
                    }
                    .buttonStyle(.borderedProminent).tint(.blue)
                    Button("Simulasi") { nav.startNavigation(simulate: true) }
                        .buttonStyle(.bordered)
                }
                Toggle(isOn: $nav.voiceEnabled) {
                    Image(systemName: nav.voiceEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                }
                .toggleStyle(.button)
                Spacer()
                Button("Hapus", role: .destructive) { nav.clearRoute() }
                    .font(.subheadline)
            }
        }
    }

    private var stepsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Langkah rute").font(.subheadline.bold()).foregroundStyle(.black)
            ForEach(Array(nav.steps.enumerated()), id: \.offset) { idx, step in
                HStack(spacing: 12) {
                    Image(systemName: step.arrowSymbol)
                        .foregroundStyle(idx == nav.currentStepIndex ? .blue : .gray)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(step.instruction)
                            .font(.subheadline).foregroundStyle(.black)
                            .fontWeight(idx == nav.currentStepIndex ? .bold : .regular)
                        Text(formatDistance(step.distanceMeters))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .opacity(idx < nav.currentStepIndex ? 0.4 : 1)
            }
        }
    }

    private func placeRow(_ place: PlaceResult) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "mappin.circle.fill")
                .foregroundStyle(.red).font(.title3)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(place.name).foregroundStyle(.black).font(.body.weight(.medium))
                if !place.address.isEmpty {
                    Text(place.address).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 6) {
                    if let distance = nav.distanceToUser(place) {
                        Text(formatDistance(distance))
                            .font(.caption.bold())
                            .foregroundStyle(distance > 100_000 ? .red : .green)
                        if distance > 100_000 {
                            Text("jauh — cek kota").font(.caption.bold()).foregroundStyle(.red)
                        }
                    }
                    if let city = place.city {
                        Text(city).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
        }
        .padding(.vertical, 8).padding(.horizontal, 10)
        .contentShape(Rectangle())
    }

    private func pick(_ place: PlaceResult) {
        searchFocused = false
        nav.searchSuggestions = []
        Task {
            await nav.calculateRoute(to: place, mode: mode)
            if nav.routePolyline != nil {
                followUser = false
                fitRoute()
            }
        }
    }

    private func turnBanner(_ step: NavStep) -> some View {
        HStack(spacing: 14) {
            Image(systemName: step.arrowSymbol)
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(Color(red: 0.05, green: 0.35, blue: 0.3),
                            in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 2) {
                Text(formatDistance(nav.distanceToManeuver ?? step.distanceMeters))
                    .font(.title2.bold()).foregroundStyle(.white)
                Text(step.instruction).font(.subheadline).foregroundStyle(.white)
                if let next = nav.nextStep {
                    Text("Lalu \(next.watchLabel) — \(next.instruction)")
                        .font(.caption).foregroundStyle(.white.opacity(0.8))
                }
            }
            Spacer()
        }
        .padding(12)
        .background(Color(red: 0.05, green: 0.42, blue: 0.36),
                    in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
    }

    private var locationStatus: String {
        if !nav.locationAuthorized { return "Izin lokasi belum aktif" }
        if nav.userLocation == nil { return "Mencari lokasimu…" }
        var text = "Lokasimu ketemu"
        if let accuracy = nav.locationAccuracy {
            text += " (±\(Int(accuracy.rounded())) m)"
        }
        return text + (ble.isAuthenticated ? " · Watch terhubung" : " · Watch belum terhubung")
    }

    private func recenter() {
        if let loc = nav.userLocation {
            camera = .region(MKCoordinateRegion(
                center: loc, latitudinalMeters: nav.isNavigating ? 700 : 1500,
                longitudinalMeters: nav.isNavigating ? 700 : 1500))
        } else {
            camera = .userLocation(fallback: .automatic)
        }
    }

    private func fitRoute() {
        guard let polyline = nav.routePolyline else { recenter(); return }
        var rect = polyline.boundingMapRect
        if let loc = nav.userLocation {
            let point = MKMapPoint(loc)
            rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 1, height: 1))
        }
        camera = .rect(rect.insetBy(dx: -rect.width * 0.18 - 200,
                                    dy: -rect.height * 0.18 - 200))
    }
}


// MARK: - Tab BLE langsung (tahap 2)

struct BLEView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var authKeyInput = ""
    @State private var authKeyStatus = ""
    @State private var showFolderPicker = false
    @State private var foundKeys: [AuthKeyImport.FoundKey] = []

    var body: some View {
        NavigationStack {
            List {
                Section("1. Auth key") {
                    Text(ble.hasAuthKey
                         ? "Auth key tersimpan di Keychain iPhone ini (tidak ditampilkan)."
                         : "Belum ada auth key. Import dari folder Mi Fitness di Files, atau isi manual.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Import dari folder Mi Fitness…") { showFolderPicker = true }
                    Text("Di Files pilih On My iPhone > Mi Fitness. Key dibaca di iPhone ini saja, disimpan ke Keychain, tidak dikirim ke mana pun. Jangan unpair/reset watch dari Mi Fitness, key bisa berubah.")
                        .font(.footnote).foregroundStyle(.orange)
                    ForEach(foundKeys) { key in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(key.deviceName)
                                Text(key.masked).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Pakai key ini") {
                                if KeychainStore.saveAuthKeys([key.hex] + KeychainStore.loadAuthKeys()) {
                                    authKeyStatus = "Key \(key.masked) tersimpan di Keychain."
                                    foundKeys = []
                                    ble.refreshAuthKeyState()
                                } else {
                                    authKeyStatus = "Gagal menyimpan ke Keychain."
                                }
                            }
                        }
                    }
                    SecureField("Atau isi manual: 32 karakter hex", text: $authKeyInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("Simpan auth key manual") {
                        if KeychainStore.isValidAuthKeyFormat(authKeyInput) {
                            authKeyStatus = KeychainStore.saveAuthKeys([authKeyInput] + KeychainStore.loadAuthKeys())
                                ? "Tersimpan di Keychain iPhone ini."
                                : "Gagal menyimpan ke Keychain."
                            authKeyInput = ""
                            ble.refreshAuthKeyState()
                        } else {
                            authKeyStatus = "Format salah: harus 32 karakter hex."
                        }
                    }
                    Button("Hapus auth key tersimpan", role: .destructive) {
                        KeychainStore.deleteAuthKey()
                        authKeyStatus = "Auth key dihapus dari Keychain."
                        ble.refreshAuthKeyState()
                    }
                    if !authKeyStatus.isEmpty {
                        Text(authKeyStatus).font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("2. Connect + auth + tes notifikasi") {
                    Text("Tutup Mi Fitness sepenuhnya dulu (swipe dari App Switcher), jangan unpair. Watch yang terhubung ke iPhone tidak muncul di scan, jadi app mengambilnya dari koneksi iOS. Selama S1 Nav memegang channel, Mi Fitness tidak bisa sync; tap Lepas channel untuk mengembalikan.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle(isOn: Binding(
                        get: { ble.useAndroidIdentityExperiment },
                        set: { ble.setAndroidIdentityExperiment($0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("⚠️ Eksperimen: identitas Android saat auth")
                            Text(ble.useAndroidIdentityExperiment
                                 ? "NYALA — Connect+Tes berikutnya memperkenalkan diri ke watch sebagai Android (device_type=0), bukan iOS. Untuk tes apakah install aplikasi pihak ketiga digate identitas iOS. Tidak tersimpan: tutup-buka app kembali iOS. Auth key tidak berubah, tidak perlu re-pair; untuk balik: Lepas channel, matikan toggle, lalu Connect+Tes lagi."
                                 : "Mati (normal iOS, device_type=1). Nyalakan hanya untuk tes install: lalu Connect+Tes, baru install Maps/Kalkulator di tab Aplikasi watch.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                    .disabled(ble.phase.isBusy || ble.isAuthenticated)
                    if ble.isAuthenticated {
                        Text("Sesi sekarang sudah auth sebagai \(ble.useAndroidIdentityExperiment ? "Android (eksperimen)" : "iOS"). Ganti identitas harus Lepas channel dulu, ubah toggle, lalu Connect+Tes lagi.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if ble.isScanning {
                        Button("Berhenti scan") { ble.stopScan() }
                    } else {
                        Button("Cari Watch S1") { ble.findWatch() }
                    }
                    ForEach(ble.discovered) { device in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(device.name)
                                Text(device.detail).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Connect + Tes") { ble.connectAuthenticateAndTest(device) }
                                .disabled(!ble.hasAuthKey || ble.phase.isBusy || ble.isAuthenticated)
                        }
                    }
                    if let name = ble.connectedName {
                        Text("Terhubung: \(name)").font(.footnote)
                    }
                    Text(statusText).font(.footnote).foregroundStyle(.secondary)
                    if ble.isAuthenticated {
                        Button("Kirim tes belokan lagi") {
                            ble.sendTestNotification()
                        }
                    }
                    Button(ble.phase.isBusy
                           ? "Batalkan koneksi"
                           : "Lepas channel (balikkan ke Mi Fitness)",
                           role: .destructive) {
                        ble.releaseChannel()
                    }
                    .disabled(!ble.phase.isBusy && ble.connectedName == nil && !ble.isAuthenticated)
                }

                if !ble.logLines.isEmpty {
                    Section("Log BLE") {
                        ForEach(Array(ble.logLines.suffix(40).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                }
            }
            .navigationTitle("BLE langsung")
            .onAppear { ble.start() }
            .fileImporter(isPresented: $showFolderPicker,
                          allowedContentTypes: [.folder, .data],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    do {
                        foundKeys = try AuthKeyImport.load(from: url)
                        authKeyStatus = "Ketemu \(foundKeys.count) key. Pilih yang untuk Watch S1 kamu."
                    } catch {
                        authKeyStatus = error.localizedDescription
                    }
                case .failure(let error):
                    authKeyStatus = "Pilih folder gagal: \(error.localizedDescription)"
                }
            }
        }
    }

    private var statusText: String {
        switch ble.phase {
        case .idle: return "Status: siap."
        case .searching: return "Status: scan FE95…"
        case .connecting: return "Status: connect + discover karakteristik…"
        case .authenticating: return "Status: auth handshake…"
        case .authenticated: return "Status: ✅ auth berhasil, channel dipegang S1 Nav."
        case .failed(let message): return "Status: gagal — \(message)"
        }
    }
}


// MARK: - Tab Aplikasi watch (install .rpk langsung via BLE)

struct WatchAppsView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var showRpkPicker = false
    @State private var appToDelete: BLEManager.WatchApp?
    @State private var showRestartConfirm = false
    @State private var showResetConfirm = false
    @State private var showFacePicker = false
    @State private var catalogFaces: [CatalogFace] = []
    @State private var catalogStatus: String?
    @State private var catalogLoading = false
    @State private var catalogApps: [CatalogFace] = []
    @State private var appCatalogStatus: String?
    @State private var appCatalogLoading = false
    @State private var showMusicPicker = false
    @State private var musicFileName: String?
    @State private var musicFileSize: Int?
    @State private var musicData: Data?
    @State private var musicDurationSec: Int = 0

    struct CatalogFace: Identifiable {
        let id: String
        let name: String
        let previewURL: URL?
        let downloadURL: URL?
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Status") {
                    Text(ble.isAuthenticated
                         ? "Terhubung + auth ke Watch S1. Install jalan langsung dari iPhone ini."
                         : "Belum terhubung. Connect + auth dulu di tab BLE langsung (tutup Mi Fitness, jangan unpair).")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let status = ble.installStatus {
                        Text(status).font(.footnote)
                    }
                    if let diag = ble.musicDiagStatus {
                        Text(diag)
                            .font(.footnote.monospaced().bold())
                            .foregroundStyle(.yellow)
                            .textSelection(.enabled)
                    }
                    if let progress = ble.installProgress {
                        ProgressView(value: progress)
                    }
                }
                Section("Rescue watch (bootloop / crash)") {
                    Text("Watch stuck logo tapi BLE nyambung? Ganti watchface aktifnya dari sini — itu penyebab crash paling mungkin. Restart/reset di bawah eksperimen: perintah resminya tidak terdokumentasi, watch bisa saja mengabaikan.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Cek baterai watch", systemImage: "battery.100") { ble.checkBattery() }
                        .disabled(!ble.isAuthenticated)
                    if let battery = ble.batteryStatus {
                        Text(battery).font(.footnote.bold())
                    }
                    Button("Selamatkan v4: hapus face lama + install face aman", systemImage: "lifepreserver.fill") {
                        ble.rescueV4InstallSafeFace()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Selamatkan v3: ganti ke watchface aman", systemImage: "lifepreserver") {
                        ble.rescueBlindSwitch()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated)
                    Button("Selamatkan: ganti watchface (dari daftar)", systemImage: "list.bullet") {
                        ble.rescueSwitchWatchface()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated)
                    ForEach(Array(ble.watchfaces.enumerated()), id: \.offset) { _, face in
                        HStack {
                            Text(face.name + (face.active ? " (aktif)" : ""))
                            Spacer()
                            if !face.active {
                                Button("Pakai") { ble.setWatchface(id: face.id, name: face.name) }
                                    .disabled(!ble.isAuthenticated)
                            }
                        }
                    }
                    if let rescue = ble.rescueStatus {
                        Text(rescue).font(.footnote)
                    }
                    Button("Coba semua perintah rescue", systemImage: "wrench.and.screwdriver") {
                        ble.rescueSweepAll()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated)
                    Button("Hapus watchface aktif (4/2)", role: .destructive) { ble.deleteActiveWatchface() }
                        .disabled(!ble.isAuthenticated)
                    Button("Restart watch (eksperimen)", role: .destructive) { showRestartConfirm = true }
                        .disabled(!ble.isAuthenticated)
                    Button("Reset pabrik (eksperimen)", role: .destructive) { showResetConfirm = true }
                        .disabled(!ble.isAuthenticated)
                }
                Section("Install app ke watch (0.2.61, Maps v25 + Kalendar v4 + Rescue v4)") {
                    Text("IKON: sesudah install, sambungkan watch ke WiFi — ikon menu baru muncul (terbukti 28 Des). Maps v23 + Kalendar baru. Jangan hapus/reset.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Refresh menu watch", systemImage: "arrow.clockwise") {
                        ble.refreshWatchMenu()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    HStack {
                        Button("Layout kotak", systemImage: "square.grid.2x2") { ble.setWatchAppLayout(0) }
                        Button("Layout list", systemImage: "list.bullet") { ble.setWatchAppLayout(1) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Install Kalkulator ke watch (tes dulu)", systemImage: "plusminus") {
                        ble.installBundledApp(resource: "S1Calc.rpk.b64", displayName: "Kalkulator")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Install Music asli (tes ikon)", systemImage: "music.note") {
                        ble.installBundledApp(resource: "MusicReal.rpk.b64", displayName: "Music asli (tes ikon)")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Install Maps ke Watch S1", systemImage: "map.fill") {
                        ble.installBundledApp(resource: "S1NavMaps.rpk.b64", displayName: "S1 Nav Maps")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Install Kalendar ke watch", systemImage: "calendar") {
                        ble.installBundledApp(resource: "S1Cal.rpk.b64", displayName: "Kalendar")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Pilih file .rpk dari Files…") { showRpkPicker = true }
                        .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Text("Belum terverifikasi di watch: hasil install (code 20/2) tampil di Status atas + log tab BLE. Screenshot itu kalau gagal.")
                        .font(.footnote).foregroundStyle(.orange)
                }
                Section("Musik ke watch") {
                    Text("Taruh watch di charger dulu sebelum upload musik, biar baterai tidak jadi alasan gagal di tengah jalan.")
                        .font(.footnote.bold()).foregroundStyle(.orange)
                    Text("Langkah: 1) Connect+auth di tab BLE. 2) Pilih file MP3/WAV dari Files (m4a tidak bisa). 3) Upload musik ke watch, tunggu selesai. 4) Buka Music player di watch — kalau ikonnya belum ada, sambungkan watch ke WiFi dulu. Tombol Cek dukungan = lihat daftar lagu di watch.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let diag = ble.musicDiagStatus {
                        Text(diag)
                            .font(.footnote.monospaced().bold())
                            .foregroundStyle(.yellow)
                            .textSelection(.enabled)
                    }
                    Button("Upload suara ikan tes (bawaan app, 12 KB)", systemImage: "fish.fill") {
                        ble.uploadBundledTestMusic()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Pilih file musik dari Files… (MP3/WAV)", systemImage: "music.note") { showMusicPicker = true }
                    if let musicFileName {
                        let ext = (musicFileName as NSString).pathExtension.lowercased()
                        if ext == "mp3" || ext == "wav" {
                            Text("\(musicFileName) · \((musicFileSize ?? 0) / 1024) KB — siap diupload.")
                                .font(.footnote)
                        } else {
                            Text("\(musicFileName) format .\(ext) tidak didukung watch (hanya MP3/WAV). Convert dulu ke MP3, mis. di PC/online converter, lalu pilih file MP3-nya. Ganti nama ekstensi saja tidak mengubah format.")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                    }
                    if !ble.watchSongs.isEmpty {
                        Text("Lagu di watch: " + ble.watchSongs.joined(separator: ", "))
                            .font(.footnote).foregroundStyle(.green)
                    }
                    Button("Cek dukungan + daftar lagu watch", systemImage: "music.note.list") {
                        ble.probeMusicSupport()
                    }
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Upload musik ke watch", systemImage: "arrow.up.circle.fill") {
                        if let musicData, let musicFileName {
                            ble.uploadMusic(data: musicData, fileName: musicFileName,
                                            durationSec: musicDurationSec)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(musicData == nil || !ble.isAuthenticated || ble.isInstallingApp
                              || !["mp3", "wav"].contains(((musicFileName ?? "") as NSString).pathExtension.lowercased()))
                }
                Section("Katalog aplikasi komunitas") {
                    Text("Katalog komunitas face.miwatch.de (dari Mi Fitness mod v2.2): hanya model + negara + jumlah yang dikirim, tanpa MAC/DID/akun. Kalau server tidak menjawab, katalog bawaan di atas tetap jalan.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(appCatalogLoading ? "Memuat katalog aplikasi…" : "Muat katalog aplikasi") {
                        Task { await loadAppCatalog() }
                    }
                    .disabled(appCatalogLoading)
                    if let appCatalogStatus {
                        Text(appCatalogStatus).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(catalogApps) { app in
                        HStack(spacing: 12) {
                            if let preview = app.previewURL {
                                AsyncImage(url: preview) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Color.gray.opacity(0.2)
                                }
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            Text(app.name)
                            Spacer()
                            Button("Install") {
                                Task { await downloadAndInstallApp(app) }
                            }
                            .disabled(app.downloadURL == nil || !ble.isAuthenticated || ble.isInstallingApp)
                        }
                    }
                }
                Section("Terinstall di watch") {
                    Button("Baca daftar aplikasi (read-only)", systemImage: "list.bullet") { ble.listWatchApps() }
                        .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    if ble.watchApps.isEmpty {
                        Text("Belum dibaca, atau watch melaporkan kosong.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(ble.watchApps) { app in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name)
                                Text("\(app.id) · v\(app.versionCode)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Buka") { ble.openWatchApp(app) }
                                .buttonStyle(.bordered)
                                .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                            if app.canRemove {
                                Button("Hapus", role: .destructive) { appToDelete = app }
                                    .disabled(ble.isInstallingApp)
                            }
                        }
                    }
                }
                Section("Watchface (katalog komunitas)") {
                    Text("Katalog dari miwatch.conversmod.ru. App hanya mengirim model watch (M2112W1), tanpa MAC/DID/akun. Install watchface via BLE belum terverifikasi di S1.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(catalogLoading ? "Memuat katalog…" : (catalogStatus?.contains("tidak menjawab") == true || catalogStatus?.contains("kosong") == true ? "Coba lagi katalog watchface" : "Muat katalog watchface")) {
                        Task { await loadCatalog() }
                    }
                    .disabled(catalogLoading)
                    Button("Pilih file watchface .bin dari Files…") { showFacePicker = true }
                        .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    if let catalogStatus {
                        Text(catalogStatus).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(catalogFaces) { face in
                        HStack(spacing: 12) {
                            if let preview = face.previewURL {
                                AsyncImage(url: preview) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Color.gray.opacity(0.2)
                                }
                                .frame(width: 56, height: 56)
                                .clipShape(Circle())
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(face.name)
                                if face.downloadURL == nil {
                                    Text("Link download tidak ada di katalog")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("Install") {
                                Task { await downloadAndInstall(face) }
                            }
                            .disabled(face.downloadURL == nil || !ble.isAuthenticated || ble.isInstallingApp)
                        }
                    }
                }
                if !ble.logLines.isEmpty {
                    Section("Log") {
                        ForEach(Array(ble.logLines.suffix(40).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                }
            }
            .navigationTitle("Aplikasi watch")
            .confirmationDialog("Hapus aplikasi ini dari watch?",
                                isPresented: Binding(
                                    get: { appToDelete != nil },
                                    set: { if !$0 { appToDelete = nil } }),
                                titleVisibility: .visible) {
                if let app = appToDelete {
                    Button("Hapus \(app.name)", role: .destructive) {
                        ble.deleteWatchApp(app)
                        appToDelete = nil
                    }
                }
                Button("Batal", role: .cancel) { appToDelete = nil }
            }
            .confirmationDialog("Restart watch sekarang?", isPresented: $showRestartConfirm, titleVisibility: .visible) {
                Button("Restart watch", role: .destructive) { ble.restartWatchExperiment() }
                Button("Batal", role: .cancel) {}
            } message: {
                Text("Perintah eksperimen, belum terbukti di S1. Data tidak dihapus kalau berhasil.")
            }
            .confirmationDialog("Reset pabrik watch?", isPresented: $showResetConfirm, titleVisibility: .visible) {
                Button("Reset pabrik", role: .destructive) { ble.factoryResetExperiment() }
                Button("Batal", role: .cancel) {}
            } message: {
                Text("Kalau berhasil: semua app, watchface, musik, dan data di watch hilang, auth key berubah dan harus pairing ulang di Mi Fitness. Perintahnya eksperimen, belum terbukti.")
            }
            .fileImporter(isPresented: $showFacePicker,
                          allowedContentTypes: [.data],
                          allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        ble.installWatchface(data: data, fileName: url.lastPathComponent)
                    }
                }
            }
            .fileImporter(isPresented: $showMusicPicker,
                          allowedContentTypes: [.audio, .mp3, .wav],
                          allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    musicFileName = url.lastPathComponent
                    musicData = try? Data(contentsOf: url)
                    musicFileSize = musicData?.count
                    musicDurationSec = 0
                    let pickedURL = url
                    Task {
                        if let duration = try? await AVURLAsset(url: pickedURL).load(.duration) {
                            musicDurationSec = Int(CMTimeGetSeconds(duration))
                        }
                    }
                }
            }
            .fileImporter(isPresented: $showRpkPicker,
                          allowedContentTypes: [.data],
                          allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url) {
                        ble.installApp(data: data, fileName: url.lastPathComponent)
                    }
                }
            }
        }
    }

    // Katalog conversmod: hanya parameter model yang dikirim.
    // Server ini sering timeout (terverifikasi 27 Des 2026 dari dua
    // jaringan); UI harus bilang server tidak menjawab, bukan
    // menyalahkan format.
    private func loadCatalog() async {
        catalogLoading = true
        defer { catalogLoading = false }
        catalogStatus = "Menghubungi server katalog watchface…"
        var sawResponse = false
        // Bentuk benar dari analisis APK mod (Drive): POST form-encoded
        // ke https://miwatch.conversmod.ru/api/<op> dengan field
        // model, firmware_version, page, size. GET api/watchface/
        // yang lama salah. Hanya model+firmware, tanpa MAC/DID.
        for model in ["M2112W1", "midr.watch.k62"] {
            for op in ["get_hot_watchface_list", "get_watchface_list"] {
                guard let url = URL(string: "https://miwatch.conversmod.ru/api/\(op)") else { continue }
                var request = URLRequest(url: url, timeoutInterval: 8)
                request.httpMethod = "POST"
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.setValue("S1Nav/0.2", forHTTPHeaderField: "User-Agent")
                let form = "model=\(model)&firmware_version=1.4.174&page=1&size=20"
                request.httpBody = Data(form.utf8)
                guard let (data, response) = try? await URLSession.shared.data(for: request)
                else { continue }
                sawResponse = true
                guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty,
                      let json = try? JSONSerialization.jsonObject(with: data)
                else { continue }
                let faces = Self.parseCatalog(json)
                if !faces.isEmpty {
                    catalogFaces = faces
                    catalogStatus = "\(faces.count) watchface dari katalog."
                    return
                }
            }
        }
        catalogStatus = sawResponse
            ? "Server katalog menjawab tapi daftarnya kosong untuk model Watch S1. Tap Coba lagi nanti, atau install dari file .bin."
            : "Server katalog watchface tidak menjawab (timeout). Ini masalah server komunitasnya, bukan watch kamu. Tap Coba lagi nanti, atau install dari file .bin."
    }

    private func downloadAndInstall(_ face: CatalogFace) async {
        guard let url = face.downloadURL else { return }
        catalogStatus = "Mengunduh \(face.name)…"
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count > 1000 else {
                catalogStatus = "Download \(face.name) gagal."
                return
            }
            catalogStatus = nil
            ble.installWatchface(data: data, fileName: face.name)
        } catch {
            catalogStatus = "Download gagal: \(error.localizedDescription)"
        }
    }

    private func loadAppCatalog() async {
        appCatalogLoading = true
        defer { appCatalogLoading = false }
        // Model string Mi Fitness untuk Watch S1 belum terkonfirmasi;
        // coba kandidat codename lalu nomor model global.
        for model in ["midr.watch.k62a", "midr.watch.k62", "M2112W1", "M2108W1"] {
            let param: [String: Any] = ["count": 20, "country": "ID",
                                        "model": model, "next_key": ""]
            guard let json = try? JSONSerialization.data(withJSONObject: param),
                  let jsonText = String(data: json, encoding: .utf8),
                  let url = URL(string: "https://face.miwatch.de/api/v2/get_watch_app_list")
            else { continue }
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded",
                             forHTTPHeaderField: "Content-Type")
            let encoded = jsonText.addingPercentEncoding(
                withAllowedCharacters: .alphanumerics) ?? jsonText
            request.httpBody = Data("data=\(encoded)".utf8)
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let parsed = try? JSONSerialization.jsonObject(with: data)
            else { continue }
            let apps = Self.parseCatalog(parsed)
            if !apps.isEmpty {
                catalogApps = apps
                appCatalogStatus = "\(apps.count) aplikasi dari katalog komunitas."
                return
            }
        }
        appCatalogStatus = "Server katalog menjawab model not found untuk semua kode S1 (dan model kontrol lain juga) — katalog ini tampaknya butuh perangkat terikat/MAC, yang sengaja tidak kami kirim. Pakai katalog bawaan S1 Nav di atas."
    }

    private func downloadAndInstallApp(_ app: CatalogFace) async {
        guard let url = app.downloadURL else { return }
        appCatalogStatus = "Mengunduh \(app.name)…"
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count > 1000 else {
                appCatalogStatus = "Download \(app.name) gagal."
                return
            }
            appCatalogStatus = nil
            ble.installApp(data: data, fileName: app.name)
        } catch {
            appCatalogStatus = "Download gagal: \(error.localizedDescription)"
        }
    }

    /// Parser generik: cari objek JSON yang punya nama + URL preview/download,
    /// karena bentuk persis API komunitas ini tidak terdokumentasi.
    private static func parseCatalog(_ json: Any) -> [CatalogFace] {
        var faces: [CatalogFace] = []
        var seen = Set<String>()
        func urlValue(_ dict: [String: Any], keys: [String]) -> URL? {
            for key in keys {
                if let value = dict[key] as? String,
                   let url = URL(string: value),
                   url.scheme == "https" || url.scheme == "http" {
                    return url
                }
            }
            return nil
        }
        func walk(_ value: Any) {
            if faces.count >= 60 { return }
            if let dict = value as? [String: Any] {
                let name = (dict["name"] as? String) ?? (dict["title"] as? String)
                    ?? (dict["face_name"] as? String)
                let preview = urlValue(dict, keys: ["preview", "preview_url", "image",
                                                    "image_url", "icon", "icon_url", "cover"])
                let download = urlValue(dict, keys: ["download_url", "download", "file_url",
                                                     "url", "bin_url", "package_url"])
                if let name, !name.isEmpty, preview != nil || download != nil {
                    let id = (dict["id"] as? NSNumber)?.stringValue
                        ?? (dict["id"] as? String) ?? name
                    if seen.insert(id).inserted {
                        faces.append(CatalogFace(id: id, name: name,
                                                 previewURL: preview,
                                                 downloadURL: download))
                    }
                }
                for child in dict.values { walk(child) }
            } else if let array = value as? [Any] {
                for child in array { walk(child) }
            }
        }
        walk(json)
        return faces
    }
}
