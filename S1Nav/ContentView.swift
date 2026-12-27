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
    @State private var mode: TransportMode = .jalanKaki
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var followUser = true
    @FocusState private var searchFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                Section("Peta") {
                    ZStack(alignment: .top) {
                        Map(position: $camera) {
                            if let polyline = nav.routePolyline {
                                MapPolyline(polyline)
                                    .stroke(.white, lineWidth: 9)
                                MapPolyline(polyline)
                                    .stroke(.blue, lineWidth: 5)
                            }
                            if let destination = nav.destinationCoordinate {
                                Marker(nav.destinationName ?? "Tujuan",
                                       systemImage: "flag.fill", coordinate: destination)
                                    .tint(.red)
                            }
                            if let loc = nav.userLocation, let heading = nav.userHeading {
                                Annotation("", coordinate: loc) {
                                    ZStack {
                                        Circle().fill(.blue.opacity(0.25))
                                            .frame(width: 44, height: 44)
                                        Image(systemName: "location.north.fill")
                                            .font(.system(size: 20, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(7)
                                            .background(.blue, in: Circle())
                                            .overlay(Circle().stroke(.white, lineWidth: 2))
                                            .rotationEffect(.degrees(heading))
                                    }
                                }
                            } else {
                                UserAnnotation()
                            }
                        }
                        .mapControls {
                            MapCompass()
                            MapScaleView()
                        }
                        if let step = nav.currentStep, nav.isNavigating || nav.isSimulating {
                            turnBanner(step)
                                .padding(10)
                        }
                    }
                    .frame(height: 340)
                    .listRowInsets(EdgeInsets())
                    HStack(spacing: 8) {
                        Label(ble.isAuthenticated ? "Watch terhubung" : "Watch belum terhubung",
                              systemImage: ble.isAuthenticated ? "applewatch.radiowaves.left.and.right" : "applewatch.slash")
                            .font(.caption.bold())
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(ble.isAuthenticated ? Color.green.opacity(0.25) : Color.gray.opacity(0.25),
                                        in: Capsule())
                        Spacer()
                        Text(locationStatus)
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack(spacing: 8) {
                        Button {
                            followUser.toggle()
                            if followUser { recenter() }
                        } label: {
                            Label(followUser ? "Mengikuti" : "Ikuti lokasiku",
                                  systemImage: followUser ? "location.fill" : "location")
                        }
                        .buttonStyle(.bordered)
                        .tint(followUser ? .cyan : .gray)
                        Button {
                            followUser = false
                            fitRoute()
                        } label: {
                            Label("Lihat rute", systemImage: "map")
                        }
                        .buttonStyle(.bordered)
                        .disabled(nav.routePolyline == nil)
                        Spacer()
                    }
                    if !nav.steps.isEmpty {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(nav.destinationName ?? "Tujuan").font(.headline)
                                Text("Sisa \(formatDistance(nav.remainingDistance)) · ±\(Int(nav.remainingTravelTime / 60)) mnt · tiba \(nav.arrivalTimeText)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if nav.isNavigating {
                                Button("Berhenti", role: .destructive) { nav.stopNavigation() }
                                    .buttonStyle(.borderedProminent)
                            } else {
                                Button("Mulai") {
                                    followUser = true
                                    nav.startNavigation(simulate: false)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                }
                Section("Tujuan") {
                    HStack {
                        TextField("Cari tempat / jalan di dekatmu…", text: $nav.searchText)
                            .autocorrectionDisabled()
                            .focused($searchFocused)
                            .submitLabel(.search)
                            .onSubmit { Task { await nav.search() } }
                            .onChange(of: nav.searchText) { _, _ in
                                if searchFocused { nav.updateSearchSuggestions() }
                            }
                        if nav.isSearching {
                            ProgressView()
                        } else {
                            Button("Cari") { Task { await nav.search() } }
                                .disabled(nav.searchText.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    if searchFocused {
                        ForEach(Array(nav.searchSuggestions.enumerated()), id: \.offset) { _, suggestion in
                            Button {
                                searchFocused = false
                                let query = suggestion.subtitle.isEmpty
                                    ? suggestion.title
                                    : "\(suggestion.title) \(suggestion.subtitle)"
                                Task { await nav.search(queryOverride: query) }
                            } label: {
                                HStack {
                                    Image(systemName: "magnifyingglass")
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading) {
                                        Text(suggestion.title).foregroundStyle(.primary)
                                        if !suggestion.subtitle.isEmpty {
                                            Text(suggestion.subtitle)
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Picker("Mode", selection: $mode) {
                        ForEach(TransportMode.allCases) { m in Text(m.rawValue).tag(m) }
                    }
                    .pickerStyle(.segmented)
                    ForEach(nav.searchResults, id: \.self) { item in
                        Button {
                            searchFocused = false
                            Task {
                                await nav.calculateRoute(to: item, mode: mode)
                                if nav.routePolyline != nil {
                                    followUser = false
                                    fitRoute()
                                }
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "mappin.circle.fill")
                                    .foregroundStyle(.red).font(.title3)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name ?? "Tanpa nama")
                                        .foregroundStyle(.primary).font(.headline)
                                    if let addr = item.placemark.title {
                                        Text(addr).font(.caption).foregroundStyle(.secondary)
                                    }
                                    HStack(spacing: 6) {
                                        if let distance = nav.distanceToUser(item) {
                                            Text(formatDistance(distance))
                                                .font(.caption.bold())
                                                .padding(.horizontal, 7).padding(.vertical, 2)
                                                .background(distanceColor(distance).opacity(0.25), in: Capsule())
                                                .foregroundStyle(distanceColor(distance))
                                            if distance > 100_000 {
                                                Text("jauh — cek kota").font(.caption.bold()).foregroundStyle(.red)
                                            }
                                        }
                                        if let city = nav.cityName(item) {
                                            Text(city).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                Spacer()
                            }
                        }
                    }
                }

                if let step = nav.currentStep {
                    Section("Belokan berikutnya") {
                        turnBanner(step)
                        if let next = nav.nextStep {
                            Text("Lalu: \(next.watchLabel) \(formatDistance(next.distanceMeters)) — \(next.instruction)")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text("Sisa \(formatDistance(nav.remainingDistance)) · ±\(Int(nav.remainingTravelTime / 60)) menit · tiba \(nav.arrivalTimeText) ke \(nav.destinationName ?? "tujuan")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                Section("Notif panah ke watch") {
                    Button(nav.isApproachTestRunning ? "Batalkan tes pendekatan" : "<< KIRI Tes pendekatan notif 300-20 m") {
                        nav.runApproachTest()
                    }
                    if let title = nav.lastNotificationTitle {
                        Text("Notif terakhir: \(title)").font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !nav.steps.isEmpty {
                    Section {
                        if nav.isNavigating {
                            Button("Berhenti navigasi", role: .destructive) { nav.stopNavigation() }
                            if nav.isSimulating {
                                Button("Maju satu langkah") { nav.advanceStep() }
                            }
                        } else {
                            Button("Mulai navigasi") {
                                followUser = true
                                nav.startNavigation(simulate: false)
                            }
                            Button("Mulai simulasi (tes di tempat)") { nav.startNavigation(simulate: true) }
                        }
                        Button("Hapus rute", role: .destructive) { nav.clearRoute() }
                    }
                    Section("Semua langkah") {
                        ForEach(Array(nav.steps.enumerated()), id: \.offset) { idx, step in
                            HStack {
                                Image(systemName: step.arrowSymbol)
                                    .foregroundStyle(idx == nav.currentStepIndex ? .cyan : .secondary)
                                    .frame(width: 28)
                                VStack(alignment: .leading) {
                                    Text(step.instruction)
                                        .fontWeight(idx == nav.currentStepIndex ? .bold : .regular)
                                    Text(formatDistance(step.distanceMeters))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .opacity(idx < nav.currentStepIndex ? 0.4 : 1)
                        }
                    }
                }

                Section {
                    Text(nav.statusMessage).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("S1 Nav")
            .onAppear {
                nav.startLocationUpdates()
                if followUser { recenter() }
            }
            .onChange(of: nav.userLocation?.latitude) { _, _ in
                if followUser { recenter() }
            }
            .onChange(of: nav.userLocation?.longitude) { _, _ in
                if followUser { recenter() }
            }
        }
    }

    private func turnBanner(_ step: NavStep) -> some View {
        HStack(spacing: 14) {
            Image(systemName: step.arrowSymbol)
                .font(.system(size: 38, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 58, height: 58)
                .background(.blue, in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 2) {
                Text(formatDistance(nav.distanceToManeuver ?? step.distanceMeters))
                    .font(.title2.bold())
                Text(step.instruction).font(.subheadline)
                Text(step.watchLabel).font(.caption.bold()).foregroundStyle(.cyan)
            }
            Spacer()
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func distanceColor(_ distance: Double) -> Color {
        switch distance {
        case ..<10000: return .green
        case ..<30000: return .cyan
        case ..<100000: return .orange
        default: return .red
        }
    }

    private var locationStatus: String {
        if !nav.locationAuthorized { return "Izin lokasi belum aktif" }
        if nav.userLocation == nil { return "Mencari lokasimu…" }
        var text = "Lokasimu ketemu"
        if let accuracy = nav.locationAccuracy {
            text += " (±\(Int(accuracy.rounded())) m)"
        }
        if let heading = nav.userHeading {
            text += ", arah \(Int(heading.rounded()))°"
        }
        return text
    }

    private func recenter() {
        if let loc = nav.userLocation {
            camera = .region(MKCoordinateRegion(
                center: loc, latitudinalMeters: nav.isNavigating ? 700 : 1200,
                longitudinalMeters: nav.isNavigating ? 700 : 1200))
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
        let padded = rect.insetBy(dx: -rect.width * 0.18 - 200,
                                  dy: -rect.height * 0.18 - 200)
        camera = .rect(padded)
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
                Section("Eksperimen install app (parkir)") {
                    Text("Install app ke watch lagi diparkir — fokus 0.2.33: notifikasi navigasi + musik. Tombol di bawah cuma eksperimen lama, tidak usah dipakai.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Install Maps ke Watch S1 (parkir)", systemImage: "map.fill") {
                        ble.installBundledApp(resource: "S1NavMaps.rpk.b64", displayName: "S1 Nav Maps")
                    }
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Install Kalkulator ke watch (tes kecil, opsional)", systemImage: "plusminus") {
                        ble.installBundledApp(resource: "S1Calc.rpk.b64", displayName: "Kalkulator")
                    }
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    HStack {
                        Label("Kalender", systemImage: "calendar")
                        Spacer()
                        Text("Segera").font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Pilih file .rpk dari Files…") { showRpkPicker = true }
                        .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Text("Parkir: jangan install Maps/Kalkulator dulu. Fokus tes notifikasi << KIRI dan upload musik (watch di charger).")
                        .font(.footnote).foregroundStyle(.orange)
                }
                Section("Musik ke watch") {
                    Text("Taruh watch di charger dulu sebelum upload musik, biar baterai tidak jadi alasan gagal di tengah jalan.")
                        .font(.footnote.bold()).foregroundStyle(.orange)
                    Text("Upload MP3/WAV langsung ke watch (protokol stock: auto-probe 18/3+18/10, metadata 18/11 + Mass type 52). Kalau gagal, screenshot baris DIAG MUSIK kuning di Status atas — itu cukup.")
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
                    Button("Cek dukungan musik watch", systemImage: "music.note.list") {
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
