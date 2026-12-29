import Compression
import CryptoKit
import Foundation

/// Install aplikasi .rpk ke Xiaomi Watch S1 lewat BLE langsung.
/// Protokol fakta dari docs/IOS-RPK-INSTALL-PROTOCOL.md (clean-room):
/// Command{20,1} prepare -> Command{22,0} data-upload type 64 ->
/// Mass buffer di karakteristik 0055 -> Command{20,2} hasil.
/// Type 32 (firmware) sengaja tidak pernah dikirim dari app ini.
struct RPKPackage {
    let name: String
    let package: String
    let versionCode: Int
    let data: Data

    var md5: Data { Data(Insecure.MD5.hash(data: data)) }

    /// Paket bawaan app, disimpan sebagai base64 .txt resource supaya
    /// ikut ter-push sebagai teks UTF-8.
    static func bundled(resource: String) -> RPKPackage? {
        guard let url = Bundle.main.url(forResource: resource, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              let data = Data(base64Encoded: text.filter { !$0.isWhitespace })
        else { return nil }
        return parse(data: data)
    }

    static func parse(data: Data) -> RPKPackage? {
        guard data.count > 100, data.count < 5_000_000,
              let manifest = ZipReader.file(named: "manifest.json", in: data),
              let json = try? JSONSerialization.jsonObject(with: manifest) as? [String: Any],
              let package = json["package"] as? String, !package.isEmpty
        else { return nil }
        let name = (json["name"] as? String) ?? package
        let versionCode = (json["versionCode"] as? NSNumber)?.intValue ?? 1
        // Paket S1 harus membawa wrapper liteWearable; tanpa itu watch
        // akan menolak / mengabaikannya.
        guard ZipReader.file(named: "entry-release-unsigned.bin", in: data) != nil,
              ZipReader.file(named: "key.txt", in: data) != nil
        else { return nil }
        return RPKPackage(name: name, package: package,
                          versionCode: versionCode, data: data)
    }

    /// Mass buffer: 00 | type64 | md5(16) | size u32LE | file | crc32 u32LE
    /// (CRC32 zlib atas semua byte sebelumnya).
    func massBuffer() -> Data { Self.massBuffer(fileType: 64, data: data) }

    static func massBuffer(fileType: UInt8, data: Data) -> Data {
        var buffer = Data([0, fileType])
        let md5 = Data(Insecure.MD5.hash(data: data))
        buffer.append(md5)
        buffer.append(Self.u32LE(UInt32(data.count)))
        buffer.append(data)
        buffer.append(Self.u32LE(CRC32.checksum(buffer)))
        return buffer
    }

    static func u32LE(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
              UInt8((value >> 16) & 0xFF), UInt8(value >> 24)])
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

/// Pembaca zip minimal: cari satu file berdasarkan nama (stored/deflate).
enum ZipReader {
    static func file(named target: String, in zip: Data) -> Data? {
        let b = [UInt8](zip)
        func u16(_ offset: Int) -> Int? {
            guard offset + 1 < b.count else { return nil }
            return Int(b[offset]) | Int(b[offset + 1]) << 8
        }
        func u32(_ offset: Int) -> Int? {
            guard offset + 3 < b.count else { return nil }
            return Int(b[offset]) | Int(b[offset + 1]) << 8
                | Int(b[offset + 2]) << 16 | Int(b[offset + 3]) << 24
        }
        // End of central directory: cari signature dari belakang.
        var eocd: Int?
        if b.count >= 22 {
            for i in stride(from: b.count - 22, through: max(0, b.count - 22 - 65536), by: -1) {
                if u32(i) == 0x06054B50 { eocd = i; break }
            }
        }
        guard let eocd, let count = u16(eocd + 10), var offset = u32(eocd + 16)
        else { return nil }
        for _ in 0..<count {
            guard u32(offset) == 0x02014B50,
                  let method = u16(offset + 10),
                  let compressedSize = u32(offset + 20),
                  let uncompressedSize = u32(offset + 24),
                  let nameLength = u16(offset + 28),
                  let extraLength = u16(offset + 30),
                  let commentLength = u16(offset + 32),
                  let localOffset = u32(offset + 42),
                  offset + 46 + nameLength <= b.count
            else { return nil }
            let name = String(bytes: b[(offset + 46)..<(offset + 46 + nameLength)],
                              encoding: .utf8) ?? ""
            if name == target {
                guard u32(localOffset) == 0x04034B50,
                      let localNameLength = u16(localOffset + 26),
                      let localExtraLength = u16(localOffset + 28)
                else { return nil }
                let start = localOffset + 30 + localNameLength + localExtraLength
                guard start + compressedSize <= b.count else { return nil }
                let compressed = Data(b[start..<(start + compressedSize)])
                switch method {
                case 0:
                    return compressed
                case 8:
                    return inflate(compressed, expectedSize: uncompressedSize)
                default:
                    return nil
                }
            }
            offset += 46 + nameLength + extraLength + commentLength
        }
        return nil
    }

    private static func inflate(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0, expectedSize < 10_000_000 else { return nil }
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.baseAddress!.assumingMemoryBound(to: UInt8.self), expectedSize,
                    src.baseAddress!.assumingMemoryBound(to: UInt8.self), data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else { return nil }
        return output
    }
}

/// Builder Command protobuf untuk RPK (type 20) + data upload (type 22).
enum RPKCommands {
    static func listApps() -> Data { command(type: 20, subtype: 0) }

    static func prepareInstall(_ package: RPKPackage) -> Data {
        var info = PBWriter()
        info.string(1, package.package)
        info.varint(2, UInt64(package.versionCode))
        info.varint(3, UInt64(package.data.count))
        // Bugreport Pad 28 Des: prepare stock persis 3 field ini
        // (payload 45B utk com.example.calculator); field nama 5
        // yang kita tambah sejak 0.2.43 dicabut, samakan stock.
        var rpk = PBWriter()
        rpk.message(2, info)
        return command(type: 20, subtype: 1, payloadField: 22, payload: rpk)
    }

    static func prepareUpload(_ package: RPKPackage) -> Data {
        prepareUpload(fileType: 64, md5: package.md5, size: package.data.count)
    }

    /// fileType 64 = RPK, 16 = watchface. Type 32 (firmware) tidak pernah
    /// dikirim dari app ini.
    static func prepareUpload(fileType: UInt64, md5: Data, size: Int, compressMode: UInt64? = nil) -> Data {
        var request = PBWriter()
        request.varint(1, fileType)
        request.bytes(2, md5)
        request.varint(3, UInt64(size))
        if let compressMode { request.varint(4, compressMode) }
        var upload = PBWriter()
        upload.message(1, request)
        return command(type: 22, subtype: 0, payloadField: 24, payload: upload)
    }

    /// Watchface install prepare Command{4,4}: watchface(6).
    /// watchfaceInstallStart(6){id=1, size=2}. Belum terverifikasi di S1.
    static func prepareWatchface(id: String, size: Int) -> Data {
        var start = PBWriter()
        start.string(1, id)
        start.varint(2, UInt64(size))
        var watchface = PBWriter()
        watchface.message(6, start)
        return command(type: 4, subtype: 4, payloadField: 6, payload: watchface)
    }

    // Refresh launcher: perintah read-only yang stock/Gadgetbridge
    // kirim saat sync (info sistem, display items, daftar watchface).
    static func systemInfo() -> Data { command(type: 2, subtype: 2) }
    static func systemCommand(subtype: UInt64) -> Data { command(type: 2, subtype: subtype) }
    static func displayItems() -> Data { command(type: 2, subtype: 29) }

    /// App layout (bugreport Pad 28 Des): stock get 2/31 bare,
    /// lalu set 2/41 payload 17B saat "AppLayout Select Item 0"
    /// sebelum install katalog yang ikonnya muncul. Field layout
    /// di dalam system(4) belum diketahui; balasan 2/31 dibaca
    /// BLEManager lalu field yang sama di-echo ke 2/41 layout 0.
    static func getAppLayout() -> Data { command(type: 2, subtype: 31) }
    static func setAppLayout(systemField: Int, layout: UInt64 = 0) -> Data {
        var inner = PBWriter(); inner.varint(1, layout)
        var system = PBWriter(); system.message(systemField, inner)
        return command(type: 2, subtype: 41, payloadField: 4, payload: system)
    }

    /// Satu entri menu watch (Gadgetbridge xiaomi.proto):
    /// DisplayItem{code=1, name=2, disabled=3, isSettings=4,
    /// unknown5=5 (selalu 1), inMoreSection=6}.
    struct DisplayItem {
        var code: String
        var name: String
        var disabled: Bool
        var isSettings: Bool
        var unknown5: UInt64
        var inMoreSection: Bool
    }

    /// SET display items 2/30 (Gadgetbridge CMD_DISPLAY_ITEMS_SET):
    /// Command{2,30}.system(4).displayItems(10).displayItem(1)[]
    static func setDisplayItems(_ items: [DisplayItem]) -> Data {
        var list = PBWriter()
        for item in items {
            var entry = PBWriter()
            entry.string(1, item.code)
            entry.string(2, item.name)
            if item.disabled { entry.varint(3, 1) }
            if item.isSettings { entry.varint(4, 1) }
            entry.varint(5, item.unknown5 == 0 ? 1 : item.unknown5)
            if item.inMoreSection { entry.varint(6, 1) }
            list.message(1, entry)
        }
        var system = PBWriter(); system.message(10, list)
        return command(type: 2, subtype: 30, payloadField: 4, payload: system)
    }
    static func listWatchfaces() -> Data { command(type: 4, subtype: 0) }
    /// Gadgetbridge/proto: watchface(6).watchfaceId(2) string LANGSUNG.
    /// Versi lama membungkus id sebagai message(2){string(1)} — salah
    /// bentuk, watch mengabaikan set/delete (rescue 0.2.58/59 gagal).
    static func deleteWatchface(id: String) -> Data {
        var face = PBWriter(); face.string(2, id)
        return command(type: 4, subtype: 2, payloadField: 6, payload: face)
    }
    static func rawCommand(type: UInt64, subtype: UInt64) -> Data {
        command(type: type, subtype: subtype)
    }
    static func setWatchface(id: String) -> Data {
        var face = PBWriter(); face.string(2, id)
        return command(type: 4, subtype: 1, payloadField: 6, payload: face)
    }
    /// Launch 20/4 (AstroBox): rpk(22).launch_info(6).
    /// {basic_info=1{package=1, sha=2}, uri=2}
    static func launchApp(package: String, sha: Data, query: String = "") -> Data {
        var basic = PBWriter(); basic.string(1, package); basic.bytes(2, sha)
        var launch = PBWriter(); launch.message(1, basic)
        launch.string(2, "hap://app/\(package)/Demo" + (query.isEmpty ? "" : "?\(query)"))
        var rpk = PBWriter(); rpk.message(6, launch)
        return command(type: 20, subtype: 4, payloadField: 22, payload: rpk)
    }

    /// Pesan ke app watch (interconnect): 20/8 SEND_PHONE_MESSAGE,
    /// rpk(22).message_content(9){basic_info(1){package=1,sha=2},
    /// content(2)=bytes}. AstroBox pb wear_thirdparty_app.proto +
    /// Gadgetbridge #7204 (20/4 launch, 20/6 status request,
    /// 20/8 message, 20/7 status sync). Belum terbukti di S1 reguler.
    static func phoneMessage(package: String, sha: Data, content: Data) -> Data {
        var basic = PBWriter(); basic.string(1, package); basic.bytes(2, sha)
        var msg = PBWriter(); msg.message(1, basic); msg.bytes(2, content)
        var rpk = PBWriter(); rpk.message(9, msg)
        return command(type: 20, subtype: 8, payloadField: 22, payload: rpk)
    }

    /// 20/7 SYNC_PHONE_APP_STATUS: rpk(22).app_status(8)
    /// {basic_info(1), status(2)=1 CONNECTED}. Jawaban 20/6.
    static func syncPhoneAppStatus(package: String, sha: Data, status: UInt64 = 1) -> Data {
        var basic = PBWriter(); basic.string(1, package); basic.bytes(2, sha)
        var st = PBWriter(); st.message(1, basic); st.varint(2, status)
        var rpk = PBWriter(); rpk.message(8, st)
        return command(type: 20, subtype: 7, payloadField: 22, payload: rpk)
    }

    /// 20/5 SYNC_PERMISSION_INFO (lever ikon): rpk(22).
    /// permission_info_list(7){basic_info(1), grant_permissions(2)[]}.
    /// Hipotesis: launcher hanya menampilkan app yang permission +
    /// status phone-app-nya tersync. Belum terbukti.
    static func syncPermissionInfo(package: String, sha: Data) -> Data {
        var basic = PBWriter(); basic.string(1, package); basic.bytes(2, sha)
        var perm = PBWriter(); perm.message(1, basic)
        for v: UInt64 in [1, 2, 3, 4, 5] { perm.varint(2, v) }
        var rpk = PBWriter(); rpk.message(7, perm)
        return command(type: 20, subtype: 5, payloadField: 22, payload: rpk)
    }

    static func deleteApp(package: String, sha: Data) -> Data {
        var del = PBWriter()
        del.string(1, package)
        del.bytes(2, sha)
        var rpk = PBWriter()
        rpk.message(5, del)
        return command(type: 20, subtype: 3, payloadField: 22, payload: rpk)
    }

    /// Musik: metadata Command{18,11}, payload field 20 (media),
    /// field 8 -> {1: song{1:id=md5 bytes mentah,2:name=judul tanpa
    /// ekstensi,3:size,4:durationDetik,5:album,6:artist}}.
    /// Dex stock (MusicPushImpl.preSendFile + proto writeTo):
    /// md5 = MD5Util.getFileMD5Bytes (16 byte, bukan hex), name =
    /// MediaStore title (bukan nama file), duration = bean ms/1000,
    /// album/artist null -> "". Serialisasi nano MENGHILANGKAN
    /// duration 0 dan album/artist kosong — ikuti persis, jangan
    /// kirim field kosong eksplisit.
    /// File dikirim Mass type 52 (3*16+4, MassDataSender
    /// getDataTypeByte) lewat prepare 22/0 yang sama seperti RPK.
    static func musicPrepare(md5: Data, name: String, size: Int,
                             durationSec: Int, album: String = "",
                             artist: String = "") -> Data {
        var song = PBWriter()
        song.bytes(1, md5); song.string(2, name)
        song.varint(3, UInt64(size))
        if durationSec > 0 { song.varint(4, UInt64(durationSec)) }
        if !album.isEmpty { song.string(5, album) }
        if !artist.isEmpty { song.string(6, artist) }
        var wrap = PBWriter(); wrap.message(1, song)
        var media = PBWriter(); media.message(8, wrap)
        return command(type: 18, subtype: 11, payloadField: 20, payload: media)
    }
    static func musicConfig() -> Data { command(type: 18, subtype: 3) }
    static func musicList(page: Int = 0) -> Data {
        var q = PBWriter(); q.varint(1, UInt64(page))
        var media = PBWriter(); media.message(6, q)
        return command(type: 18, subtype: 10, payloadField: 20, payload: media)
    }

    private static func command(type: UInt64, subtype: UInt64,
                                payloadField: Int? = nil,
                                payload: PBWriter? = nil) -> Data {
        var command = PBWriter()
        command.varint(1, type)
        command.varint(2, subtype)
        if let payloadField, let payload {
            command.message(payloadField, payload)
        }
        return command.data
    }
}
