import SwiftUI

/// Layar "Pengaturan band > Tampilan", meniru screenshot referensi:
/// 4 gaya layar + toggle matikan notifikasi + getar menjelang belok.
struct SettingsView: View {
    @EnvironmentObject var nav: NavigationManager
    @State private var savedMessage = ""
    @State private var permissionMessage = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("GAYA LAYAR")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())],
                              spacing: 12) {
                        ForEach(ScreenStyle.allCases) { style in
                            styleCard(style)
                        }
                    }

                    if !savedMessage.isEmpty {
                        Text(savedMessage)
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }

                    Text(nav.screenStyle.description)
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Divider()

                    Toggle(isOn: $nav.muteNotifications) {
                        VStack(alignment: .leading) {
                            Text("Matikan notifikasi")
                            Text("Petunjuk arah tidak dikirim ke watch selama navigasi")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $nav.vibrateBeforeTurn) {
                        VStack(alignment: .leading) {
                            Text("Getar menjelang belok")
                            Text("Notifikasi petunjuk arah berbunyi supaya watch bergetar")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }

                    Divider()

                    Button {
                        Task {
                            let ok = await NotificationSender.requestPermission()
                            permissionMessage = ok
                                ? "Izin notifikasi diberikan."
                                : "Izin notifikasi ditolak. Aktifkan di Pengaturan iPhone > S1 Nav > Notifikasi."
                            if ok {
                                NotificationSender.sendTest(style: nav.screenStyle,
                                                            vibrate: nav.vibrateBeforeTurn)
                            }
                        }
                    } label: {
                        Label("Tes kirim ke watch", systemImage: "paperplane")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    if !permissionMessage.isEmpty {
                        Text(permissionMessage).font(.footnote).foregroundStyle(.secondary)
                    }

                    Text("Tes ini mengirim notifikasi contoh (<< KIRI / >> KANAN + jarak + jalan). " +
                         "Supaya sampai ke Watch S1: buka Mi Fitness > perangkat > " +
                         "Notifikasi aplikasi, lalu izinkan notifikasi dari S1 Nav. " +
                         "Kalau notifikasi muncul di iPhone tapi tidak di watch, " +
                         "cek izin itu dan pastikan watch terhubung ke Mi Fitness.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding()
            }
            .navigationTitle("Tampilan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack {
                        Text("Pengaturan band").font(.caption).foregroundStyle(.secondary)
                        Text("Tampilan").font(.headline)
                    }
                }
            }
        }
    }

    private func styleCard(_ style: ScreenStyle) -> some View {
        let selected = nav.screenStyle == style
        return Button {
            nav.screenStyle = style
            savedMessage = "Gaya \(style.rawValue) tersimpan"
        } label: {
            VStack(spacing: 8) {
                Image(systemName: style.icon)
                    .font(.system(size: 30))
                Text(style.rawValue)
                    .font(.subheadline.bold())
                // Pratinjau mini isi layar watch untuk gaya ini
                Text(previewText(style))
                    .font(.caption2)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 130)
            .padding(10)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(selected ? Color.blue : Color.clear, lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    private func previewText(_ style: ScreenStyle) -> String {
        switch style {
        case .lengkap: return ">> KANAN 120 m - sisa 1,4 km\nBelok kanan ke\nJl. Asia Afrika"
        case .duaBelokan: return ">> KANAN 120 m\nBelok kanan...\nLalu << KIRI 350 m"
        case .peta: return "🗺️ peta rute\n(butuh BLE\nlangsung)"
        case .dasbor: return ">> KANAN 120 m\nBelok kanan ke\nJl. Asia Afrika"
        }
    }
}
