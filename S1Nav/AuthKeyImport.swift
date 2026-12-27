import Foundation
import SQLite3

/// Import auth key dari folder Mi Fitness di Files iPhone.
///
/// Fakta format (Freeband, MIT, docs/findings bagian 7): di dalam folder
/// Mi Fitness ada `.../VirtualDevice_registerList/manifest.sqlite`
/// (cache YYKVStorage). Entri `registerList_*` berisi binary plist /
/// keyed archive dengan field `encryptKey` (32 hex). Nilai bisa inline
/// (`inline_data`) atau di file `data/<filename>` di sebelah manifest.
///
/// Key hanya dibaca di iPhone ini dan disimpan ke Keychain oleh pemanggil.
/// Tidak pernah ditampilkan utuh, tidak pernah dikirim ke mana pun.
enum AuthKeyImport {
    struct FoundKey: Identifiable {
        let id = UUID()
        let deviceName: String
        let hex: String
        /// Untuk UI: hanya 4 karakter terakhir, sisanya disamarkan.
        var masked: String { "••••••••" + String(hex.suffix(4)) }
    }

    enum Failure: LocalizedError {
        case noManifest
        case unreadable(String)
        case noKeys(String)

        var errorDescription: String? {
            switch self {
            case .noManifest:
                return "Tidak ada VirtualDevice_registerList/manifest.sqlite di folder yang dipilih. Pilih folder Mi Fitness (Files > On My iPhone > Mi Fitness)."
            case .unreadable(let why):
                return "manifest.sqlite tidak bisa dibaca: \(why)"
            case .noKeys(let detail):
                return "encryptKey tidak ketemu. Detail: \(detail)"
            }
        }
    }

    /// Terima folder Mi Fitness (atau folder di atas manifest, atau file
    /// manifest.sqlite itu sendiri). Kembalikan semua key perangkat yang
    /// ketemu, tanpa duplikat.
    static func load(from url: URL) throws -> [FoundKey] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var manifests: [URL] = []
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            if let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) {
                while let file = walker.nextObject() as? URL {
                    if file.lastPathComponent == "manifest.sqlite",
                       file.deletingLastPathComponent().lastPathComponent == "VirtualDevice_registerList" {
                        manifests.append(file)
                    }
                }
            }
        } else if url.lastPathComponent == "manifest.sqlite" {
            manifests = [url]
        }
        guard !manifests.isEmpty else { throw Failure.noManifest }

        var found: [FoundKey] = []
        var notes: [String] = []
        for manifest in manifests {
            let (keys, note) = try readManifest(manifest)
            notes.append(note)
            for key in keys where !found.contains(where: { $0.hex == key.hex }) {
                found.append(key)
            }
        }
        guard !found.isEmpty else {
            throw Failure.noKeys("\(manifests.count) manifest; " + notes.joined(separator: " | "))
        }
        return found
    }

    private static func readManifest(_ manifest: URL) throws -> ([FoundKey], String) {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        for suffix in ["", "-wal", "-shm"] {
            let source = URL(fileURLWithPath: manifest.path + suffix)
            if fm.fileExists(atPath: source.path) {
                try fm.copyItem(at: source,
                                to: work.appendingPathComponent("manifest.sqlite" + suffix))
            }
        }

        var db: OpaquePointer?
        let path = work.appendingPathComponent("manifest.sqlite").path
        guard sqlite3_open(path, &db) == SQLITE_OK else {
            let why = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite open gagal"
            if let db { sqlite3_close(db) }
            throw Failure.unreadable(why)
        }
        defer { sqlite3_close(db) }

        func rows(_ sql: String) throws -> [[Any?]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw Failure.unreadable(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(statement) }
            var out: [[Any?]] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                out.append((0..<sqlite3_column_count(statement)).map { i -> Any? in
                    switch sqlite3_column_type(statement, i) {
                    case SQLITE_TEXT:
                        return sqlite3_column_text(statement, i).map { String(cString: $0) }
                    case SQLITE_BLOB:
                        guard let bytes = sqlite3_column_blob(statement, i) else { return Data() }
                        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, i)))
                    case SQLITE_INTEGER:
                        return Int(sqlite3_column_int64(statement, i))
                    default:
                        return nil
                    }
                })
            }
            return out
        }

        let entries = try rows("select key, inline_data, filename from manifest where key like 'registerList%'")
        guard !entries.isEmpty else {
            let names = try rows("select key from manifest limit 15").compactMap { $0[0] as? String }
            return ([], "tidak ada entri registerList; entri: \(names.joined(separator: ","))")
        }

        var keys: [FoundKey] = []
        var notes: [String] = []
        for entry in entries {
            let name = entry[0] as? String ?? "?"
            var blob = entry[1] as? Data ?? Data()
            var source = "inline \(blob.count)B"
            if blob.isEmpty, let file = entry[2] as? String, !file.isEmpty {
                let fileURL = manifest.deletingLastPathComponent()
                    .appendingPathComponent("data").appendingPathComponent(file)
                blob = (try? Data(contentsOf: fileURL)) ?? Data()
                source = "data/ \(blob.count)B"
            }
            let parsed = parseRegisterList(blob)
            keys += parsed
            notes.append("\(name): \(source), key=\(parsed.count)")
        }
        return (keys, notes.joined(separator: "; "))
    }

    /// Cari dictionary berisi encryptKey di keyed archive ($objects),
    /// plist biasa, atau JSON. Nama/MAC perangkat tidak disimpan/ditampilkan
    /// kecuali nama untuk memilih key yang benar.
    static func parseRegisterList(_ blob: Data) -> [FoundKey] {
        let root = (try? PropertyListSerialization.propertyList(from: blob, format: nil))
            ?? (try? JSONSerialization.jsonObject(with: blob))
        guard let root else { return [] }

        let objects = (root as? [String: Any])?["$objects"] as? [Any]
        func deref(_ value: Any?) -> Any? {
            guard let value else { return nil }
            if let objects, let index = uidIndex(value) {
                guard index < objects.count, (objects[index] as? String) != "$null" else { return nil }
                return objects[index]
            }
            return value
        }
        func text(_ value: Any?) -> String? {
            switch deref(value) {
            case let s as String:
                return s
            case let d as Data:
                return d.map { String(format: "%02x", $0) }.joined()
            case let wrapped as [String: Any]:
                return text(wrapped["NS.string"]) ?? text(wrapped["NS.bytes"]) ?? text(wrapped["NS.data"])
            default:
                return nil
            }
        }

        var dictionaries: [[String: Any]] = []
        if let objects {
            for case let object as [String: Any] in objects {
                if let names = object["NS.keys"] as? [Any],
                   let values = object["NS.objects"] as? [Any] {
                    var dict: [String: Any] = [:]
                    for (name, value) in zip(names, values) {
                        if let name = text(name) { dict[name] = value }
                    }
                    dictionaries.append(dict)
                } else {
                    dictionaries.append(object)
                }
            }
        } else {
            func walk(_ node: Any) {
                if let dict = node as? [String: Any] {
                    dictionaries.append(dict)
                    dict.values.forEach(walk)
                } else if let list = node as? [Any] {
                    list.forEach(walk)
                }
            }
            walk(root)
        }

        var keys: [FoundKey] = []
        for dict in dictionaries {
            guard let field = dict.keys.first(where: {
                $0.lowercased().replacingOccurrences(of: "_", with: "") == "encryptkey"
            }), var hex = text(dict[field])?.lowercased() else { continue }
            if hex.hasPrefix("0x") { hex.removeFirst(2) }
            guard hex.count == 32, hex.allSatisfy(\.isHexDigit) else { continue }
            let name = text(dict["name"]) ?? text(dict["deviceName"]) ?? "Perangkat Xiaomi"
            if !keys.contains(where: { $0.hex == hex }) {
                keys.append(FoundKey(deviceName: name, hex: hex))
            }
        }
        return keys
    }

    /// Referensi NSKeyedArchiver tampil sebagai CFKeyedArchiverUID;
    /// indeksnya hanya terbaca dari deskripsinya.
    private static func uidIndex(_ value: Any) -> Int? {
        let description = String(describing: value)
        guard description.contains("CFKeyedArchiverUID"),
              let range = description.range(of: #"value = (\d+)"#, options: .regularExpression)
        else { return nil }
        return Int(description[range].dropFirst("value = ".count))
    }
}
