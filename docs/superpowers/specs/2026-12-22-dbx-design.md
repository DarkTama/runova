# Buka database di DBX — desain

Tanggal: 2026-12-22. Status: arah disetujui Kang Ari (DBX web di-host sendiri, dibuka dari panel lewat `/dbx/<kode>`, akses dibatasi per pengguna). Bagian bertanda *(usulan)* adalah pilihan penulis yang belum dikonfirmasi.

## Tujuan

Pengguna menekan **Buka di DBX** di halaman Database dan langsung bekerja di [DBX](https://github.com/t8y2/dbx) (klien database web, Apache-2.0) dengan databasenya sudah tersambung, tanpa memasang apa pun dan tanpa login kedua.

**Bukan sasaran (fase 1):** menghapus halaman Tabel dan Query yang lama; mengganti pembuatan database, kuota, password, dan backup; menyimpan riwayat query atau SQL tersimpan di DBX; membuka database selain PostgreSQL Runova.

**Anti-sasaran** (gagal walau fiturnya jalan)
- Pengguna bisa memakai DBX, koneksi, atau isi database pengguna lain.
- Link `/dbx/<kode>` berguna bagi orang yang tidak login sebagai pemiliknya.
- Cookie sesi Runova sampai ke container DBX.
- Container DBX melemahkan `checkSpec`, punya akses internet, atau bisa menjangkau container app.

## Hasil uji coba

Diuji di GitHub Actions dengan `t8y2/dbx:0.6.84`, batas memori 128, 256, dan 512 MB, memakai data palsu dan proxy tiruan.

| Hal | Hasil |
|---|---|
| User `100001`, rootfs read-only, tanpa capability, no-new-privileges | Jalan, siap dalam 0,3–0,4 detik |
| Memori | 10 MB diam, 30 MB tersambung, puncak 47–65 MB dengan satu tab browser |
| `DBX_PUBLIC_BASE_PATH=/dbx/<kode>` di dalam iframe | Jalan, tanpa permintaan gagal dan tanpa permintaan ke host lain |
| Koneksi diisi lewat `POST /api/connection/save` | Langsung muncul, tanpa layar password |
| Role pengguna ke database pengguna lain | Ditolak PostgreSQL |
| Container di jaringan lain | Tidak terjangkau |
| Ukuran image | ±430 MB di disk, dipakai bersama |

Yang ditemukan dan harus ditangani: nama database lain terlihat di daftar; `GET /api/connection/list` mengembalikan password koneksi ke browser; menu plugin, driver, dan AI tetap tampil.

**Belum diuji:** ekspor atau impor besar, banyak tab, jumlah koneksi PostgreSQL yang dibuka DBX, `visible_databases` (kolomnya ada di 0.6.84), `/app/data` di tmpfs, CSP di bagian 4, `ufw` aktif, dan lalu lintas latar belakang saat tab dibiarkan terbuka.

## Pendekatan

1. **Satu container DBX per pengguna, menyala saat dibuka (dipilih).** Batas antarpengguna dijaga oleh container, jaringan, dan role PostgreSQL yang terpisah.
2. Satu DBX bersama: paling hemat, tetapi DBX 0.6.84 hanya mengenal satu password. Semua orang yang masuk melihat semua koneksi, jadi ditolak. PR multi-pengguna DBX (#5842) belum di-merge.
3. Tautan `dbx://` ke DBX desktop: tanpa beban server, tetapi pengguna harus memasang aplikasi dan menjangkau port 5432. Bukan yang diminta.

## Keputusan

### 1. Alur

```text
POST /api/databases/{id}/dbx          # user, pemilik database
  DBX menyala di setelan server? database milik pengguna ini?
  container pengguna sudah jalan? → pakai lagi
  belum → ambil slot → buat jaringan → buat container → tunggu siap
  login ke DBX → simpan koneksi database yang diminta
  ← {"url": "/dbx/<kode>/"}
panel membuka url di tab baru (noopener)

/dbx/{kode}/…                          # setiap permintaan
  sesi Runova sah? kode milik pengguna ini? jalur diizinkan? → teruskan
```

- **Tab baru** *(usulan)*: layar DBX padat, dan halaman panel tidak menjadi `parent` dari DBX. Kang Ari menyebut "embed"; bila maksudnya tampil di dalam halaman panel, iframe sudah terbukti jalan di origin yang sama. Syaratnya ada di bagian 4.
- Satu instance memuat semua database milik pengguna yang sudah ia buka; menekan tombol untuk database kedua menambah koneksi ke instance yang sama.
- Hanya pemilik. Admin tidak bisa membuka DBX pengguna lain, sama seperti Tabel dan Query sekarang.
- Dua klik bersamaan tidak boleh membuat dua container: pembuatan dikunci per pengguna.

### 2. Kode dan sesi

- Kode: 128 bit acak, dibuat baru setiap container dibuat, hanya disimpan di memori. Kode **bukan** pengaman; ia hanya memilih instance.
- Tidak login → 401. Login sebagai pengguna lain atau kode tidak dikenal → 404, supaya tidak membocorkan bahwa kodenya ada.
- Sesi diperiksa pada setiap permintaan. Koneksi panjang (SSE, WebSocket) diperiksa ulang tiap 30 detik dan diputus bila sesinya berakhir.
- Container dihentikan saat pengguna dinonaktifkan atau dihapus, password database diganti, atau password Runova-nya diganti.

### 3. Proxy

Handler `/dbx/{kode}/` di Runova memakai `httputil.ReverseProxy` bawaan Go ke IP container; tidak ada port host. Caddy hanya perlu route baru bila DBX memakai domain sendiri (bagian 4).

- **Cookie dari browser dibuang semua**, diganti sesi `dbx_session` yang dipegang Runova. `Set-Cookie` dari DBX tidak diteruskan. `Authorization` ikut dibuang.
- Password DBX acak per container, hanya di memori. Bila DBX menjawab 401, Runova login ulang satu kali.
- Aturan `sameOrigin` tetap berlaku untuk permintaan yang mengubah data; WebSocket juga wajib ber-`Origin` host panel.
- **Semua jalur memakai daftar izin**, bukan daftar larangan, karena DBX sering menambah fitur. Di luar `/api/` hanya GET dan HEAD untuk berkas statis yang diteruskan; `/mcp` berada di luar `/api/` dan ditutup. Yang dibutuhkan PostgreSQL (koneksi, skema, query, ekspor, impor, riwayat, setelan tampilan) dibuka; selain itu 403. Yang pasti ditutup: login/setup/logout/ganti password, plugin, agent dan driver JDBC, AI, MCP, cloud sync, SSH dan tunnel, backup terjadwal, cek pembaruan. Daftar persisnya disusun dari rute versi yang dikunci dan dijaga tes.
- Batas unggah mengikuti `upload_limit_mb`.

### 4. Asal (origin) yang sama dengan panel

Ini risiko terbesar desain ini. `panel.domain/dbx/…` satu origin dengan panel. Bila DBX punya celah XSS, misalnya saat menampilkan isi tabel yang ditulis pengunjung aplikasi, skrip itu bisa memanggil API Runova sebagai pengguna yang sedang login. Bila korbannya admin, dampaknya seluruh server. Membuang cookie di proxy **tidak** mencegah ini, karena browser sendiri yang mengirim cookie ke `/api/`.

| Pilihan | Perlindungan | Biaya |
|---|---|---|
| A. Path yang sama + CSP | Mempersulit, bukan batas pasti | Tidak ada |
| B. Domain sendiri (`dbx.panel.domain`) | Origin berbeda: browser melarang skrip DBX membaca jawaban API panel, dan panel menolak perubahan data darinya | Satu record DNS, satu route dan sertifikat Caddy, dan tiket sekali pakai |

*(usulan)* **B untuk server yang punya domain panel.** A hanya bila admin sengaja memilihnya setelah membaca peringatan risikonya. Alasannya: Runova memegang Docker di seluruh server, jadi satu celah di aplikasi pihak ketiga yang sering berubah tidak boleh cukup untuk mengambil alih panel. Kang Ari menyebut bentuk alamatnya bebas asal self-hosted dan tertanam.

- **B:** `POST …/dbx` mengembalikan `https://<dbx_domain>/open?t=<tiket>`. Tiket acak, sekali pakai, berlaku 30 detik, terikat ke sesi Runova pengguna. Domain DBX menukarnya dengan cookie khusus `runova_dbx` (HttpOnly, Secure, `SameSite=Strict`, tanpa atribut `Domain`) lalu mengalihkan ke `/dbx/<kode>/`. Cookie itu tidak diterima API panel, dan mati bersama sesi Runova-nya. Domain DBX hanya melayani `/open` dan `/dbx/…`, dan domain panel tidak melayani `/dbx/…`; pemisahannya berdasarkan `Host` di Runova.
- **Yang menjaga panel di B:** kedua domain masih satu *site*, jadi `SameSite` tidak memisahkannya dan cookie panel tetap terkirim. Penjaganya adalah aturan baca lintas origin di browser, pemeriksaan `Origin` di `sameOrigin`, kewajiban `application/json` di `decode`, dan `OriginPatterns` WebSocket. `sameOrigin` meloloskan permintaan tanpa header `Origin`; tes harus membuktikan browser selalu mengirimnya untuk permintaan dari domain DBX, dan tidak ada endpoint GET yang mengubah data.
- **Caddy di B:** `caddy.State` mendapat `DBXDomain` yang menuju upstream panel, divalidasi seperti `PanelDomain` dan tidak boleh sama dengan domain panel, app, atau domain hosting. Sertifikatnya diterbitkan dengan cara yang sama seperti domain lain, dan admin membuat record DNS-nya sendiri; panel menampilkan Cek DNS yang sudah ada. Di belakang Cloudflare, `dbx.panel.domain` adalah subdomain dua tingkat bila panelnya sendiri sudah subdomain, dan sertifikat bawaan Cloudflare hanya mencakup satu tingkat. Panel menyarankan nama setingkat, misalnya `dbx.domain`.
- **Server tanpa domain panel** (panel lewat IP) tidak bisa memakai B; yang tersedia hanya A dengan peringatannya.
- **Bila iframe yang dipilih:** `frame-ancestors` diisi origin panel, bukan `'none'`; `X-Frame-Options` dari DBX dibuang; dan untuk B, CSP panel perlu `frame-src` ke domain DBX. Kombinasi iframe dan B belum diuji.
- **A dan B:** respons DBX diberi CSP: skrip, gambar, dan gaya hanya dari origin sendiri; `connect-src` hanya ke `/dbx/<kode>/`; `frame-src 'none'`; `form-action 'none'`; `frame-ancestors 'none'`. Untuk A ini tetap bisa dilewati, misalnya dengan membuka jendela panel yang satu origin.

### 5. Container dan jaringan

| Field | Nilai |
|---|---|
| Image | `t8y2/dbx@sha256:…`, dikunci di kode Runova dan dinaikkan lewat rilis Runova |
| User | `100000+id`, sama seperti app |
| Rootfs, capability, no-new-privileges, pids | Kebijakan `CreateContainer` yang ada |
| Memori | 256 MB *(usulan; puncak uji coba 65 MB)* |
| `/app/data`, `/tmp` | tmpfs, terhitung dalam batas memori |
| Label | `runova.dbx=<user id>`, tanpa `runova.app` supaya `Reconcile` app tidak menganggapnya yatim |
| Port host | Tidak ada |

- **Data di tmpfs** *(usulan)*: password tidak pernah ditulis ke disk, tidak ada kuota disk atau backup baru, dan tidak ada yang perlu dibersihkan. Akibatnya riwayat dan SQL tersimpan hilang saat instance berhenti; panel mengatakannya di dekat tombol.
- **Jaringan internal per instance** `runova-dbx-<user id>`, tanpa internet. `EnsureNetwork` sekarang belum bisa membuat jaringan `Internal`, jadi perlu parameter baru. `NetIndex` berhenti di 254, sehingga `172.30.255.0/24` bebas; tiap slot memakai satu `/28` di dalamnya dan sudah tercakup `pg_hba`.
- PostgreSQL dijangkau lewat gateway jaringan itu sendiri. `host.docker.internal` milik app menunjuk gateway bridge bawaan, yang tidak punya rute dari jaringan internal.
- Port host lain yang mendengarkan di semua alamat (SSH, 80, 443) tetap terjangkau lewat gateway, sama seperti dari container app.

### 6. Koneksi PostgreSQL

- Role dan password milik pengguna, lewat jalur `dbs.Service` yang sudah ada (`owned`, `creds`). Role inilah batas sebenarnya; DBX tidak pernah mendapat role `runova`.
- `visible_databases` diisi database milik pengguna supaya nama lain tidak tampil. Ini hanya tampilan: PostgreSQL memperlihatkan nama semua database ke setiap role yang login, dan hal itu sudah berlaku hari ini dari app maupun DBeaver. Isinya tetap ditolak.
- Password role terkirim ke browser pemiliknya oleh DBX. Pemilik memang sudah bisa melihatnya lewat **Lihat password**, tetapi pembukaan DBX dicatat di Aktivitas (`db.dbx`).
- Koneksi DBX memakan `CONNECTION LIMIT` role yang juga dipakai app. Jumlahnya diukur dulu; bila DBX bisa membatasi pool, batas dipasang di koneksi yang disimpan.

### 7. Umur dan kapasitas

- Berhenti setelah 15 menit tanpa permintaan dan tanpa koneksi panjang yang terbuka, dan paling lama 8 jam *(usulan)*.
- Paling banyak **3 instance bersamaan** per server *(usulan)*, jadi terburuk 768 MB. Tidak dihitung ke kuota memori pengguna: kuota itu dibagi habis untuk app, dan pengguna dengan kuota penuh jadi tidak bisa membuka databasenya. Slot penuh → 503 "DBX sedang dipakai penuh. Coba lagi beberapa menit lagi."
- Saat Runova mulai, semua container dan jaringan berlabel `runova.dbx` dihapus, karena kode dan passwordnya hanya ada di memori. Saat Runova berhenti, instance ikut dihentikan.

### 8. Setelan

- Mati secara bawaan. Admin menyalakannya di **Server**; saat itu image diunduh dengan progres yang terlihat, bukan saat pengguna pertama menekan tombol.
- Setelan baru: `dbx_enabled` dan `dbx_domain`. Batas instance, memori, dan waktu diam adalah konstanta sampai ada yang butuh mengubahnya.
- Mematikan setelan menghentikan semua instance dan menyembunyikan tombolnya.
- Image DBX tidak melewati `images_allowlist`; daftar itu untuk image pilihan pengguna, sedangkan ini dikunci oleh Runova.

### 9. Letak kode

- `internal/dbx`: siklus hidup instance, slot, pembersihan, klien login dan simpan koneksi.
- `internal/api/dbx.go`: endpoint buka, tiket, dan proxy.
- `internal/caddy` dan `internal/apps/caddystate.go`: route domain DBX (pilihan B).
- `internal/docker`: opsi `Internal` untuk jaringan dan IP container di hasil inspect.
- `web/js/pages/databases.js`: tombol **Buka di DBX**. `web/js/pages/server.js`: setelan.
- Tidak ada migrasi skema: setelan masuk ke mekanisme `Settings` yang ada, dan instance tidak disimpan.
- Tidak ada dependensi Go baru.

## Pengujian

- **Unit:** kode milik pengguna lain dan kode asing sama-sama 404; tanpa sesi 401; cookie dan `Authorization` tidak sampai ke upstream; `Set-Cookie` tidak sampai ke browser; jalur di luar daftar izin 403, termasuk varian `..`, `%2e`, dan garis miring ganda; tiket hanya sekali, kedaluwarsa, dan terikat sesi; cookie `runova_dbx` ditolak API panel; klik bersamaan membuat satu container; slot penuh; waktu diam; koneksi panjang putus setelah logout.
- **Caddy:** domain DBX menuju Runova, bentrok domain ditolak, dan domain DBX tidak melayani panel maupun API-nya.
- **Fake engine:** spec container dan jaringan internal; pembersihan saat mulai; `Reconcile` app tidak menyentuh container DBX.
- **Integrasi (CI):** DBX dan PostgreSQL nyata: buka, query, dan ditolak saat ke database pengguna lain, container app, dan internet; `/app/data` di tmpfs; jumlah koneksi PostgreSQL.
- **Panel (Playwright):** tombol, koneksi terlihat, tidak ada pelanggaran CSP, tidak ada permintaan ke host lain.
- **System test:** dengan `ufw` aktif di Ubuntu 26.04.

## Tahapan

1. **Uji lanjutan** untuk daftar "belum diuji". Bila DBX rusak di bawah CSP atau tmpfs, bagian 4 atau 5 ditinjau ulang sebelum kode ditulis.
2. `internal/docker` dan `internal/dbx` dengan tes.
3. Proxy, tiket, route Caddy, dan setelan.
4. Panel, dokumentasi dua bahasa, dan CHANGELOG.

## Yang perlu diputuskan Kang Ari

1. **Alamat:** domain terpisah untuk DBX (disarankan), atau path di domain panel dengan risiko di bagian 4?
2. **Tampilan:** tab baru (disarankan), atau iframe di dalam halaman panel?
3. **Riwayat dan SQL tersimpan** hilang saat DBX berhenti. Cukup untuk fase 1?
4. **Batas 3 instance** bersamaan dan tidak dihitung ke kuota pengguna. Cocok?
5. **Nama database pengguna lain** disembunyikan dari tampilan, tetapi tetap bisa dibaca lewat SQL. Diterima?
