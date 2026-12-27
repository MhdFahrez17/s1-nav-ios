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

/// Satu langkah belokan dari MKDirections, disederhanakan untuk ditampilkan/dikirim.
struct NavStep: Identifiable, Equatable {
    let id = UUID()
    let instruction: String
    let distanceMeters: Double
    let notice: String?

    var arrowSymbol: String {
        let t = instruction.lowercased()
        if t.contains("kiri") || t.contains("left") { return "arrow.turn.up.left" }
        if t.contains("kanan") || t.contains("right") { return "arrow.turn.up.right" }
        if t.contains("putar balik") || t.contains("u-turn") { return "arrow.uturn.up" }
        if t.contains("tiba") || t.contains("sampai") || t.contains("arrive") { return "flag.checkered" }
        return "arrow.up"
    }

    var arrowEmoji: String {
        switch arrowSymbol {
        case "arrow.turn.up.left": return "⬅️"
        case "arrow.turn.up.right": return "➡️"
        case "arrow.uturn.up": return "↩️"
        case "flag.checkered": return "🏁"
        default: return "⬆️"
        }
    }
}

func formatDistance(_ meters: Double) -> String {
    if meters < 1000 {
        return "\(Int(meters.rounded())) m"
    }
    let km = meters / 1000
    return String(format: "%.1f km", km).replacingOccurrences(of: ".", with: ",")
}
