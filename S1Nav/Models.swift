import Foundation
import MapKit

/// Gaya layar navigasi di watch, meniru pilihan di screenshot referensi.
enum ScreenStyle: String, CaseIterable, Identifiable {
    case lengkap = "Lengkap"
    case duaBelokan = "Dua belokan"
    case peta = "Peta"
    case dasbor = "Dasbor"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .lengkap: return "list.bullet.rectangle"
        case .duaBelokan: return "arrow.triangle.turn.up.right.diamond"
        case .peta: return "map"
        case .dasbor: return "gauge.with.dots.needle.33percent"
        }
    }

    var description: String {
        switch self {
        case .lengkap: return "Panah, jarak, nama jalan, dan langkah berikutnya"
        case .duaBelokan: return "Belokan ini dan belokan sesudahnya"
        case .peta: return "Butuh jalur BLE langsung (belum jalan, lihat README)"
        case .dasbor: return "Ringkas: panah besar + jarak + jalan"
        }
    }
}

enum TransportMode: String, CaseIterable, Identifiable {
    case jalanKaki = "Jalan kaki"
    case sepeda = "Sepeda"
    case mobil = "Mobil"

    var id: String { rawValue }

    var mkType: MKDirectionsTransportType {
        switch self {
        case .jalanKaki: return .walking
        case .sepeda: return .walking
        case .mobil: return .automobile
        }
    }
}

/// Jenis manuver belokan, diparsing dari teks instruksi MKDirections
/// (Bahasa Indonesia + Inggris). Urutan cek di `parse` penting:
/// bundaran/putar-balik/tajam/sedikit harus menang atas kiri/kanan polos,
/// mis. "putar balik ke kiri" adalah U-turn, bukan belok kiri.
enum Maneuver: Equatable {
    case straight
    case slightLeft, slightRight   // termasuk "keep left/right", "tetap di kiri"
    case left, right
    case sharpLeft, sharpRight
    case uTurnLeft, uTurnRight
    case roundabout
    case arrive

    /// Panah besar untuk judul notifikasi watch. Ditaruh paling depan
    /// dan digandakan di judul (lihat NotificationSender) supaya
    /// kebaca sekilas di layar kecil.
    var arrowGlyph: String {
        switch self {
        case .straight: return "⬆️"
        case .slightLeft: return "↖️"
        case .slightRight: return "↗️"
        case .left: return "⬅️"
        case .right: return "➡️"
        case .sharpLeft: return "↙️"
        case .sharpRight: return "↘️"
        case .uTurnLeft: return "↩️"
        case .uTurnRight: return "↪️"
        case .roundabout: return "🔄"
        case .arrive: return "🏁"
        }
    }

    /// Label ASCII untuk layar watch: font watch me-render emoji
    /// panah sebagai **** (terbukti di S1), jadi string ke watch
    /// WAJIB ASCII. Emoji arrowGlyph hanya untuk UI iPhone.
    var watchLabel: String {
        switch self {
        case .straight: return "^^ LURUS"
        case .slightLeft: return "< KIRI"
        case .slightRight: return "> KANAN"
        case .left: return "<< KIRI"
        case .right: return ">> KANAN"
        case .sharpLeft: return "<< KIRI tajam"
        case .sharpRight: return ">> KANAN tajam"
        case .uTurnLeft, .uTurnRight: return "U-TURN"
        case .roundabout: return "BUNDARAN"
        case .arrive: return "SAMPAI"
        }
    }

    /// Simbol SF untuk tampilan di iPhone.
    var sfSymbol: String {
        switch self {
        case .straight: return "arrow.up"
        case .slightLeft: return "arrow.up.left"
        case .slightRight: return "arrow.up.right"
        case .left: return "arrow.turn.up.left"
        case .right: return "arrow.turn.up.right"
        case .sharpLeft: return "arrow.turn.down.left"
        case .sharpRight: return "arrow.turn.down.right"
        case .uTurnLeft: return "arrow.uturn.up"
        case .uTurnRight: return "arrow.uturn.right"
        case .roundabout: return "arrow.triangle.2.circlepath"
        case .arrive: return "flag.checkered"
        }
    }

    static func parse(instruction: String) -> Maneuver {
        let t = instruction.lowercased()
        func has(_ words: [String]) -> Bool { words.contains { t.contains($0) } }
        // Arah yang disebut duluan menang kalau dua-duanya muncul
        // ("belok kiri lalu kanan" -> kiri).
        func firstDirection() -> Maneuver? {
            let leftAt = ["kiri", "left"].compactMap { t.range(of: $0)?.lowerBound }.min()
            let rightAt = ["kanan", "right"].compactMap { t.range(of: $0)?.lowerBound }.min()
            switch (leftAt, rightAt) {
            case let (l?, r?): return l < r ? .left : .right
            case (_?, nil): return .left
            case (nil, _?): return .right
            case (nil, nil): return nil
            }
        }

        if has(["tiba di", "sampai di tujuan", "arrive", "destination is",
                "tujuan berada", "you have arrived"]) {
            return .arrive
        }
        if has(["bundaran", "roundabout", "rotary", "traffic circle"]) {
            return .roundabout
        }
        if has(["putar balik", "balik arah", "u-turn", "uturn", "make a u"]) {
            return firstDirection() == .right ? .uTurnRight : .uTurnLeft
        }
        if has(["tajam", "sharp", "hard left", "hard right"]) {
            return firstDirection() == .right ? .sharpRight : .sharpLeft
        }
        if has(["sedikit", "slight", "agak", "condong", "bear left", "bear right",
                "keep left", "keep right", "tetap di kiri", "tetap di kanan",
                "jalur kiri", "jalur kanan", "stay left", "stay right"]) {
            return firstDirection() == .right ? .slightRight : .slightLeft
        }
        if let direction = firstDirection() { return direction }
        // "lurus/straight/lanjut/continue/head/menuju/ambil pintu keluar"
        // tanpa arah = jalan terus.
        return .straight
    }
}

/// Satu langkah belokan dari MKDirections, disederhanakan untuk ditampilkan/dikirim.
struct NavStep: Identifiable, Equatable {
    let id = UUID()
    let instruction: String
    let distanceMeters: Double
    let notice: String?

    var maneuver: Maneuver { Maneuver.parse(instruction: instruction) }
    var arrowSymbol: String { maneuver.sfSymbol }
    var arrowEmoji: String { maneuver.arrowGlyph }
    var watchLabel: String { maneuver.watchLabel }
}

func formatDistance(_ meters: Double) -> String {
    if meters < 1000 {
        return "\(Int(meters.rounded())) m"
    }
    let km = meters / 1000
    return String(format: "%.1f km", km).replacingOccurrences(of: ".", with: ",")
}


/// Terjemahkan instruksi MKDirections (sering Inggris walau locale ID)
/// ke Bahasa Indonesia, nama jalan dipertahankan. Urutan: frasa
/// panjang dulu supaya tidak tertimpa penggantian kata pendek.
func indonesianInstruction(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespaces)
    let phrases: [(String, String)] = [
        ("At the roundabout, turn right onto", "Di bundaran, belok kanan ke"),
        ("At the roundabout, turn left onto", "Di bundaran, belok kiri ke"),
        ("At the roundabout, continue straight onto", "Di bundaran, lurus ke"),
        ("At the roundabout, take the", "Di bundaran, ambil pintu keluar ke-"),
        ("exit onto", "menuju"),
        ("Make a U-turn", "Putar balik"),
        ("make a U-turn", "putar balik"),
        ("Turn sharp right onto", "Belok kanan tajam ke"),
        ("Turn sharp left onto", "Belok kiri tajam ke"),
        ("Turn slight right onto", "Belok kanan sedikit ke"),
        ("Turn slight left onto", "Belok kiri sedikit ke"),
        ("Turn right onto", "Belok kanan ke"),
        ("Turn left onto", "Belok kiri ke"),
        ("turn right onto", "belok kanan ke"),
        ("turn left onto", "belok kiri ke"),
        ("Keep right onto", "Tetap di kanan ke"),
        ("Keep left onto", "Tetap di kiri ke"),
        ("keep right", "tetap di kanan"),
        ("keep left", "tetap di kiri"),
        ("Bear right onto", "Condong kanan ke"),
        ("Bear left onto", "Condong kiri ke"),
        ("Continue straight onto", "Lurus terus ke"),
        ("Continue onto", "Lanjut ke"),
        ("Continue straight", "Lurus terus"),
        ("Head north on", "Menuju utara lewat"),
        ("Head south on", "Menuju selatan lewat"),
        ("Head east on", "Menuju timur lewat"),
        ("Head west on", "Menuju barat lewat"),
        ("Head northeast on", "Menuju timur laut lewat"),
        ("Head northwest on", "Menuju barat laut lewat"),
        ("Head southeast on", "Menuju tenggara lewat"),
        ("Head southwest on", "Menuju barat daya lewat"),
        ("Merge onto", "Gabung ke"),
        ("Take the exit onto", "Ambil pintu keluar menuju"),
        ("Take the ramp onto", "Ambil ramp menuju"),
        ("Destination is on your right", "Tujuan ada di sebelah kanan"),
        ("Destination is on your left", "Tujuan ada di sebelah kiri"),
        ("destination is on your right", "tujuan ada di sebelah kanan"),
        ("destination is on your left", "tujuan ada di sebelah kiri"),
        ("You have arrived", "Kamu sudah tiba"),
        ("Arrive at", "Tiba di"),
        ("onto", "ke"),
        ("toward", "menuju"),
    ]
    for (en, id) in phrases { s = s.replacingOccurrences(of: en, with: id) }
    return s
}
