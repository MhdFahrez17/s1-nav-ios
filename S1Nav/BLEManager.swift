import Foundation
import CoreBluetooth
import Combine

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

    func connectAuthenticateAndTest(_ device: DiscoveredDevice) {
        bleQueue.async { [weak self] in
            guard let self, !self.phaseInternal.isBusy,
                  self.phaseInternal != .authenticated else {
                self?.logThrottled("busy", "Connect diabaikan: sesi BLE sedang berjalan. Tap Batal/Lepas dulu kalau mau ulang.")
                return
            }
            self.notificationCounter &+= 1
            self.pendingAfterAuth = [XiaomiAuth.notificationCommand(
                id: self.notificationCounter, appName: "S1 Nav",
                title: "➡️ 120 m",
                body: "Belok kanan ke Jl. Asia Afrika\nTes BLE langsung S1 Nav")]
            self.connectOnQueue(device)
        }
    }

    @discardableResult
    func sendTurnNotification(title: String, body: String) -> Bool {
        guard isAuthenticated else { return false }
        bleQueue.async { [weak self] in
            guard let self, self.phaseInternal == .authenticated else { return }
            self.notificationCounter &+= 1
            self.sendCommand(XiaomiAuth.notificationCommand(
                id: self.notificationCounter, appName: "S1 Nav", title: title, body: body))
            self.logThrottled("turn", "→ Notifikasi belokan terkirim via BLE: \(title)", interval: 2)
        }
        return true
    }

    /// Batal / lepas channel supaya Mi Fitness bisa sync lagi.
    func releaseChannel() {
        bleQueue.async { [weak self] in
            guard let self else { return }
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
        guard let command = PBMessage(body) else {
            logThrottled("nonpb", "← Pesan bukan protobuf Command (\(body.count) byte), diabaikan.")
            return
        }
        let type = command.varints[1] ?? 0
        let subtype = command.varints[2] ?? 0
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
                deviceName: "S1 Nav") else {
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
            log("→ Auth langkah 3 (confirm, device_type iOS)")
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
            setPhase(.authenticated)
            if keyIndex < candidateKeys.count {
                KeychainStore.promoteAuthKey(candidateKeys[keyIndex])
            }
            log("✅ Auth BLE berhasil. S1 Nav memegang channel; Mi Fitness tidak bisa sync sampai channel dilepas.")
            let pending = pendingAfterAuth
            pendingAfterAuth = []
            for command in pending { sendCommand(command) }
            if !pending.isEmpty {
                log("→ Notifikasi tes terkirim. Cek watch: harus muncul + getar.")
            }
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
            if accepted {
                logThrottled("ack", "← \(uuid.uuidString) ack diterima")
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
        peripheral.discoverCharacteristics([Self.v1Read, Self.v1Write], for: service)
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
        log("FE95: \(found.map { $0.uuid.uuidString }.joined(separator: ", ")) (hanya 0051/0052 yang di-subscribe)")
        let required = [Self.v1Read, Self.v1Write]
        guard required.allSatisfy({ uuid in found.contains { $0.uuid == uuid } }) else {
            failOnQueue("Channel V1 (0051/0052) tidak lengkap. Watch ini mungkin channel lain; kirim log ini ke Ben.")
            return
        }
        let maxWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
        log("Channel BLE V1, write maks \(maxWrite) byte. Nyalakan notify 0052+0051…")
        characteristics = [:]
        channels = [:]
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
