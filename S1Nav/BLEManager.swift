import Foundation
import CoreBluetooth
import Combine
import CryptoKit

/// Tahap 2: koneksi BLE langsung ke Xiaomi Watch S1 (MIUI Watch 1.0,
/// firmware 1.4.174) lewat channel V1 FE95.
///
/// PENTING (fix freeze 0.2.1): semua kerja CoreBluetooth + pemrosesan paket
/// jalan di serial queue khusus (`bleQueue`), BUKAN main thread. UI hanya
/// menerima snapshot state + log yang di-coalesce (maks ~2-3x/detik, maks
/// 60 baris). Di 0.2 central manager memakai main queue dan setiap paket
/// masuk membuat Task @MainActor + baris log SwiftUI; lalu lintas sisa
/// Mi Fitness/activity bisa membanjiri main thread sampai layar tidak
/// bisa disentuh.
///
/// Hanya 0051 (command read: balasan watch) + 0052 (command write: perintah
/// HP + ack) yang di-subscribe — itu yang dibutuhkan auth + notifikasi
/// menurut docs/BLE-V1.md Freeband. 0053 (activity) dan 0055 (upload)
/// sengaja TIDAK di-subscribe supaya banjir data aktivitas tidak masuk.
///
/// Protokol: lihat XiaomiProtocol.swift (fakta dari Freeband MIT).
final class BLEManager: NSObject, ObservableObject, @unchecked Sendable {
    static let fe95 = CBUUID(string: "FE95")
    static let v1Read = CBUUID(string: "0051")
    static let v1Write = CBUUID(string: "0052")
    static let v1Upload = CBUUID(string: "0055")
    private static let subscribeOrder = [v1Write, v1Read]

    enum Phase: Equatable {
        case idle
        case searching
        case connecting
        case authenticating
        case authenticated
        case failed(String)

        var isBusy: Bool {
            switch self {
            case .searching, .connecting, .authenticating: return true
            case .idle, .authenticated, .failed: return false
            }
        }
    }

    struct WatchApp: Identifiable {
        let id: String // package
        let name: String
        let versionCode: Int
        let canRemove: Bool
        let sha: Data
    }

    struct DiscoveredDevice: Identifiable {
        let id: UUID
        let name: String
        let detail: String
        let peripheral: CBPeripheral
    }

    // Snapshot UI — hanya diubah di main queue.
    @Published var bluetoothState: CBManagerState = .unknown
    @Published var discovered: [DiscoveredDevice] = []
    @Published var connectedName: String?
    @Published var phase: Phase = .idle
    @Published var logLines: [String] = []
    @Published var isScanning = false
    @Published var hasAuthKey = !KeychainStore.loadAuthKeys().isEmpty
    @Published var watchApps: [WatchApp] = []
    @Published var installProgress: Double?
    @Published var installStatus: String?
    /// Baris diag musik selalu tampil di tab Aplikasi: kode balasan
    /// watch terakhir (18/3, 18/10, 18/11, 22/0, 18/12) supaya
    /// screenshot saja cukup untuk diagnosis, tanpa log.
    @Published var musicDiagStatus: String?
    @Published var watchSongs: [String] = []
    @Published var watchfaces: [(id: String, name: String, active: Bool)] = []
    @Published var rescueStatus: String?
    @Published var batteryStatus: String?
    @Published var isInstallingApp = false
    /// EKSPERIMEN gate install: kalau true, auth confirm Connect+Tes
    /// berikutnya memperkenalkan diri sebagai Android (device_type=0)
    /// alih-alih iOS (1). Default OFF, SENGAJA tidak dipersist
    /// (tanpa UserDefaults/Keychain): tiap app dibuka ulang kembali
    /// iOS, jadi identitas Android tidak bisa tertinggal diam-diam.
    /// Hanya diubah dari UI/main lewat setAndroidIdentityExperiment.
    @Published var useAndroidIdentityExperiment = false

    private let authLock = NSLock()
    private var authenticatedFlag = false
    var isAuthenticated: Bool {
        authLock.lock(); defer { authLock.unlock() }
        return authenticatedFlag
    }
    private func setAuthenticatedFlag(_ value: Bool) {
        authLock.lock(); authenticatedFlag = value; authLock.unlock()
    }

    // Semua state di bawah ini hanya disentuh di bleQueue.
    private let bleQueue = DispatchQueue(label: "com.fahrez.s1nav.ble", qos: .userInitiated)
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var channels: [CBUUID: XiaomiV1Channel] = [:]
    private var writeQueue: [(Data, CBCharacteristic)] = []
    private var phaseInternal: Phase = .idle
    private var scanningInternal = false
    private var discoveredInternal: [DiscoveredDevice] = []

    private var phoneNonce = Data()
    private var candidateKeys: [String] = []
    private var keyIndex = 0
    private var pendingAfterAuth: [Data] = []
    private var notificationCounter: UInt32 = 0
    private var sessionGeneration = 0
    /// Identitas companion untuk sesi connect yang sedang berjalan,
    /// di-snapshot saat Connect+Tes ditekan (bleQueue saja). Toggle
    /// yang diubah di tengah sesi tidak mengubah sesi ini.
    private var sessionDeviceType: XiaomiAuth.CompanionDeviceType = .iOS

    private var connectWatchdog: DispatchWorkItem?
    private var authTimeout: DispatchWorkItem?
    private var scanTimeout: DispatchWorkItem?
    private var sliceTimers: [CBUUID: DispatchWorkItem] = [:]

    // Log coalescing + rate limit.
    private var pendingLogs: [String] = []
    private var droppedPendingLogs = 0
    private var logFlushScheduled = false
    private var lastLogAt: [String: Date] = [:]
    private var suppressedLogs: [String: Int] = [:]
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH.mm.ss"
        return formatter
    }()

    // Flood guard paket masuk.
    private var uploadCharacteristic: CBCharacteristic?
    private enum InstallStage { case idle, waitPrepare, waitFacePrepare, waitUploadAck, uploading, waitResult, waitFaceResult, waitMusicPrepare, waitMusicResult }
    private var installStage: InstallStage = .idle
    private var installPackage: RPKPackage?
    private var installFileName: String?
    private var installFileData: Data?
    private var installFileType: UInt8 = 64
    private var uploadParts: [Data] = []
    private var uploadIndex = 0
    private var installTimeout: DispatchWorkItem?
    private var listAppsReplied = true
    private var watchAppsInternal: [WatchApp] = []
    private var activeWatchfaceId: String?
    private var pendingRescueSwitch = false
    private var pendingRescueV4Set = false
    // Display items (menu watch) terakhir dari 2/29 + flag: refresh
    // berikutnya menulis ulang 2/30 menambahkan app pihak ketiga
    // yang belum ada di menu.
    private var displayItemsInternal: [RPKCommands.DisplayItem] = []
    private var displaySetPending = false
    private var pendingAppLayout: UInt64?
    private var prepareAttempts = 0
    private var uploadVariant = 0
    private var expectedSliceLength: Int?
    // Jendela dengar pasca-upload: hasil install bisa datang telat /
    // dengan id tak terduga; semua command dalam jendela ini di-log diag.
    private var postUploadListenUntil = Date.distantPast
    private var pendingResultPackage: String?
    // Diag musik (bleQueue): potongan status per tahap.
    private var musicDiagProbe = "18/3 —, 18/10 —"
    private var musicDiagPrepare = "18/11 —"
    private var musicDiagAck = "22/0 —"
    private var musicDiagResult = "18/12 —"
    private var musicDiagParts = "seg=- parts 0/0"
    private var musicUploadToken = 0
    /// Notifikasi navigasi yang menunggu auth (auto-connect saat Mulai).
    private var pendingNavNotification: (title: String, body: String)?
    private var autoConnectForNav = false
    // Auto-refresh sesi basi sebelum install (Fahrez kena prepare
    // timeout 2x karena sesi auth lama tidak dijawab watch lagi):
    // kalau balasan watch terakhir >45 detik lalu, atau 20/0+prepare
    // tidak dijawab, app reconnect+auth ulang sekali lalu install
    // dilanjutkan otomatis. Identitas sesi (iOS/Android) dipertahankan.
    private var lastWatchReplyAt = Date.distantPast
    private var lastDevice: DiscoveredDevice?
    private var pendingInstallAfterRefresh: RPKPackage?
    // Diag launch 20/4 (0.2.45): Kalkulator+Maps sama-sama tidak
    // kebuka walau tadi bisa — catat umur auth + balasan terakhir
    // sebelum launch, balasan/status 20/4, dan auto re-auth sekali
    // kalau sesi basi / 20/4 tidak dijawab.
    private var authenticatedAt = Date.distantPast
    private var pendingLaunchAfterRefresh: WatchApp?
    private var launchToken = 0
    private var launchAwaiting: (app: WatchApp, sentAt: Date, token: Int, retried: Bool)?
    private var installRefreshAllowed = true
    // Streaming frame live ke Maps watch (20/8), token buat stop.
    private var mapsStreamToken = 0
    private var mapsStreamFrame: (() -> Data?)?
    /// 0.2.55: tahan notifikasi belokan selama Maps live stream
    /// aktif (toggle UI, default ON = tahan).
    var suppressTurnNotifDuringMaps = true
    private var mapsStreamActive = false
    // True selama install berjalan: notifikasi belokan ditahan supaya
    // prepare/upload jadi satu-satunya pesan dalam penerbangan.
    private var installActiveFlag = false
    var isInstallActive: Bool { installActiveFlag }

    private var packetWindowStart = Date.distantPast
    private var packetsInWindow = 0
    private var droppedInWindow = 0

    // MARK: - API publik (dipanggil dari UI/main, kerja di bleQueue)

    func start() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            if self.central == nil {
                self.central = CBCentralManager(delegate: self, queue: self.bleQueue)
            }
        }
        refreshAuthKeyState()
    }

    func refreshAuthKeyState() {
        let value = !KeychainStore.loadAuthKeys().isEmpty
        DispatchQueue.main.async { [weak self] in self?.hasAuthKey = value }
    }

    func findWatch() {
        bleQueue.async { [weak self] in self?.findWatchOnQueue() }
    }

    func stopScan() {
        bleQueue.async { [weak self] in self?.stopScanOnQueue() }
    }

    /// Dipanggil dari UI/main. Nilai hanya berlaku untuk
    /// Connect+Tes berikutnya; sesi yang sudah auth tidak berubah.
    func setAndroidIdentityExperiment(_ enabled: Bool) {
        useAndroidIdentityExperiment = enabled
        bleQueue.async { [weak self] in
            self?.log(enabled
                ? "⚠️ EKSPERIMEN identitas Android DINYALAKAN: Connect+Tes berikutnya auth sebagai Android (device_type=0). Tidak tersimpan; tutup-buka app = kembali iOS."
                : "Eksperimen identitas Android dimatikan: Connect+Tes berikutnya auth sebagai iOS (device_type=1).")
        }
    }

    func connectAuthenticateAndTest(_ device: DiscoveredDevice) {
        // Snapshot di main sebelum masuk bleQueue: toggle yang
        // diubah setelah tombol ditekan tidak ikut sesi ini.
        let deviceType: XiaomiAuth.CompanionDeviceType =
            useAndroidIdentityExperiment ? .android : .iOS
        bleQueue.async { [weak self] in
            guard let self, !self.phaseInternal.isBusy,
                  self.phaseInternal != .authenticated else {
                self?.logThrottled("busy", "Connect diabaikan: sesi BLE sedang berjalan. Tap Batal/Lepas dulu kalau mau ulang.")
                return
            }
            self.notificationCounter &+= 1
            self.pendingAfterAuth = [XiaomiAuth.notificationCommand(
                id: self.notificationCounter, appName: "S1 Nav",
                title: ">> KANAN 120 m",
                body: "Belok kanan ke Jl. Asia Afrika\nTes BLE langsung S1 Nav #\(self.notificationCounter)")]
            self.sessionDeviceType = deviceType
            self.pendingInstallAfterRefresh = nil
            self.log("Connect+Tes: identitas companion sesi ini = \(deviceType.logLabel).")
            self.connectOnQueue(device)
        }
    }

    @discardableResult
    func sendTurnNotification(title: String, body: String) -> Bool {
        guard isAuthenticated else { return false }
        // Selama install .rpk/watchface, tahan notifikasi belokan:
        // spam notifikasi tiap beberapa detik bersaing dengan prepare
        // 20/1 di channel yang sama (timeout 18.15 WIB, 0.2.14).
        // Return true supaya tidak jatuh ke notifikasi lokal iPhone.
        if installActiveFlag { return true }
        if suppressTurnNotifDuringMaps && mapsStreamActive { return true }
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else { return }
            guard self.installStage == .idle else {
                self.logThrottled("turnhold", "Notifikasi belokan ditahan selama install aplikasi watch.")
                return
            }
            // Anti-spam cukup di NavNotificationPolicy (bucket jarak);
            // dedup 30 detik di sini pernah menelan notif awal saat
            // navigasi dimulai ulang, jadi sengaja dihapus.
            self.notificationCounter &+= 1
            self.sendCommand(XiaomiAuth.notificationCommand(
                id: self.notificationCounter, appName: "S1 Nav", title: title, body: body))
            self.logThrottled("turn", "→ Notifikasi belokan terkirim via BLE: \(title)", interval: 2)
        }
        return true
    }

    /// Pastikan watch terhubung+auth untuk navigasi. Kalau sudah
    /// auth, notif langsung terkirim. Kalau belum, notif diantre
    /// (diganti yang terbaru) dan app connect sendiri: perangkat
    /// terakhir / FE95 yang sudah terhubung di iOS / scan FE95.
    /// Return true = terkirim atau antre (jangan fallback lokal).
    @discardableResult
    func ensureWatchConnectedForNavigation(title: String, body: String) -> Bool {
        if isAuthenticated { return sendTurnNotification(title: title, body: body) }
        bleQueue.async { [weak self] in
            guard let self else { return }
            if self.phaseInternal == .authenticated {
                self.notificationCounter &+= 1
                self.sendCommand(XiaomiAuth.notificationCommand(
                    id: self.notificationCounter, appName: "S1 Nav",
                    title: title, body: body))
                return
            }
            self.pendingNavNotification = (title, body)
            self.autoConnectForNav = true
            self.log("Navigasi mulai tapi BLE belum auth: notif diantre, auto-connect ke watch… (tutup Mi Fitness kalau lama)")
            self.startAutoConnectOnQueue()
        }
        return true
    }

    private func startAutoConnectOnQueue() {
        guard phaseInternal != .authenticated, !phaseInternal.isBusy else { return }
        if central == nil {
            central = CBCentralManager(delegate: self, queue: bleQueue)
        }
        guard let central, central.state == .poweredOn else {
            log("Auto-connect menunggu Bluetooth nyala…")
            return
        }
        if let lastDevice {
            sessionDeviceType = .iOS
            connectOnQueue(lastDevice)
            return
        }
        if let peripheral = central.retrieveConnectedPeripherals(withServices: [Self.fe95]).first {
            sessionDeviceType = .iOS
            connectOnQueue(DiscoveredDevice(
                id: peripheral.identifier,
                name: peripheral.name ?? "Xiaomi Watch S1",
                detail: "Auto-connect navigasi", peripheral: peripheral))
            return
        }
        log("Auto-connect: scan FE95…")
        scanningInternal = true
        publishScanning()
        setPhase(.searching)
        central.scanForPeripherals(withServices: [Self.fe95],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.scanningInternal else { return }
            self.stopScanOnQueue()
            if self.pendingNavNotification != nil {
                self.autoConnectForNav = false
                self.log("Auto-connect gagal: watch tidak ketemu di scan. Buka tab BLE langsung > Cari Watch S1 > Connect + Tes, lalu Mulai lagi.")
            }
        }
        scanTimeout = work
        bleQueue.asyncAfter(deadline: .now() + 12, execute: work)
    }

    /// Tes manual: SELALU terkirim, bypass dedup 30 detik navigasi.
    /// Konten unik per tap (nomor urut) supaya watch tidak menganggap
    /// notifikasi yang sama dan menyembunyikannya (bug 22.55 WIB:
    /// tes hanya muncul sekali). ID juga unik per tap.
    func sendTestNotification() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else { return }
            self.notificationCounter &+= 1
            let n = self.notificationCounter
            self.sendCommand(XiaomiAuth.notificationCommand(
                id: n, appName: "S1 Nav",
                title: "<< KIRI 80 m (tes #\(n))",
                body: "Belok kiri ke Jl. Braga\nTes BLE langsung S1 Nav #\(n)"))
            self.log("→ Notifikasi tes manual #\(n) terkirim (bypass dedup).")
        }
    }

    // MARK: - Aplikasi watch (.rpk)

    func listWatchApps() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                self?.publishInstallStatus("Connect + auth dulu di tab BLE langsung, baru daftar aplikasi bisa dibaca.")
                return
            }
            guard self.listAppsReplied else {
                self.logThrottled("listbusy", "Baca daftar aplikasi masih berjalan, tap berulang diabaikan.")
                return
            }
            self.log("→ [diag] Minta daftar aplikasi watch (20/0 bare, read-only)…")
            self.publishInstallStatus("Membaca daftar aplikasi watch (20/0)…")
            self.listAppsReplied = false
            self.sendCommand(RPKCommands.listApps())
            let generation = self.sessionGeneration
            self.bleQueue.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.sessionGeneration == generation,
                      self.phaseInternal == .authenticated, !self.listAppsReplied
                else { return }
                self.listAppsReplied = true
                self.log("← [diag] 20/0 TIDAK dijawab watch dalam 10 detik. Type 20 mungkin tidak didukung firmware S1 reguler ini, atau butuh payload lain. Screenshot log ini kirim ke Ben.")
                self.publishInstallStatus("Watch tidak menjawab daftar aplikasi (20/0) dalam 10 detik. Install Maps tetap bisa dicoba; screenshot log [diag] kirim ke Ben.")
            }
        }
    }

    /// Refresh menu watch: urutan sync ala stock — daftar app
    /// 20/0, info sistem 2/2, display items 2/29, daftar
    /// watchface 4/0, set watchface aktif lagi 4/1, lalu launch
    /// 20/4 tiap app pihak ketiga (mendaftarkan ulang launcher).
    func refreshWatchMenu() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                self?.publishInstallStatus("Connect + auth dulu, baru Refresh menu watch.")
                return
            }
            guard self.installStage == .idle else {
                self.publishInstallStatus("Install lain sedang berjalan, tunggu selesai.")
                return
            }
            self.refreshLauncherOnQueue(reason: "manual", launchApps: false)
        }
    }

    /// Layout menu watch: 0=kotak-kotak (grid), 1=list (kata Fahrez,
    /// Mi Fitness punya 2 type). Get 2/31 dulu, handler set 2/41.
    func setWatchAppLayout(_ layout: UInt64) {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                self?.publishInstallStatus("Connect + auth dulu, baru ganti layout.")
                return
            }
            self.pendingAppLayout = layout
            self.log("→ Layout \(layout == 0 ? "kotak" : "list") (\(layout)): get 2/31 dulu…")
            self.publishInstallStatus("Mengganti layout menu ke \(layout == 0 ? "kotak-kotak" : "list")…")
            self.sendCommand(RPKCommands.getAppLayout())
        }
    }

    /// Buka satu app watch dari iPhone (20/4 launch) — jalan pintas
    /// selama ikon menu belum balik. Diag 0.2.45: log keadaan auth
    /// sebelum launch; sesi basi (balasan watch terakhir >45 detik)
    /// -> reconnect + auth ulang otomatis lalu launch dilanjutkan.
    func openWatchApp(_ app: WatchApp) {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                self?.publishInstallStatus("Connect + auth dulu, baru Buka \(app.name).")
                return
            }
            let replyAge = Int(Date().timeIntervalSince(self.lastWatchReplyAt))
            if replyAge > 45 {
                self.log("[diag] Buka \(app.name): sesi basi (balasan watch terakhir \(replyAge) detik lalu, auth \(Int(Date().timeIntervalSince(self.authenticatedAt))) detik lalu). Reconnect + auth ulang otomatis, launch dilanjutkan sesudahnya.")
                self.refreshSessionThenLaunch(app, reason: "balasan terakhir \(replyAge) detik lalu")
                return
            }
            self.launchOnQueue(app, retried: false)
        }
    }


    /// Buka Maps watch sambil kirim data posisi/jalan asli sebagai
    /// parameter URI launch (live=1&lat=..&street=..). Return false
    /// kalau belum auth / Maps belum ada di daftar terinstall.
    /// Catatan jujur: gambar satelit ke app watch butuh interconnect
    /// type 23 yang belum terbukti di S1; ini data aslinya dulu.
    @discardableResult
    func openMapsWithLiveQuery(_ query: String) -> Bool {
        var found = false
        bleQueue.sync {
            guard phaseInternal == .authenticated,
                  let app = watchAppsInternal.first(where: { $0.id == "com.fahrez.s1nav.maps" })
            else { return }
            found = true
            log("→ Buka Maps watch (launch + parameter live).")
            launchOnQueue(app, retried: false, query: query)
        }
        return found
    }

    /// Maps BERGERAK di watch: launch Maps, lalu stream frame JSON
    /// posisi/jalan/belokan tiap 2 detik via 20/8 interconnect.
    /// TANPA notifikasi pesan. Frame dibuat UI (GPS terbaru).
    @discardableResult
    func startMapsLiveStream(query: String = "", frame: @escaping () -> Data?) -> Bool {
        var found = false
        bleQueue.sync {
            guard phaseInternal == .authenticated,
                  let app = watchAppsInternal.first(where: { $0.id == "com.fahrez.s1nav.maps" })
            else { return }
            found = true
            mapsStreamToken += 1
            let token = mapsStreamToken
            mapsStreamFrame = frame
            mapsStreamActive = true
            log("→ Maps bergerak: launch Maps + stream frame live 20/8 tiap 2 detik (tanpa notifikasi).")
            publishInstallStatus("Maps bergerak di watch: streaming posisi live…")
            // Status connected dulu (20/7) + permission (20/5 lever ikon),
            // lalu launch, frame pertama sesudah app kebuka.
            sendCommand(RPKCommands.syncPhoneAppStatus(package: app.id, sha: app.sha))
            sendCommand(RPKCommands.syncPermissionInfo(package: app.id, sha: app.sha))
            launchOnQueue(app, retried: false, query: query)
            func tick(_ n: Int) {
                bleQueue.asyncAfter(deadline: .now() + (n == 0 ? 1.5 : 2)) { [weak self] in
                    guard let self, self.mapsStreamToken == token,
                          self.phaseInternal == .authenticated else { return }
                    if let data = self.mapsStreamFrame?() {
                        // 0.2.54: gilir 3 bentuk content 20/8 (plain JSON,
                        // {"data":json} ala send watch, tanpa sha) — watch
                        // unwrap semua; yang tembus bikin f naik/LIVE.
                        let variant = n % 3
                        let content: Data
                        if variant == 1, let js = String(data: data, encoding: .utf8) {
                            content = (try? JSONSerialization.data(withJSONObject: ["data": js])) ?? data
                        } else { content = data }
                        self.sendCommand(RPKCommands.phoneMessage(
                            package: app.id, sha: variant == 2 ? Data() : app.sha, content: content))
                        if n < 5 || n % 10 == 0 {
                            let snip = String(data: data, encoding: .utf8)?.prefix(90) ?? "?"
                            self.log("→ Frame live #\(n + 1) 20/8 \(data.count)B: \(snip)")
                        }
                    }
                    tick(n + 1)
                }
            }
            tick(0)
        }
        return found
    }

    func stopMapsLiveStream() {
        bleQueue.async { [weak self] in self?.stopMapsStreamOnQueue() }
    }
    /// Wajib di bleQueue. Stream Maps live HARUS berhenti sebelum
    /// upload apa pun: frame 2 dtk + part 0055 berebut antrean
    /// write (cap 128) -> part musik tidak pernah ke-ack (diag
    /// 29 Des: 22/0 status100=1 normal, parts 0/4 macet).
    private func stopMapsStreamOnQueue() {
        guard mapsStreamActive else { return }
        mapsStreamToken += 1
        mapsStreamFrame = nil
        mapsStreamActive = false
        log("→ Stream Maps watch berhenti (upload/install jalan).")
    }

    private func launchOnQueue(_ app: WatchApp, retried: Bool, query: String = "") {
        launchToken += 1
        let token = launchToken
        launchAwaiting = (app, Date(), token, retried)
        log("→ [diag] Buka \(app.name) v\(app.versionCode) (20/4 launch \(app.id), sha \(app.sha.count)B, auth \(Int(Date().timeIntervalSince(authenticatedAt))) detik lalu, balasan watch terakhir \(Int(Date().timeIntervalSince(lastWatchReplyAt))) detik lalu, channel sibuk=\(channels[Self.v1Write]?.isBusy == true)\(retried ? ", retry sesudah re-auth" : ""))")
        publishInstallStatus("Membuka \(app.name) di watch…")
        sendCommand(RPKCommands.launchApp(package: app.id, sha: app.sha, query: query))
        bleQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, let awaiting = self.launchAwaiting,
                  awaiting.token == token else { return }
            self.launchAwaiting = nil
            // Tanpa balasan 20/4 bukan otomatis sesi basi (Kalkulator
            // terbukti kebuka di sesi yang sama 28 Des) — cukup catat,
            // jangan reconnect yang mengotori tes.
            self.log("← [diag] 20/4 launch \(app.name) TIDAK dijawab watch dalam 5 detik\(retried ? " (sesudah re-auth)" : ""). Kalau app lain kebuka di sesi ini, masalahnya di app \(app.name) sendiri — screenshot log [diag] kirim ke Ben.")
            self.publishInstallStatus("\(app.name) tidak menjawab launch 20/4 dalam 5 detik. Cek layar watch; screenshot log kirim ke Ben.")
        }
    }

    /// Reconnect + auth ulang sekali, lalu launch dilanjutkan
    /// otomatis (pendingLaunchAfterRefresh di auth sukses).
    private func refreshSessionThenLaunch(_ app: WatchApp, reason: String) {
        guard let device = lastDevice else {
            log("[diag] Sesi basi (\(reason)) dan perangkat tidak dikenal untuk reconnect. Lepas channel, Connect + Tes, lalu Buka lagi.")
            publishInstallStatus("Sesi basi. Lepas channel, Connect + Tes, lalu Buka \(app.name) lagi.")
            return
        }
        pendingLaunchAfterRefresh = app
        pendingAfterAuth = []
        teardownOnQueue()
        publishInstallStatus("Sesi basi, reconnect + auth ulang otomatis…")
        bleQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.pendingLaunchAfterRefresh != nil else { return }
            self.connectOnQueue(device)
        }
    }

    private func refreshLauncherOnQueue(reason: String, launchApps: Bool) {
        if launchApps { displaySetPending = true }
        log("→ Refresh menu watch (\(reason)): 20/0 → 2/2 → 2/29 → 4/0\(launchApps ? " → 4/1 → 20/4 launch" : "")…")
        publishInstallStatus("Refresh menu watch berjalan… cek menu di bawah Settings sesudahnya.")
        sendCommand(RPKCommands.listApps())
        // Lever ikon 0.2.49 (belum terbukti): Refresh TIDAK lagi
        // kirim 20/5 permission + 20/7 status tiap app. Stock Pad
        // tidak kirim keduanya sesudah install dan ikon katalog
        // muncul; status CONNECTED blanket mungkin bikin launcher
        // anggap app ini app pendamping HP dan sembunyikan ikon.
        // 20/7 tetap dijawab saat watch tanya 20/6 / stream Maps.
        let steps: [(Double, () -> Data, String)] = [
            (1, { RPKCommands.systemInfo() }, "2/2 info sistem"),
            (2, { RPKCommands.displayItems() }, "2/29 display items"),
            (2.5, { RPKCommands.getAppLayout() }, "2/31 get app layout"),
            (3, { RPKCommands.listWatchfaces() }, "4/0 daftar watchface"),
        ]
        for (delay, make, label) in steps {
            bleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.phaseInternal == .authenticated, self.installStage == .idle else { return }
                self.log("→ Refresh: \(label)")
                self.sendCommand(make())
            }
        }
        guard launchApps else { return }
        bleQueue.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.phaseInternal == .authenticated, self.installStage == .idle else { return }
            if let faceId = self.activeWatchfaceId {
                self.log("→ Refresh: 4/1 set watchface aktif lagi (id \(faceId))")
                self.sendCommand(RPKCommands.setWatchface(id: faceId))
            } else {
                self.log("[diag] Refresh: watchface aktif belum terbaca dari 4/0, 4/1 dilewati.")
            }
            for (i, app) in self.watchAppsInternal.enumerated() {
                self.bleQueue.asyncAfter(deadline: .now() + Double(i + 1) * 2) { [weak self] in
                    guard let self, self.phaseInternal == .authenticated, self.installStage == .idle else { return }
                    self.log("→ Refresh: 20/4 launch \(app.name) (\(app.id))")
                    self.sendCommand(RPKCommands.launchApp(package: app.id, sha: app.sha))
                }
            }
            let doneDelay = Double(self.watchAppsInternal.count + 1) * 2 + 1
            self.bleQueue.asyncAfter(deadline: .now() + doneDelay) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                self.sendCommand(RPKCommands.listApps())
                self.publishInstallStatus("Refresh menu selesai. Cek menu watch di bawah Settings — ikon Kalkulator/Maps/Music muncul? Screenshot log [diag] kalau belum.")
            }
        }
    }

    /// Rescue bootloop: daftar watchface lalu ganti ke yang tidak aktif
    /// (watchface aktif yang crash/AOD rusak ditinggalkan).
    func checkBattery() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                DispatchQueue.main.async { [weak self] in self?.batteryStatus = "Connect + auth dulu bro." }
                return
            }
            self.log("→ Cek baterai watch 2/1…")
            self.sendCommand(RPKCommands.systemCommand(subtype: 1))
        }
    }
    func rescueSwitchWatchface() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                DispatchQueue.main.async { [weak self] in self?.rescueStatus = "Connect + auth dulu bro." }
                return
            }
            self.pendingRescueSwitch = true
            self.log("→ Rescue: minta daftar watchface 4/0…")
            self.sendCommand(RPKCommands.listWatchfaces())
        }
    }
    /// Rescue v3 (0.2.60): payload set/delete lama salah bentuk.
    /// ID dikenal dari .bin kita (offset 0x28): crash AOD v4
    /// 700004353, aman TVA Tree v3 700004349, Iron Man 700004338,
    /// TVA 700004339. Set buta tanpa nunggu daftar 4/0 (UI crash
    /// bisa bikin 4/0 tidak dijawab), lalu hapus face crash.
    func rescueBlindSwitch() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                DispatchQueue.main.async { [weak self] in self?.rescueStatus = "Connect + auth dulu bro." }
                return
            }
            let safe: [(String, String)] = [
                ("700004349", "TVA Tree v3 (aman)"),
                ("700004338", "Iron Man (aman)"),
                ("700004339", "TVA (aman)"),
            ]
            self.log("→ Rescue v3: set watchface aman buta (payload 4/1 dibenerin)…")
            DispatchQueue.main.async { [weak self] in
                self?.rescueStatus = "Rescue v3 jalan. Perhatikan layar watch ±30 detik."
            }
            for (i, face) in safe.enumerated() {
                self.bleQueue.asyncAfter(deadline: .now() + Double(i) * 6.0) { [weak self] in
                    guard let self, self.phaseInternal == .authenticated else { return }
                    self.log("→ Rescue v3 set \(face.1) id \(face.0) (4/1)…")
                    self.sendCommand(RPKCommands.setWatchface(id: face.0))
                }
            }
            self.bleQueue.asyncAfter(deadline: .now() + 20) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                self.log("→ Rescue v3 hapus face crash AOD v4 id 700004353 (4/2)…")
                self.sendCommand(RPKCommands.deleteWatchface(id: "700004353"))
            }
            self.bleQueue.asyncAfter(deadline: .now() + 26) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                self.log("→ Rescue v3 minta daftar 4/0 buat verifikasi…")
                self.sendCommand(RPKCommands.listWatchfaces())
                DispatchQueue.main.async { [weak self] in
                    self?.rescueStatus = "Rescue v3 selesai. Layar watch berubah? Screenshot log."
                }
            }
        }
    }

    /// Rescue v4 (0.2.61): set/delete saja tidak tembus (UI crash).
    /// Urutan: hapus SEMUA watchface dikenal kecuali TVA Tree v3
    /// aman 700004349 (termasuk crash AOD v4 700004353 + semua
    /// AOD/concentric/gerak) supaya watch jatuh ke face stock,
    /// lalu INSTALL ULANG TVA Tree v3 .bin bawaan app (nimpa,
    /// 4/4 prepare + 22/0 type 16 + upload), sesudah hasil 4/5
    /// set 700004349 + minta daftar 4/0. Kalau install gagal/
    /// timeout, tetap set 700004349 (lihat abort/result).
    func rescueV4InstallSafeFace() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                DispatchQueue.main.async { [weak self] in self?.rescueStatus = "Connect + auth dulu bro." }
                return
            }
            guard self.installStage == .idle else {
                DispatchQueue.main.async { [weak self] in self?.rescueStatus = "Install lain jalan, tunggu dulu bro." }
                return
            }
            let known: [(String, String)] = [
                ("700004353", "AOD v4 CRASH"), ("700004352", "AOD v3"),
                ("700004351", "AOD v2"), ("700004350", "AOD v1"),
                ("700004348", "TVA Tree v2"), ("700004347", "TVA Tree v1"),
                ("700004346", "Concentric v6"), ("700004345", "Concentric v5"),
                ("700004344", "Concentric v4"), ("700004343", "Concentric v3"),
                ("700004342", "Concentric v2"), ("700004341", "Concentric v1"),
                ("700004340", "Gerak"), ("700004339", "TVA"),
                ("700004338", "Iron Man"),
            ]
            self.log("→ Rescue v4: hapus \(known.count) watchface dikenal (kecuali TVA Tree v3 aman), lalu install ulang face aman nimpa…")
            DispatchQueue.main.async { [weak self] in
                self?.rescueStatus = "Rescue v4 jalan: hapus face lama ±25 dtk, lalu upload face aman 3,8 MB. Perhatikan layar watch."
            }
            for (i, face) in known.enumerated() {
                self.bleQueue.asyncAfter(deadline: .now() + Double(i) * 1.5) { [weak self] in
                    guard let self, self.phaseInternal == .authenticated else { return }
                    self.log("→ Rescue v4 hapus \(face.1) id \(face.0) (4/2)…")
                    self.sendCommand(RPKCommands.deleteWatchface(id: face.0))
                }
            }
            let installAt = Double(known.count) * 1.5 + 3
            self.bleQueue.asyncAfter(deadline: .now() + installAt) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                guard let url = Bundle.main.url(forResource: "SafeFace.bin.b64", withExtension: "txt"),
                      let text = try? String(contentsOf: url, encoding: .utf8),
                      let compressed = Data(base64Encoded: text.filter { !$0.isWhitespace }),
                      let data = try? (compressed as NSData).decompressed(using: .zlib) as Data,
                      data.count > 1000000 else {
                    self.log("→ Rescue v4: face aman bawaan rusak, set buta 700004349 saja…")
                    self.sendCommand(RPKCommands.setWatchface(id: "700004349"))
                    return
                }
                self.pendingRescueV4Set = true
                self.log("→ Rescue v4: install ulang TVA Tree v3 aman nimpa (\(data.count) byte, 4/4 + 22/0)…")
                DispatchQueue.main.async { [weak self] in
                    self?.rescueStatus = "Rescue v4: upload face aman jalan. Tunggu progress selesai, perhatikan layar watch."
                }
                self.installWatchface(data: data, fileName: "tva-tree-fahrez-v3.bin")
            }
        }
    }
    func setWatchface(id: String, name: String) {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else { return }
            self.log("→ Ganti watchface ke \(name) (4/1)…")
            self.sendCommand(RPKCommands.setWatchface(id: id))
        }
    }
    /// EKSPERIMEN: tidak ada perintah reboot/reset terdokumentasi di
    /// Gadgetbridge untuk Xiaomi protobuf. Kandidat system subtype
    /// dikirim bare; watch mungkin mengabaikan. Rescue utama tetap
    /// ganti watchface di atas.
    func restartWatchExperiment() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else { return }
            self.log("→ Restart watch (eksperimen 2/15)…")
            self.sendCommand(RPKCommands.systemCommand(subtype: 15))
            DispatchQueue.main.async { [weak self] in self?.rescueStatus = "Perintah restart terkirim (eksperimen). Watch bereaksi?" }
        }
    }
    func factoryResetExperiment() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else { return }
            self.log("→ Reset pabrik (eksperimen 2/16)…")
            self.sendCommand(RPKCommands.systemCommand(subtype: 16))
            DispatchQueue.main.async { [weak self] in self?.rescueStatus = "Perintah reset terkirim (eksperimen). Watch bereaksi?" }
        }
    }

    /// Rescue v2: sapu subtype system yang belum dikenal satu-satu,
    /// jeda 2 detik, semua balasan masuk log. Yang dikenal/dicoba
    /// dilewati: 1 baterai, 2 info, 15/16 restart/reset (diabaikan),
    /// 18 find device, 29/30 display items.
    func rescueSweepAll() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                DispatchQueue.main.async { [weak self] in self?.rescueStatus = "Connect + auth dulu bro." }
                return
            }
            let skip: Set<UInt64> = [1, 2, 15, 16, 18, 29, 30]
            let subtypes = (UInt64(2)...UInt64(30)).filter { !skip.contains($0) }
            self.log("→ Rescue v2: sapu \(subtypes.count) perintah system 2/x, jeda 2 dtk…")
            DispatchQueue.main.async { [weak self] in
                self?.rescueStatus = "Sapuan rescue jalan. Perhatikan layar watch, screenshot log sesudahnya."
            }
            for (i, subtype) in subtypes.enumerated() {
                self.bleQueue.asyncAfter(deadline: .now() + Double(i) * 2.0) { [weak self] in
                    guard let self, self.phaseInternal == .authenticated else {
                        self?.log("← Rescue v2 berhenti di 2/\(subtype): watch disconnect (mungkin restart!).")
                        return
                    }
                    self.log("→ Rescue v2 coba 2/\(subtype)…")
                    self.sendCommand(RPKCommands.systemCommand(subtype: subtype))
                }
            }
            let end = Double(subtypes.count) * 2.0 + 3
            self.bleQueue.asyncAfter(deadline: .now() + end) { [weak self] in
                guard let self else { return }
                self.log("→ Rescue v2: hapus watchface aktif (4/2) + unpair (1/2) + cek firmware (2/28 ulang)…")
                if let activeId = self.activeWatchfaceId {
                    self.log("→ Hapus watchface aktif (4/2)…")
                    self.sendCommand(RPKCommands.deleteWatchface(id: activeId))
                } else {
                    self.log("→ Watchface aktif tidak diketahui, minta daftar 4/0 dulu…")
                    self.sendCommand(RPKCommands.listWatchfaces())
                }
                self.bleQueue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.phaseInternal == .authenticated else { return }
                    self.log("→ Rescue v2 coba unpair 1/2…")
                    self.sendCommand(RPKCommands.rawCommand(type: 1, subtype: 2))
                }
                DispatchQueue.main.async { [weak self] in
                    self?.rescueStatus = "Sapuan selesai. Screenshot log-nya kirim ke Ben."
                }
            }
        }
    }
    func deleteActiveWatchface() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else { return }
            if let activeId = self.activeWatchfaceId {
                self.log("→ Hapus watchface aktif (4/2)…")
                self.sendCommand(RPKCommands.deleteWatchface(id: activeId))
            } else {
                self.pendingRescueSwitch = false
                self.log("→ Minta daftar watchface 4/0…")
                self.sendCommand(RPKCommands.listWatchfaces())
                DispatchQueue.main.async { [weak self] in
                    self?.rescueStatus = "Daftar watchface diminta. Tap lagi sesudah daftar tampil."
                }
            }
        }
    }

    func installBundledApp(resource: String, displayName: String) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard let package = RPKPackage.bundled(resource: resource) else {
                self.publishInstallStatus("Paket \(displayName) bawaan app rusak/tidak ketemu.")
                return
            }
            self.beginInstall(package)
        }
    }

    func installApp(data: Data, fileName: String) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard let package = RPKPackage.parse(data: data) else {
                self.publishInstallStatus("File \(fileName) bukan .rpk S1 yang valid (manifest/entry/key tidak lengkap).")
                return
            }
            self.beginInstall(package)
        }
    }

    /// Upload musik MP3/WAV ke watch. Urutan stock: halaman push
    /// loadConfig 18/3 dulu (mask format), daftar 18/10, baru
    /// metadata 18/11 -> 22/0 type 52 -> Mass 0055 -> hasil 18/12.
    /// Auto-probe di sini supaya Fahrez tidak perlu menekan cek
    /// dukungan terpisah dan diag selalu terisi.
    func uploadMusic(data: Data, fileName: String, durationSec: Int) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard self.phaseInternal == .authenticated else {
                self.publishInstallStatus("Connect + auth dulu di tab BLE langsung, baru upload musik."); return }
            guard self.installStage == .idle else {
                self.publishInstallStatus("Upload/install lain sedang berjalan, tunggu selesai dulu."); return }
            self.stopMapsStreamOnQueue()
            self.enableUploadChannel()
            guard self.channels[Self.v1Upload] != nil else {
                self.publishInstallStatus("Channel upload 0055 tidak tersedia."); return }
            // Stock mengirim MediaStore title, bukan nama file:
            // buang ekstensi (.mp3/.wav) dari name metadata.
            let title = (fileName as NSString).deletingPathExtension
            self.installPackage = nil
            self.installFileName = fileName
            self.installFileData = data
            self.installFileType = 52
            self.expectedSliceLength = nil
            self.installStage = .waitMusicPrepare
            self.musicUploadToken += 1
            let token = self.musicUploadToken
            self.musicDiagProbe = "18/3 …, 18/10 …"
            self.musicDiagPrepare = "18/11 …"
            self.musicDiagAck = "22/0 —"
            self.musicDiagResult = "18/12 —"
            self.musicDiagParts = "seg=- parts 0/0"
            self.publishMusicDiag()
            self.publishInstalling(true); self.publishInstallProgress(0)
            self.publishInstallStatus("Cek dukungan musik (18/3 + 18/10), lalu upload \(fileName) (\(data.count / 1024) KB)…")
            self.log("→ Auto-probe musik 18/3 + 18/10 sebelum upload \(fileName)…")
            self.sendCommand(RPKCommands.musicConfig())
            self.bleQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.musicUploadToken == token,
                      self.installStage == .waitMusicPrepare else { return }
                self.sendCommand(RPKCommands.musicList())
            }
            self.bleQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.musicUploadToken == token,
                      self.installStage == .waitMusicPrepare,
                      self.phaseInternal == .authenticated else { return }
                let md5 = Data(Insecure.MD5.hash(data: data))
                self.log("→ Musik prepare 18/11: name=\"\(title)\" (tanpa ekstensi), \(data.count) byte, durasi \(durationSec)s, md5 \(md5.map { String(format: "%02x", $0) }.joined())")
                self.publishInstallStatus("Mengirim metadata musik 18/11 (\(title))…")
                self.sendCommand(RPKCommands.musicPrepare(md5: md5, name: title, size: data.count, durationSec: durationSec))
                self.armInstallTimeout(seconds: 30, message: "Watch tidak menjawab prepare musik (18/11). Mungkin S1 reguler tidak mendukung simpan musik, atau sesi basi — Lepas channel, Connect + Tes, coba lagi. Screenshot baris DIAG MUSIK kirim ke Ben.")
            }
        }
    }

    /// Lagu tes bawaan app (suara ikan 3 detik, 12 KB) sebagai
    /// base64 .txt resource seperti .rpk, supaya tes tidak
    /// tergantung file picker / durasi metadata.
    func uploadBundledTestMusic() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard let url = Bundle.main.url(forResource: "SuaraIkanTest.mp3.b64", withExtension: "txt"),
                  let text = try? String(contentsOf: url, encoding: .utf8),
                  let data = Data(base64Encoded: text.filter { !$0.isWhitespace }),
                  data.count > 1000 else {
                self.publishInstallStatus("Lagu tes bawaan app rusak/tidak ketemu.")
                return
            }
            self.uploadMusic(data: data, fileName: "suara-ikan-test.mp3", durationSec: 3)
        }
    }

    /// Probe read-only dukungan musik: 18/3 config + 18/10 daftar lagu.
    func probeMusicSupport() {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else {
                self?.publishInstallStatus("Connect + auth dulu, baru cek dukungan musik."); return }
            self.musicDiagProbe = "18/3 …, 18/10 …"
            self.publishMusicDiag()
            self.log("→ Probe musik 18/3 (config/format) + 18/10 (daftar lagu)…")
            self.sendCommand(RPKCommands.musicConfig())
            self.bleQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.sendCommand(RPKCommands.musicList())
            }
        }
    }

    private func publishMusicDiag() {
        let line = "DIAG MUSIK: \(musicDiagProbe) | \(musicDiagPrepare) | \(musicDiagAck) | \(musicDiagResult) | \(musicDiagParts)"
        DispatchQueue.main.async { [weak self] in self?.musicDiagStatus = line }
    }

    /// Install watchface .bin (type 16). Jalur ini mengikuti spec
    /// protokol yang sama, tapi BELUM terverifikasi di Watch S1.
    func installWatchface(data: Data, fileName: String) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard self.phaseInternal == .authenticated else {
                self.publishInstallStatus("Connect + auth dulu di tab BLE langsung, baru install watchface.")
                return
            }
            guard self.installStage == .idle else {
                self.publishInstallStatus("Install lain sedang berjalan, tunggu selesai dulu.")
                return
            }
            self.stopMapsStreamOnQueue()
            self.enableUploadChannel()
            guard self.channels[Self.v1Upload] != nil else {
                self.publishInstallStatus("Channel upload 0055 tidak tersedia.")
                return
            }
            // ID watchface ada di offset 0x28 file .bin (header 5A A5).
            var faceId = "0"
            if data.count > 0x40, data[0] == 0x5A, data[1] == 0xA5 {
                let raw = data[0x28..<min(0x28 + 16, data.count)]
                if let end = raw.firstIndex(of: 0) {
                    faceId = String(data: raw[..<end], encoding: .utf8) ?? "0"
                }
            }
            self.installPackage = nil
            self.installFileName = fileName
            self.installFileData = data
            self.installFileType = 16
            self.installStage = .waitFacePrepare
            self.publishInstalling(true)
            self.publishInstallProgress(0)
            self.publishInstallStatus("Menyiapkan install watchface \(fileName) (belum terverifikasi di S1)…")
            self.log("→ Watchface prepare 4/4: id \(faceId), \(data.count) byte")
            self.sendCommand(RPKCommands.prepareWatchface(id: faceId, size: data.count))
            self.armInstallTimeout(seconds: 20, message: "Watch tidak menjawab prepare watchface (4/4).")
        }
    }

    func deleteWatchApp(_ app: WatchApp) {
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else { return }
            self.log("→ Hapus aplikasi \(app.name) (20/3)…")
            self.publishInstallStatus("Menghapus \(app.name)…")
            self.sendCommand(RPKCommands.deleteApp(package: app.id, sha: app.sha))
            self.bleQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                self.refreshLauncherOnQueue(reason: "sesudah hapus", launchApps: false)
            }
        }
    }

    /// Batal / lepas channel supaya Mi Fitness bisa sync lagi.
    func releaseChannel() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.pendingInstallAfterRefresh = nil
            self.pendingLaunchAfterRefresh = nil
            self.launchAwaiting = nil
            self.teardownOnQueue()
            self.setPhase(.idle)
            self.log("Channel dilepas. Mi Fitness bisa connect/sync lagi.")
        }
    }

    func disconnect() { releaseChannel() }

    // MARK: - Cari watch (bleQueue)

    private func findWatchOnQueue() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: bleQueue)
        }
        guard let central, central.state == .poweredOn else {
            log("Bluetooth belum nyala / izin belum diberikan.")
            return
        }
        guard !phaseInternal.isBusy, phaseInternal != .authenticated else {
            logThrottled("busy", "Cari diabaikan: sesi BLE sedang berjalan.")
            return
        }
        discoveredInternal.removeAll()
        publishDiscovered()
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.fe95])
        if !connected.isEmpty {
            for p in connected {
                discoveredInternal.append(DiscoveredDevice(
                    id: p.identifier,
                    name: p.name ?? "Perangkat Xiaomi",
                    detail: "Sudah terhubung di iOS (Mi Fitness)",
                    peripheral: p))
            }
            publishDiscovered()
            log("Ketemu lewat koneksi iOS: \(connected.map { $0.name ?? "tanpa nama" }.joined(separator: ", "))")
            setPhase(.idle)
            return
        }
        log("Tidak ada FE95 yang terhubung di iOS, mulai scan…")
        scanningInternal = true
        publishScanning()
        setPhase(.searching)
        central.scanForPeripherals(withServices: [Self.fe95],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.scanningInternal else { return }
            self.stopScanOnQueue()
            if self.discoveredInternal.isEmpty {
                self.log("Scan kosong. Watch yang terhubung ke Mi Fitness memang tidak advertise; pastikan watch dekat, Bluetooth nyala, lalu tap Cari lagi.")
                self.setPhase(.failed("Watch tidak ketemu"))
            }
        }
        scanTimeout = work
        bleQueue.asyncAfter(deadline: .now() + 12, execute: work)
    }

    private func stopScanOnQueue() {
        scanTimeout?.cancel()
        scanTimeout = nil
        central?.stopScan()
        if scanningInternal {
            scanningInternal = false
            publishScanning()
        }
        if phaseInternal == .searching { setPhase(.idle) }
    }

    // MARK: - Connect + auth (bleQueue)

    private func connectOnQueue(_ device: DiscoveredDevice) {
        stopScanOnQueue()
        sessionGeneration += 1
        let generation = sessionGeneration
        lastDevice = device
        peripheral = device.peripheral
        device.peripheral.delegate = self
        characteristics = [:]
        channels = [:]
        writeQueue = []
        setAuthenticatedFlag(false)
        setPhase(.connecting)
        log("Connect ke \(device.name)… Tutup Mi Fitness dulu supaya channel bebas.")
        central?.connect(device.peripheral, options: nil)
        // Watchdog keseluruhan: connect+discover+auth tidak boleh menggantung.
        connectWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGeneration == generation,
                  self.phaseInternal == .connecting || self.phaseInternal == .authenticating
            else { return }
            self.failOnQueue("Timeout connect/auth (18 detik). Channel dilepas otomatis. Tutup Mi Fitness sepenuhnya (swipe dari App Switcher), jangan unpair, lalu coba lagi.")
        }
        connectWatchdog = work
        bleQueue.asyncAfter(deadline: .now() + 18, execute: work)
    }

    private func beginAuth() {
        candidateKeys = KeychainStore.loadAuthKeys()
        guard !candidateKeys.isEmpty else {
            failOnQueue("Auth key belum ada. Import folder Mi Fitness atau isi manual dulu, lalu connect lagi.")
            return
        }
        keyIndex = 0
        startAuthAttempt()
    }

    private func startAuthAttempt() {
        var nonce = Data(count: 16)
        let status = nonce.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!)
        }
        guard status == errSecSuccess else {
            failOnQueue("Gagal membuat nonce acak.")
            return
        }
        phoneNonce = nonce
        setPhase(.authenticating)
        log("→ Auth langkah 1 (kandidat key \(keyIndex + 1)/\(candidateKeys.count))")
        sendCommand(XiaomiAuth.nonceCommand(phoneNonce: nonce))
        authTimeout?.cancel()
        let generation = sessionGeneration
        let attempt = keyIndex
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGeneration == generation,
                  self.keyIndex == attempt, self.phaseInternal == .authenticating
            else { return }
            self.failOnQueue("Watch tidak menjawab auth. Kemungkinan Mi Fitness masih memegang channel: tutup Mi Fitness sepenuhnya (swipe dari App Switcher), jangan unpair, lalu coba lagi.")
        }
        authTimeout = work
        bleQueue.asyncAfter(deadline: .now() + 10, execute: work)
    }

    private func handleCommand(_ body: Data) {
        lastWatchReplyAt = Date()
        guard let command = PBMessage(body) else {
            logThrottled("nonpb", "← Pesan bukan protobuf Command (\(body.count) byte), diabaikan.")
            return
        }
        let type = command.varints[1] ?? 0
        let subtype = command.varints[2] ?? 0
        if installStage != .idle || Date() < postUploadListenUntil {
            log("← [diag] Command masuk \(installStage == .idle ? "pasca-upload" : "saat install"): \(type)/\(subtype) (\(body.count) byte, status100=\(command.varints[100].map { signed($0) } ?? "-"), cmd{\(fieldSummary(command))})")
        }
        switch (type, subtype) {
        case (1, 26):
            guard phaseInternal == .authenticating else {
                logThrottled("authlate", "← Balasan auth di luar sesi auth, diabaikan.")
                return
            }
            guard let verify = command.message(3)?.message(31),
                  let watchNonce = verify.blobs[1],
                  let watchHmac = verify.blobs[2] else {
                failOnQueue("Balasan auth watch tidak lengkap. Mungkin Mi Fitness masih memegang channel; tutup Mi Fitness lalu coba lagi.")
                return
            }
            guard keyIndex < candidateKeys.count,
                  let authKey = KeychainStore.hexData(candidateKeys[keyIndex]) else {
                failOnQueue("Auth key tersimpan formatnya rusak. Import ulang folder Mi Fitness.")
                return
            }
            guard let result = XiaomiAuth.confirmCommand(
                authKey: authKey, phoneNonce: phoneNonce,
                watchNonce: watchNonce, watchHmac: watchHmac,
                deviceName: "S1 Nav",
                deviceType: sessionDeviceType) else {
                if keyIndex + 1 < candidateKeys.count {
                    keyIndex += 1
                    log("HMAC tidak cocok, coba kandidat key berikutnya…")
                    startAuthAttempt()
                } else {
                    failOnQueue("Auth key tidak cocok dengan watch ini. Sync watch di Mi Fitness, lalu import ulang folder Mi Fitness (key bisa berubah kalau pernah unpair/reset).")
                }
                return
            }
            for uuid in Array(channels.keys) { channels[uuid]?.keys = result.keys }
            log("→ Auth langkah 3 (confirm, identitas \(sessionDeviceType.logLabel))")
            sendCommand(result.command)
        case (1, 27):
            guard phaseInternal == .authenticating else {
                logThrottled("authlate", "← Konfirmasi auth di luar sesi auth, diabaikan.")
                return
            }
            authTimeout?.cancel()
            connectWatchdog?.cancel()
            for uuid in Array(channels.keys) { channels[uuid]?.authenticated() }
            setAuthenticatedFlag(true)
            authenticatedAt = Date()
            setPhase(.authenticated)
            if keyIndex < candidateKeys.count {
                KeychainStore.promoteAuthKey(candidateKeys[keyIndex])
            }
            bleQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                self.sendCommand(RPKCommands.systemCommand(subtype: 1))
            }
            log("✅ Auth BLE berhasil (identitas sesi: \(sessionDeviceType.logLabel)). S1 Nav memegang channel; Mi Fitness tidak bisa sync sampai channel dilepas.")
            self.enableUploadChannel()
            let pending = pendingAfterAuth
            pendingAfterAuth = []
            for command in pending { sendCommand(command) }
            if !pending.isEmpty {
                log("→ Notifikasi tes terkirim. Cek watch: harus muncul + getar.")
            }
            if let nav = pendingNavNotification {
                pendingNavNotification = nil
                autoConnectForNav = false
                notificationCounter &+= 1
                sendCommand(XiaomiAuth.notificationCommand(
                    id: notificationCounter, appName: "S1 Nav",
                    title: nav.title, body: nav.body))
                log("→ Notifikasi navigasi antrean terkirim setelah auth: \(nav.title)")
            }
            if let resume = pendingInstallAfterRefresh {
                pendingInstallAfterRefresh = nil
                log("[diag] Sesi segar, lanjut install \(resume.name) otomatis.")
                publishInstallStatus("Sesi diperbarui, lanjut install \(resume.name)…")
                bleQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.beginInstall(resume, allowRefresh: false)
                }
            }
            if let launchApp = pendingLaunchAfterRefresh {
                pendingLaunchAfterRefresh = nil
                log("[diag] Sesi segar, lanjut Buka \(launchApp.name) otomatis.")
                bleQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, self.phaseInternal == .authenticated else { return }
                    self.launchOnQueue(launchApp, retried: true)
                }
            }
        case (20, 0):
            handleAppList(command, raw: body)
        case (20, 1):
            handleInstallPrepareReply(command, raw: body)
        case (20, 2):
            handleInstallResult(command, raw: body)
        case (2, 29):
            handleDisplayItems(command, raw: body)
        case (2, 31):
            // Balasan get app layout: system field 18 blob 2B,
            // inner varint1 = layout sekarang (0 kotak / 1 list).
            let system = command.message(4)
            var current: UInt64?
            if let system {
                for field in system.blobs.keys.sorted() {
                    if let inner = system.message(field), let v = inner.varints[1] { current = v }
                }
            }
            log("← [diag] 2/31 app layout raw \(body.count)B status100=\(command.varints[100].map { signed($0) } ?? "-") system{\(fieldSummary(system))} layout sekarang=\(current.map { "\($0) (\($0 == 0 ? "kotak" : "list"))" } ?? "?")")
            if let target = pendingAppLayout {
                pendingAppLayout = nil
                if let system {
                    for field in system.blobs.keys.sorted() where system.message(field) != nil {
                        log("→ [diag] 2/41 set app layout \(target) (\(target == 0 ? "kotak" : "list")) via system field \(field)")
                        sendCommand(RPKCommands.setAppLayout(systemField: field, layout: target))
                    }
                }
            }
        case (2, 41):
            log("← [diag] 2/41 set app layout balasan raw \(body.count)B status100=\(command.varints[100].map { signed($0) } ?? "-") system{\(fieldSummary(command.message(4)))}")
            if installStage == .waitPrepare, prepareAttempts == 0 {
                installTimeout?.cancel()
                log("→ [stage 0/4] Layout 0 ter-set, lanjut prepare 20/1 (urutan stock).")
                bleQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard let self, self.installStage == .waitPrepare, self.prepareAttempts == 0 else { return }
                    self.sendPrepareWhenChannelFree(attempt: 1)
                }
            } else {
                publishInstallStatus("App layout di-set (2/41). Cek menu watch — ikon muncul?")
            }
        case (2, 30):
            log("← [diag] SET display items 2/30 balasan raw \(body.count)B status100=\(command.varints[100].map { signed($0) } ?? "-") cmd{\(fieldSummary(command))}")
            publishInstallStatus("Menu watch ditulis ulang (2/30). Cek menu di bawah Settings — ikon Kalkulator/Maps muncul?")
            bleQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                self.log("→ Verifikasi menu: 2/29 lagi")
                self.sendCommand(RPKCommands.displayItems())
            }
        case (20, 4):
            let elapsed = launchAwaiting.map { String(format: "%.1f", Date().timeIntervalSince($0.sentAt)) } ?? "-"
            let name = launchAwaiting?.app.name ?? "?"
            launchAwaiting = nil
            log("← [diag] Balasan launch 20/4 \(name) sesudah \(elapsed) detik: raw \(body.count)B status100=\(command.varints[100].map { signed($0) } ?? "-") cmd{\(fieldSummary(command))} rpk{\(fieldSummary(command.message(22)))}")
            publishInstallStatus("Watch menjawab launch \(name) (20/4 status100=\(command.varints[100].map { signed($0) } ?? "-")). Cek layar watch.")
        case (20, 6):
            // Watch tanya status phone-app (app buka interconnect):
            // jawab CONNECTED 20/7 + kirim frame live langsung.
            let rpkMsg = command.message(22)
            var pkg = rpkMsg?.message(5)?.blobs[1].flatMap { String(data: $0, encoding: .utf8) } ?? "?"
            if pkg == "?", let rpkMsg {
                for f in rpkMsg.blobs.keys.sorted() {
                    if let inner = rpkMsg.message(f),
                       let cand = inner.blobs[1].flatMap({ String(data: $0, encoding: .utf8) }),
                       cand.contains(".") { pkg = cand; break }
                }
            }
            log("← [diag] 20/6 watch tanya status phone-app \(pkg) raw \(body.count)B rpk{\(fieldSummary(rpkMsg))} — jawab CONNECTED 20/7.")
            // Fallback: Maps satu-satunya app interconnect kita; kalau
            // pkg tidak terbaca/tidak cocok, tetap jawab untuk Maps
            // supaya getApkStatus di watch tidak ERROR.
            if let app = watchAppsInternal.first(where: { $0.id == pkg })
                ?? watchAppsInternal.first(where: { $0.id == "com.fahrez.s1nav.maps" }) {
                sendCommand(RPKCommands.syncPhoneAppStatus(package: app.id, sha: app.sha))
                if let data = mapsStreamFrame?() {
                    sendCommand(RPKCommands.phoneMessage(package: app.id, sha: app.sha, content: data))
                    log("→ Frame live langsung sesudah 20/6 (20/8, \(data.count)B).")
                }
            }
        case (20, 9):
            let msg = command.message(22)?.message(9)
            let content = msg?.blobs[2].flatMap { String(data: $0, encoding: .utf8) } ?? ""
            log("← [diag] 20/9 pesan dari app watch: \(content.prefix(80))")
            if let app = watchAppsInternal.first(where: { $0.id == "com.fahrez.s1nav.maps" }),
               let data = mapsStreamFrame?() {
                sendCommand(RPKCommands.phoneMessage(package: app.id, sha: app.sha, content: data))
                log("→ Balas frame live ke Maps (20/8, \(data.count)B).")
            }
        case (20, 5), (20, 7), (20, 8):
            log("← [diag] Balasan \(type)/\(subtype) raw \(body.count)B status100=\(command.varints[100].map { signed($0) } ?? "-") rpk{\(fieldSummary(command.message(22)))}")
        case (2, 1), (2, 79):
            // Baterai: system(4).power.battery{level,state} (Gadgetbridge).
            // Field persis belum terpetakan di S1: pindai pesan bersarang
            // cari varint 0...100 sebagai level.
            var level: UInt64?
            func scan(_ m: PBMessage?, depth: Int) {
                guard let m, depth < 4 else { return }
                for (f, v) in m.varints.sorted(by: { $0.key < $1.key }) where v <= 100 && f <= 3 {
                    if level == nil { level = v }
                }
                for f in m.blobs.keys.sorted() { scan(m.message(f), depth: depth + 1) }
            }
            scan(command.message(4), depth: 0)
            log("← [diag] Baterai 2/\(subtype) raw \(body.count)B level=\(level.map(String.init) ?? "?") system{\(fieldSummary(command.message(4)))}")
            DispatchQueue.main.async { [weak self] in
                self?.batteryStatus = level.map { "Baterai watch: \($0)%" } ?? "Baterai tidak terbaca, screenshot log."
            }
        case (2, 2), (4, 1):
            log("← [diag] Refresh balasan \(type)/\(subtype) raw \(body.count)B status100=\(command.varints[100].map { signed($0) } ?? "-") cmd{\(fieldSummary(command))}")
        case (4, 0):
            handleWatchfaceList(command, raw: body)
        case (20, 3):
            log("← Balasan hapus aplikasi diterima.")
            publishInstallStatus("Aplikasi terhapus (cek daftar).")
        case (22, 0):
            handleUploadAck(command, raw: body)
        case (4, 4):
            handleWatchfacePrepareReply(command)
        case (4, 5):
            handleWatchfaceResult(command, raw: body)
        case (18, 11):
            handleMusicPrepareReply(command, raw: body)
        case (18, 12):
            handleMusicResult(command, raw: body)
        case (18, 3), (18, 10):
            handleMusicProbe(command, raw: body, subtype: subtype)
        default:
            logThrottled("cmd", "← Command \(type)/\(subtype) (\(body.count) byte)")
        }
    }

    // MARK: - Kirim / terima V1 (bleQueue)

    private func sendCommand(_ protobuf: Data) {
        step(Self.v1Write) { $0.send(protobuf) }
    }

    private func step(_ uuid: CBUUID, _ action: (inout XiaomiV1Channel) -> XiaomiV1Channel.Output) {
        guard var channel = channels[uuid], let characteristic = characteristics[uuid] else {
            logThrottled("nochan", "Channel \(uuid.uuidString) belum siap.")
            return
        }
        if let peripheral {
            channel.maxWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
        }
        let out = action(&channel)
        channels[uuid] = channel
        // Antrean write dibatasi keras supaya tidak ada loop yang menumpuk.
        for value in out.writes {
            if writeQueue.count >= 128 {
                logThrottled("writefull", "Antrean write penuh, paket dibuang demi keamanan UI.")
                break
            }
            writeQueue.append((value, characteristic))
        }
        pumpWrites()
        armSliceTimer(uuid)
        for event in out.events {
            handleEvent(event, from: uuid)
        }
    }

    private func handleEvent(_ event: XiaomiV1Channel.Event, from uuid: CBUUID) {
        switch event {
        case .message(let body):
            if uuid == Self.v1Read || uuid == Self.v1Write {
                handleCommand(body)
            } else {
                logThrottled("activity", "← \(uuid.uuidString) \(body.count) byte (diabaikan)")
            }
        case .acknowledged(let accepted):
            lastWatchReplyAt = Date()
            if uuid == Self.v1Upload, installStage == .uploading {
                if accepted {
                    uploadIndex += 1
                    if installFileType == 52 {
                        musicDiagParts = "seg=\(expectedSliceLength.map(String.init) ?? "-") parts \(uploadIndex)/\(uploadParts.count)"
                        publishMusicDiag()
                    }
                    publishInstallProgress(Double(uploadIndex) / Double(max(uploadParts.count, 1)))
                    sendNextUploadPart()
                } else {
                    abortInstall("Watch menolak potongan upload \(uploadIndex + 1)/\(uploadParts.count) di 0055. Install dibatalkan, sesi BLE tetap jalan. Screenshot log kirim ke Ben.")
                }
                return
            }
            if accepted {
                if launchAwaiting != nil {
                    log("← [diag] \(uuid.uuidString) ack launch diterima watch")
                } else {
                    logThrottled("ack", "← \(uuid.uuidString) ack diterima")
                }
            } else {
                log("← \(uuid.uuidString) pesan ditolak watch")
            }
        case .undecryptable(let count):
            logThrottled("undec", "← \(uuid.uuidString) \(count) byte tidak bisa didekripsi (sisa sesi Mi Fitness sebelumnya, diabaikan)")
        case .unexpected(let what):
            logThrottled("unexpected-\(uuid.uuidString)", "← \(uuid.uuidString) \(what)")
        }
    }

    private func armSliceTimer(_ uuid: CBUUID) {
        sliceTimers[uuid]?.cancel()
        sliceTimers[uuid] = nil
        guard channels[uuid]?.isReceiving == true else { return }
        let generation = sessionGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sessionGeneration == generation else { return }
            self.step(uuid) { $0.requestMissing() }
        }
        sliceTimers[uuid] = work
        bleQueue.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func pumpWrites() {
        guard let peripheral else { return }
        while !writeQueue.isEmpty, peripheral.canSendWriteWithoutResponse {
            let next = writeQueue.removeFirst()
            peripheral.writeValue(next.0, for: next.1, type: .withoutResponse)
        }
    }

    /// True kalau paket boleh diproses; banjir paket dibuang, dan banjir
    /// yang tidak berhenti membuat sesi gagal + channel dilepas.
    private func admitPacket() -> Bool {
        let now = Date()
        if now.timeIntervalSince(packetWindowStart) >= 1 {
            packetWindowStart = now
            packetsInWindow = 0
            droppedInWindow = 0
        }
        packetsInWindow += 1
        if packetsInWindow <= 250 { return true }
        droppedInWindow += 1
        if droppedInWindow == 1 {
            logThrottled("flood", "Banjir paket BLE terdeteksi, paket berlebih dibuang supaya layar tetap responsif.")
        }
        if droppedInWindow >= 1000 {
            failOnQueue("Banjir paket BLE tidak berhenti, channel dilepas otomatis demi keamanan. Tutup Mi Fitness lalu coba lagi.")
        }
        return false
    }

    // MARK: - Install .rpk (bleQueue)

    private func enableUploadChannel() {
        guard let peripheral, let upload = uploadCharacteristic else {
            log("Karakteristik upload 0055 tidak ada; install aplikasi tidak tersedia di watch ini.")
            return
        }
        if channels[Self.v1Upload] == nil {
            var channel = XiaomiV1Channel(
                maxWrite: peripheral.maximumWriteValueLength(for: .withoutResponse))
            channel.keys = channels[Self.v1Write]?.keys
            // Mass 0055 stock: counter tetap 0, tanpa prefix counter.
            channel.fixedCounterZero = true
            channel.authenticated()
            channels[Self.v1Upload] = channel
            characteristics[Self.v1Upload] = upload
        } else {
            channels[Self.v1Upload]?.fixedCounterZero = true
        }
        if !upload.isNotifying {
            peripheral.setNotifyValue(true, for: upload)
        }
    }

    private func beginInstall(_ package: RPKPackage, allowRefresh: Bool = true) {
        guard phaseInternal == .authenticated else {
            publishInstallStatus("Connect + auth dulu di tab BLE langsung, baru install \(package.name).")
            return
        }
        guard installStage == .idle else {
            publishInstallStatus("Install lain sedang berjalan, tunggu selesai dulu.")
            return
        }
        stopMapsStreamOnQueue()
        installRefreshAllowed = allowRefresh
        if allowRefresh, Date().timeIntervalSince(lastWatchReplyAt) > 45 {
            refreshSessionThenInstall(package, reason: "balasan watch terakhir \(Int(Date().timeIntervalSince(lastWatchReplyAt))) detik lalu")
            return
        }
        enableUploadChannel()
        guard channels[Self.v1Upload] != nil else {
            publishInstallStatus("Channel upload 0055 tidak tersedia, install tidak bisa jalan.")
            return
        }
        installPackage = package
        installFileName = package.name
        installFileData = package.data
        installFileType = 64
        prepareAttempts = 0
        uploadVariant = 0
        expectedSliceLength = nil
        installStage = .waitPrepare
        publishInstalling(true)
        publishInstallProgress(0)
        publishInstallStatus("Menyiapkan install \(package.name) v\(package.versionCode) (\(package.data.count) byte)…")
        log("Install \(package.name) v\(package.versionCode): identitas companion sesi = \(sessionDeviceType.logLabel). Tes ikon 0.2.53 = install Maps v22 saat identitas Android NYALA.")
        log("Install dimulai: notifikasi belokan ditahan sampai install selesai/gagal.")
        // Buang antrean perintah non-install (mis. notifikasi belokan
        // yang belum terkirim) supaya prepare jadi satu-satunya pesan.
        let dropped = dropQueuedCommands()
        if dropped > 0 { log("[diag] \(dropped) perintah antrean dibuang sebelum prepare (anti-spam).") }
        // Baca daftar aplikasi dulu (20/0, read-only, terbukti dijawab
        // watch): membangunkan layanan type 20 sebelum prepare.
        // Balasan 20/0 memicu prepare; kalau tidak dijawab 6 detik,
        // prepare tetap dikirim (timeout di bawah).
        log("→ [stage 0/4] Baca daftar aplikasi 20/0 sebelum prepare…")
        listAppsReplied = false
        sendCommand(RPKCommands.listApps())
        armInstallTimeout(seconds: 6, message: "__list_before_prepare__")
    }

    /// Reconnect + auth ulang sekali, lalu install dilanjutkan
    /// otomatis (lihat pendingInstallAfterRefresh di auth sukses).
    /// Identitas companion sesi dipertahankan; tidak unpair/reset.
    private func refreshSessionThenInstall(_ package: RPKPackage, reason: String) {
        guard let device = lastDevice else {
            abortInstall("Sesi basi (\(reason)) dan perangkat tidak dikenal untuk reconnect. Lepas channel, Connect + Tes, lalu Install lagi.")
            return
        }
        log("[diag] Sesi dianggap basi (\(reason)). Reconnect + auth ulang otomatis, install \(package.name) dilanjutkan sesudahnya.")
        pendingInstallAfterRefresh = package
        pendingAfterAuth = []
        installStage = .idle
        installPackage = nil
        teardownOnQueue()
        publishInstalling(true)
        publishInstallStatus("Sesi basi, reconnect + auth ulang otomatis…")
        bleQueue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.pendingInstallAfterRefresh != nil else { return }
            self.connectOnQueue(device)
        }
    }

    /// Kirim prepare 20/1 setelah channel 0052 kosong (sole in-flight).
    private func sendPrepareWhenChannelFree(attempt: Int) {
        guard installStage == .waitPrepare, let package = installPackage else { return }
        if channels[Self.v1Write]?.isBusy == true {
            bleQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.sendPrepareWhenChannelFree(attempt: attempt)
            }
            return
        }
        prepareAttempts = attempt
        log("→ [stage 1/4] Install prepare 20/1 (percobaan \(attempt)/2): \(package.package) v\(package.versionCode), \(package.data.count) byte")
        sendCommand(RPKCommands.prepareInstall(package))
        armInstallTimeout(seconds: 20, message: "__prepare_timeout__")
    }

    private func dropQueuedCommands() -> Int {
        guard var channel = channels[Self.v1Write] else { return 0 }
        let dropped = channel.dropQueued()
        channels[Self.v1Write] = channel
        return dropped
    }

    private func handleAppList(_ command: PBMessage, raw: Data) {
        listAppsReplied = true
        let rpk = command.message(22)
        log("← [diag] Daftar aplikasi 20/0 raw \(raw.count)B, status100=\(command.varints[100].map { signed($0) } ?? "-"), cmd{\(fieldSummary(command))}, rpk{\(fieldSummary(rpk))}, list{\(fieldSummary(rpk?.message(1)))}")
        // Bentuk utama: rpk(22).rpkList(1).rpkInfo(1)[]. Cadangan toleran:
        // rpk(22).rpkInfo(1)[] langsung, kalau firmware S1 beda nesting.
        var infos = rpk?.message(1)?.blobsList[1] ?? []
        if infos.isEmpty { infos = rpk?.blobsList[1] ?? [] }
        var apps: [WatchApp] = []
        for raw in infos {
            guard let info = PBMessage(raw),
                  let package = info.blobs[1].flatMap({ String(data: $0, encoding: .utf8) })
            else { continue }
            apps.append(WatchApp(
                id: package,
                name: info.blobs[5].flatMap { String(data: $0, encoding: .utf8) } ?? package,
                versionCode: Int(info.varints[3] ?? 0),
                canRemove: (info.varints[4] ?? 0) != 0,
                sha: info.blobs[2] ?? Data()))
        }
        log("← Daftar aplikasi watch: \(apps.count) aplikasi pihak ketiga\(apps.isEmpty ? " (normal — Maps belum terinstall)" : ": " + apps.map { "\($0.name) v\($0.versionCode)" }.joined(separator: ", ")).")
        if let pending = pendingResultPackage {
            let found = apps.contains { $0.id == pending }
            log("[diag] Cek install senyap \(pending): \(found ? "ADA di daftar — install berhasil tanpa 20/2" : "tidak ada di daftar — install gagal senyap di watch").")
            if found {
                publishInstallStatus("✅ Aplikasi terinstall di watch (terdeteksi dari daftar, hasil 20/2 tidak dikirim watch). Buka dari menu aplikasi watch.")
                publishInstallProgress(1)
            }
            pendingResultPackage = nil
        }
        publishInstallStatus(apps.isEmpty
            ? "0 aplikasi pihak ketiga terinstall di watch. Normal — Maps belum terinstall, lanjut Install Maps."
            : "Daftar aplikasi terbaca: \(apps.count) aplikasi pihak ketiga.")
        watchAppsInternal = apps
        DispatchQueue.main.async { [weak self] in self?.watchApps = apps }
        if installStage == .waitPrepare, prepareAttempts == 0 {
            // Urutan stock Pad persis: 20/0 -> 2/31 -> 2/41 layout 0
            // -> baru prepare 20/1. Handler 2/41 memicu prepare.
            installTimeout?.cancel()
            pendingAppLayout = 0
            log("→ [stage 0/4] Stock sequence: 2/31 get layout, lalu 2/41 set layout 0 sebelum prepare…")
            sendCommand(RPKCommands.getAppLayout())
            armInstallTimeout(seconds: 6, message: "__layout_before_prepare__")
        }
    }

    /// 2/29: system(4).displayItems(10).displayItem(1)[]
    /// {code=1,name=2,disabled=3,isSettings=4,unknown5=5,inMore=6}.
    /// Kalau refresh menunggu, tulis ulang 2/30: semua entri lama
    /// dipertahankan persis (urutan Gadgetbridge: aktif dulu, lalu
    /// disabled), app pihak ketiga yang belum ada di menu
    /// ditambahkan aktif sesudah Settings. Batal kalau daftar
    /// kosong / Settings tidak ketemu — jangan tebak-tulis.
    private func handleDisplayItems(_ command: PBMessage, raw: Data) {
        let list = command.message(4)?.message(10)
        let entries = list?.blobsList[1] ?? []
        var items: [RPKCommands.DisplayItem] = []
        for rawEntry in entries {
            guard let entry = PBMessage(rawEntry),
                  let code = entry.blobs[1].flatMap({ String(data: $0, encoding: .utf8) }),
                  !code.isEmpty else { continue }
            items.append(RPKCommands.DisplayItem(
                code: code,
                name: entry.blobs[2].flatMap { String(data: $0, encoding: .utf8) } ?? code,
                disabled: (entry.varints[3] ?? 0) != 0,
                isSettings: (entry.varints[4] ?? 0) != 0,
                unknown5: entry.varints[5] ?? 1,
                inMoreSection: (entry.varints[6] ?? 0) != 0))
        }
        displayItemsInternal = items
        log("← [diag] Display items 2/29 raw \(raw.count)B status100=\(command.varints[100].map { signed($0) } ?? "-"): \(items.count) entri [\(items.map { "\($0.code)\($0.disabled ? "(off)" : "")\($0.isSettings ? "(settings)" : "")\($0.inMoreSection ? "(more)" : "")" }.joined(separator: ", "))]")
        guard displaySetPending else { return }
        displaySetPending = false
        let codes = Set(items.map(\.code))
        let missing = watchAppsInternal.filter { !codes.contains($0.id) }
        guard !items.isEmpty, items.contains(where: \.isSettings) else {
            log("[diag] SET display items DIBATALKAN: daftar kosong / Settings tidak ada. Screenshot log ini.")
            return
        }
        guard !missing.isEmpty else {
            log("[diag] Semua app pihak ketiga sudah ada di display items — tidak perlu SET 2/30.")
            return
        }
        var enabled = items.filter { !$0.disabled }
        let disabled = items.filter(\.disabled)
        let additions = missing.map {
            RPKCommands.DisplayItem(code: $0.id, name: $0.name, disabled: false,
                                    isSettings: false, unknown5: 1, inMoreSection: false)
        }
        if let settingsIndex = enabled.firstIndex(where: \.isSettings) {
            enabled.insert(contentsOf: additions, at: settingsIndex + 1)
        } else {
            enabled.append(contentsOf: additions)
        }
        let newItems = enabled + disabled
        log("→ SET display items 2/30: \(items.count) → \(newItems.count) entri, tambah [\(missing.map(\.id).joined(separator: ", "))]")
        publishInstallStatus("Menulis ikon \(missing.map(\.name).joined(separator: ", ")) ke menu watch (2/30)…")
        sendCommand(RPKCommands.setDisplayItems(newItems))
    }

    private func handleWatchfaceList(_ command: PBMessage, raw: Data) {
        let face = command.message(6)
        log("← [diag] Daftar watchface 4/0 raw \(raw.count)B status100=\(command.varints[100].map { signed($0) } ?? "-") face{\(fieldSummary(face))} list{\(fieldSummary(face?.message(1)))}")
        // watchface(6).watchfaceList(1).watchface(1)[] {id=1,name=2,active=3}
        let entries = face?.message(1)?.blobsList[1] ?? face?.blobsList[1] ?? []
        var faces: [(id: String, name: String, active: Bool)] = []
        for rawEntry in entries {
            guard let entry = PBMessage(rawEntry),
                  let id = entry.blobs[1].flatMap({ String(data: $0, encoding: .utf8) })
            else { continue }
            let name = entry.blobs[2].flatMap({ String(data: $0, encoding: .utf8) }) ?? id
            let active = (entry.varints[3] ?? 0) != 0
            if active { activeWatchfaceId = id }
            faces.append((id: id, name: name, active: active))
        }
        DispatchQueue.main.async { [weak self] in self?.watchfaces = faces }
        if pendingRescueSwitch {
            pendingRescueSwitch = false
            if let target = faces.first(where: { !$0.active }) {
                log("→ Rescue: ganti watchface ke \(target.name) (4/1)…")
                sendCommand(RPKCommands.setWatchface(id: target.id))
                DispatchQueue.main.async { [weak self] in self?.rescueStatus = "Watchface diganti ke \(target.name). Lihat layar watch." }
            } else {
                DispatchQueue.main.async { [weak self] in self?.rescueStatus = "Tidak ada watchface lain di watch. Install watchface .bin yang aman." }
            }
        }
        log("[diag] Watchface aktif terbaca: \(activeWatchfaceId ?? "tidak ada") (\(entries.count) entri).")
    }

    /// Ringkasan field protobuf untuk log diagnostik (tanpa isi blob:
    /// tidak ada key/MAC/serial/md5 yang ikut tercetak).
    private func fieldSummary(_ message: PBMessage?) -> String {
        guard let message else { return "tidak ada" }
        let vars = message.varints.keys.sorted().map { "\($0)=\(signed(message.varints[$0] ?? 0))" }
        let blobs = message.blobs.keys.sorted().map { "\($0):\(message.blobs[$0]?.count ?? 0)B" }
        return "varint[\(vars.joined(separator: ","))] blob[\(blobs.joined(separator: ","))]"
    }

    /// Varint protobuf bisa membawa int32/int64 negatif (mis. -1 =
    /// 18446744073709551615). Tampilkan sebagai signed supaya terbaca.
    private func signed(_ value: UInt64) -> String {
        value > UInt64(Int64.max) ? String(Int64(bitPattern: value)) : String(value)
    }

    private func handleInstallPrepareReply(_ command: PBMessage, raw: Data) {
        guard installStage == .waitPrepare, let package = installPackage else {
            logThrottled("rpkprep", "← Balasan prepare install di luar sesi install, diabaikan.")
            return
        }
        let start = command.message(22)?.message(3)
        log("← [diag] Prepare 20/1 raw \(raw.count)B, status100=\(command.varints[100].map { signed($0) } ?? "-"), rpk{\(fieldSummary(command.message(22)))}, start{\(fieldSummary(start))}")
        guard let start else {
            abortInstall("Balasan prepare install (20/1) tidak berisi rpkInstallStart. Screenshot log [diag] ini kirim ke Ben.")
            return
        }
        // Proto2: field optional yang tidak dikirim = nilai default 0.
        // Di 0.2.7 field absen dibaca UInt64.max sehingga sukses (0)
        // terlihat seperti penolakan errno -1.
        let status = start.varints[1] ?? 0
        log("← Prepare install: status \(signed(status))\(start.varints[1] == nil ? " (field absen = 0)" : ""), expected_slice_length \(start.varints[2].map { signed($0) } ?? "-").")
        guard status == 0 else {
            abortInstall("Watch menolak prepare install (status \(signed(status))). Mungkin versi sama/lebih rendah atau aplikasi sudah ada.")
            return
        }
        expectedSliceLength = start.varints[2].map { Int($0) }
        sendUploadPrepareVariant(package)
    }

    /// Varian 22/0 dicoba berurutan kalau watch membalas status100!=0
    /// tanpa ack (terbukti di S1 reguler 18.15 WIB: status100=1).
    /// 0: md5 raw, size=file (spec Gadgetbridge)
    /// 1: md5 raw, size=mass buffer total (file+26)
    /// 2: md5 hex string, size=file
    /// 3: md5 hex string, size=mass buffer total
    /// 4: md5 raw, size=file, +field4 support_compress_mode=0 eksplisit
    private func sendUploadPrepareVariant(_ package: RPKPackage) {
        installStage = .waitUploadAck
        publishInstallStatus("Prepare OK, minta izin upload file (varian \(uploadVariant + 1)/5)…")
        enableUploadChannel()
        let notifying = uploadCharacteristic?.isNotifying ?? false
        let bufferSize = package.data.count + 26
        let hex = package.md5.map { String(format: "%02x", $0) }.joined()
        log("→ [stage 2/4] Data-upload prepare 22/0 varian \(uploadVariant + 1)/5 type 64, 0055 notify=\(notifying), expected_slice=\(expectedSliceLength.map(String.init) ?? "-")…")
        switch uploadVariant {
        case 0: sendCommand(RPKCommands.prepareUpload(fileType: 64, md5: package.md5, size: package.data.count))
        case 1: sendCommand(RPKCommands.prepareUpload(fileType: 64, md5: package.md5, size: bufferSize))
        case 2: sendCommand(RPKCommands.prepareUpload(fileType: 64, md5: Data(hex.utf8), size: package.data.count))
        case 3: sendCommand(RPKCommands.prepareUpload(fileType: 64, md5: Data(hex.utf8), size: bufferSize))
        default: sendCommand(RPKCommands.prepareUpload(fileType: 64, md5: package.md5, size: package.data.count, compressMode: 0))
        }
        armInstallTimeout(seconds: 20, message: "Watch tidak menjawab prepare upload (22/0).")
    }

    private func handleUploadAck(_ command: PBMessage, raw: Data) {
        guard installStage == .waitUploadAck,
              let fileData = installPackage?.data ?? installFileData else {
            logThrottled("uplack", "← Balasan upload di luar sesi install, diabaikan.")
            return
        }
        let ack = command.message(24)?.message(2)
        log("← [diag] Upload ack 22/0 raw \(raw.count)B, status100=\(command.varints[100].map { signed($0) } ?? "-"), dataUpload{\(fieldSummary(command.message(24)))}, ack{\(fieldSummary(ack))}")
        if installFileType == 52 {
            musicDiagAck = "22/0 status100=\(command.varints[100].map { signed($0) } ?? "-") errno=\(ack?.varints[2].map { signed($0) } ?? (ack == nil ? "tanpa-ack" : "0(absen)")) chunk=\(ack?.varints[5].map(String.init) ?? "-") resume=\(ack?.varints[4].map(String.init) ?? "-")"
            publishMusicDiag()
        }
        guard let ack else {
            // Stock Mi Fitness (analisis APK 27 Des): Mass prepare
            // yang balas error 1 (NOT_SUPPORT) bukan fatal — sender
            // lanjut chunking dengan segmentLength dari prepare 20/1
            // (expected_slice_length) dari offset 0. Di S1 reguler
            // 22/0 selalu balas status100=1 tanpa ack untuk semua
            // varian md5/size, jadi ikuti fallback stock itu.
            if command.varints[100] == 1 {
                // Stock MassDataDispatcher.o(): expectedSlice<=0
                // -> default 4096. Musik: segment dari 18/11 field2
                // (4000, lihat handleMusicPrepareReply).
                let fallbackChunk = expectedSliceLength ?? (installFileType == 52 ? 4096 : 4000)
                log("[diag] 22/0 status100=1 (NOT_SUPPORT) — fallback stock: langsung upload chunk 0055, segmentLength=\(fallbackChunk).")
                startUpload(fileData: fileData, chunkSize: fallbackChunk,
                            exactSegment: installFileType == 52 || installFileType == 64 || installFileType == 16)
                return
            }
            if installFileType == 64, uploadVariant < 4, let package = installPackage {
                uploadVariant += 1
                prepareAttempts = 0
                installStage = .waitPrepare
                log("[diag] 22/0 varian ditolak watch (status100=\(command.varints[100].map { signed($0) } ?? "-")). Ulang prepare 20/1 lalu varian \(uploadVariant + 1)/5…")
                publishInstallStatus("Upload prepare ditolak, coba varian \(uploadVariant + 1)/5…")
                sendPrepareWhenChannelFree(attempt: 1)
            } else {
                abortInstall("Balasan upload (22/0) tidak berisi dataUploadAck setelah semua varian. Screenshot log [diag] ini kirim ke Ben.")
            }
            return
        }
        // Proto2: errno optional absen = default 0 = siap upload.
        // Bug 0.2.7: absen dibaca UInt64.max (18446744073709551615)
        // lalu dilaporkan sebagai penolakan watch, padahal watch
        // sebenarnya mengizinkan upload.
        let errno = ack.varints[2] ?? 0
        let resume = ack.varints[4] ?? 0
        let chunkSize = ack.varints[5].map { Int($0) }
        log("← Upload ack: errno \(signed(errno))\(ack.varints[2] == nil ? " (field absen = 0, siap)" : ""), resume \(resume), chunkSize \(chunkSize.map(String.init) ?? "tidak ada (pakai 2048)").")
        guard errno == 0 else {
            abortInstall("Watch menolak upload (errno \(signed(errno)): 1 sibuk, 2 sudah ada, 3 ruang penuh, 4 baterai rendah, 5 downgrade, 6 tidak didukung, 7 batas aplikasi, -1/255 error umum). Screenshot log [diag] kirim ke Ben.")
            return
        }
        guard resume == 0 else {
            abortInstall("Watch minta resume di offset \(resume); versi ini belum mendukung resume, install dibatalkan dengan aman. Coba lagi dari awal.")
            return
        }
        startUpload(fileData: fileData, chunkSize: chunkSize ?? expectedSliceLength ?? (installFileType == 52 ? 4096 : 2048),
                    exactSegment: installFileType == 52 || installFileType == 64 || installFileType == 16)
    }

    /// `exactSegment` untuk MUSIK (0.2.32, terbukti code 0) dan
    /// sejak 0.2.36 juga install .rpk (type 64): payload slice =
    /// segmentLength persis (mis. 4000), bukan segment-4 (3996)
    /// yang jadi tersangka gagal install. Watchface (type 16)
    /// Watchface (type 16) sejak 0.2.38 juga exact segment
    /// (4000), sama seperti musik/.rpk; sebelumnya 3996.
    private func startUpload(fileData: Data, chunkSize size: Int,
                             exactSegment: Bool = false) {
        guard size > 16 else {
            abortInstall("chunkSize dari watch tidak masuk akal (\(size)), install dibatalkan.")
            return
        }
        let buffer = RPKPackage.massBuffer(fileType: installFileType, data: fileData)
        // Musik + .rpk + watchface: slice = segment persis
        // (part = 4B header total/index u16LE 1-based + payload).
        let sliceSize = exactSegment ? size : size - 4
        let total = (buffer.count + sliceSize - 1) / sliceSize
        guard total <= 65535 else {
            abortInstall("File terlalu besar untuk protokol upload ini.")
            return
        }
        uploadParts = (0..<total).map { index in
            var part = Data([UInt8(total & 0xFF), UInt8((total >> 8) & 0xFF),
                             UInt8((index + 1) & 0xFF), UInt8(((index + 1) >> 8) & 0xFF)])
            let start = index * sliceSize
            part.append(buffer[start..<min(start + sliceSize, buffer.count)])
            return part
        }
        uploadIndex = 0
        installStage = .uploading
        publishInstallStatus("Mengupload \(installPackage?.name ?? installFileName ?? "file"): \(total) potongan…")
        log("→ [stage 3/4] Upload Mass buffer \(buffer.count) byte (header 22B + file + crc32) dalam \(total) potongan payload slice \(sliceSize)B\(exactSegment ? " (=segment persis, part=4B header+payload)" : " (=segment-4)") ke 0055…")
        if installFileType == 52 {
            musicDiagParts = "seg=\(sliceSize) parts 0/\(total)"
            publishMusicDiag()
        }
        armInstallTimeout(seconds: max(120, Double(total) * 2), message: "Upload timeout.")
        sendNextUploadPart()
    }

    private func sendNextUploadPart() {
        guard installStage == .uploading else { return }
        guard uploadIndex < uploadParts.count else {
            if installFileType == 52 {
                installStage = .waitMusicResult
                postUploadListenUntil = Date().addingTimeInterval(180)
                publishInstallStatus("Upload musik selesai, menunggu hasil 18/12…")
                log("→ Semua potongan musik ter-ack. Menunggu hasil 18/12…")
                armInstallTimeout(seconds: 90, message: "Watch tidak mengirim hasil musik (18/12) dalam 90 detik. Cek menu Musik di watch, screenshot log kirim ke Ben.")
            } else if installFileType == 16 {
                installStage = .waitFaceResult
                publishInstallStatus("Upload watchface selesai, menunggu hasil 4/5…")
                log("→ Semua potongan ter-ack. Menunggu hasil watchface 4/5…")
                armInstallTimeout(seconds: 60, message: "Watch tidak mengirim hasil watchface (4/5) dalam 60 detik. Cek watchface di watch.")
            } else {
                installStage = .waitResult
                pendingResultPackage = installPackage?.package
                postUploadListenUntil = Date().addingTimeInterval(180)
                publishInstallStatus("Upload selesai, watch sedang verifikasi + install…")
                log("→ Semua potongan ter-ack. Menunggu hasil install 20/2 (diag semua command masuk 180 detik)…")
                armInstallTimeout(seconds: 90, message: "__result_timeout__")
            }
            return
        }
        let part = uploadParts[uploadIndex]
        step(Self.v1Upload) { $0.send(part) }
        // Watchdog ack part: macet >15 dtk = abort cepat + diag
        // jelas (dulu nunggu timeout 120 dtk, parts 0/4).
        let idx = uploadIndex
        bleQueue.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self, self.installStage == .uploading,
                  self.uploadIndex == idx else { return }
            if self.installFileType == 52 {
                self.musicDiagParts = "seg=\(self.expectedSliceLength.map(String.init) ?? "-") parts \(idx)/\(self.uploadParts.count) MACET ack part \(idx + 1)"
                self.publishMusicDiag()
            }
            self.abortInstall("Potongan upload \(idx + 1)/\(self.uploadParts.count) tidak di-ack watch 15 detik. Stream Maps sudah dimatikan otomatis; coba upload lagi. Screenshot baris DIAG MUSIK kirim ke Ben.")
        }
    }

    private func handleInstallResult(_ command: PBMessage, raw: Data) {
        let result = command.message(22)?.message(4)
        let code = result?.varints[1] ?? result?.varints.values.first
        log("← [stage 4/4] Hasil install 20/2: code \(code.map { signed($0) } ?? "tidak terbaca") (raw \(raw.count)B, result{\(fieldSummary(result))}, status100=\(command.varints[100].map { signed($0) } ?? "-")).")
        installTimeout?.cancel()
        let name = installPackage?.name ?? "Aplikasi"
        installStage = .idle
        installPackage = nil
        uploadParts = []
        publishInstalling(false)
        publishInstallProgress(code == 0 ? 1 : nil)
        if code == 0 {
            publishInstallStatus("✅ \(name) terinstall. Cek ikon di menu watch sekarang (fotoin).")
            // Stock Pad: sesudah 20/2 code 0 TIDAK ada paket keluar.
            // Refresh/20/0 sesudah install dicabut (0.2.54 tes ikon).
        } else {
            publishInstallStatus("Install \(name) gagal di watch (code \(code.map(String.init) ?? "?"): 1 error, 2 verifikasi gagal). Kirim log ini ke Ben.")
        }
    }

    private func handleWatchfacePrepareReply(_ command: PBMessage) {
        guard installStage == .waitFacePrepare, let data = installFileData else {
            logThrottled("faceprep", "← Balasan prepare watchface di luar sesi, diabaikan.")
            return
        }
        let face = command.message(6)
        let status = face?.message(5)?.varints[1]
            ?? face?.message(5)?.varints.values.first
            ?? face?.varints[1]
        log("← Prepare watchface: status \(status.map { signed($0) } ?? "tidak terbaca") (status100=\(command.varints[100].map { signed($0) } ?? "-"), face{\(fieldSummary(face))}, prep{\(fieldSummary(face?.message(5)))}).")
        if let status, status != 0 {
            abortInstall("Watch menolak prepare watchface (status \(status)).")
            return
        }
        installStage = .waitUploadAck
        publishInstallStatus("Prepare watchface OK, minta izin upload…")
        sendCommand(RPKCommands.prepareUpload(
            fileType: 16,
            md5: Data(Insecure.MD5.hash(data: data)),
            size: data.count))
        armInstallTimeout(seconds: 20, message: "Watch tidak menjawab prepare upload watchface (22/0).")
    }

    private func handleWatchfaceResult(_ command: PBMessage, raw: Data) {
        // Kode hasil watchface (AstroBox): 0 verifikasi gagal,
        // 1 install gagal, 2 sukses, 3 sudah dipakai.
        let finish = command.message(6)?.message(7)
        let code = finish?.varints[2] ?? finish?.varints.values.first
        log("← Hasil watchface 4/5: code \(code.map(String.init) ?? "tidak terbaca") (raw \(raw.count) byte).")
        installTimeout?.cancel()
        let name = installFileName ?? "Watchface"
        installStage = .idle
        installFileData = nil
        uploadParts = []
        publishInstalling(false)
        publishInstallProgress(code == 2 || code == 3 ? 1 : nil)
        publishInstallStatus(code == 2 || code == 3
            ? "✅ Watchface \(name) terinstall. Cek layar watch."
            : "Install watchface \(name) gagal (code \(code.map(String.init) ?? "?")). Kirim log ini ke Ben.")
        if pendingRescueV4Set {
            pendingRescueV4Set = false
            log("→ Rescue v4: set TVA Tree v3 aman 700004349 (4/1) sesudah install…")
            sendCommand(RPKCommands.setWatchface(id: "700004349"))
            bleQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                self.log("→ Rescue v4: minta daftar 4/0 verifikasi…")
                self.sendCommand(RPKCommands.listWatchfaces())
                DispatchQueue.main.async { [weak self] in
                    self?.rescueStatus = "Rescue v4 selesai. Layar watch berubah? Screenshot log."
                }
            }
        }
    }

    private func handleMusicPrepareReply(_ command: PBMessage, raw: Data) {
        let reply = command.message(20)?.message(9)
        let status100 = command.varints[100].map { signed($0) } ?? "-"
        log("← [diag] Musik prepare 18/11 raw \(raw.count)B, status100=\(status100), reply{\(fieldSummary(reply))}")
        // Stock: onSuccess hanya lanjut kalau media field9 ada;
        // status a: 0=lanjut sendFile, 2=DUPLICATED (dianggap
        // sukses, tidak upload), 3=LOW_STORAGE, lain=gagal.
        // 0.2.32: field2 (4000 di S1) diperlakukan segmentLength
        // payload (bukan cuma massId): kalau 512..8192, simpan
        // sebagai expectedSliceLength untuk slice persis.
        if let f2 = reply?.varints[2], (512...8192).contains(Int(f2)) {
            expectedSliceLength = Int(f2)
        }
        musicDiagPrepare = "18/11 status100=\(status100) status=\(reply?.varints[1].map { signed($0) } ?? "tanpa-reply") seg=\(expectedSliceLength.map(String.init) ?? "-") f2=\(reply?.varints[2].map(String.init) ?? "-")"
        publishMusicDiag()
        guard installStage == .waitMusicPrepare, let data = installFileData else { return }
        guard let reply, let status = reply.varints[1] else {
            abortInstall("Watch menjawab 18/11 tanpa reply musik (status100=\(status100)) — prepare ditolak/tidak didukung. Screenshot baris DIAG MUSIK kirim ke Ben.")
            return
        }
        if status == 2 {
            installTimeout?.cancel()
            installStage = .idle; installFileData = nil; uploadParts = []
            publishInstalling(false); publishInstallProgress(1)
            publishInstallStatus("Lagu sudah ada di watch (18/11 status 2 DUPLICATED). Cek menu Musik di watch.")
            return
        }
        if status == 3 { abortInstall("Memori watch penuh untuk lagu ini (18/11 status 3 LOW_STORAGE)."); return }
        guard status == 0 else {
            abortInstall("Watch menolak prepare musik (18/11 status \(signed(status)), status100=\(status100)). Screenshot baris DIAG MUSIK kirim ke Ben."); return }
        installStage = .waitUploadAck
        publishInstallStatus("Prepare musik OK (segment \(expectedSliceLength.map(String.init) ?? "-")), minta izin upload 22/0 type 52…")
        log("→ Musik upload prepare 22/0 type 52, segment=\(expectedSliceLength.map(String.init) ?? "-") (f2=\(reply.varints[2].map(String.init) ?? "-"))")
        sendCommand(RPKCommands.prepareUpload(fileType: 52,
            md5: Data(Insecure.MD5.hash(data: data)), size: data.count))
        armInstallTimeout(seconds: 20, message: "Watch tidak menjawab prepare upload musik (22/0). Screenshot baris DIAG MUSIK kirim ke Ben.")
    }

    private func handleMusicResult(_ command: PBMessage, raw: Data) {
        // Stock mediaHandler: 18/12 field10 {1:code enum 0/1/2,
        // 2:id bytes}; code 0 = sukses, selain itu gagal.
        let result = command.message(20)?.message(10)
        let code = result?.varints[1]
        log("← Hasil musik 18/12: code \(code.map { signed($0) } ?? "tidak terbaca") (raw \(raw.count)B, status100=\(command.varints[100].map { signed($0) } ?? "-"), result{\(fieldSummary(result))})")
        musicDiagResult = "18/12 code=\(code.map { signed($0) } ?? "tanpa-code") status100=\(command.varints[100].map { signed($0) } ?? "-")"
        publishMusicDiag()
        guard installStage == .waitMusicResult else { return }
        installTimeout?.cancel()
        let name = installFileName ?? "Lagu"
        installStage = .idle; installFileData = nil; uploadParts = []
        publishInstalling(false)
        publishInstallProgress(code == 0 ? 1 : nil)
        publishInstallStatus(code == 0
            ? "✅ Musik \(name) terupload ke watch. Cek menu Musik di watch."
            : "Upload musik \(name) gagal di watch (18/12 code \(code.map(String.init) ?? "?")). Screenshot baris DIAG MUSIK kirim ke Ben.")
        if code == 0 {
            // Verifikasi seperti stock daftar lagu: 18/10 sesudahnya.
            bleQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                self.sendCommand(RPKCommands.musicList())
            }
        }
    }

    private func handleMusicProbe(_ command: PBMessage, raw: Data, subtype: UInt64) {
        let media = command.message(20)
        let status100 = command.varints[100].map { signed($0) } ?? "-"
        log("← [diag] Probe musik 18/\(subtype) raw \(raw.count)B, status100=\(status100), media{\(fieldSummary(media))}, f3{\(fieldSummary(media?.message(3)))}, f7{\(fieldSummary(media?.message(7)))})")
        if subtype == 3 {
            // Stock loadConfig: config field3 {1:supportFormat mask,
            // 2,3,4:info lain}; mask bit1 mp3,2 aac,4 wav,8 wma.
            // onError stock menganggap mask 15 (semua) — di sini
            // status100 dicatat apa adanya untuk diag.
            let cfg = media?.message(3)
            let mask = cfg?.varints[1]
            var formats: [String] = []
            if let mask {
                if mask & 1 != 0 { formats.append("MP3") }
                if mask & 2 != 0 { formats.append("AAC") }
                if mask & 4 != 0 { formats.append("WAV") }
                if mask & 8 != 0 { formats.append("WMA") }
            }
            musicDiagProbe = "18/3 status100=\(status100) mask=\(mask.map(String.init) ?? "-")\(formats.isEmpty ? "" : " (\(formats.joined(separator: ",")))") f2=\(cfg?.varints[2].map(String.init) ?? "-") f3=\(cfg?.varints[3].map(String.init) ?? "-"), " + (musicDiagProbe.components(separatedBy: ", 18/10").last.map { "18/10\($0)" } ?? "18/10 —")
            publishMusicDiag()
            if installStage == .idle {
                publishInstallStatus(formats.isEmpty
                    ? "Probe musik: watch menjawab 18/3 tapi format tidak terbaca (mask \(mask.map(String.init) ?? "-"), status100=\(status100)). Screenshot baris DIAG MUSIK kirim ke Ben."
                    : "Probe musik: watch mendukung format \(formats.joined(separator: ", ")).")
            }
        } else {
            let list = media?.message(7)
            let entries = list?.blobsList[1] ?? []
            let songs = entries.count
            // Nama lagu: entry 18/10 = submessage; ambil string
            // terpanjang yang terbaca (judul/file) tiap entry.
            var names: [String] = []
            for e in entries {
                if let sub = PBMessage(e) {
                    let cands = sub.blobs.values.compactMap { String(data: $0, encoding: .utf8) }
                        .filter { $0.count >= 2 && $0.unicodeScalars.allSatisfy { $0.value >= 32 } }
                    if let best = cands.max(by: { $0.count < $1.count }) { names.append(best) }
                }
            }
            if !names.isEmpty {
                DispatchQueue.main.async { [weak self] in self?.watchSongs = names }
            }
            log("← Daftar lagu di watch: \(songs) lagu (halaman ini), total field2=\(list?.varints[2].map(String.init) ?? "-")\(names.isEmpty ? "" : ": " + names.joined(separator: ", ")).")
            let head = musicDiagProbe.components(separatedBy: ", 18/10").first ?? "18/3 —"
            musicDiagProbe = "\(head), 18/10 status100=\(status100) lagu=\(songs) total=\(list?.varints[2].map(String.init) ?? "-")"
            publishMusicDiag()
        }
    }

    private func abortInstall(_ message: String) {
        if installFileType == 52 {
            musicDiagResult = musicDiagResult.hasSuffix("—") || musicDiagResult.hasSuffix("…")
                ? "18/12 — (berhenti: \(message.prefix(60))…)" : musicDiagResult
            musicDiagParts = "seg=\(expectedSliceLength.map(String.init) ?? "-") parts \(uploadIndex)/\(uploadParts.count) abort: \(message.prefix(60))"
            publishMusicDiag()
        }
        installTimeout?.cancel()
        installStage = .idle
        installPackage = nil
        uploadParts = []
        publishInstalling(false)
        publishInstallProgress(nil)
        publishInstallStatus(message)
        log("Install dibatalkan: \(message)")
        if pendingRescueV4Set {
            pendingRescueV4Set = false
            log("→ Rescue v4: install gagal, tetap set TVA Tree v3 aman 700004349 (4/1) + hapus crash 700004353 (4/2)…")
            sendCommand(RPKCommands.setWatchface(id: "700004349"))
            bleQueue.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self, self.phaseInternal == .authenticated else { return }
                self.sendCommand(RPKCommands.deleteWatchface(id: "700004353"))
                DispatchQueue.main.async { [weak self] in
                    self?.rescueStatus = "Rescue v4 install gagal, set buta terkirim. Layar berubah? Screenshot log."
                }
            }
        }
    }

    private func armInstallTimeout(seconds: Double, message: String) {
        installTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.installStage != .idle else { return }
            if message == "__list_before_prepare__" {
                self.listAppsReplied = true
                if self.installRefreshAllowed, let package = self.installPackage {
                    self.installRefreshAllowed = false
                    self.refreshSessionThenInstall(package, reason: "20/0 sebelum prepare tidak dijawab 6 detik")
                } else {
                    self.log("[diag] 20/0 sebelum prepare tidak dijawab 6 detik; lanjut prepare 20/1 tetap.")
                    self.sendPrepareWhenChannelFree(attempt: 1)
                }
                return
            }
            if message == "__layout_before_prepare__" {
                self.log("[diag] 2/31/2/41 sebelum prepare tidak dijawab 6 detik; lanjut prepare 20/1 tetap.")
                self.sendPrepareWhenChannelFree(attempt: 1)
                return
            }
            if message == "__result_timeout__" {
                // Hasil 20/2 tidak datang: mungkin install senyap
                // berhasil/gagal. Cek daftar aplikasi otomatis dan
                // tetap dengarkan command telat (diag) 120 detik lagi.
                let pkg = self.pendingResultPackage ?? "?"
                self.log("[diag] Hasil 20/2 tidak datang 60 detik. Cek daftar aplikasi 20/0 otomatis untuk \(pkg)…")
                self.installStage = .idle
                self.installPackage = nil
                self.uploadParts = []
                self.publishInstalling(false)
                self.publishInstallProgress(nil)
                self.publishInstallStatus("Watch tidak mengirim hasil install (20/2) dalam 60 detik. Mengecek daftar aplikasi otomatis…")
                self.postUploadListenUntil = Date().addingTimeInterval(120)
                self.sendCommand(RPKCommands.listApps())
                return
            }
            if message == "__prepare_timeout__" {
                if self.prepareAttempts < 2 {
                    self.log("[diag] Prepare 20/1 tidak dijawab 20 detik; coba sekali lagi (aman, belum ada byte file terkirim).")
                    self.sendPrepareWhenChannelFree(attempt: 2)
                } else if self.installRefreshAllowed, let package = self.installPackage {
                    self.installRefreshAllowed = false
                    self.refreshSessionThenInstall(package, reason: "prepare 20/1 tidak dijawab 2 percobaan")
                } else {
                    self.abortInstall("Watch tidak menjawab prepare install (20/1) setelah 2 percobaan. Screenshot log [diag] kirim ke Ben.")
                }
                return
            }
            self.abortInstall(message)
        }
        installTimeout = work
        bleQueue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func publishInstallStatus(_ status: String?) {
        DispatchQueue.main.async { [weak self] in self?.installStatus = status }
    }

    private func publishInstallProgress(_ progress: Double?) {
        DispatchQueue.main.async { [weak self] in self?.installProgress = progress }
    }

    private func publishInstalling(_ value: Bool) {
        installActiveFlag = value
        DispatchQueue.main.async { [weak self] in self?.isInstallingApp = value }
    }

    // MARK: - Teardown / fail (bleQueue)

    private func teardownOnQueue() {
        sessionGeneration += 1
        connectWatchdog?.cancel(); connectWatchdog = nil
        authTimeout?.cancel(); authTimeout = nil
        scanTimeout?.cancel(); scanTimeout = nil
        for work in sliceTimers.values { work.cancel() }
        sliceTimers = [:]
        if let peripheral {
            for characteristic in characteristics.values where characteristic.isNotifying {
                peripheral.setNotifyValue(false, for: characteristic)
            }
            central?.cancelPeripheralConnection(peripheral)
        }
        installTimeout?.cancel(); installTimeout = nil
        installStage = .idle
        installActiveFlag = false
        installPackage = nil
        uploadParts = []
        uploadIndex = 0
        uploadCharacteristic = nil
        publishInstallProgress(nil)
        publishInstalling(false)
        peripheral = nil
        characteristics = [:]
        channels = [:]
        writeQueue = []
        phoneNonce = Data()
        pendingAfterAuth = []
        setAuthenticatedFlag(false)
        publishConnectedName(nil)
    }

    private func failOnQueue(_ message: String) {
        pendingInstallAfterRefresh = nil
        pendingLaunchAfterRefresh = nil
        launchAwaiting = nil
        teardownOnQueue()
        setPhase(.failed(message))
        log("Gagal: \(message)")
    }

    // MARK: - Publish ke UI (coalesced)

    private func setPhase(_ newPhase: Phase) {
        phaseInternal = newPhase
        DispatchQueue.main.async { [weak self] in self?.phase = newPhase }
    }

    private func publishDiscovered() {
        let snapshot = discoveredInternal
        DispatchQueue.main.async { [weak self] in self?.discovered = snapshot }
    }

    private func publishScanning() {
        let value = scanningInternal
        DispatchQueue.main.async { [weak self] in self?.isScanning = value }
    }

    private func publishConnectedName(_ name: String?) {
        DispatchQueue.main.async { [weak self] in self?.connectedName = name }
    }

    private func log(_ line: String) {
        pendingLogs.append("[\(Self.timeFormatter.string(from: Date()))] \(line)")
        if pendingLogs.count > 40 {
            let excess = pendingLogs.count - 40
            pendingLogs.removeFirst(excess)
            droppedPendingLogs += excess
        }
        scheduleLogFlush()
    }

    private func logThrottled(_ key: String, _ line: String, interval: TimeInterval = 5) {
        let now = Date()
        if let last = lastLogAt[key], now.timeIntervalSince(last) < interval {
            suppressedLogs[key, default: 0] += 1
            return
        }
        lastLogAt[key] = now
        let suppressed = suppressedLogs[key] ?? 0
        suppressedLogs[key] = 0
        log(suppressed > 0 ? "\(line) (+\(suppressed) serupa ditekan)" : line)
    }

    private func scheduleLogFlush() {
        guard !logFlushScheduled else { return }
        logFlushScheduled = true
        bleQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.logFlushScheduled = false
            var lines = self.pendingLogs
            self.pendingLogs = []
            if self.droppedPendingLogs > 0 {
                lines.append("[log] \(self.droppedPendingLogs) baris lama dibuang (anti-banjir).")
                self.droppedPendingLogs = 0
            }
            guard !lines.isEmpty else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.logLines.append(contentsOf: lines)
                if self.logLines.count > 60 {
                    self.logLines.removeFirst(self.logLines.count - 60)
                }
            }
        }
    }
}

// MARK: - CBCentralManagerDelegate (callback di bleQueue)

extension BLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        DispatchQueue.main.async { [weak self] in self?.bluetoothState = state }
        logThrottled("btstate", "Status Bluetooth: \(state.rawValue)", interval: 2)
        if state == .poweredOn, pendingNavNotification != nil {
            startAutoConnectOnQueue()
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let name = peripheral.name
            ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? "Perangkat Xiaomi"
        let device = DiscoveredDevice(id: peripheral.identifier, name: name,
                                      detail: "Scan FE95, RSSI \(RSSI)",
                                      peripheral: peripheral)
        if let idx = discoveredInternal.firstIndex(where: { $0.id == peripheral.identifier }) {
            discoveredInternal[idx] = device
        } else {
            discoveredInternal.append(device)
            log("Ketemu scan: \(name) RSSI \(RSSI)")
        }
        publishDiscovered()
        if autoConnectForNav, pendingNavNotification != nil,
           phaseInternal == .searching {
            autoConnectForNav = false
            sessionDeviceType = .iOS
            log("Auto-connect: ketemu \(name), connect…")
            connectOnQueue(device)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral == self.peripheral else { return }
        let name = peripheral.name ?? "Xiaomi Watch S1"
        publishConnectedName(name)
        log("Terhubung ke \(name). Discover FE95…")
        peripheral.discoverServices([Self.fe95])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        guard peripheral == self.peripheral else { return }
        failOnQueue("Gagal connect: \(error?.localizedDescription ?? "tidak diketahui")")
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard peripheral == self.peripheral else { return }
        let wasAuthenticated = phaseInternal == .authenticated
        let keepFailure: Bool
        if case .failed = phaseInternal { keepFailure = true } else { keepFailure = false }
        teardownOnQueue()
        if !keepFailure { setPhase(.idle) }
        log(wasAuthenticated
            ? "Terputus. Channel bebas untuk Mi Fitness lagi."
            : "Terputus\(error.map { ": \($0.localizedDescription)" } ?? "").")
    }
}

// MARK: - CBPeripheralDelegate (callback di bleQueue)

extension BLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral == self.peripheral else { return }
        if let error {
            failOnQueue("Discover service gagal: \(error.localizedDescription)")
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.fe95 }) else {
            failOnQueue("Service FE95 tidak ada di perangkat ini.")
            return
        }
        peripheral.discoverCharacteristics([Self.v1Read, Self.v1Write, Self.v1Upload], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard peripheral == self.peripheral else { return }
        if let error {
            failOnQueue("Discover karakteristik gagal: \(error.localizedDescription)")
            return
        }
        let found = service.characteristics ?? []
        log("FE95: \(found.map { $0.uuid.uuidString }.joined(separator: ", ")) (0051/0052 sekarang, 0055 setelah auth untuk install .rpk)")
        let required = [Self.v1Read, Self.v1Write]
        guard required.allSatisfy({ uuid in found.contains { $0.uuid == uuid } }) else {
            failOnQueue("Channel V1 (0051/0052) tidak lengkap. Watch ini mungkin channel lain; kirim log ini ke Ben.")
            return
        }
        let maxWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
        log("Channel BLE V1, write maks \(maxWrite) byte. Nyalakan notify 0052+0051…")
        characteristics = [:]
        channels = [:]
        uploadCharacteristic = found.first { $0.uuid == Self.v1Upload }
        for uuid in Self.subscribeOrder {
            guard let characteristic = found.first(where: { $0.uuid == uuid }) else { continue }
            characteristics[uuid] = characteristic
            channels[uuid] = XiaomiV1Channel(maxWrite: maxWrite)
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard peripheral == self.peripheral,
              characteristics[characteristic.uuid] != nil else { return }
        if let error {
            failOnQueue("Notify \(characteristic.uuid.uuidString) gagal: \(error.localizedDescription). Tutup Mi Fitness lalu coba lagi.")
            return
        }
        let ready = [Self.v1Read, Self.v1Write].allSatisfy {
            characteristics[$0]?.isNotifying == true
        }
        if ready, phaseInternal == .connecting {
            beginAuth()
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard peripheral == self.peripheral,
              channels[characteristic.uuid] != nil,
              let value = characteristic.value else { return }
        guard admitPacket() else { return }
        step(characteristic.uuid) { $0.receive(value) }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral == self.peripheral else { return }
        pumpWrites()
    }
}
