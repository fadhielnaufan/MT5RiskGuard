# MT5 Risk Guard (iOS Tweak untuk LiveContainer)

Tweak ringan berbasis **pure Objective-C runtime** (tanpa CydiaSubstrate / ElleKit) untuk **MetaTrader 5 iOS** (`v5.0.6300`).

## Fitur Utama
- **Floating HUD Harian** (bisa digeser ke mana saja, tap untuk buka menu).
- **Daily PnL Otomatis**: Mencatat *Starting Balance* pertama kali buka tab Trade setiap hari (reset otomatis jam `00:00`), lalu menghitung `Daily PnL = Equity Sekarang - Starting Balance` (sudah mencakup realized + floating).
- **Max Daily Loss & Daily Profit Target**: Bisa pilih mode **Nominal (`$`)** atau **Persen (`%`)**.
  - **70% Max Loss** -> muncul banner kuning peringatan.
  - **100% Max Loss / Target Profit** -> kunci tombol entry baru (**menutup posisi & ubah SL/TP tetap selalu bisa**).
  - **Override Darurat dengan Friction**: Wajib tunggu **60 detik** + ketik **`SAYA SADAR`** untuk membuka kunci sementara 15 menit.
- **Anti-Revenge Cooldown**: Otomatis aktif (default 10 menit) jika terdeteksi balance turun akibat close loss.
- **Max Entry per Hari**: Batas jumlah order baru per hari (default 5x).
- **Pre-Trade Quick Check**: Popup 1 klik pengingat disiplin sebelum entry (bisa ON/OFF).
- **Kunci Setting Sampai Besok**: Mencegah kamu menaikkan limit loss saat sedang emosi.

---

## Cara Build `.dylib` Tanpa Mac (GitHub Actions — Gratis)

1. Buat repository baru di GitHub (boleh **Private**).
2. Upload semua isi folder `MT5RiskGuard/` (termasuk folder `.github/workflows/build.yml`, `Makefile`, dan `Tweak/MT5RiskGuard.m`).
3. Buka tab **Actions** di repo GitHub tersebut -> pilih workflow **Build MT5RiskGuard Dylib** -> klik **Run workflow** (atau otomatis jalan saat push).
4. Setelah hijau (~30 detik), download artifact **`MT5RiskGuard-dylib`** lalu ekstrak untuk mendapatkan file **`MT5RiskGuard.dylib`**.

*(Jika punya Mac dengan Xcode, cukup jalankan `make` di folder `MT5RiskGuard`.)*

---

## Cara Pasang di LiveContainer (Tanpa Inject IPA Manual)

LiveContainer sudah punya fitur **Tweak Loader** bawaan, jadi kamu **tidak perlu** memodifikasi ulang file `.ipa`-nya:

1. Install `net.metaquotes.MetaTrader5Terminal_v5.0.6300_und3fined.ipa` ke dalam **LiveContainer** seperti biasa.
2. Kirim file `MT5RiskGuard.dylib` ke iPhone (via AirDrop / iCloud Drive / Telegram Saved Messages).
3. Di aplikasi **LiveContainer**:
   - Tekan lama ikon **MetaTrader 5** -> pilih **Settings** (atau buka menu **Tweaks** di LiveContainer).
   - Aktifkan **Inject Tweaks** / **Tweak Folder**, lalu masukkan `MT5RiskGuard.dylib` ke folder tweak aplikasi MT5 (biasanya di `Files -> On My iPhone -> LiveContainer -> Tweaks` atau folder tweak khusus MT5).
4. Jalankan **MetaTrader 5** dari LiveContainer.
5. Buka tab **Trade** sekali agar Balance & Equity langsung terbaca -> HUD kecil akan muncul di bagian atas layar. Tap HUD untuk mengatur limit harianmu!
