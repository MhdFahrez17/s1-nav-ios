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
    private var simulationTimer: Timer?
    private var lastSentStepIndex = -1
    private var pendingFarDestination: String?

    override init() {
        let defaults = UserDefaults.standard
        screenStyle = ScreenStyle(rawValue: defaults.string(forKey: "screenStyle") ?? "") ?? .dasbor
        muteNotifications = defaults.bool(forKey: "muteNotifications")
        vibrateBeforeTurn = defaults.object(forKey: "vibrateBeforeTurn") == nil
            ? true : defaults.bool(forKey: "vibrateBeforeTurn")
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

    func distanceToUser(_ item: MKMapItem) -> Double? {
        guard let loc = userLocation else { return nil }
        let here = CLLocation(latitude: loc.latitude, longitude: loc.longitude)
        let there = CLLocation(latitude: item.placemark.coordinate.latitude,
                               longitude: item.placemark.coordinate.longitude)
        return here.distance(from: there)
    }

    func search() async {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        startLocationUpdates()
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = [.pointOfInterest, .address]
        if let loc = userLocation {
            request.region = MKCoordinateRegion(center: loc,
                latitudinalMeters: 20000, longitudinalMeters: 20000)
        }
        do {
            let response = try await MKLocalSearch(request: request).start()
            var items = response.mapItems
            if userLocation != nil {
                items.sort { (distanceToUser($0) ?? .greatestFiniteMagnitude)
                    < (distanceToUser($1) ?? .greatestFiniteMagnitude) }
            }
            searchResults = Array(items.prefix(10))
            statusMessage = searchResults.isEmpty
                ? "Tidak ketemu di sekitar kamu. Coba tambah nama kota, mis. 'Podomoro Bandung'."
                : "Pilih tujuan dari daftar di bawah (terdekat di atas). Cek kota + jaraknya sebelum tap."
        } catch {
            statusMessage = "Pencarian gagal: \(error.localizedDescription)"
        }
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
            steps = route.steps
                .filter { !$0.instructions.isEmpty }
                .map { NavStep(instruction: $0.instructions,
                               distanceMeters: $0.distance,
                               notice: $0.notice) }
            currentStepIndex = 0
            lastSentStepIndex = -1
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
        lastSentStepIndex = -1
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
        statusMessage = "Navigasi berhenti."
    }

    func advanceStep() {
        guard currentStepIndex < steps.count - 1 else {
            statusMessage = "Sampai tujuan 🏁"
            stopNavigation()
            return
        }
        currentStepIndex += 1
        sendCurrentStepIfNeeded()
    }

    /// Kirim langkah saat ini ke watch lewat notifikasi (jalur tahap 1),
    /// kecuali pengguna mematikan notifikasi di Pengaturan.
    func sendCurrentStepIfNeeded(force: Bool = false) {
        guard let step = currentStep else { return }
        guard force || currentStepIndex != lastSentStepIndex else { return }
        lastSentStepIndex = currentStepIndex
        guard !muteNotifications else { return }
        let formatted = NotificationSender.formatted(step: step, nextStep: nextStep,
                                                     style: screenStyle,
                                                     remainingMeters: remainingDistance)
        if ble?.sendTurnNotification(title: formatted.title, body: formatted.body) == true {
            statusMessage = "Belokan terkirim ke watch via BLE langsung."
            return
        }
        NotificationSender.send(step: step, nextStep: nextStep, style: screenStyle,
                                remainingMeters: remainingDistance,
                                vibrate: vibrateBeforeTurn)
    }
}

extension NavigationManager: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager,
                                     didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in
            self.userLocation = loc.coordinate
            self.locationAccuracy = loc.horizontalAccuracy >= 0 ? loc.horizontalAccuracy : nil
            // Kemajuan kasar: kalau sudah dekat titik akhir langkah saat ini
            // (polyline langkah), maju ke langkah berikutnya.
            guard self.isNavigating, !self.isSimulating,
                  let route = self.route,
                  self.currentStepIndex < route.steps.count else { return }
            let stepEnd = route.steps[self.currentStepIndex].polyline.coordinate
            let endLoc = CLLocation(latitude: stepEnd.latitude, longitude: stepEnd.longitude)
            if loc.distance(from: endLoc) < 30 {
                self.advanceStep()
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
