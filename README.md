# S1 Nav — prototipe navigasi iPhone → Xiaomi Watch S1

App iOS (SwiftUI) yang meniru ide postingan Threads @agusnnugraha
(app custom hasil Claude buat Mi Band 8 Pro pairing iOS, dengan pengaturan
tampilan navigasi: gaya layar Lengkap / Dua belokan / Peta / Dasbor,
toggle matikan notifikasi + getar menjelang belok) — versi ini untuk
**Xiaomi Watch S1 yang pairing ke iPhone**.

> ⚠️ Ini **source project**, bukan file `.ipa` jadi. Mesin pembuatnya Linux,
> tidak ada Xcode, jadi app ini belum pernah di-build. Kamu perlu build
> sendiri di Mac (Xcode) atau sideload. Lihat "Cara build" di bawah.

## Status jujur: yang jalan vs belum

| Bagian | Status |
|---|---|
| Layar Pengaturan band > Tampilan (4 gaya layar, tersimpan, toggle matikan notifikasi, toggle getar menjelang belok) | ✅ Ditulis lengkap, dark mode mirip screenshot |
| Cari tujuan + rute jalan kaki/sepeda/mobil (MapKit/MKDirections) | ✅ Ditulis lengkap |
| Langkah belokan berikutnya + jarak, ikut posisi GPS | ✅ Ditulis (kemajuan langkah kasar: dekat titik akhir langkah < 30 m) |
| Mode simulasi rute (tes tanpa jalan) | ✅ Ditulis, langkah maju tiap 6 detik / tombol manual |
| **Tahap 1**: kirim petunjuk arah sebagai notifikasi iPhone, diteruskan Mi Fitness ke watch | ✅ Ditulis + tombol "Tes kirim ke watch". **Perlu diverifikasi di iPhone/watch kamu** (lihat cara tes) |
| **Tahap 2**: BLE langsung — scan service FE95, daftar device, connect, discover service/karakteristik, log | ✅ Kerangka jalan |
| **Tahap 2**: auth handshake + enkripsi Xiaomi protobuf | ❌ **Belum diimplementasikan** (lihat alasan di bawah) |
| **Tahap 2**: kirim notifikasi/getar lewat BLE langsung, gaya layar Peta beneran | ❌ Belum, tergantung handshake |
| Auth key disimpan lokal di Keychain, validasi format 32 hex | ✅ Ditulis |

### Kenapa handshake BLE belum dibuat

Watch S1 adalah perangkat "Xiaomi protobuf": komunikasinya pakai protobuf
terenkripsi di atas BLE service `0xFE95`, dan butuh **auth key** 16 byte
(32 karakter hex) dari pairing server Mi Fitness. Gadgetbridge (Android)
sudah mendukung Watch S1 secara eksperimental, termasuk auth/encryption dan
"navigation instructions, sent as notifications" — tapi Gadgetbridge
berlisensi **AGPL**, jadi kodenya tidak disalin ke project ini. Xiaomi tidak
mempublikasikan dokumentasi protokolnya. Menulis handshake sendiri butuh
capture trafik pairing (mis. BTSnoop log dari Android) lalu reverse
engineering urutan pesannya — TODO spesifiknya ada di komentar
`S1Nav/BLEManager.swift`.

Catatan lain dari Gadgetbridge: sebagian perangkat Xiaomi mendukung BLE dan
Bluetooth Classic tergantung firmware; kalau FE95 tidak muncul di scan,
kemungkinan watch sedang terhubung ke Mi Fitness (perangkat BLE umumnya
hanya melayani satu koneksi) atau firmware-nya memakai Classic.

## Cara build / sideload

Butuh Mac dengan Xcode 15+ (target iOS 16+):

1. Buka `S1Nav.xcodeproj` di Xcode.
2. Pilih target **S1Nav** > Signing & Capabilities > pilih Team kamu
   (Apple ID gratis cukup untuk tes di iPhone sendiri, app berlaku 7 hari
   lalu perlu di-install ulang). Kalau bundle ID `com.fahrez.s1nav` bentrok,
   ganti sedikit.
3. Colok iPhone, pilih device-nya, tekan Run (▶).
4. Di iPhone: Pengaturan > Umum > VPN & Pengelolaan Perangkat > percayai
   sertifikat developer kamu kalau diminta.

Alternatif tanpa Mac: build `.ipa` lewat layanan CI (mis. GitHub Actions
macOS runner) lalu sideload pakai AltStore/SideStore. Itu di luar cakupan
prototipe ini dan tetap butuh Apple ID kamu sendiri.

## Cara tes tahap 1 (langkah pertama yang harus kamu coba)

1. Install app, buka tab **Pengaturan band**.
2. Pilih gaya layar (coba **Dasbor** dulu), pastikan "Matikan notifikasi"
   mati dan "Getar menjelang belok" nyala.
3. Di **Mi Fitness**: perangkat Watch S1 > Notifikasi aplikasi > izinkan
   notifikasi dari **S1 Nav**. (Kalau S1 Nav belum muncul di daftar,
   kirim satu notifikasi tes dulu dari app, lalu cek lagi daftarnya.)
4. Balik ke S1 Nav, tekan **"Tes kirim ke watch"**, izinkan notifikasi.
5. Dalam ~1 detik notifikasi contoh muncul di iPhone. **Yang mau dibuktikan:
   notifikasi yang sama muncul + watch bergetar.** Kalau muncul di iPhone
   tapi tidak di watch: cek izin di langkah 3, pastikan watch terhubung ke
   Mi Fitness, dan mode Jangan Ganggu di watch mati.
6. Kalau tes lolos: tab **Navigasi** > cari tujuan > pilih mode > tap hasil
   pencarian > **Mulai simulasi** buat tes di tempat (petunjuk arah terkirim
   tiap langkah), atau **Mulai navigasi** buat jalan beneran.

Batasan tahap 1: ini notifikasi teks biasa. Watch menampilkannya seperti
notifikasi app lain (tidak ada layar navigasi khusus, tidak ada peta),
dan getar mengikuti pengaturan notifikasi Mi Fitness. Gaya "Peta" karena itu
hanya teks + catatan sampai tahap 2 beres.

## Auth key: cara dapat yang aman (untuk tahap 2 nanti)

- Auth key **jangan pernah dikirim lewat chat** ke siapa pun, termasuk ke Ben.
  App ini menerimanya lewat input lokal di iPhone dan menyimpannya di Keychain.
- **Jangan unpair / factory reset watch dari Mi Fitness** — key bisa berubah
  atau hilang, dan pairing ulang menghasilkan key baru.
- Cara resmi komunitas (rujuk Gadgetbridge, halaman "Huami/Xiaomi server
  pairing"): key tersimpan di server Xiaomi/Huami atau di data app Mi Fitness
  Android. Tool publik seperti `huami-token` mengambilnya dengan login akun
  Xiaomi kamu sendiri di komputer kamu sendiri. Baca panduannya di
  https://gadgetbridge.org/basics/pairing/huami-xiaomi-server/ dan putuskan
  sendiri — memasukkan password akun Xiaomi ke tool pihak ketiga itu risiko
  kamu; jangan pakai tool yang tidak kamu percaya.
- Format key: 32 karakter hex (boleh diawali `0x`).

## Struktur project

```
watch-s1-nav-ios/
├── README.md
└── S1Nav.xcodeproj/          # project Xcode (dibuat manual)
    └── project.pbxproj
└── S1Nav/
    ├── S1NavApp.swift        # entry point, dark mode
    ├── ContentView.swift     # tab Navigasi + tab BLE langsung
    ├── SettingsView.swift    # Pengaturan band > Tampilan (4 gaya + toggle + tes)
    ├── Models.swift          # ScreenStyle, TransportMode, NavStep
    ├── NavigationManager.swift  # MapKit search/rute, CoreLocation, simulasi
    ├── NotificationSender.swift # tahap 1: local notification terformat
    ├── BLEManager.swift      # tahap 2: retrieve connected + scan, auth V1, notifikasi BLE
    ├── KeychainStore.swift   # simpan auth key lokal
    ├── Info.plist            # izin Bluetooth/Lokasi, background modes
    └── Assets.xcassets/
```

## Sumber riset

- Gadgetbridge — Xiaomi protobuf watches (daftar device termasuk Watch S1,
  fitur auth/encryption + navigation-as-notifications, status eksperimental,
  catatan BLE vs Bluetooth Classic):
  https://gadgetbridge.org/basics/topics/xiaomi-protobuf/
- Gadgetbridge — Huami/Xiaomi server pairing (auth key, jangan unpair):
  https://gadgetbridge.org/basics/pairing/huami-xiaomi-server/
- Postingan referensi: Threads @agusnnugraha, 26 Des 2026 (Mi Band 8 Pro).

Tidak ada kode Gadgetbridge (AGPL) yang disalin ke project ini; implementasi
ditulis dari nol berdasarkan fakta protokol di atas.

## Tahap 2 — BLE langsung (v0.2)

Tab **BLE langsung**: import auth key dari folder Mi Fitness (Files >
On My iPhone > Mi Fitness, key disimpan di Keychain, tidak ditampilkan),
lalu **Cari Watch S1** (mengambil watch yang sudah terhubung di iOS via
`retrieveConnectedPeripherals`, scan hanya fallback), lalu
**Connect + Tes**: discover FE95, auth V1 (0051/0052/0053, AES-CCM),
kirim notifikasi belokan terenkripsi langsung ke watch tanpa Mi Fitness.
Selama sesi BLE aktif Mi Fitness tidak bisa sync bersamaan — tutup
Mi Fitness dulu, dan tap **Lepas channel** selesai navigasi.
Jangan unpair/reset watch (auth key berubah).

Fakta protokol V1 dari Freeband (MIT, github.com/cobanov/freeband),
terverifikasi di Watch S1 Active firmware 1.4.174; implementasi Swift
di `S1Nav/XiaomiProtocol.swift` ditulis sendiri untuk app ini.
Rencana app maps di watch: `docs/WATCH-MAPS-PLAN.md`.

<!-- 0.2.28 build retrigger -->
<!-- retrigger 2 -->

<!-- 0.2.32 build retrigger (run 42 cancelled in queue) -->
<!-- 0.2.32 build retrigger 2 (run 43 cancelled in queue) -->

<!-- 0.2.33 maps search bias + map polish -->

<!-- 0.2.35 build retrigger (run 47 queued >13 min) -->

<!-- 0.2.36 build retrigger (run 51 cancelled in queue) -->
<!-- 0.2.43 -->

<!-- 0.2.44 retrigger: Maps v15 launch fix -->

<!-- 0.2.49 retrigger: run 74 queue -->
<!-- 0.2.49 retrigger 2 -->

<!-- 0.2.50 retrigger -->

<!-- 0.2.51 retrigger -->

<!-- retrigger 0.2.52 -->

<!-- build 0.2.53 retrigger -->

 

<!-- 0.2.57 denah+navigasi+musik build -->



<!-- retrigger 0.2.60 -->

<!-- retrigger 0.2.60 b -->

<!-- retrigger 0.2.60 c -->

<!-- retrigger 0.2.61 -->
