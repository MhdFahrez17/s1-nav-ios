import CommonCrypto
import CryptoKit
import Foundation

// Protokol Xiaomi wearable BLE V1 (service FE95, karakteristik 0051/0052/0053),
// untuk Watch S1 / S1 Active firmware 1.4.174 (MIUI Watch 1.0).
//
// Fakta protokol (layout byte, HKDF "miwear-auth", AES-CCM per pesan, field
// protobuf Command) ditulis dari dokumentasi publik Freeband
// (github.com/cobanov/freeband, lisensi MIT, Copyright (c) 2026 Mert Cobanov;
// docs/BLE-V1.md dan findings.md) yang sendiri merujuk Gadgetbridge.
// Implementasi Swift di file ini ditulis untuk S1 Nav berdasarkan fakta
// tersebut; tidak ada kode Gadgetbridge (AGPL) yang disalin.

// MARK: - Protobuf minimal (tulis + baca field yang dibutuhkan)

struct PBWriter {
    private(set) var data = Data()

    mutating func varint(_ field: Int, _ value: UInt64) {
        putVarint(UInt64(field) << 3)
        putVarint(value)
    }

    mutating func bytes(_ field: Int, _ value: Data) {
        putVarint(UInt64(field) << 3 | 2)
        putVarint(UInt64(value.count))
        data.append(value)
    }

    mutating func string(_ field: Int, _ value: String) {
        bytes(field, Data(value.utf8))
    }

    mutating func message(_ field: Int, _ value: PBWriter) {
        bytes(field, value.data)
    }

    private mutating func putVarint(_ value: UInt64) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8(v & 0x7F) | 0x80)
            v >>= 7
        }
        data.append(UInt8(v))
    }
}

struct PBMessage {
    private(set) var varints: [Int: UInt64] = [:]
    private(set) var blobs: [Int: Data] = [:]
    private(set) var blobsList: [Int: [Data]] = [:]

    init?(_ data: Data) {
        let b = [UInt8](data)
        var i = 0
        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while i < b.count, shift < 64 {
                let x = b[i]
                i += 1
                result |= UInt64(x & 0x7F) << shift
                if x & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }
        while i < b.count {
            guard let key = readVarint() else { return nil }
            let field = Int(key >> 3)
            switch key & 7 {
            case 0:
                guard let v = readVarint() else { return nil }
                varints[field] = v
            case 1:
                guard b.count - i >= 8 else { return nil }
                i += 8
            case 2:
                guard let n = readVarint(), n <= UInt64(b.count - i) else { return nil }
                let blob = Data(b[i..<(i + Int(n))])
                if blobs[field] == nil { blobs[field] = blob }
                blobsList[field, default: []].append(blob)
                i += Int(n)
            case 5:
                guard b.count - i >= 4 else { return nil }
                i += 4
            default:
                return nil
            }
        }
    }

    func message(_ field: Int) -> PBMessage? {
        blobs[field].flatMap(PBMessage.init)
    }
}

// MARK: - Kripto sesi

enum XiaomiCrypto {
    static func hmacSHA256(key: Data, _ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    /// HKDF-SHA256: salt = phoneNonce‖watchNonce, IKM = auth key,
    /// info = "miwear-auth", keluaran 64 byte.
    static func sessionKeyMaterial(authKey: Data, phoneNonce: Data, watchNonce: Data) -> Data {
        let okm = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: authKey),
                                         salt: phoneNonce + watchNonce,
                                         info: Data("miwear-auth".utf8),
                                         outputByteCount: 64)
        return okm.withUnsafeBytes { Data($0) }
    }

    private static func aesBlock(key: Data, _ block: Data) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let status = key.withUnsafeBytes { k in
            block.withUnsafeBytes { b in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode), k.baseAddress, key.count, nil,
                        b.baseAddress, 16, &out, 16, &moved)
            }
        }
        return status == kCCSuccess ? out : nil
    }

    // AES-128-CCM (RFC 3610), nonce 12 byte, tag 4 byte, tanpa AAD.
    // Apple tidak menyediakan CCM, jadi dibangun di atas AES-ECB CommonCrypto.
    private static let tagLength = 4
    private static let lengthSize = 3 // 15 - nonce 12

    private static func counterBlock(nonce: Data, counter: Int) -> Data {
        var out = Data([UInt8(lengthSize - 1)])
        out.append(nonce)
        out.append(contentsOf: [UInt8((counter >> 16) & 0xFF),
                                UInt8((counter >> 8) & 0xFF),
                                UInt8(counter & 0xFF)])
        return out
    }

    private static func ccmTag(key: Data, nonce: Data, plaintext: [UInt8]) -> [UInt8]? {
        var b0 = Data([UInt8(((tagLength - 2) / 2) << 3 | (lengthSize - 1))])
        b0.append(nonce)
        b0.append(contentsOf: [UInt8((plaintext.count >> 16) & 0xFF),
                               UInt8((plaintext.count >> 8) & 0xFF),
                               UInt8(plaintext.count & 0xFF)])
        guard var mac = aesBlock(key: key, b0) else { return nil }
        var offset = 0
        while offset < plaintext.count {
            var block = mac
            let take = min(16, plaintext.count - offset)
            for j in 0..<take { block[j] ^= plaintext[offset + j] }
            guard let next = aesBlock(key: key, Data(block)) else { return nil }
            mac = next
            offset += 16
        }
        guard let s0 = aesBlock(key: key, counterBlock(nonce: nonce, counter: 0)) else { return nil }
        return (0..<tagLength).map { mac[$0] ^ s0[$0] }
    }

    private static func ccmKeystream(key: Data, nonce: Data, _ input: [UInt8]) -> Data? {
        var out = Data()
        var offset = 0
        var counter = 1
        while offset < input.count {
            guard let s = aesBlock(key: key, counterBlock(nonce: nonce, counter: counter)) else { return nil }
            let take = min(16, input.count - offset)
            for j in 0..<take { out.append(input[offset + j] ^ s[j]) }
            offset += 16
            counter += 1
        }
        return out
    }

    /// Hasil: ciphertext‖tag. Nil kalau kripto gagal (seharusnya tidak terjadi).
    static func ccmEncrypt(key: Data, nonce: Data, plaintext: Data) -> Data? {
        guard nonce.count == 12,
              let tag = ccmTag(key: key, nonce: nonce, plaintext: [UInt8](plaintext)),
              let body = ccmKeystream(key: key, nonce: nonce, [UInt8](plaintext))
        else { return nil }
        return body + Data(tag)
    }

    /// Nil kalau tag tidak cocok.
    static func ccmDecrypt(key: Data, nonce: Data, ciphertextAndTag: Data) -> Data? {
        let c = [UInt8](ciphertextAndTag)
        guard nonce.count == 12, c.count >= tagLength else { return nil }
        let bodyCount = c.count - tagLength
        guard let plain = ccmKeystream(key: key, nonce: nonce, Array(c[..<bodyCount])),
              let tag = ccmTag(key: key, nonce: nonce, plaintext: [UInt8](plain))
        else { return nil }
        var diff: UInt8 = 0
        for j in 0..<tagLength { diff |= tag[j] ^ c[bodyCount + j] }
        return diff == 0 ? plain : nil
    }
}

// MARK: - Auth + perintah

enum XiaomiAuth {
    /// CompanionDevice.device_type (field 1) di auth confirm langkah 3.
    /// Nilai enum dari dokumentasi publik Freeband (findings.md §4.4,
    /// merujuk skema protobuf publik): ANDROID=0, IOS=1, VELA=2,
    /// OTHER=15. Hanya 0/1 yang dipakai di sini. Ini identitas sesi
    /// yang diperkenalkan ulang tiap handshake; auth key + turunan
    /// kunci sesi (HKDF dari auth key + nonce) tidak bergantung padanya.
    enum CompanionDeviceType: UInt64 {
        case android = 0
        case iOS = 1

        var logLabel: String {
            switch self {
            case .android: return "Android (device_type=0, EKSPERIMEN)"
            case .iOS: return "iOS (device_type=1)"
            }
        }
    }

    struct SessionKeys {
        let decryptionKey: Data   // watch -> iPhone
        let encryptionKey: Data   // iPhone -> watch
        let decryptionNonce: Data // 4 byte
        let encryptionNonce: Data // 4 byte
    }

    /// Langkah 1: Command{type 1, subtype 26, account(3).appVerify(30){nonce(1)}}.
    static func nonceCommand(phoneNonce: Data) -> Data {
        var verify = PBWriter()
        verify.bytes(1, phoneNonce)
        var account = PBWriter()
        account.message(30, verify)
        var command = PBWriter()
        command.varint(1, 1)
        command.varint(2, 26)
        command.message(3, account)
        return command.data
    }

    /// Langkah 3: turunkan kunci sesi, verifikasi HMAC watch (nil = auth key
    /// salah), bangun Command{type 1, subtype 27, account.appConfirm(32)}.
    /// CompanionDevice: device_type (default iOS=1; Android=0 hanya
    /// untuk eksperimen gate install, lihat BLEManager), device_name,
    /// app_capability 0xFFFFFFFF, dienkripsi AES-CCM counter 0.
    /// Selain device_type, isi blob identik di kedua mode supaya
    /// perbandingan A/B bersih satu variabel.
    static func confirmCommand(authKey: Data, phoneNonce: Data,
                               watchNonce: Data, watchHmac: Data,
                               deviceName: String,
                               deviceType: CompanionDeviceType = .iOS) -> (command: Data, keys: SessionKeys)? {
        let okm = [UInt8](XiaomiCrypto.sessionKeyMaterial(authKey: authKey,
                                                          phoneNonce: phoneNonce,
                                                          watchNonce: watchNonce))
        guard okm.count == 64 else { return nil }
        let keys = SessionKeys(decryptionKey: Data(okm[0..<16]),
                               encryptionKey: Data(okm[16..<32]),
                               decryptionNonce: Data(okm[32..<36]),
                               encryptionNonce: Data(okm[36..<40]))
        guard XiaomiCrypto.hmacSHA256(key: keys.decryptionKey, watchNonce + phoneNonce) == watchHmac
        else { return nil }

        var companion = PBWriter()
        // Eksplisit juga untuk 0 (Android): PBWriter selalu menulis
        // field-nya, jadi watch menerima 08 00, bukan field absen.
        companion.varint(1, deviceType.rawValue) // device_type
        companion.string(3, deviceName)
        companion.varint(4, 0xFFFF_FFFF)

        let nonce = keys.encryptionNonce + Data(count: 8)
        guard let encryptedInfo = XiaomiCrypto.ccmEncrypt(key: keys.encryptionKey,
                                                          nonce: nonce,
                                                          plaintext: companion.data)
        else { return nil }

        var confirm = PBWriter()
        confirm.bytes(1, XiaomiCrypto.hmacSHA256(key: keys.encryptionKey, phoneNonce + watchNonce))
        confirm.bytes(2, encryptedInfo)
        var account = PBWriter()
        account.message(32, confirm)
        var command = PBWriter()
        command.varint(1, 1)
        command.varint(2, 27)
        command.message(3, account)
        return (command.data, keys)
    }

    /// Command{type 7, subtype 0}: notifikasi yang ditampilkan watch
    /// (termasuk getar). notification(9).notification2(3).notification3(1):
    /// package 1, appName 2, title 3, unknown4 4 (""), body 5,
    /// timestamp 6 "yyyyMMdd'T'HHmmss" lokal, id 7.
    static func notificationCommand(id: UInt32, appName: String,
                                    title: String, body: String,
                                    date: Date = Date()) -> Data {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyyMMdd'T'HHmmss"
        var n3 = PBWriter()
        n3.string(1, "com.fahrez.s1nav")
        n3.string(2, appName)
        n3.string(3, title)
        n3.string(4, "")
        n3.string(5, body)
        n3.string(6, format.string(from: date))
        n3.varint(7, UInt64(id))
        var n2 = PBWriter()
        n2.message(1, n3)
        var notification = PBWriter()
        notification.message(3, n2)
        var command = PBWriter()
        command.varint(1, 7)
        command.varint(2, 0)
        command.message(9, notification)
        return command.data
    }

    /// Command{type 2, subtype 18, system(4).findDevice(5)}: 0 mulai getar,
    /// 1 berhenti. Di S1 Active perintah ini di-ACK tapi watch tidak bergetar;
    /// di S1 reguler (fw 1.4.174) belum teruji dan BLEManager belum punya
    /// sender publik untuknya (findWatch() di sana adalah scan, bukan ini).
    /// Getar belokan yang terbukti = notifikasi Command 7/0 di atas;
    /// bucket <=50 m mengandalkan itu sebagai pulse sekali per bucket.
    static func findCommand(start: Bool) -> Data {
        var system = PBWriter()
        system.varint(5, start ? 0 : 1)
        var command = PBWriter()
        command.varint(1, 2)
        command.varint(2, 18)
        command.message(4, system)
        return command.data
    }
}

// MARK: - Channel BLE V1 (satu karakteristik)

/// Framing V1 per karakteristik (docs/BLE-V1.md Freeband bagian 5-8):
/// - Setiap write/notify diawali u16 chunk. chunk != 0 = potongan pesan
///   chunked nomor chunk. chunk == 0 = kontrol: byte berikutnya tipe.
///   0 = awal chunked (enc, jumlah potongan u16), 1 = ack chunked
///   (01 siap, 00 lengkap, 02 ditolak, 05 minta kirim ulang),
///   2 = pesan single-write (enc: 1 terenkripsi + ctr u16, 2 plain),
///   3 = ack single-write (0 diterima).
/// - Satu pesan keluar dalam penerbangan per karakteristik.
/// - Enkripsi AES-CCM: nonce = nonce4‖0‖counter u32 LE. Keluar memakai
///   counter pesan (mulai 1 setelah auth); masuk selalu counter 0.
struct XiaomiV1Channel {
    enum Event {
        case message(Data)
        case acknowledged(Bool)
        case undecryptable(Int)
        case unexpected(String)
    }

    struct Output {
        var writes: [Data] = []
        var events: [Event] = []
        mutating func append(_ other: Output) {
            writes += other.writes
            events += other.events
        }
    }

    var maxWrite: Int
    var keys: XiaomiAuth.SessionKeys?
    private(set) var encrypts = false
    private var counter: UInt16 = 1
    /// Channel upload 0055 (Mass, type 104 di stock): counter TIDAK
    /// dinaikkan, TIDAK ada prefix counter 2 byte, nonce counter selalu
    /// 0 untuk tiap segmen (analisis APK stock 27 Des: shouldCheckCounter
    /// hanya untuk type 101). Channel command 0052 tetap counter naik +
    /// prefix. Di 0.2.21 segmen 0055 terkirim dengan counter naik +
    /// prefix: framing V1 di-ack watch, tapi dekripsi gagal diam-diam
    /// sehingga tidak ada hasil install 20/2.
    var fixedCounterZero = false

    private enum InFlight {
        case single
        case chunked(body: [UInt8], sliceSize: Int)
    }
    private var queue: [Data] = []
    private var inFlight: InFlight?

    private var expectedSlices = 0
    private var incomingEncrypted = false
    private var slices: [Int: Data] = [:]

    init(maxWrite: Int = 244) { self.maxWrite = maxWrite }

    var isReceiving: Bool { expectedSlices > 0 }
    /// True kalau ada pesan keluar dalam penerbangan / antrean.
    var isBusy: Bool { inFlight != nil || !queue.isEmpty }
    /// Buang pesan antrean yang belum terkirim (bukan yang in-flight).
    mutating func dropQueued() -> Int {
        let count = queue.count
        queue = []
        return count
    }
    private var writeSize: Int { max(maxWrite, 20) }

    /// Watch menerima auth: mulai enkripsi, counter dari 1, buang antrean.
    mutating func authenticated() {
        encrypts = true
        counter = 1
        queue = []
        inFlight = nil
        expectedSlices = 0
        slices = [:]
    }

    mutating func send(_ message: Data) -> Output {
        // Antrean dibatasi: tidak boleh ada loop yang menumpuk pesan.
        guard queue.count < 16 else {
            var out = Output()
            out.events.append(.unexpected("antrean kirim penuh, pesan dibuang"))
            return out
        }
        queue.append(message)
        return sendNext()
    }

    mutating func receive(_ value: Data) -> Output {
        var out = Output()
        let b = [UInt8](value)
        guard b.count >= 3 else {
            out.events.append(.unexpected("nilai pendek \(b.count) byte"))
            return out
        }
        let chunk = Int(b[0]) | Int(b[1]) << 8
        if chunk != 0 {
            receiveSlice(chunk, Data(b[2...]), &out)
            return out
        }
        let type = b[2]
        guard type <= 3, b.count >= (type == 0 ? 6 : 4) else {
            out.events.append(.unexpected("kontrol tak dikenal \(b.count) byte"))
            return out
        }
        switch type {
        case 0:
            let count = Int(b[4]) | Int(b[5]) << 8
            guard count > 0, count <= 512 else {
                out.events.append(.unexpected("jumlah potongan tidak masuk akal: \(count)"))
                return out
            }
            incomingEncrypted = b[3] == 1
            expectedSlices = count
            slices = [:]
            out.writes.append(Data([0, 0, 1, 1]))
        case 1:
            chunkAcknowledgement(b[3], Array(b[4...]), &out)
        case 2:
            out.writes.append(Data([0, 0, 3, 0]))
            deliver(Data(b[4...]), encrypted: b[3] == 1, &out)
        default:
            guard case .single? = inFlight else {
                out.events.append(.unexpected("ack tanpa pesan single dalam penerbangan"))
                return out
            }
            inFlight = nil
            out.events.append(.acknowledged(b[3] == 0))
            out.append(sendNext())
        }
        return out
    }

    mutating func requestMissing() -> Output {
        var out = Output()
        guard expectedSlices > 0 else { return out }
        let missing = (1...expectedSlices).filter { slices[$0] == nil }
        guard !missing.isEmpty else { return out }
        var write = Data([0, 0, 1, 5])
        for index in missing.prefix(max(0, (writeSize - 4) / 2)) {
            write.append(Self.u16(index))
        }
        out.writes.append(write)
        return out
    }

    private mutating func sendNext() -> Output {
        var out = Output()
        guard inFlight == nil, !queue.isEmpty else { return out }
        let message = queue.removeFirst()
        var body = message
        var ctr: UInt16?
        if encrypts, let keys {
            if fixedCounterZero {
                // Mass 0055: nonce counter 0, tanpa prefix counter.
                let nonce = Self.ccmNonce(keys.encryptionNonce, counter: 0)
                if let encrypted = XiaomiCrypto.ccmEncrypt(key: keys.encryptionKey,
                                                           nonce: nonce, plaintext: message) {
                    body = encrypted
                }
            } else {
                ctr = counter
                let nonce = Self.ccmNonce(keys.encryptionNonce, counter: UInt32(counter))
                if let encrypted = XiaomiCrypto.ccmEncrypt(key: keys.encryptionKey,
                                                           nonce: nonce, plaintext: message) {
                    body = encrypted
                }
                counter &+= 1
            }
        }
        if !fixedCounterZero, body.count + 6 <= writeSize {
            var write = Data([0, 0, 2, ctr == nil ? 2 : 1])
            if let ctr { write.append(Self.u16(Int(ctr))) }
            write.append(body)
            inFlight = .single
            out.writes.append(write)
        } else {
            let whole = (ctr.map { [UInt8](Self.u16(Int($0))) } ?? []) + [UInt8](body)
            let sliceSize = writeSize - 2
            let count = (whole.count + sliceSize - 1) / sliceSize
            inFlight = .chunked(body: whole, sliceSize: sliceSize)
            out.writes.append(Data([0, 0, 0, (ctr == nil && !fixedCounterZero) ? 0 : 1]) + Self.u16(count))
        }
        return out
    }

    private mutating func chunkAcknowledgement(_ subtype: UInt8, _ rest: [UInt8], _ out: inout Output) {
        guard case .chunked(let body, let sliceSize)? = inFlight else {
            out.events.append(.unexpected("ack chunked tanpa pesan chunked dalam penerbangan"))
            return
        }
        let count = (body.count + sliceSize - 1) / sliceSize
        func slice(_ index: Int) -> Data {
            let start = (index - 1) * sliceSize
            return Self.u16(index) + Data(body[start..<min(start + sliceSize, body.count)])
        }
        switch subtype {
        case 1:
            for index in 1...count { out.writes.append(slice(index)) }
        case 0, 2:
            inFlight = nil
            out.events.append(.acknowledged(subtype == 0))
            out.append(sendNext())
        case 5:
            var wanted: [Int] = []
            var i = 0
            while i + 1 < rest.count {
                wanted.append(Int(rest[i]) | Int(rest[i + 1]) << 8)
                i += 2
            }
            for index in wanted where index >= 1 && index <= count {
                out.writes.append(slice(index))
            }
        default:
            out.events.append(.unexpected("ack chunked subtype \(subtype)"))
        }
    }

    private mutating func receiveSlice(_ index: Int, _ bytes: Data, _ out: inout Output) {
        guard expectedSlices > 0, index <= expectedSlices else {
            out.events.append(.unexpected("potongan \(index) di luar \(expectedSlices)"))
            return
        }
        slices[index] = bytes
        guard slices.count == expectedSlices else { return }
        out.writes.append(Data([0, 0, 1, 0]))
        var joined = Data()
        for i in 1...expectedSlices { joined.append(slices[i] ?? Data()) }
        expectedSlices = 0
        slices = [:]
        deliver(joined, encrypted: incomingEncrypted, chunked: true, &out)
    }

    private func deliver(_ body: Data, encrypted: Bool, chunked: Bool = false, _ out: inout Output) {
        guard encrypted else {
            out.events.append(.message(body))
            return
        }
        // Pesan chunked terenkripsi: keseluruhan diawali counter u16,
        // baru ciphertext+tag. Single-write masuk tidak membawa counter.
        let payload = chunked && body.count > 2 ? Data(body.dropFirst(2)) : body
        guard let keys,
              let plain = XiaomiCrypto.ccmDecrypt(
                key: keys.decryptionKey,
                nonce: Self.ccmNonce(keys.decryptionNonce, counter: 0),
                ciphertextAndTag: payload)
        else {
            out.events.append(.undecryptable(body.count))
            return
        }
        out.events.append(.message(plain))
    }

    static func ccmNonce(_ base: Data, counter: UInt32) -> Data {
        var out = Data(base)
        out.append(contentsOf: [0, 0, 0, 0])
        out.append(contentsOf: [UInt8(counter & 0xFF), UInt8((counter >> 8) & 0xFF),
                                UInt8((counter >> 16) & 0xFF), UInt8(counter >> 24)])
        return out
    }

    private static func u16(_ value: Int) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }
}
