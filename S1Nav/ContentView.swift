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
        .tint(.blue)
    }
}

// MARK: - Tab Navigasi

struct NavigationTab: View {
    @EnvironmentObject var nav: NavigationManager
    @State private var mode: TransportMode = .jalanKaki
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var followUser = true

    var body: some View {
        NavigationStack {
            List {
                Section("Peta") {
                    Map(position: $camera) {
                        UserAnnotation()
                        if let destination = nav.destinationCoordinate {
                            Marker(nav.destinationName ?? "Tujuan", coordinate: destination)
                        }
                        if let polyline = nav.routePolyline {
                            MapPolyline(polyline)
                                .stroke(.blue, lineWidth: 5)
                        }
                    }
                    .frame(height: 320)
                    .listRowInsets(EdgeInsets())
                    HStack {
                        Button(followUser ? "Mengikuti lokasiku" : "Pusatkan ke lokasiku") {
                            followUser = true
                            recenter()
                        }
                        Spacer()
                        Text(locationStatus)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Tujuan") {
                    HStack {
                        TextField("Cari tempat / jalan…", text: $nav.searchText)
                            .autocorrectionDisabled()
                        Button("Cari") { Task { await nav.search() } }
                    }
                    Picker("Mode", selection: $mode) {
                        ForEach(TransportMode.allCases) { m in Text(m.rawValue).tag(m) }
                    }
                    .pickerStyle(.segmented)
                    ForEach(nav.searchResults, id: \.self) { item in
                        Button {
                            Task { await nav.calculateRoute(to: item, mode: mode) }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(item.name ?? "Tanpa nama").foregroundStyle(.primary)
                                if let addr = item.placemark.title {
                                    Text(addr).font(.caption).foregroundStyle(.secondary)
                                }
                                if let distance = nav.distanceToUser(item) {
                                    Text("\(formatDistance(distance)) dari lokasimu")
                                        .font(.caption.bold())
                                        .foregroundStyle(distance > 100_000 ? .red : .secondary)
                                }
                            }
                        }
                    }
                }

                if let step = nav.currentStep {
                    Section("Belokan berikutnya") {
                        HStack(spacing: 16) {
                            Image(systemName: step.arrowSymbol)
                                .font(.system(size: 44))
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading) {
                                Text(formatDistance(step.distanceMeters))
                                    .font(.title2.bold())
                                Text(step.instruction)
                            }
                        }
                        if let next = nav.nextStep {
                            Text("Lalu: \(next.arrowEmoji) \(formatDistance(next.distanceMeters)) — \(next.instruction)")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text("Sisa \(formatDistance(nav.remainingDistance)) ke \(nav.destinationName ?? "tujuan")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !nav.steps.isEmpty {
                    Section {
                        if nav.isNavigating {
                            Button("Berhenti", role: .destructive) { nav.stopNavigation() }
                            if nav.isSimulating {
                                Button("Maju satu langkah") { nav.advanceStep() }
                            }
                        } else {
                            Button("Mulai navigasi") { nav.startNavigation(simulate: false) }
                            Button("Mulai simulasi (tes di tempat)") { nav.startNavigation(simulate: true) }
                        }
                    }
                    Section("Semua langkah") {
                        ForEach(Array(nav.steps.enumerated()), id: \.offset) { idx, step in
                            HStack {
                                Text(step.arrowEmoji)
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
                center: loc, latitudinalMeters: 1200, longitudinalMeters: 1200))
        } else {
            camera = .userLocation(fallback: .automatic)
        }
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
                            ble.sendTurnNotification(title: "⬅️ 80 m",
                                                     body: "Belok kiri ke Jl. Braga\nTes BLE langsung S1 Nav")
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
                    if let progress = ble.installProgress {
                        ProgressView(value: progress)
                    }
                }
                Section("Aplikasi bawaan S1 Nav") {
                    Button("Install Kalkulator ke watch") {
                        ble.installBundledApp(resource: "S1Calc.rpk.b64", displayName: "Kalkulator")
                    }
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Install S1 Nav Maps ke watch") {
                        ble.installBundledApp(resource: "S1NavMaps.rpk.b64", displayName: "S1 Nav Maps")
                    }
                    .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Button("Pilih file .rpk dari Files…") { showRpkPicker = true }
                        .disabled(!ble.isAuthenticated || ble.isInstallingApp)
                    Text("Urutan aman: baca daftar aplikasi dulu, install Kalkulator (kecil), baru Maps. Layar iPhone tetap nyala + watch dekat selama upload.")
                        .font(.footnote).foregroundStyle(.orange)
                }
                Section("Terinstall di watch") {
                    Button("Baca daftar aplikasi (read-only)") { ble.listWatchApps() }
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
}
