import Foundation
import UserNotifications

/// Jalur tahap 1: kirim petunjuk arah sebagai local notification iPhone.
/// Harapannya Mi Fitness meneruskan notifikasi app ini ke Watch S1
/// (sama seperti notifikasi app lain yang diizinkan di Mi Fitness).
/// Ini BUKAN koneksi langsung ke watch — lihat README untuk batasannya.
enum NotificationSender {

    static func requestPermission() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

    /// Format judul/isi sesuai gaya layar yang dipilih.
    static func formatted(step: NavStep, nextStep: NavStep?, style: ScreenStyle,
                          remainingMeters: Double) -> (title: String, body: String) {
        let dist = formatDistance(step.distanceMeters)
        switch style {
        case .dasbor:
            return ("\(step.arrowEmoji) \(dist)", step.instruction)
        case .duaBelokan:
            var body = step.instruction
            if let next = nextStep {
                body += "\nLalu \(next.arrowEmoji) \(formatDistance(next.distanceMeters)) — \(next.instruction)"
            }
            return ("\(step.arrowEmoji) \(dist)", body)
        case .lengkap:
            return ("\(step.arrowEmoji) \(dist) • sisa \(formatDistance(remainingMeters))",
                    step.instruction + (step.notice.map { "\n\($0)" } ?? ""))
        case .peta:
            // Peta beneran tidak bisa lewat notifikasi teks.
            return ("\(step.arrowEmoji) \(dist)",
                    step.instruction + "\n(gaya Peta butuh BLE langsung, belum jalan)")
        }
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

    private static func sendRaw(title: String, body: String, vibrate: Bool) {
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
