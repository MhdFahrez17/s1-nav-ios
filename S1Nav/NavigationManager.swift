import Foundation
import MapKit
import CoreLocation
import Combine
import AVFoundation

/// Hasil pencarian gabungan OpenStreetMap (Photon) + Apple Maps.
struct PlaceResult: Identifiable, Equatable {
    let id: String
    let name: String
    let address: String
    let city: String?
    let latitude: Double
    let longitude: Double
    let source: String
    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
    static func == (a: PlaceResult, b: PlaceResult) -> Bool { a.id == b.id }
}

/// Navigasi sisi iPhone: cari tujuan (MapKit), hitung rute (MKDirections),
/// ikuti posisi (CoreLocation) atau simulasi rute untuk tes di tempat.
@MainActor
final class NavigationManager: NSObject, ObservableObject {
    @Published var searchText = ""
    @Published var searchResults: [PlaceResult] = []
    @Published var searchSuggestions: [PlaceResult] = []
    @Published var isSearching = false
    @Published var destinationName: String?
    @Published var steps: [NavStep] = []
    @Published var currentStepIndex = 0
    @Published var totalDistance: Double = 0
    @Published var expectedTravelTime: TimeInterval = 0
    @Published var isNavigating = false
    @Published var isSimulating = false
    @Published var statusMessage = "Cari tujuan dulu bro."
    @Published var userLocation: CLLocationCoordinate2D?
    @Published var userHeading: Double?
    /// Nama jalan posisi sekarang (reverse geocode), buat Maps watch
    /// tanpa rute aktif — bukan demo.
    @Published var currentStreet: String?
    private var lastGeocodeAt = Date.distantPast
    private var lastGeocodeLoc: CLLocation?
    @Published var locationAccuracy: Double?
    @Published var locationAuthorized = false
    @Published var destinationCoordinate: CLLocationCoordinate2D?
    @Published var routePolyline: MKPolyline?
    /// Alternatif rute ala Google Maps: (jarak m, waktu detik, ringkasan jalan).
    @Published var routeOptions: [(distance: Double, time: TimeInterval, summary: String)] = []
    @Published var selectedRouteIndex = 0
    @Published var voiceEnabled: Bool {
        didSet { UserDefaults.standard.set(voiceEnabled, forKey: "voiceEnabled") }
    }
    /// Jarak tersisa (meter) menuju manuver berikutnya, dari GPS
    /// atau tes pendekatan. Nil kalau belum ada data.
    @Published var distanceToManeuver: Double?
    /// Judul notifikasi navigasi terakhir yang terkirim (buat UI/log).
    @Published var lastNotificationTitle: String?
    /// Status notif watch yang selalu tampil di sheet (terkirim/antre).
    @Published var watchNotificationStatus: String?
    /// Pin hasil tap POI / long-press peta / lokasi sendiri.
    @Published var selectedPlace: PlaceResult?
    @Published var isResolvingPlace = false
    /// True selama tes pendekatan 300→20 m berjalan (label tombol UI).
    @Published var isApproachTestRunning = false

    // Pengaturan tampilan (tersimpan otomatis)
    @Published var screenStyle: ScreenStyle {
        didSet { UserDefaults.standard.set(screenStyle.rawValue, forKey: "screenStyle") }
    }
    @Published var muteNotifications: Bool {
        didSet { UserDefaults.standard.set(muteNotifications, forKey: "muteNotifications") }
    }
    @Published var vibrateBeforeTurn: Bool {
        didSet { UserDefaults.standard.set(vibrateBeforeTurn, forKey: "vibrateBeforeTurn") }
    }

    /// Diisi S1NavApp: jalur BLE langsung tahap 2 (kalau sudah auth,
    /// belokan dikirim ke watch tanpa Mi Fitness).
    weak var ble: BLEManager?

    private let locationManager = CLLocationManager()
    private var route: MKRoute?
    private var allRoutes: [MKRoute] = []
    private var lastMode: TransportMode = .jalanKaki
    private var lastRerouteAt: Date = .distantPast
    private let speech = AVSpeechSynthesizer()
    private var simulationTimer: Timer?
    private var pendingFarDestination: String?
    /// Titik akhir tiap langkah (sejajar indeks dengan `steps` yang
    /// sudah disaring) — acuan hitung jarak tersisa + maju langkah.
    private var stepEndCoordinates: [CLLocationCoordinate2D] = []
    /// Anti-spam bucket jarak notifikasi (lihat NavNotificationPolicy).
    private var navPolicy = NavNotificationPolicy()
    private var approachTestTask: Task<Void, Never>?
    private var approachTestGeneration = 0

    override init() {
        let defaults = UserDefaults.standard
        screenStyle = ScreenStyle(rawValue: defaults.string(forKey: "screenStyle") ?? "") ?? .dasbor
        muteNotifications = defaults.bool(forKey: "muteNotifications")
        vibrateBeforeTurn = defaults.object(forKey: "vibrateBeforeTurn") == nil
            ? true : defaults.bool(forKey: "vibrateBeforeTurn")
        voiceEnabled = defaults.object(forKey: "voiceEnabled") == nil
            ? true : defaults.bool(forKey: "voiceEnabled")
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
    }

    var currentStep: NavStep? {
        steps.indices.contains(currentStepIndex) ? steps[currentStepIndex] : nil
    }
    var nextStep: NavStep? {
        steps.indices.contains(currentStepIndex + 1) ? steps[currentStepIndex + 1] : nil
    }
    var remainingDistance: Double {
        steps.dropFirst(currentStepIndex).reduce(0) { $0 + $1.distanceMeters }
    }
    /// ETA tersisa sebanding sisa jarak (perkiraan, bukan lalu lintas live).
    var remainingTravelTime: TimeInterval {
        guard totalDistance > 0 else { return expectedTravelTime }
        return expectedTravelTime * min(1, remainingDistance / totalDistance)
    }
    var arrivalTimeText: String {
        let f = DateFormatter(); f.locale = Locale(identifier: "id_ID")
        f.dateFormat = "HH.mm"
        return f.string(from: Date().addingTimeInterval(remainingTravelTime))
    }
    /// Reverse geocode throttled (15 dtk / 50 m): jalan asli
    /// posisi sekarang, dipakai frame Maps watch tanpa rute.
    func updateCurrentStreet(_ loc: CLLocation) {
        let moved = lastGeocodeLoc.map { loc.distance(from: $0) } ?? 999
        guard Date().timeIntervalSince(lastGeocodeAt) > 15 || moved > 50 else { return }
        lastGeocodeAt = Date(); lastGeocodeLoc = loc
        Task { [weak self] in
            let marks = try? await CLGeocoder().reverseGeocodeLocation(loc)
            guard let self, let m = marks?.first else { return }
            self.currentStreet = m.thoroughfare ?? m.name ?? m.subLocality ?? m.locality
        }
    }
    // MARK: - Denah jalan asli buat Maps watch (OSM Overpass)
    /// Segmen jalan sekitar posisi: (lat1,lon1,lat2,lon2,kelas 2=mayor/1=minor)
    private var roadSegments: [(Double, Double, Double, Double, Int)] = []
    private var roadCenter: CLLocationCoordinate2D?
    private var lastRoadFetchAt = Date.distantPast
    private var roadFetchInFlight = false
    private var watchFrameCount = 0
    func resetWatchDenah() { watchFrameCount = 0 }
    private func relMeters(_ c: CLLocationCoordinate2D,
                           from u: CLLocationCoordinate2D) -> (Int, Int) {
        let dx = (c.longitude - u.longitude) * 111_320 * cos(u.latitude * .pi / 180)
        let dy = (c.latitude - u.latitude) * 110_540
        return (Int(dx.rounded()), Int(dy.rounded()))
    }
    /// Ambil jalan OSM radius 420 m (throttle: geser >120 m / 60 dtk).
    func refreshRoadsIfNeeded(_ u: CLLocationCoordinate2D) {
        let moved = roadCenter.map {
            CLLocation(latitude: $0.latitude, longitude: $0.longitude)
                .distance(from: CLLocation(latitude: u.latitude, longitude: u.longitude))
        } ?? 9999
        guard !roadFetchInFlight,
              moved > 120 || Date().timeIntervalSince(lastRoadFetchAt) > 60 else { return }
        roadFetchInFlight = true; lastRoadFetchAt = Date()
        let q = "[out:json][timeout:10];way[highway~\"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential|living_street|service|pedestrian|path|footway|cycleway)$\"](around:420,\(u.latitude),\(u.longitude));out geom;"
        var req = URLRequest(url: URL(string: "https://overpass-api.de/api/interpreter")!)
        req.httpMethod = "POST"; req.timeoutInterval = 12
        req.httpBody = ("data=" + (q.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? "")).data(using: .utf8)
        Task { [weak self] in
            defer { Task { @MainActor in self?.roadFetchInFlight = false } }
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let els = json["elements"] as? [[String: Any]] else { return }
            var segs: [(Double, Double, Double, Double, Int)] = []
            for el in els {
                let hw = (el["tags"] as? [String: Any])?["highway"] as? String ?? ""
                let major = ["motorway","trunk","primary","secondary","tertiary"].contains(hw)
                guard let geom = el["geometry"] as? [[String: Any]], geom.count > 1 else { continue }
                for i in 1..<geom.count {
                    guard let la1 = geom[i-1]["lat"] as? Double, let lo1 = geom[i-1]["lon"] as? Double,
                          let la2 = geom[i]["lat"] as? Double, let lo2 = geom[i]["lon"] as? Double
                    else { continue }
                    segs.append((la1, lo1, la2, lo2, major ? 2 : 1))
                }
            }
            await MainActor.run {
                guard let self, !segs.isEmpty else { return }
                self.roadSegments = segs; self.roadCenter = u
            }
        }
    }
    /// Field denah buat frame watch. roads dikirim frame awal + tiap
    /// 15 frame (watch cache); rcx/rcy tiap frame biar denah geser
    /// ngikutin user. route/dest/man = meter rel. user.
    func watchDenahFields(user u: CLLocationCoordinate2D) -> [String: Any] {
        refreshRoadsIfNeeded(u)
        watchFrameCount += 1
        var out: [String: Any] = [:]
        if let c = roadCenter {
            let (cx, cy) = relMeters(c, from: u)
            out["rcx"] = cx; out["rcy"] = cy
            if watchFrameCount <= 3 || watchFrameCount % 15 == 0 {
                let sorted = roadSegments.sorted { $0.4 > $1.4 }
                var parts: [String] = []
                for seg in sorted.prefix(110) {
                    let a = relMeters(CLLocationCoordinate2D(latitude: seg.0, longitude: seg.1), from: c)
                    let b = relMeters(CLLocationCoordinate2D(latitude: seg.2, longitude: seg.3), from: c)
                    parts.append("\(a.0),\(a.1),\(b.0),\(b.1),\(seg.4)")
                }
                if !parts.isEmpty { out["roads"] = parts.joined(separator: ";") }
            }
        }
        if let poly = routePolyline, poly.pointCount > 1 {
            var pts: [String] = []; var last: (Int, Int)?
            for i in 0..<poly.pointCount {
                let r = relMeters(poly.points()[i].coordinate, from: u)
                if abs(r.0) > 460 || abs(r.1) > 460 { continue }
                if let l = last, abs(r.0 - l.0) + abs(r.1 - l.1) < 18 { continue }
                pts.append("\(r.0),\(r.1)"); last = r
                if pts.count >= 45 { break }
            }
            out["route"] = pts.joined(separator: ";")
        } else { out["route"] = "" }
        if let d = destinationCoordinate {
            let r = relMeters(d, from: u); out["dest"] = "\(r.0),\(r.1)"
        } else { out["dest"] = "" }
        if stepEndCoordinates.indices.contains(currentStepIndex) {
            let r = relMeters(stepEndCoordinates[currentStepIndex], from: u)
            out["man"] = "\(r.0),\(r.1)"
        } else { out["man"] = "" }
        return out
    }
    func clearRoute() {
        stopNavigation()
        steps = []; stepEndCoordinates = []; route = nil; routePolyline = nil
        allRoutes = []; routeOptions = []; selectedRouteIndex = 0
        destinationName = nil; destinationCoordinate = nil
        totalDistance = 0; expectedTravelTime = 0; currentStepIndex = 0
        distanceToManeuver = nil; lastNotificationTitle = nil
        watchNotificationStatus = nil; selectedPlace = nil
        statusMessage = "Rute dihapus. Cari tujuan baru bro."
    }

    // MARK: - Pencarian tujuan

    /// Nyalakan update lokasi sejak tab Navigasi dibuka, supaya titik
    /// lokasi pengguna tampil di peta dan pencarian terbias ke sekitar
    /// posisi sebenarnya (sebelumnya lokasi baru jalan saat navigasi
    /// dimulai, jadi search tidak terbias dan bisa memilih kota lain).
    func startLocationUpdates() {
        locationAuthorized = locationManager.authorizationStatus == .authorizedWhenInUse
            || locationManager.authorizationStatus == .authorizedAlways
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        locationManager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() {
            locationManager.startUpdatingHeading()
        }
    }

    /// Saran saat mengetik dari Photon (OSM), dibias lokasi sekarang.
    /// Apple Maps di Indonesia sering cuma mengembalikan tempat jauh
    /// (mis. "podomoro" dari Bojongsoang -> Lampung 344 km), Photon
    /// dengan lat/lon mengembalikan Podomoro Park Bandung di atas.
    private var suggestionTask: Task<Void, Never>?
    func updateSearchSuggestions() {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        startLocationUpdates()
        suggestionTask?.cancel()
        if q.count < 2 { searchSuggestions = []; return }
        suggestionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, !Task.isCancelled else { return }
            let found = await self.photonSearch(query: q, limit: 6, bounded: true)
            if !Task.isCancelled { self.searchSuggestions = found }
        }
    }

    func distanceToUser(_ place: PlaceResult) -> Double? {
        guard let loc = userLocation else { return nil }
        return CLLocation(latitude: loc.latitude, longitude: loc.longitude)
            .distance(from: CLLocation(latitude: place.latitude, longitude: place.longitude))
    }

    func search(queryOverride: String? = nil) async {
        let query = (queryOverride ?? searchText).trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        if queryOverride != nil { searchText = query }
        searchSuggestions = []
        isSearching = true
        defer { isSearching = false }
        startLocationUpdates()
        for _ in 0..<15 where userLocation == nil && locationAuthorized {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // OSM dulu (terbias + bounded sekitar pengguna), Apple sebagai
        // pelengkap. Keduanya digabung, dedupe, urut jarak.
        async let osmBounded = photonSearch(query: query, limit: 15, bounded: true)
        async let apple = appleSearch(query: query)
        var merged = await osmBounded + apple
        if merged.isEmpty {
            merged = await photonSearch(query: query, limit: 15, bounded: false)
        }
        searchResults = ranked(merged, query: query)
        if searchResults.isEmpty {
            statusMessage = "Tidak ketemu di sekitar kamu. Coba tambah nama kota, mis. 'Podomoro Bandung'."
        } else if userLocation == nil {
            statusMessage = "Lokasi belum ketemu, hasil belum tentu dekat. Nyalakan izin lokasi, lalu cari lagi."
        } else {
            statusMessage = "Hasil terdekat di atas (OpenStreetMap + Apple Maps)."
        }
    }

    private struct PhotonResponse: Decodable {
        struct Feature: Decodable {
            struct Properties: Decodable {
                let osm_id: Int?
                let name: String?
                let street: String?
                let district: String?
                let city: String?
                let county: String?
                let state: String?
                let country: String?
            }
            struct Geometry: Decodable { let coordinates: [Double] }
            let properties: Properties
            let geometry: Geometry
        }
        let features: [Feature]
    }

    private func photonSearch(query: String, limit: Int, bounded: Bool) async -> [PlaceResult] {
        var components = URLComponents(string: "https://photon.komoot.io/api/")!
        var items = [URLQueryItem(name: "q", value: query),
                     URLQueryItem(name: "limit", value: String(limit))]
        if let loc = userLocation {
            items.append(URLQueryItem(name: "lat", value: String(loc.latitude)))
            items.append(URLQueryItem(name: "lon", value: String(loc.longitude)))
            if bounded {
                // Kotak ~±55 km di sekitar pengguna: hasil kota lain
                // yang jauh tidak ikut masuk sama sekali.
                let bbox = "\(loc.longitude - 0.55),\(loc.latitude - 0.5),"
                    + "\(loc.longitude + 0.55),\(loc.latitude + 0.5)"
                items.append(URLQueryItem(name: "bbox", value: bbox))
            }
        }
        components.queryItems = items
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("S1Nav/0.2.38 (iOS; pencarian tempat)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(PhotonResponse.self, from: data)
        else { return [] }
        return decoded.features.compactMap { feature in
            guard feature.geometry.coordinates.count == 2,
                  let name = feature.properties.name, !name.isEmpty else { return nil }
            let p = feature.properties
            let address = [p.street, p.district, p.city, p.county, p.state]
                .compactMap { $0 }.filter { !$0.isEmpty }
                .joined(separator: ", ")
            return PlaceResult(
                id: "osm-\(p.osm_id ?? Int(feature.geometry.coordinates[0] * 1e6))-\(name)",
                name: name, address: address,
                city: p.city ?? p.county,
                latitude: feature.geometry.coordinates[1],
                longitude: feature.geometry.coordinates[0],
                source: "OSM")
        }
    }

    private func appleSearch(query: String) async -> [PlaceResult] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        if let loc = userLocation {
            request.region = MKCoordinateRegion(center: loc,
                latitudinalMeters: 80000, longitudinalMeters: 80000)
        }
        guard let items = try? await MKLocalSearch(request: request).start().mapItems
        else { return [] }
        return items.map { item in
            PlaceResult(
                id: "apple-\(item.name ?? "")-\(item.placemark.coordinate.latitude),\(item.placemark.coordinate.longitude)",
                name: item.name ?? "Tanpa nama",
                address: item.placemark.title ?? "",
                city: item.placemark.locality ?? item.placemark.subAdministrativeArea,
                latitude: item.placemark.coordinate.latitude,
                longitude: item.placemark.coordinate.longitude,
                source: "Apple")
        }
    }

    /// Dedupe (nama sama + <200 m = tempat yang sama), buang yang
    /// sangat jauh kalau ada yang dekat, urut jarak terdekat.
    private func ranked(_ places: [PlaceResult], query: String) -> [PlaceResult] {
        var unique: [PlaceResult] = []
        for place in places {
            let duplicate = unique.contains { existing in
                existing.name.lowercased() == place.name.lowercased()
                    && CLLocation(latitude: existing.latitude, longitude: existing.longitude)
                        .distance(from: CLLocation(latitude: place.latitude,
                                                   longitude: place.longitude)) < 200
            }
            if !duplicate { unique.append(place) }
        }
        if userLocation != nil {
            let hasNear = unique.contains { (distanceToUser($0) ?? .infinity) <= 30000 }
            if hasNear {
                unique = unique.filter { (distanceToUser($0) ?? .infinity) <= 100000 }
            }
            unique.sort { (distanceToUser($0) ?? .infinity) < (distanceToUser($1) ?? .infinity) }
        }
        return Array(unique.prefix(12))
    }

    // MARK: - Pin dari peta (tap POI / long-press / lokasi sendiri)

    /// Tap POI atau long-press di mana saja: jatuhkan pin, lalu
    /// reverse-geocode nama + alamatnya. Pin tampil duluan supaya
    /// terasa responsif, alamat menyusul.
    func selectMapCoordinate(_ coordinate: CLLocationCoordinate2D,
                             suggestedName: String? = nil) {
        let provisional = PlaceResult(
            id: "pin-\(coordinate.latitude),\(coordinate.longitude)",
            name: suggestedName ?? "Pin lokasi",
            address: "Mencari alamat…", city: nil,
            latitude: coordinate.latitude, longitude: coordinate.longitude,
            source: "pin")
        selectedPlace = provisional
        isResolvingPlace = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let location = CLLocation(latitude: coordinate.latitude,
                                      longitude: coordinate.longitude)
            let placemarks = try? await CLGeocoder().reverseGeocodeLocation(location)
            guard self.selectedPlace?.id == provisional.id else { return }
            self.isResolvingPlace = false
            if let mark = placemarks?.first {
                let name = suggestedName ?? mark.name ?? mark.thoroughfare
                    ?? "Pin lokasi"
                let address = [mark.thoroughfare, mark.subLocality,
                               mark.locality, mark.subAdministrativeArea]
                    .compactMap { $0 }.filter { !$0.isEmpty }
                    .joined(separator: ", ")
                self.selectedPlace = PlaceResult(
                    id: provisional.id, name: name,
                    address: address.isEmpty ? "Alamat tidak diketahui" : address,
                    city: mark.locality ?? mark.subAdministrativeArea,
                    latitude: coordinate.latitude,
                    longitude: coordinate.longitude, source: "pin")
            } else if suggestedName == nil {
                self.selectedPlace = PlaceResult(
                    id: provisional.id, name: "Pin lokasi",
                    address: String(format: "%.5f, %.5f",
                                    coordinate.latitude, coordinate.longitude),
                    city: nil, latitude: coordinate.latitude,
                    longitude: coordinate.longitude, source: "pin")
            }
        }
    }

    /// Tap titik lokasi sendiri: tampilkan info, tanpa tombol rute.
    func selectOwnLocation() {
        guard let loc = userLocation else { return }
        var info = "Kamu di sini"
        if let accuracy = locationAccuracy {
            info += " · akurasi ±\(Int(accuracy.rounded())) m"
        }
        if let heading = userHeading {
            info += " · arah \(Int(heading.rounded()))°"
        }
        selectedPlace = PlaceResult(
            id: "own-location", name: "Lokasimu", address: info, city: nil,
            latitude: loc.latitude, longitude: loc.longitude, source: "own")
    }

    func clearSelectedPlace() {
        selectedPlace = nil
        isResolvingPlace = false
    }

    // MARK: - Rute

    func calculateRoute(to item: PlaceResult, mode: TransportMode) async {
        // Peringatan tujuan yang tidak masuk akal jauhnya untuk mode ini;
        // tap hasil yang sama sekali lagi untuk tetap lanjut.
        if let distance = distanceToUser(item) {
            let limit: Double
            switch mode {
            case .jalanKaki: limit = 25_000
            case .sepeda: limit = 100_000
            case .mobil: limit = 600_000
            }
            let key = "\(item.name)|\(item.latitude),\(item.longitude)|\(mode.rawValue)"
            if distance > limit, pendingFarDestination != key {
                pendingFarDestination = key
                statusMessage = "⚠️ Tujuan ini \(formatDistance(distance)) dari kamu untuk mode \(mode.rawValue) — mungkin kota yang salah. Cek alamatnya; tap sekali lagi kalau memang itu tujuannya."
                return
            }
        }
        pendingFarDestination = nil
        destinationName = item.name
        destinationCoordinate = item.coordinate
        let request = MKDirections.Request()
        request.source = MKMapItem.forCurrentLocation()
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: item.coordinate))
        request.transportType = mode.mkType
        request.requestsAlternateRoutes = true
        lastMode = mode
        do {
            let response = try await MKDirections(request: request).calculate()
            guard let route = response.routes.first else {
                statusMessage = "Rute tidak ditemukan untuk mode \(mode.rawValue)."
                return
            }
            allRoutes = response.routes
            routeOptions = response.routes.map { r in
                (distance: r.distance, time: r.expectedTravelTime,
                 summary: r.name.isEmpty ? "Rute" : "via \(r.name)")
            }
            selectedRouteIndex = 0
            applyRoute(route)
        } catch {
            statusMessage = "Hitung rute gagal: \(error.localizedDescription)"
        }
    }

    private func applyRoute(_ route: MKRoute) {
        self.route = route
        routePolyline = route.polyline
        totalDistance = route.distance
        expectedTravelTime = route.expectedTravelTime
        let routeSteps = route.steps.filter { !$0.instructions.isEmpty }
        steps = routeSteps.map { NavStep(instruction: indonesianInstruction($0.instructions),
                                         distanceMeters: $0.distance,
                                         notice: $0.notice) }
        stepEndCoordinates = routeSteps.map { step in
            guard step.polyline.pointCount > 0 else { return step.polyline.coordinate }
            return step.polyline.points()[step.polyline.pointCount - 1].coordinate
        }
        currentStepIndex = 0
        navPolicy.reset()
        distanceToManeuver = nil
        statusMessage = "Rute siap: \(formatDistance(totalDistance)), " +
            "\(Int(expectedTravelTime / 60)) menit, \(steps.count) langkah" +
            (routeOptions.count > 1 ? ", \(routeOptions.count) alternatif." : ".")
    }

    /// Pilih alternatif rute (kartu di bawah peta, ala Google Maps).
    func selectRoute(_ index: Int) {
        guard allRoutes.indices.contains(index), index != selectedRouteIndex else { return }
        selectedRouteIndex = index
        applyRoute(allRoutes[index])
    }

    /// Reroute otomatis kalau posisi menyimpang >80 m dari garis rute.
    private func rerouteIfOffRoute(_ loc: CLLocation) {
        guard isNavigating, !isSimulating,
              let destination = destinationCoordinate,
              Date().timeIntervalSince(lastRerouteAt) > 20,
              let polyline = routePolyline, polyline.pointCount > 1 else { return }
        var nearest = Double.greatestFiniteMagnitude
        let points = polyline.points()
        for i in 0..<polyline.pointCount {
            let c = points[i].coordinate
            nearest = min(nearest, loc.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude)))
            if nearest <= 80 { return }
        }
        lastRerouteAt = Date()
        statusMessage = "Kamu keluar rute, menghitung ulang…"
        let place = PlaceResult(id: "reroute", name: destinationName ?? "Tujuan",
                                address: "", city: nil,
                                latitude: destination.latitude,
                                longitude: destination.longitude, source: "reroute")
        pendingFarDestination = "reroute|\(destination.latitude),\(destination.longitude)|\(lastMode.rawValue)"
        Task { await calculateRoute(to: place, mode: lastMode) }
    }

    private func speak(_ text: String) {
        guard voiceEnabled else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "id-ID")
        utterance.rate = 0.52
        speech.speak(utterance)
    }

    // MARK: - Jalan / simulasi

    func startNavigation(simulate: Bool) {
        guard !steps.isEmpty else {
            statusMessage = "Hitung rute dulu sebelum mulai."
            return
        }
        isNavigating = true
        isSimulating = simulate
        currentStepIndex = 0
        navPolicy.reset()
        // Notif manuver pertama LANGSUNG dikirim berapa pun jaraknya
        // (800 m pun), tidak menunggu bucket 500 m. Kalau BLE belum
        // auth, deliver() auto-connect + antre notifnya.
        sendCurrentStepIfNeeded(force: true)
        if simulate {
            statusMessage = "Simulasi jalan: langkah maju tiap 6 detik."
            simulationTimer?.invalidate()
            simulationTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.advanceStep() }
            }
        } else {
            // Jangan timpa status notif watch dari deliver().
            if watchNotificationStatus == nil {
                statusMessage = "Navigasi jalan. Ikuti petunjuk di watch."
            }
            locationManager.requestWhenInUseAuthorization()
            locationManager.startUpdatingLocation()
        }
    }

    func stopNavigation() {
        isNavigating = false
        isSimulating = false
        simulationTimer?.invalidate()
        simulationTimer = nil
        navPolicy.reset()
        distanceToManeuver = nil
        statusMessage = "Navigasi berhenti."
    }

    func advanceStep() {
        guard !steps.isEmpty else { return }
        guard currentStepIndex < steps.count - 1 else {
            // Notifikasi tiba sekali, lalu berhenti.
            let arrive = NavStep(
                instruction: "Tiba di \(destinationName ?? "tujuan")",
                distanceMeters: 0, notice: nil)
            deliver(step: arrive, distanceMeters: 0, following: nil,
                    urgent: true, remainingOverride: 0)
            stopNavigation()
            statusMessage = "Sampai tujuan 🏁"
            return
        }
        currentStepIndex += 1
        sendCurrentStepIfNeeded()
    }

    /// Manuver yang sedang didekati + jarak menuju manuver itu.
    /// Semantik MKDirections: instruksi langkah i adalah manuver di
    /// AWAL langkah i, jadi selama menempuh langkah i manuver
    /// berikutnya adalah instruksi langkah i+1 dengan hitung mundur
    /// = sisa langkah i. Langkah terakhir: manuvernya sendiri.
    private func upcomingManeuver(distanceOverride: Double?)
        -> (step: NavStep, distance: Double, following: NavStep?)? {
        guard let current = currentStep else { return nil }
        let distance = distanceOverride ?? current.distanceMeters
        if let next = nextStep {
            let following = steps.indices.contains(currentStepIndex + 2)
                ? steps[currentStepIndex + 2] : nil
            return (next, distance, following)
        }
        return (current, distance, nil)
    }

    /// Kirim notifikasi manuver berikutnya kalau kebijakan bucket
    /// mengizinkan (manuver baru / masuk bucket lebih dekat).
    /// `force` = reset kebijakan dulu (awal navigasi).
    func sendCurrentStepIfNeeded(force: Bool = false, distanceOverride: Double? = nil) {
        guard let upcoming = upcomingManeuver(distanceOverride: distanceOverride)
        else { return }
        if force { navPolicy.reset() }
        switch navPolicy.decide(stepKey: upcoming.step.id.uuidString,
                                distanceMeters: upcoming.distance) {
        case .skip:
            return
        case .send(_, let urgent):
            deliver(step: upcoming.step, distanceMeters: upcoming.distance,
                    following: upcoming.following, urgent: urgent)
        }
    }

    /// Umpan jarak tersisa menuju manuver berikutnya (dari GPS).
    /// Hanya bucket yang lebih dekat yang memicu notifikasi baru;
    /// bucket sama = diam (anti-spam).
    func updateDistanceToManeuver(_ meters: Double) {
        distanceToManeuver = meters
        guard isNavigating, !isSimulating else { return }
        sendCurrentStepIfNeeded(distanceOverride: meters)
    }

    /// Format + kirim satu notifikasi manuver: BLE langsung kalau
    /// sudah auth, kalau tidak fallback notifikasi lokal iPhone.
    /// Bucket urgent (<=50 m): notifikasi yang masuk itu sendiri
    /// getar pulse-nya di watch (Command 7/0 terbukti). Pulse
    /// tambahan via find-device (2/18) belum ada sender-nya di
    /// BLEManager dan belum terbukti bergetar di S1 reguler —
    /// kalau mau dicoba, tambah method publik di BLEManager yang
    /// mengirim XiaomiAuth.findCommand(start: true) lalu
    /// (start: false) ~1 detik kemudian, panggil di sini saat
    /// `urgent && vibrateBeforeTurn`.
    private func deliver(step: NavStep, distanceMeters: Double,
                         following: NavStep?, urgent: Bool,
                         remainingOverride: Double? = nil) {
        guard !muteNotifications else { return }
        let formatted = NotificationSender.formatted(
            step: step, distanceMeters: distanceMeters, nextStep: following,
            style: screenStyle,
            remainingMeters: remainingOverride ?? remainingDistance,
            urgent: urgent)
        lastNotificationTitle = formatted.title
        if isNavigating {
            speak("\(formatDistance(distanceMeters)) lagi, \(step.instruction)")
        }
        if let ble {
            let wasAuthenticated = ble.isAuthenticated
            if ble.ensureWatchConnectedForNavigation(
                title: formatted.title, body: formatted.body) {
                watchNotificationStatus = wasAuthenticated
                    ? "Notif watch terkirim: \(formatted.title)"
                    : "Menghubungkan watch… notif antre: \(formatted.title). Tutup Mi Fitness kalau lama."
                statusMessage = watchNotificationStatus!
                return
            }
        }
        NotificationSender.sendRaw(title: formatted.title, body: formatted.body,
                                   vibrate: vibrateBeforeTurn)
        watchNotificationStatus = "Notif watch BELUM terkirim (BLE tidak tersedia): \(formatted.title)"
        statusMessage = watchNotificationStatus!
    }

    // MARK: - Tes pendekatan (simulasi hitung mundur ke belokan)

    /// Tes ala BandNav tanpa jalan beneran: satu belokan kiri
    /// didekati 300→200→100→50→20 m, jeda 4 detik, lewat jalur
    /// kirim yang sama dengan navigasi asli (BLE / fallback lokal)
    /// dan kebijakan bucket yang sama. Di tengah ada umpan 90 m
    /// (bucket 100 yang sama) yang harus DITOLAK dedup — status
    /// menunjukkannya. Panggil lagi saat berjalan = batalkan.
    /// API untuk UI: `nav.runApproachTest()` +
    /// `nav.isApproachTestRunning` untuk label tombol.
    func runApproachTest() {
        if isApproachTestRunning {
            cancelApproachTest()
            return
        }
        guard !isNavigating else {
            statusMessage = "Berhentikan navigasi dulu sebelum tes pendekatan."
            return
        }
        guard !muteNotifications else {
            statusMessage = "Notifikasi lagi dimatikan di Pengaturan, tes pendekatan tidak akan terkirim."
            return
        }
        let maneuver = NavStep(instruction: "Belok kiri ke Jl. Braga",
                               distanceMeters: 300, notice: nil)
        let following = NavStep(instruction: "Belok kanan ke Jl. Asia Afrika",
                                distanceMeters: 350, notice: nil)
        isApproachTestRunning = true
        approachTestGeneration += 1
        let generation = approachTestGeneration
        approachTestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var policy = NavNotificationPolicy()
            // (jarak, jeda sebelum umpan ini)
            let feeds: [(Double, TimeInterval)] = [
                (300, 0), (200, 4), (100, 4), (90, 1), (50, 3), (20, 4),
            ]
            for (distance, delay) in feeds {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                if Task.isCancelled { break }
                self.distanceToManeuver = distance
                switch policy.decide(stepKey: maneuver.id.uuidString,
                                     distanceMeters: distance) {
                case .send(_, let urgent):
                    self.deliver(step: maneuver, distanceMeters: distance,
                                 following: following, urgent: urgent,
                                 remainingOverride: distance + following.distanceMeters)
                case .skip(let reason):
                    self.statusMessage = "Tes pendekatan: \(Int(distance)) m dilewati dedup (\(reason))."
                }
            }
            // Jangan timpa state tes yang lebih baru (batal lalu mulai lagi).
            guard generation == self.approachTestGeneration else { return }
            self.isApproachTestRunning = false
            if !Task.isCancelled {
                self.statusMessage = "Tes pendekatan selesai: 300→200→100→50→20 m, 90 m tertahan dedup."
            }
        }
    }

    func cancelApproachTest() {
        approachTestTask?.cancel()
        approachTestTask = nil
        isApproachTestRunning = false
        statusMessage = "Tes pendekatan dibatalkan."
    }
}

extension NavigationManager: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in
            self.userLocation = loc.coordinate
            self.updateCurrentStreet(loc)
            self.locationAccuracy = loc.horizontalAccuracy >= 0 ? loc.horizontalAccuracy : nil
            // Jarak tersisa menuju akhir langkah saat ini = hitung
            // mundur ke manuver berikutnya. Umpankan ke kebijakan
            // bucket (notifikasi hanya saat bucket mengecil), dan
            // maju langkah kalau sudah dekat titik akhirnya.
            self.rerouteIfOffRoute(loc)
            guard self.isNavigating, !self.isSimulating,
                  self.stepEndCoordinates.indices.contains(self.currentStepIndex)
            else { return }
            let stepEnd = self.stepEndCoordinates[self.currentStepIndex]
            let endLoc = CLLocation(latitude: stepEnd.latitude, longitude: stepEnd.longitude)
            let remaining = loc.distance(from: endLoc)
            if remaining < 30 {
                self.advanceStep()
            } else if loc.horizontalAccuracy >= 0, loc.horizontalAccuracy <= 65 {
                // Akurasi jelek = jarak loncat-loncat; jangan umpankan
                // ke bucket supaya tidak kirim bucket yang salah.
                self.updateDistanceToManeuver(remaining)
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateHeading newHeading: CLHeading) {
        let heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in self.userHeading = heading }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.locationAuthorized = manager.authorizationStatus == .authorizedWhenInUse
                || manager.authorizationStatus == .authorizedAlways
            if self.locationAuthorized { self.startLocationUpdates() }
            if manager.authorizationStatus == .denied {
                self.statusMessage = "Izin lokasi ditolak. Aktifkan di Pengaturan iPhone > S1 Nav > Lokasi."
            }
        }
    }
}
