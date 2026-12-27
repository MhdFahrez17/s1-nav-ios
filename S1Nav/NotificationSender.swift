import Foundation
import UserNotifications

/// Kebijakan anti-spam notifikasi navigasi ala BandNav: notifikasi
/// hanya dikirim saat manuver berganti atau jarak masuk bucket yang
/// lebih dekat (500/300/200/100/50/20 m). Bucket yang sama tidak
/// pernah dikirim ulang, dan jarak yang naik lagi (GPS jitter) tidak
/// memicu kirim ulang saat turun kembali ke bucket yang sudah terkirim.
/// Ini perbaikan bug lama: notifikasi yang sama berulang tiap ~10 detik.
struct NavNotificationPolicy {
    /// Ambang bucket jarak (meter), dari jauh ke dekat.
    static let thresholds: [Double] = [500, 300, 200, 100, 50, 20]
    /// Bucket <= ini dianggap "sebentar lagi": notifikasi masuk =
    /// getar pulse sekali di watch (Command 7/0 terbukti bergetar;
    /// find-device 2/18 belum terbukti di S1 reguler, lihat
    /// XiaomiAuth.findCommand).
    static let urgentThreshold: Double = 50
    /// Jeda minimum antar-kiriman bucket (manuver berganti boleh
    /// menembus jeda ini). Kiriman yang tertahan jeda TIDAK dicatat,
    /// jadi update GPS berikutnya tetap mengirim bucket itu.
    var minimumInterval: TimeInterval = 2.5

    enum Decision: Equatable {
        case send(bucket: Double?, urgent: Bool)
        case skip(reason: String)
    }

    private var lastStepKey: String?
    private var closestBucketRank: Int?
    private var lastSentAt: Date?

    /// Bucket untuk jarak: ambang terkecil yang masih >= jarak.
    /// > 500 m = nil (di luar bucket; hanya kiriman awal manuver).
    static func bucket(forDistance meters: Double) -> Double? {
        thresholds.last { meters <= $0 }
    }

    mutating func reset() {
        lastStepKey = nil
        closestBucketRank = nil
        lastSentAt = nil
    }

    /// `stepKey` identitas manuver yang sedang didekati (mis. id
    /// NavStep). Ganti key = manuver baru = selalu kirim.
    mutating func decide(stepKey: String, distanceMeters: Double,
                         now: Date = Date()) -> Decision {
        let bucket = Self.bucket(forDistance: distanceMeters)
        let rank = bucket.flatMap { Self.thresholds.firstIndex(of: $0) }
        let urgent = (bucket ?? .infinity) <= Self.urgentThreshold

        if stepKey != lastStepKey {
            lastStepKey = stepKey
            closestBucketRank = rank
            lastSentAt = now
            return .send(bucket: bucket, urgent: urgent)
        }
        guard let rank else {
            return .skip(reason: "masih >500 m, tunggu bucket 500")
        }
        if let closest = closestBucketRank, rank <= closest {
            return .skip(reason: "bucket \(Int(Self.thresholds[rank])) m sudah terkirim")
        }
        if let lastSentAt, now.timeIntervalSince(lastSentAt) < minimumInterval {
            return .skip(reason: "jeda minimum \(minimumInterval) dtk")
        }
        closestBucketRank = rank
        lastSentAt = now
        return .send(bucket: bucket, urgent: urgent)
    }
}

/// Jalur tahap 1: kirim petunjuk arah sebagai local notification iPhone.
/// Harapannya Mi Fitness meneruskan notifikasi app ini ke Watch S1
/// (sama seperti notifikasi app lain yang diizinkan di Mi Fitness).
/// Ini BUKAN koneksi langsung ke watch — lihat README untuk batasannya.
/// Jalur utama sekarang BLE langsung (BLEManager.sendTurnNotification);
/// format judul/isi di sini dipakai bersama kedua jalur.
enum NotificationSender {

    static func requestPermission() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

    /// Jarak untuk judul: bulat ke 10 m terdekat di bawah 1 km
    /// (83 -> "80 m", 47 -> "50 m"), km satu desimal di atasnya.
    static func titleDistance(_ meters: Double) -> String {
        if meters >= 1000 { return formatDistance(meters) }
        if meters < 5 { return "0 m" }
        let rounded = max(10, (meters / 10).rounded() * 10)
        return "\(Int(rounded)) m"
    }

    /// Format BandNav: judul = panah besar digandakan + jarak ke
    /// manuver ("⬅️⬅️ 80 m"), isi = instruksi/jalan + langkah
    /// sesudahnya. `distanceMeters` adalah jarak tersisa menuju
    /// manuver `step` (bukan panjang langkahnya).
    static func formatted(step: NavStep, distanceMeters: Double,
                          nextStep: NavStep?, style: ScreenStyle,
                          remainingMeters: Double,
                          urgent: Bool = false) -> (title: String, body: String) {
        let glyph = step.arrowEmoji
        let title = "\(glyph)\(glyph) \(titleDistance(distanceMeters))"
        var body = (urgent ? "Sebentar lagi: " : "") + step.instruction
        if let notice = step.notice, style == .lengkap {
            body += "\n\(notice)"
        }
        if let next = nextStep {
            body += "\nLalu \(next.arrowEmoji) \(titleDistance(next.distanceMeters)) — \(next.instruction)"
        }
        if style == .lengkap {
            body += "\nSisa \(formatDistance(remainingMeters))"
        }
        return (title, body)
    }

    /// Kompatibilitas pemanggil lama: jarak = panjang langkah itu sendiri.
    static func formatted(step: NavStep, nextStep: NavStep?, style: ScreenStyle,
                          remainingMeters: Double) -> (title: String, body: String) {
        formatted(step: step, distanceMeters: step.distanceMeters,
                  nextStep: nextStep, style: style,
                  remainingMeters: remainingMeters)
    }

    static func send(step: NavStep, nextStep: NavStep?, style: ScreenStyle,
                     remainingMeters: Double, vibrate: Bool) {
        let (title, body) = formatted(step: step, nextStep: nextStep, style: style,
                                      remainingMeters: remainingMeters)
        sendRaw(title: title, body: body, vibrate: vibrate)
    }

    static func sendTest(style: ScreenStyle, vibrate: Bool) {
        let dummy = NavStep(instruction: "Belok kanan ke Jl. Asia Afrika",
                            distanceMeters: 120, notice: nil)
        let next = NavStep(instruction: "Belok kiri ke Jl. Braga",
                           distanceMeters: 350, notice: nil)
        send(step: dummy, nextStep: next, style: style,
             remainingMeters: 1400, vibrate: vibrate)
    }

    /// Kirim judul/isi yang sudah diformat sebagai notifikasi lokal
    /// (fallback kalau BLE langsung belum auth). Identifier selalu
    /// unik per kiriman supaya watch/iOS tidak menyembunyikannya
    /// sebagai duplikat.
    static func sendRaw(title: String, body: String, vibrate: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        // Suara notifikasi = pemicu getar di watch lewat Mi Fitness.
        // Tanpa suara, watch biasanya tidak bergetar.
        content.sound = vibrate ? .default : nil
        content.interruptionLevel = .timeSensitive
        let request = UNNotificationRequest(
            identifier: "s1nav-\(UUID().uuidString)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        UNUserNotificationCenter.current().add(request)
    }
}
