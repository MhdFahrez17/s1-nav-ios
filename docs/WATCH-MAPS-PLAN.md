# Rencana app maps di watch (MIUI Watch 1.0, Watch S1 reguler)

Target: tampilan maps ala G Navigation di Xiaomi Watch S1 Fahrez
(MIUI Watch 1.0, firmware 1.4.174). G Navigation resmi hanya untuk
Xiaomi HyperOS/Vela (Band 9/10/11, Redmi Watch 6, Watch S4/S5), jadi
mini-app Gnavi tidak bisa dipasang di S1 MIUI ini. Jalur kita custom.

## Fakta yang sudah diketahui

- S1/S1 Active menjalankan runtime JS HarmonyOS Lite (ACE Lite di atas
  JerryScript 2.1), bukan Vela QuickApp. Paket store `.rpk` hanya wrapper;
  app aslinya di dalam, dan watch hanya menjalankan page kalau ada file
  `.bc` (snapshot JerryScript v2.1.0) di samping `.js`-nya.
  Sumber: isfa.dev, "Building an Adzan App for the Xiaomi Watch S1 Active"
  (terverifikasi di S1 Active firmware 1.4.174).
- Install app custom: Mi Fitness Android punya installer developer
  tersembunyi (`ThirdAppDebugFragment`) yang bisa di-host activity
  ter-export `CommonBaseActivity`; instrumentation test kecil memulai
  activity itu menunjuk ke `.rpk`, Mi Fitness mendorongnya ke watch via
  Bluetooth seperti app store. Sukses = logcat
  `handleInstallResultPacket code:0`.
- Companion BLE tanpa Mi Fitness/cloud sudah terbukti di tahap 2 S1 Nav
  (channel V1 FE95, auth key dari folder Mi Fitness iOS, notifikasi
  Command{7,0}). App watch maps butuh jalur data yang sama, tapi payload
  lebih besar dari notifikasi: pakai karakteristik upload 0055 atau
  pesan chunked V1 di 0052 setelah auth.

## Arsitektur yang direncanakan

1. **Watch app (JS Harmony Lite, `.rpk` + `.bc`)**
   - Layar bulat 466x466: gambar peta, garis rute, panah belokan,
     jarak ke belokan, nama jalan, ETA.
   - Terima frame dari iPhone: (a) gambar peta ter-render (PNG/JPEG
     kecil, mis. 240x240 atau 320x320, dikirim chunked), atau
     (b) vektor rute sederhana (polyline titik relatif + label) yang
     digambar canvas watch. Mulai dari (b) karena bandwidth BLE V1
     terbatas dan tidak butuh tile server; naik ke (a) kalau vektor
     terasa kurang "maps".
   - Getar menjelang belok dipicu iPhone (notifikasi Command{7,0}
     tetap dipakai sebagai fallback + getar).

2. **iPhone (S1 Nav tahap 3)**
   - Render potongan peta sekitar posisi dari MapKit snapshot
     (MKMapSnapshotter) atau ekstrak polyline rute MKDirections jadi
     titik relatif terhadap posisi + heading.
   - Kirim update tiap posisi/heading berubah signifikan (mis. tiap
     10-20 m atau belokan berganti), bukan streaming terus-menerus.
   - Tetap pegang sesi BLE V1 selama navigasi; Mi Fitness ditutup
     selama itu (batas satu sesi per channel).

3. **Install sekali lewat Android**
   - HP Android Fahrez + Mi Fitness (watch harus pairing ke Android
     saat install; hati-hati: unpair/re-pair mengubah auth key —
     rencanakan urutannya: install app watch dulu, lalu pairing balik
     ke iPhone, lalu import ulang auth key dari folder Mi Fitness iOS).
   - Tooling: Node/npm, Python 3, OpenSSL, CMake, git, adb, apktool,
     zipalign, apksigner; build `jerry-snapshot` v2.1.0 untuk `.bc`;
     pack `.rpk` dengan tool sejenis `litebin.py` dari artikel isfa.dev.
   - Jangan factory reset watch. Jangan kirim auth key lewat chat.

## Urutan kerja

1. ✅ Tahap 2: BLE V1 auth + notifikasi belokan langsung (IPA tes).
2. Buktikan app watch kosong ("Hello S1 Nav") bisa terinstall via
   Android Mi Fitness dan muncul di menu watch.
3. App watch menggambar vektor rute statis dari data contoh.
4. iPhone mengirim polyline rute asli + posisi via BLE chunked;
   watch menggambar ulang.
5. Tambah gambar peta ter-render (snapshot MapKit terkompresi) kalau
   bandwidth cukup; ukur waktu kirim per frame di watch asli.
6. Polish: heading-up rotation, getar, ETA, mode motor/mobil.

## Risiko jujur

- Belum ada yang membuktikan app maps custom di S1 reguler (bukti ada
  di S1 Active firmware sama 1.4.174; runtime sama, tapi tetap perlu
  tes di watch Fahrez).
- Install route memakai installer tersembunyi Mi Fitness Android;
  update Mi Fitness bisa menutupnya.
- Re-pair Android<->iPhone mengubah auth key; setiap pindah pairing,
  import ulang key di S1 Nav.
- Bandwidth BLE V1 membatasi fps peta; target realistis update
  beberapa detik sekali, bukan peta mulus seperti Gnavi di Vela.

<!-- 0.2.27 retrigger: macOS queue -->
<!-- retrigger2 -->
