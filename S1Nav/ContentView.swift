import SwiftUI
import MapKit

struct ContentView: View {
    var body: some View {
        TabView {
            NavigationTab()
                .tabItem { Label("Navigasi", systemImage: "location.north.line") }
            SettingsView()
                .tabItem { Label("Pengaturan band", systemImage: "applewatch") }
            BLEView()
                .tabItem { Label("BLE langsung", systemImage: "antenna.radiowaves.left.and.right") }
        }
        .tint(.blue)
    }
}

// MARK: - Tab Navigasi

struct NavigationTab: View {
    @EnvironmentObject var nav: NavigationManager
    @State private var mode: TransportMode = .jalanKaki

    var body: some View {
        NavigationStack {
            List {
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
        }
    }
}

// MARK: - Tab BLE langsung (tahap 2, kerangka)

struct BLEView: View {
    @EnvironmentObject var ble: BLEManager
    @State private var authKeyInput = ""
    @State private var authKeyStatus = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Koneksi BLE langsung (tahap 2)") {
                    Text("Scan service Xiaomi FE95. Watch harus dekat dan Bluetooth nyala. " +
                         "Catatan: selama Watch S1 masih terhubung ke Mi Fitness, dia mungkin " +
                         "tidak muncul di scan / tidak bisa di-connect app lain.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if ble.isScanning {
                        Button("Berhenti scan") { ble.stopScan() }
                    } else {
                        Button("Scan Watch S1 (FE95)") { ble.startScan() }
                    }
                    if let name = ble.connectedName {
                        HStack {
                            Text("Terhubung: \(name)")
                            Spacer()
                            Button("Putus", role: .destructive) { ble.disconnect() }
                        }
                    }
                    ForEach(ble.discovered) { device in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(device.name)
                                Text("RSSI \(device.rssi)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Connect") { ble.connect(device) }
                        }
                    }
                }

                Section("Auth key (disimpan lokal di Keychain)") {
                    SecureField("32 karakter hex", text: $authKeyInput)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("Simpan auth key") {
                        if KeychainStore.isValidAuthKeyFormat(authKeyInput) {
                            authKeyStatus = KeychainStore.saveAuthKey(authKeyInput)
                                ? "Tersimpan di Keychain iPhone ini."
                                : "Gagal menyimpan ke Keychain."
                            authKeyInput = ""
                        } else {
                            authKeyStatus = "Format salah: harus 32 karakter hex."
                        }
                    }
                    Button("Hapus auth key tersimpan", role: .destructive) {
                        KeychainStore.deleteAuthKey()
                        authKeyStatus = "Auth key dihapus dari Keychain."
                    }
                    if !authKeyStatus.isEmpty {
                        Text(authKeyStatus).font(.footnote).foregroundStyle(.secondary)
                    }
                    Text(KeychainStore.loadAuthKey() == nil
                         ? "Belum ada auth key tersimpan."
                         : "Ada auth key tersimpan (tidak ditampilkan).")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("Jangan kirim auth key lewat chat ke siapa pun. " +
                         "Cara dapatnya ada di README. Jangan unpair watch dari Mi Fitness, " +
                         "key bisa jadi tidak berlaku.")
                        .font(.footnote).foregroundStyle(.orange)
                }

                Section("Status jujur tahap 2") {
                    Text("Scan + connect + daftar service/karakteristik: jalan. " +
                         "Auth handshake + kirim notifikasi/getar lewat BLE: BELUM diimplementasikan. " +
                         "Untuk tes kirim ke watch sekarang, pakai tombol tes di tab Pengaturan band.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                if !ble.logLines.isEmpty {
                    Section("Log BLE") {
                        ForEach(Array(ble.logLines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                }
            }
            .navigationTitle("BLE langsung")
            .onAppear { ble.start() }
        }
    }
}
