import Foundation
import CoreBluetooth
import Combine

/// Jalur tahap 2 (KERANGKA, belum lengkap): koneksi BLE langsung ke Watch S1.
///
/// Yang sudah jalan di file ini:
/// - Scan perangkat yang mengiklankan service Xiaomi 0xFE95
/// - Tampilkan daftar perangkat ketemu, connect, discover service/karakteristik
/// - Log semua karakteristik yang ditemukan (buat riset lanjutan)
/// - Simpan auth key lokal di Keychain (lihat KeychainStore)
///
/// Yang BELUM jalan (jujur, jangan dianggap beres):
/// - Auth handshake + enkripsi sesi Xiaomi protobuf
/// - Mengirim notifikasi/vibrasi lewat BLE langsung
///
/// Kenapa belum: protokol Xiaomi protobuf tidak didokumentasikan resmi oleh
/// Xiaomi. Implementasi publik yang ada (Gadgetbridge, lisensi AGPL) tidak
/// boleh disalin ke project ini. Handshake-nya perlu ditulis sendiri dari
/// fakta protokol hasil capture (mis. BTSnoop log pairing Mi Fitness) atau
/// dari dokumentasi pihak ketiga yang lisensinya mengizinkan.
///
/// TODO spesifik untuk melengkapi tahap 2:
/// 1. Capture trafik pairing Mi Fitness <-> Watch S1 (Android BTSnoop),
///    dekripsi pakai auth key sendiri, catat urutan pesan auth.
/// 2. Tulis encoder/decoder protobuf minimal untuk pesan auth + notifikasi
///    (skema .proto hasil reverse engineering, bukan salinan Gadgetbridge).
/// 3. Implementasikan derivasi kunci sesi + enkripsi per pesan sesuai hasil
///    capture, uji lawan watch sendiri.
/// 4. Baru setelah auth lolos: kirim notifikasi navigasi + perintah getar.
@MainActor
final class BLEManager: NSObject, ObservableObject {
    /// Service BLE Xiaomi protobuf.
    static let xiaomiServiceUUID = CBUUID(string: "FE95")

    @Published var bluetoothState: CBManagerState = .unknown
    @Published var discovered: [DiscoveredDevice] = []
    @Published var connectedName: String?
    @Published var logLines: [String] = []
    @Published var isScanning = false

    struct DiscoveredDevice: Identifiable {
        let id: UUID
        let name: String
        let rssi: Int
        let peripheral: CBPeripheral
    }

    private var central: CBCentralManager?
    private var connectedPeripheral: CBPeripheral?

    func start() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil)
        }
    }

    func startScan() {
        start()
        guard central?.state == .poweredOn else {
            log("Bluetooth belum nyala / izin belum diberikan.")
            return
        }
        discovered.removeAll()
        isScanning = true
        central?.scanForPeripherals(withServices: [Self.xiaomiServiceUUID],
                                     options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        log("Scan service FE95 dimulai…")
    }

    func stopScan() {
        central?.stopScan()
        isScanning = false
        log("Scan berhenti.")
    }

    func connect(_ device: DiscoveredDevice) {
        stopScan()
        connectedPeripheral = device.peripheral
        device.peripheral.delegate = self
        central?.connect(device.peripheral)
        log("Connect ke \(device.name)…")
    }

    func disconnect() {
        if let p = connectedPeripheral {
            central?.cancelPeripheralConnection(p)
        }
        connectedPeripheral = nil
        connectedName = nil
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
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "(tanpa nama)"
        Task { @MainActor in
            if let idx = self.discovered.firstIndex(where: { $0.id == peripheral.identifier }) {
                self.discovered[idx] = DiscoveredDevice(id: peripheral.identifier,
                                                        name: name, rssi: RSSI.intValue,
                                                        peripheral: peripheral)
            } else {
                self.discovered.append(DiscoveredDevice(id: peripheral.identifier,
                                                        name: name, rssi: RSSI.intValue,
                                                        peripheral: peripheral))
                self.log("Ketemu: \(name) RSSI \(RSSI)")
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.connectedName = peripheral.name ?? "(tanpa nama)"
            self.log("Terhubung ke \(self.connectedName ?? "?"). Discover service…")
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            self.log("Gagal connect: \(error?.localizedDescription ?? "tidak diketahui")")
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager,
                                    didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            self.connectedName = nil
            self.log("Terputus\(error.map { ": \($0.localizedDescription)" } ?? "").")
        }
    }
}

extension BLEManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        Task { @MainActor in
            if let error { self.log("Discover service gagal: \(error.localizedDescription)"); return }
            for service in services {
                self.log("Service: \(service.uuid.uuidString)")
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        let chars = service.characteristics ?? []
        Task { @MainActor in
            if let error { self.log("Discover karakteristik gagal: \(error.localizedDescription)"); return }
            for c in chars {
                self.log("  Karakteristik \(c.uuid.uuidString) props=\(c.properties.rawValue)")
            }
            self.log("Discovery selesai. Auth handshake BELUM diimplementasikan (lihat TODO di BLEManager.swift).")
        }
    }
}
