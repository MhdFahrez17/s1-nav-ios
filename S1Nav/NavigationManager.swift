import Foundation
import MapKit
import CoreLocation
import Combine

/// Navigasi sisi iPhone: cari tujuan (MapKit), hitung rute (MKDirections),
/// ikuti posisi (CoreLocation) atau simulasi rute untuk tes di tempat.
@MainActor
final class NavigationManager: NSObject, ObservableObject {
    @Published var searchText = ""
    @Published var searchResults: [MKMapItem] = []
    @Published var searchSuggestions: [MKLocalSearchCompletion] = []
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
    @Published var locationAccuracy: Double?
    @Published var locationAuthorized = false
    @Published var destinationCoordinate: CLLocationCoordinate2D?
    @Published var routePolyline: MKPolyline?
    /// Jarak tersisa (meter) menuju manuver berikutnya, dari GPS
    /// atau tes pendekatan. Nil kalau belum ada data.
    @Published var distanceToManeuver: Double?
    /// Judul notifikasi navigasi terakhir yang terkirim (buat UI/log).
    @Published var lastNotificationTitle: String?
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
    private let searchCompleter = MKLocalSearchCompleter()
    private var route: MKRoute?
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
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        searchCompleter.delegate = self
        searchCompleter.resultTypes = [.pointOfInterest, .address]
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
    func clearRoute() {
        stopNavigation()
        steps = []; stepEndCoordinates = []; route = nil; routePolyline = nil
        destinationName = nil; destinationCoordinate = nil
        totalDistance = 0; expectedTravelTime = 0; currentStepIndex = 0
        distanceToManeuver = nil; lastNotificationTitle = nil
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
        updateCompleterRegion()
    }

    private func updateCompleterRegion() {
        if let loc = userLocation {
            // Region sempit: saran nama tempat generik (mis. "Podomoro",
            // "Alfamart") dibias ke kota pengguna, bukan kota lain.
            searchCompleter.region = MKCoordinateRegion(
                center: loc, latitudinalMeters: 15000, longitudinalMeters: 15000)
        }
    }

    /// Saran saat mengetik, terbias region lokasi sekarang.
    func updateSearchSuggestions() {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        startLocationUpdates()
        updateCompleterRegion()
        if q.count < 2 { searchSuggestions = []; return }
        searchCompleter.queryFragment = q
    }

    func cityName(_ item: MKMapItem) -> String? {
        item.placemark.locality ?? item.placemark.subAdministrativeArea
            ?? item.placemark.administrativeArea
    }

    func distanceToUser(_ item: MKMapItem) -> Double? {
        guard let loc = userLocation else { return nil }
        let here = CLLocation(latitude: loc.latitude, longitude: loc.longitude)
        let there = CLLocation(latitude: item.placemark.coordinate.latitude,
                               longitude: item.placemark.coordinate.longitude)
        return here.distance(from: there)
    }

    func search(queryOverride: String? = nil) async {
        let query = (queryOverride ?? searchText).trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        if queryOverride != nil { searchText = query }
        searchSuggestions = []
        isSearching = true
        defer { isSearching = false }
        startLocationUpdates()
        // Tunggu lokasi sebentar: tanpa lokasi, MapKit bebas memilih
        // kota mana pun — penyebab utama hasil "kejauhan".
        for _ in 0..<15 where userLocation == nil && locationAuthorized {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        updateCompleterRegion()
        do {
            // Pass 1 region sempit 15 km. Kalau kosong/semua jauh,
            // pass 2 melebar 80 km (tujuan antar-kota tetap ketemu).
            var items = try await localSearch(query: query, radiusMeters: 15000)
            let nearEnough = items.contains { (distanceToUser($0) ?? .infinity) <= 30000 }
            if items.isEmpty || (userLocation != nil && !nearEnough) {
                let wider = try await localSearch(query: query, radiusMeters: 80000)
                var seen = Set(items.map { "\($0.name ?? "")|\($0.placemark.coordinate.latitude),\($0.placemark.coordinate.longitude)" })
                for item in wider {
                    let key = "\(item.name ?? "")|\(item.placemark.coordinate.latitude),\(item.placemark.coordinate.longitude)"
                    if seen.insert(key).inserted { items.append(item) }
                }
            }
            searchResults = ranked(items, query: query)
            if searchResults.isEmpty {
                statusMessage = "Tidak ketemu di sekitar kamu. Coba tambah nama kota, mis. 'Podomoro Bandung'."
            } else if userLocation == nil {
                statusMessage = "Lokasi belum ketemu, hasil belum tentu dekat. Nyalakan izin lokasi, lalu cari lagi."
            } else {
                statusMessage = "Hasil terdekat di atas. Cek jarak + kotanya sebelum tap."
            }
        } catch {
            statusMessage = "Pencarian gagal: \(error.localizedDescription)"
        }
    }

    private func localSearch(query: String, radiusMeters: Double) async throws -> [MKMapItem] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        if let loc = userLocation {
            request.region = MKCoordinateRegion(center: loc,
                latitudinalMeters: radiusMeters, longitudinalMeters: radiusMeters)
        }
        return try await MKLocalSearch(request: request).start().mapItems
    }

    /// Urutkan: bucket jarak dulu (dekat menang), nama persis menang
    /// di bucket yang sama. Buang hasil sangat jauh kalau ada yang
    /// dekat, kecuali namanya persis sama dengan yang dicari.
    private func ranked(_ items: [MKMapItem], query: String) -> [MKMapItem] {
        let q = query.lowercased()
        func exact(_ item: MKMapItem) -> Bool {
            (item.name ?? "").lowercased() == q
        }
        func bucket(_ d: Double) -> Int {
            switch d {
            case ..<2000: return 0
            case ..<10000: return 1
            case ..<30000: return 2
            case ..<100000: return 3
            default: return 4
            }
        }
        var pool = items
        if userLocation != nil {
            let hasNear = pool.contains { (distanceToUser($0) ?? .infinity) <= 30000 }
            let hasMid = pool.contains { (distanceToUser($0) ?? .infinity) <= 100000 }
            if hasNear {
                pool = pool.filter { exact($0) || (distanceToUser($0) ?? .infinity) <= 100000 }
            } else if hasMid {
                pool = pool.filter { exact($0) || (distanceToUser($0) ?? .infinity) <= 300000 }
            }
            pool.sort {
                let da = distanceToUser($0) ?? .infinity
                let db = distanceToUser($1) ?? .infinity
                if bucket(da) != bucket(db) { return bucket(da) < bucket(db) }
                if exact($0) != exact($1) { return exact($0) }
                return da < db
            }
        }
        return Array(pool.prefix(10))
    }

    // MARK: - Rute

    func calculateRoute(to item: MKMapItem, mode: TransportMode) async {
        // Peringatan tujuan yang tidak masuk akal jauhnya untuk mode ini;
        // tap hasil yang sama sekali lagi untuk tetap lanjut.
        if let distance = distanceToUser(item) {
            let limit: Double
            switch mode {
            case .jalanKaki: limit = 25_000
            case .sepeda: limit = 100_000
            case .mobil: limit = 600_000
            }
            let key = "\(item.name ?? "")|\(item.placemark.coordinate.latitude),\(item.placemark.coordinate.longitude)|\(mode.rawValue)"
            if distance > limit, pendingFarDestination != key {
                pendingFarDestination = key
                statusMessage = "⚠️ Tujuan ini \(formatDistance(distance)) dari kamu untuk mode \(mode.rawValue) — mungkin kota yang salah. Cek alamatnya; tap sekali lagi kalau memang itu tujuannya."
                return
            }
        }
        pendingFarDestination = nil
        destinationName = item.name ?? "Tujuan"
        destinationCoordinate = item.placemark.coordinate
        let request = MKDirections.Request()
        request.source = MKMapItem.forCurrentLocation()
        request.destination = item
        request.transportType = mode.mkType
        do {
            let response = try await MKDirections(request: request).calculate()
            guard let route = response.routes.first else {
                statusMessage = "Rute tidak ditemukan untuk mode \(mode.rawValue)."
                return
            }
            self.route = route
            routePolyline = route.polyline
            totalDistance = route.distance
            expectedTravelTime = route.expectedTravelTime
            // Langkah pertama MKDirections biasanya kosong ("mulai"), saring.
            // steps + titik akhir dibangun dari daftar saringan yang sama
            // supaya indeksnya sejajar (dulu GPS memakai route.steps
            // mentah, indeksnya bisa geser dari steps).
            let routeSteps = route.steps.filter { !$0.instructions.isEmpty }
            steps = routeSteps.map { NavStep(instruction: $0.instructions,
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
                "\(Int(expectedTravelTime / 60)) menit, \(steps.count) langkah."
        } catch {
            statusMessage = "Hitung rute gagal: \(error.localizedDescription)"
        }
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
        sendCurrentStepIfNeeded(force: true)
        if simulate {
            statusMessage = "Simulasi jalan: langkah maju tiap 6 detik."
            simulationTimer?.invalidate()
            simulationTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.advanceStep() }
            }
        } else {
            statusMessage = "Navigasi jalan. Ikuti petunjuk di watch."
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
        if ble?.sendTurnNotification(title: formatted.title, body: formatted.body) == true {
            statusMessage = urgent
                ? "⚠️ \(formatted.title) — sebentar lagi, watch harus getar."
                : "Belokan terkirim ke watch via BLE langsung: \(formatted.title)"
            return
        }
        NotificationSender.sendRaw(title: formatted.title, body: formatted.body,
                                   vibrate: vibrateBeforeTurn)
        statusMessage = "Notifikasi lokal terkirim: \(formatted.title) (BLE belum auth)."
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
            self.updateCompleterRegion()
            self.locationAccuracy = loc.horizontalAccuracy >= 0 ? loc.horizontalAccuracy : nil
            // Jarak tersisa menuju akhir langkah saat ini = hitung
            // mundur ke manuver berikutnya. Umpankan ke kebijakan
            // bucket (notifikasi hanya saat bucket mengecil), dan
            // maju langkah kalau sudah dekat titik akhirnya.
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

extension NavigationManager: MKLocalSearchCompleterDelegate {
    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let results = Array(completer.results.prefix(6))
        Task { @MainActor in self.searchSuggestions = results }
    }
    nonisolated func completer(_ completer: MKLocalSearchCompleter,
                               didFailWithError error: Error) {
        Task { @MainActor in self.searchSuggestions = [] }
    }
}
