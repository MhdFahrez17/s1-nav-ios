import Foundation
import CoreBluetooth
import Combine

/// Tahap 2: koneksi BLE langsung ke Xiaomi Watch S1 (MIUI Watch 1.0,
/// firmware 1.4.174) lewat channel V1 FE95/0051/0052/0053.
///
/// Alur:
/// 1. Watch yang sudah terhubung ke iPhone (Mi Fitness) tidak advertise,
///    jadi diambil lewat `retrieveConnectedPeripherals(withServices: [FE95])`
///    dulu; scan hanya fallback.
/// 2. Discover karakteristik FE95, nyalakan notify 0052, 0051, 0053
///    (0055 kalau ada), lalu auth 3 langkah (nonce -> HMAC -> confirm).
/// 3. Setelah auth, kirim notifikasi belokan terenkripsi Command{7,0}.
/// 4. `releaseChannel()` mematikan notify + putus koneksi supaya Mi Fitness
///    bisa mengambil alih lagi. Selama sesi S1 Nav aktif, Mi Fitness tidak
///    bisa sync bersamaan — itu batas protokolnya, bukan bug.
///
/// Protokol: lihat XiaomiProtocol.swift (fakta dari Freeband MIT).
@MainActor
final class BLEManager: NSObject, ObservableObject {
    static let fe95 = CBUUID(string: "FE95")
    static let v1Read = CBUUID(string: "0051")
    static let v1Write = CBUUID(string: "0052")
    static let v1Activity = CBUUID(string: "0053")
    static let v1Upload = CBUUID(string: "0055")
    private static let subscribeOrder = [v1Write, v1Read, v1Activity, v1Upload]

    enum Phase: Equatable {
        case idle
        case searching
        case connecting
        case authenticating
        case authenticated
        case failed(String)
    }

    struct DiscoveredDevice: Identifiable {
        let id: UUID
        let name: String
        let detail: String
        let peripheral: CBPeripheral
    }

    @Published var bluetoothState: CBManagerState = .unknown
    @Published var discovered: [DiscoveredDevice] = []
    @Published var connectedName: String?
    @Published var phase: Phase = .idle
    @Published var logLines: [String] = []
    @Published var isScanning = false
    @Published var hasAuthKey = !KeychainStore.loadAuthKeys().isEmpty

    var isAuthenticated: Bool { phase == .authenticated }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var channels: [CBUUID: XiaomiV1Channel] = [:]
    private var writeQueue: [(Data, CBCharacteristic)] = []

    private var phoneNonce = Data()
    private var candidateKeys: [String] = []
    private var keyIndex = 0
    private var pendingAfterAuth: [Data] = []
    private var authTimeout: Task<Void, Never>?
    private var notificationCounter: UInt32 = 0
    private var sliceTimers: [CBUUID: Task<Void, Never>] = [:]

    func start() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil)
        }
        hasAuthKey = !KeychainStore.loadAuthKeys().isEmpty
    }

    func refreshAuthKeyState() {
        hasAuthKey = !KeychainStore.loadAuthKeys().isEmpty
    }

    // MARK: - Cari watch

    func findWatch() {
        start()
        guard let central, central.state == .poweredOn else {
            log("Bluetooth belum nyala / izin belum diberikan.")
            return
        }
        discovered.removeAll()
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.fe95])
        if !connected.isEmpty {
            for p in connected {
                discovered.append(DiscoveredDevice(
                    id: p.identifier,
                    name: p.name ?? "Perangkat Xiaomi",
                    detail: "Sudah terhubung di iOS (Mi Fitness)",
                    peripheral: p))
                log("Ketemu lewat koneksi iOS: \(p.name ?? "tanpa nama")")
            }
            phase = .idle
            return
        }
        log("Tidak ada FE95 yang terhubung di iOS, mulai scan…")
        isScanning = true
        phase = .searching
        central.scanForPeripherals(withServices: [Self.fe95],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            if self.isScanning {
                self.stopScan()
                if self.discovered.isEmpty {
                    self.log("Scan kosong. Watch yang terhubung ke Mi Fitness memang tidak advertise; pastikan watch dekat, Bluetooth nyala, lalu tap Cari lagi.")
                    self.phase = .failed("Watch tidak ketemu")
                }
            }
        }
    }

    func stopScan() {
        central?.stopScan()
        isScanning = false
        if phase == .searching { phase = .idle }
    }

    // MARK: - Connect + auth

    func connect(_ device: DiscoveredDevice) {
        stopScan()
        peripheral = device.peripheral
        device.peripheral.delegate = self
        phase = .connecting
        log("Connect ke \(device.name)… Tutup Mi Fitness dulu supaya channel bebas.")
        central?.connect(device.peripheral, options: nil)
    }

    func connectAuthenticateAndTest(_ device: DiscoveredDevice) {
        notificationCounter &+= 1
        pendingAfterAuth = [XiaomiAuth.notificationCommand(
            id: notificationCounter, appName: "S1 Nav",
            title: "➡️ 120 m",
            body: "Belok kanan ke Jl. Asia Afrika\nTes BLE langsung S1 Nav")]
        connect(device)
    }

    @discardableResult
    func sendTurnNotification(title: String, body: String) -> Bool {
        guard isAuthenticated else { return false }
        notificationCounter &+= 1
        sendCommand(XiaomiAuth.notificationCommand(
            id: notificationCounter, appName: "S1 Nav", title: title, body: body))
        log("→ Notifikasi belokan terkirim via BLE: \(title)")
        return true
    }

    /// Lepas channel supaya Mi Fitness bisa sync lagi.
    func releaseChannel() {
        authTimeout?.cancel()
        for task in sliceTimers.values { task.cancel() }
        sliceTimers = [:]
        if let peripheral {
            for characteristic in characteristics.values where characteristic.isNotifying {
                peripheral.setNotifyValue(false, for: characteristic)
            }
            central?.cancelPeripheralConnection(peripheral)
        }
        resetSession()
        phase = .idle
        log("Channel dilepas. Mi Fitness bisa connect/sync lagi.")
    }

    func disconnect() { releaseChannel() }

    private func resetSession() {
        peripheral = nil
        connectedName = nil
        characteristics = [:]
        channels = [:]
        writeQueue = []
        phoneNonce = Data()
        pendingAfterAuth = []
    }

    private func fail(_ message: String) {
        authTimeout?.cancel()
        log("Gagal: \(message)")
        phase = .failed(message)
        if let peripheral {
            for characteristic in characteristics.values where characteristic.isNotifying {
                peripheral.setNotifyValue(false, for: characteristic)
            }
        }
    }

    // MARK: - Auth

    private func beginAuth() {
        candidateKeys = KeychainStore.loadAuthKeys()
        guard !candidateKeys.isEmpty else {
            fail("Auth key belum ada. Import folder Mi Fitness atau isi manual dulu, lalu connect lagi.")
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
            fail("Gagal membuat nonce acak.")
            return
        }
        phoneNonce = nonce
        phase = .authenticating
        log("→ Auth langkah 1 (kandidat key \(keyIndex + 1)/\(candidateKeys.count))")
        sendCommand(XiaomiAuth.nonceCommand(phoneNonce: nonce))
        authTimeout?.cancel()
        authTimeout = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, self.phase == .authenticating else { return }
            self.fail("Watch tidak menjawab auth. Kemungkinan Mi Fitness masih memegang channel: tutup Mi Fitness sepenuhnya (swipe dari App Switcher), jangan unpair, lalu coba lagi.")
        }
    }

    private func handleCommand(_ body: Data) {
        guard let command = PBMessage(body) else {
            log("← Pesan bukan protobuf Command (\(body.count) byte), diabaikan.")
            return
        }
        let type = command.varints[1] ?? 0
        let subtype = command.varints[2] ?? 0
        switch (type, subtype) {
        case (1, 26):
            guard let verify = command.message(3)?.message(31),
                  let watchNonce = verify.blobs[1],
                  let watchHmac = verify.blobs[2] else {
                fail("Balasan auth watch tidak lengkap. Mungkin Mi Fitness masih memegang channel; tutup Mi Fitness lalu coba lagi.")
                return
            }
            guard keyIndex < candidateKeys.count,
                  let authKey = KeychainStore.hexData(candidateKeys[keyIndex]) else {
                fail("Auth key tersimpan formatnya rusak. Import ulang folder Mi Fitness.")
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
                    fail("Auth key tidak cocok dengan watch ini. Sync watch di Mi Fitness, lalu import ulang folder Mi Fitness (key bisa berubah kalau pernah unpair/reset).")
                }
                return
            }
            for uuid in Array(channels.keys) { channels[uuid]?.keys = result.keys }
            log("→ Auth langkah 3 (confirm, device_type iOS)")
            sendCommand(result.command)
        case (1, 27):
            authTimeout?.cancel()
            for uuid in Array(channels.keys) { channels[uuid]?.authenticated() }
            phase = .authenticated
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
            log("← Command \(type)/\(subtype) (\(body.count) byte)")
        }
    }

    // MARK: - Kirim / terima V1

    private func sendCommand(_ protobuf: Data) {
        step(Self.v1Write) { $0.send(protobuf) }
    }

    private func step(_ uuid: CBUUID, _ action: (inout XiaomiV1Channel) -> XiaomiV1Channel.Output) {
        guard var channel = channels[uuid], let characteristic = characteristics[uuid] else {
            log("Channel \(uuid.uuidString) belum siap.")
            return
        }
        if let peripheral {
            channel.maxWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
        }
        let out = action(&channel)
        channels[uuid] = channel
        for value in out.writes {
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
                log("← \(uuid.uuidString) \(body.count) byte (data aktivitas, diabaikan)")
            }
        case .acknowledged(let accepted):
            log(accepted ? "← \(uuid.uuidString) ack diterima" : "← \(uuid.uuidString) pesan ditolak watch")
        case .undecryptable(let count):
            log("← \(uuid.uuidString) \(count) byte tidak bisa didekripsi (sisa sesi Mi Fitness sebelumnya, diabaikan)")
        case .unexpected(let what):
            log("← \(uuid.uuidString) \(what)")
        }
    }

    private func armSliceTimer(_ uuid: CBUUID) {
        sliceTimers[uuid]?.cancel()
        guard channels[uuid]?.isReceiving == true else { return }
        sliceTimers[uuid] = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self.step(uuid) { $0.requestMissing() }
        }
    }

    private func pumpWrites() {
        guard let peripheral else { return }
        while !writeQueue.isEmpty, peripheral.canSendWriteWithoutResponse {
            let next = writeQueue.removeFirst()
            peripheral.writeValue(next.0, for: next.1, type: .withoutResponse)
        }
    }

    private func log(_ line: String) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logLines.append("[\(time)] \(line)")
        if logLines.count > 200 { logLines.removeFirst(logLines.count - 200) }
    }
}

extension BLEManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            self.bluetoothState = central.state
            self.log("Status Bluetooth: \(central.state.rawValue)")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any],
                                    rssi RSSI: NSNumber) {
        let name = peripheral.name
            ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? "Perangkat Xiaomi"
        Task { @MainActor in
            let device = DiscoveredDevice(id: peripheral.identifier, name: name,
                                          detail: "Scan FE95, RSSI \(RSSI)",
                                          peripheral: peripheral)
            if let idx = self.discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
                self.discovered[idx] = device
            } else {
                self.discovered.append(device)
                self.log("Ketemu scan: \(name) RSSI \(RSSI)")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            guard peripheral == self.peripheral else { return }
            self.connectedName = peripheral.name ?? "Xiaomi Watch S1"
            self.log("Terhubung ke \(self.connectedName ?? "?"). Discover FE95…")
            peripheral.discoverServices([Self.fe95])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            self.fail("Gagal connect: \(error?.localizedDescription ?? "tidak diketahui")")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            guard peripheral == self.peripheral else { return }
            let wasAuthenticated = self.isAuthenticated
            self.resetSession()
            if self.phase != .idle {
                self.phase = .idle
            }
            self.log(wasAuthenticated
                     ? "Terputus. Channel bebas untuk Mi Fitness lagi."
                     : "Terputus\(error.map { ": \($0.localizedDescription)" } ?? "").")
        }
    }
}

extension BLEManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverServices error: Error?) {
        Task { @MainActor in
            if let error {
                self.fail("Discover service gagal: \(error.localizedDescription)")
                return
            }
            guard let service = peripheral.services?.first(where: { $0.uuid == Self.fe95 }) else {
                self.fail("Service FE95 tidak ada di perangkat ini.")
                return
            }
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        Task { @MainActor in
            if let error {
                self.fail("Discover karakteristik gagal: \(error.localizedDescription)")
                return
            }
            let found = service.characteristics ?? []
            self.log("FE95 punya \(found.count) karakteristik:")
            for c in found {
                self.log("  \(c.uuid.uuidString) props=\(c.properties.rawValue)")
            }
            let required = [Self.v1Read, Self.v1Write, Self.v1Activity]
            guard required.allSatisfy({ uuid in found.contains { $0.uuid == uuid } }) else {
                self.fail("Channel V1 (0051/0052/0053) tidak lengkap. Watch ini mungkin channel lain; kirim log karakteristik ini ke Ben.")
                return
            }
            let maxWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
            self.log("Channel BLE V1, write maks \(maxWrite) byte. Nyalakan notify…")
            self.characteristics = [:]
            self.channels = [:]
            for uuid in Self.subscribeOrder {
                guard let characteristic = found.first(where: { $0.uuid == uuid }) else { continue }
                self.characteristics[uuid] = characteristic
                self.channels[uuid] = XiaomiV1Channel(maxWrite: maxWrite)
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        Task { @MainActor in
            guard self.characteristics[characteristic.uuid] != nil else { return }
            if let error {
                self.log("Notify \(characteristic.uuid.uuidString) ditolak: \(error.localizedDescription)")
                if characteristic.uuid == Self.v1Upload {
                    self.characteristics[Self.v1Upload] = nil
                    self.channels[Self.v1Upload] = nil
                } else {
                    self.fail("Notify \(characteristic.uuid.uuidString) gagal. Tutup Mi Fitness lalu coba lagi.")
                    return
                }
            }
            let required = [Self.v1Read, Self.v1Write, Self.v1Activity]
            let ready = required.allSatisfy { self.characteristics[$0]?.isNotifying == true }
            if ready, self.phase == .connecting {
                self.beginAuth()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard let value = characteristic.value else { return }
        Task { @MainActor in
            guard self.channels[characteristic.uuid] != nil else { return }
            self.step(characteristic.uuid) { $0.receive(value) }
        }
    }

    nonisolated func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        Task { @MainActor in self.pumpWrites() }
    }
}
