# Deploy Docker image dari registry — desain

Tanggal: 2026-12-21. Status: pendekatan dan keputusan utama disetujui di percakapan; bagian bertanda *(usulan)* adalah pilihan penulis yang belum dikonfirmasi.

## Tujuan

Runova menjadi universal: selain `.jar` dan binary, pengguna bisa men-deploy **Docker image jadi dari registry** (terutama GHCR) dengan alur, isolasi, dan kuota yang sama. Targetnya image buatan sendiri hasil CI (tim kantor, anak PKL) dan image pihak ketiga yang root-nya hanya dipakai untuk `chown` lalu turun ke user biasa. Dev Runova sudah menyetujui arah ini; MCP dikerjakan dev Runova dan di luar dokumen ini.

**Tes penerimaan:** dua image nyata harus berjalan di Runova:

| Image | Kasus | Yang dibutuhkan |
|---|---|---|
| `ghcr.io/darktama/nineguard` | Sudah dirancang tanpa root (`USER 10001`), menulis hanya ke `/data`, `EXPOSE 8080`, port dari `NINEGUARD_PORT` | Tidak ada; port 8080 diambil dari `ExposedPorts` |
| `ghcr.io/decolua/9router` | Entrypoint `chown` + `su-exec node` (butuh root), `DATA_DIR=/app/data` milik UID 1000 | Perintah start `node custom-server.js` dan folder tersimpan `/app/data` |

## Sasaran, bukan sasaran, anti-sasaran

**Sasaran**
- Deploy, deploy ulang tanpa jeda, versi baru (tag baru), dan rollback app image dari panel.
- Registry publik dan privat (token).
- Pesan jelas saat image ditolak (di luar allowlist, arsitektur salah, terlalu besar) dan saat container gagal karena butuh root atau menulis ke tempat terlarang.

**Bukan sasaran (fase 1)**
- Image yang benar-benar butuh root (nginx resmi yang men-`chown` cache-nya). Jalur untuk itu (`userns-remap`) dicatat di akhir dokumen sebagai pekerjaan nanti.
- Docker Compose, build dari source, beberapa container per app.
- Halaman pembersihan image (fase 3), deploy token CI (fase 4).
- Cek ukuran image *sebelum* pull (butuh client registry sendiri; bisa ditambah tanpa membongkar desain ini).

**Anti-sasaran** (gagal walau fiturnya jalan)
- Ada jalur apa pun yang melemahkan `checkSpec`: container root, tanpa batas memori, rootfs bisa ditulis, atau capability tambahan.
- Panel atau API bisa mengubah allowlist image.
- Token registry muncul di log, Aktivitas, respons API, atau trace deploy.

## Pendekatan

Dipertimbangkan tiga cara membaca image sebelum deploy:

1. **Lewat Docker Engine saja (dipilih).** `GET /distribution/{name}/json` untuk digest dan platform tanpa pull, lalu pull dengan `X-Registry-Auth`, lalu `GET /images/{name}/json` untuk config. Kode paling sedikit, mengikuti gaya `internal/docker/client.go` (Engine API mentah tanpa SDK), dan jalan untuk registry apa pun. Kekurangannya: ukuran baru diketahui saat pull.
2. Client registry sendiri (OCI distribution API): ukuran dan config diketahui sebelum unduh, tapi alur token auth tiap registry harus ditulis sendiri, kira-kira dua kali kodenya.
3. Library `go-containerregistry`: seperti (2) dengan auth siap pakai, tapi menambah dependensi besar ke proyek yang sengaja minimalis (`go.mod` hanya enam dependensi langsung).

Struktur data: app image adalah **`App.Kind` baru** di tabel yang sudah ada, bukan subsistem terpisah, supaya alur deploy, zero-downtime, domain, env, database, folder tersimpan, log, monitor, dan rollback dipakai ulang.

Untuk image yang butuh root, dipilih **"tingkat A"**: diakali tanpa melonggarkan keamanan (perintah start, folder tersimpan, sysctl port). Melonggarkan rootfs read-only (dibahas sebelumnya) dibatalkan karena tidak menyelesaikan masalah kepemilikan UID.

## Keputusan

### 1. Jenis dan izin

- `artifact.KindImage = "image"`. Bahasa/logo di panel: logo Docker.
- Runtime baru `image` di setelan server (`settings.Runtimes`), **bawaan mati**. Admin menyalakannya di halaman Server seperti runtime lain. *(usulan: semua pengguna boleh memakai bila runtime menyala, tanpa izin per pengguna.)*
- **Allowlist di server**: `RUNOVA_IMAGES` di `runova.env`, daftar pola dipisah koma, misalnya `ghcr.io/kantor/*,ghcr.io/darktama/nineguard`. `*` cocok dengan apa pun kecuali `/`; pola tanpa tag cocok dengan semua tag. Diatur dengan `sudo runova panel set --images '<pola>'` (dan `--images ""` untuk mengosongkan). Panel hanya menampilkannya (halaman Server, wizard). Kosong = deploy image ditolak walau runtime menyala. Referensi dinormalisasi sebelum dicocokkan (`nginx` → `docker.io/library/nginx:latest`).

### 2. Alur memeriksa image (pengganti langkah Unggah)

Langkah 1 wizard deploy punya dua pilihan: **Unggah file** (seperti sekarang) atau **Image**. Untuk Image, pengguna mengisi referensi (`ghcr.io/darktama/nineguard:v1.1.0`) dan memilih kredensial registry bila perlu.

`POST /api/images/inspect` `{ref, credential_id?}` → menjalankan, berurutan:

1. Normalisasi referensi; tolak bila tidak cocok allowlist ("Image ini tidak diizinkan di server ini. Yang diizinkan: …").
2. `GET /distribution/{name}/json` (dengan `X-Registry-Auth` bila ada kredensial). Platform harus memuat `linux/amd64`; kalau tidak, tolak dengan daftar platform yang tersedia. Digest dicatat.
3. Pull `name@digest` dengan `platform=linux/amd64`. Progress stream dibaca; jumlah `progressDetail.total` dari layer berbeda yang melewati `image_max_mb` (setelan server, bawaan 2048) membatalkan pull dengan pesan ukuran. Pull memakai context permintaan yang dibatasi waktu (bawaan 10 menit) dan melaporkan progres ke panel (cara pelaporan: lihat Diserahkan ke pembuat).
4. `GET /images/{digest}/json`, lalu bangun `Report`:
   - `Kind=image`, `ImageRef` (yang diketik, dinormalisasi), `Digest`, `Size`.
   - `Port`: port TCP terkecil dari `ExposedPorts`; tidak ada → 8080, sumber "bawaan".
   - `Env`: nama dari `Config.Env` sebagai baris env, **tanpa nilai** (nilai bawaan image tetap berlaku bila pengguna tidak mengisi). Nama berisi `PASSWORD|SECRET|TOKEN|KEY` ditandai rahasia, sama dengan aturan `.env.example`.
   - `Folders`: setiap `Config.Volumes` selain `/data` menjadi folder terdeteksi (dicentang di review), lewat aturan folder tersimpan biasa.
   - `Entrypoint`, `Cmd`, `User`, `WorkingDir` image ditampilkan di review supaya pengguna tahu apa yang akan dijalankan.
   - Peringatan (bukan penolakan) bila `User` kosong/`root`/`0`: "Image ini disiapkan untuk berjalan sebagai root. Runova menjalankannya sebagai user biasa; bila gagal, isi perintah start atau folder tersimpan."
5. Hasil disimpan sebagai **unggahan berjenis image** di tabel `uploads` yang sudah ada, tanpa file *(usulan: agar `POST /api/apps` dan `POST /api/apps/{id}/versions` tetap menerima `upload_id` tanpa perubahan bentuk)*. Respons sama bentuknya dengan `POST /api/uploads`.

### 3. Data

Migrasi `0007_image_apps.sql`:
- `deployments`: `image_ref TEXT`, `image_digest TEXT`, `start_cmd TEXT` (JSON array; kosong = bawaan image). Untuk app image `artifact_path`/`file_name` kosong dan `sha256` diisi digest.
- `apps`: `start_cmd TEXT` (nilai yang dipakai deploy berikutnya, seperti `jvm_opts`) dan `registry_credential_id INTEGER` (boleh kosong).
- `registry_credentials`: `id`, `user_id`, `host`, `username`, `token_enc` (dienkripsi lewat `internal/secret`), `created_at`. Satu kredensial per (user, host).

### 4. Container app image

`ContainerSpec` bercabang untuk `KindImage`:

| Field | App artefak (sekarang) | App image |
|---|---|---|
| `Image` | base image runtime | `<repo>@<digest>` |
| Entrypoint/Cmd | Runova mengisi (`java -jar …` / binary) | Perintah start kosong → bawaan image. Terisi → `Entrypoint=[argv0]`, `Cmd=argv[1:]` (entrypoint image dilewati) |
| `WorkingDir` | `/data` | `WorkingDir` image (kosong → `/`) |
| Bind artefak `/app/<file>` | ada | tidak ada |
| `/data` (workspace) | ada | ada |
| `User` | `100000+id` | sama |
| `ReadOnly`, tmpfs `/tmp`, memori, cap-drop, no-new-privileges | ada | sama |
| Env Runova | `PORT`, `RUNOVA_DATA_DIR`, `HOME=/tmp` (+`SERVER_PORT` JAR) | `PORT`, `RUNOVA_DATA_DIR`, `HOME=/tmp` |
| Sysctl | — | `net.ipv4.ip_unprivileged_port_start=0` |

- `docker.ContainerSpec` mendapat field `Entrypoint []string` dan `Sysctls map[string]string`. `checkSpec` tidak berubah.
- Sysctl itu membuat image yang listen di port < 1024 (misalnya 80) jalan tanpa capability. Port internal app tetap dari report/pengguna.
- Perintah start di panel diketik satu baris dan dipecah seperti kata shell: spasi memisah, kutip tunggal/ganda mengelompokkan, tanpa ekspansi variabel. Butuh shell → tulis `sh -c '...'`.
- Health check: TCP seperti sekarang, batas waktu app image 120 detik *(usulan; runtime image tidak diketahui)*.
- Pull saat deploy (langkah `stepImage`): bila digest sudah ada di server, lewati; bila tidak (rollback ke versi yang image-nya sudah dihapus), pull `repo@digest` dengan kredensial pemilik app.

### 5. Folder tersimpan untuk app image

`internal/folders` menolak `/app` dan induknya karena di sana artefak di-mount. Untuk app image **tidak ada artefak**, jadi:
- `/app` (persis) tetap ditolak (terlalu luas, biasanya berisi kode image), tetapi **path di bawahnya diizinkan** (`/app/data`). Larangan lain tetap.
- Contoh 9router: folder tersimpan `/app/data` → workspace `9router/data`.
- Aturan baru ini dipilih berdasarkan `Kind` app; app artefak tidak berubah.

### 6. Kredensial registry

- Halaman **Akun → Registry**: tambah (host, username, token), hapus. Token tidak pernah ditampilkan lagi.
- Dipakai sebagai `X-Registry-Auth` (base64 JSON `{username,password,serveraddress}`) untuk distribution, pull saat periksa, dan pull saat deploy/rollback.
- Kredensial dipilih per app (disimpan `apps.registry_credential_id`); menghapus kredensial yang dipakai app ditolak dengan daftar app-nya.
- Aktivitas: `registry.add`, `registry.delete` (tanpa token).

### 7. Rollback dan disk

- Setiap deployment terkunci ke digest, jadi rollback memakai image yang persis sama.
- Image disimpan untuk **3 deployment terakhir** per app *(usulan)*. Saat `prune`, image milik deployment yang lebih lama dihapus (`DELETE /images/{digest}` tanpa force) bila tidak dipakai deployment lain yang disimpan atau container mana pun; gagal hapus = diam (log debug). Rollback ke versi lebih lama memicu pull ulang berdasarkan digest; bila registry tidak lagi menyimpannya, deploy gagal dengan pesan jelas.
- Ukuran image **tidak** dihitung ke kuota disk pengguna (layer dipakai bersama); batasnya `image_max_mb` per image di tingkat server. Halaman Server menampilkan total ukuran image app.

### 8. Diagnosis kegagalan

Memakai sistem `Problem` deploy yang ada. Untuk app image, saat container keluar sebelum sehat, log terakhir dicocokkan:

| Pola di log | Diagnosis |
|---|---|
| `su-exec`, `gosu`, `setgroups`, `Operation not permitted` | "Entrypoint image butuh root. Isi Perintah start dengan perintah app-nya langsung (lihat CMD image: …)." |
| `EACCES`, `Permission denied`, `Read-only file system` + path | "App menulis ke `<path>`. Tambahkan `<dir>` sebagai folder tersimpan, atau arahkan ke `/data`." |
| keluar tanpa listen | diagnosis yang sudah ada (port salah, dan seterusnya) |

### 9. Terminal

Tombol terminal aktif untuk app image. Bila `exec /bin/sh` gagal (image tanpa shell), panel menampilkan "Image ini tidak punya shell".

## API ringkas

- `POST /api/images/inspect` (user, runtime `image` menyala) → report seperti unggahan.
- `GET/POST/DELETE /api/registry-credentials` (user, milik sendiri).
- `POST /api/apps`, `POST /api/apps/{id}/versions`: tidak berubah bentuk; menerima `upload_id` unggahan image dan `start_cmd` opsional.
- `PUT /api/apps/{id}` (Lanjutan): `start_cmd` → `redeploy_required`.
- `GET /api/server` (admin): `images_allowlist`, `image_max_mb`, total ukuran image.

## Pengujian

- **Go unit:** normalisasi referensi dan pencocokan allowlist (tabel); pemecah perintah start; `ContainerSpec` app image (tanpa bind artefak, Entrypoint/Cmd, WorkingDir, sysctl, user non-root); aturan folder `/app/...` per kind; pembatas ukuran dari progress stream palsu; pencocokan pola diagnosis; kredensial terenkripsi dan tidak bocor di JSON.
- **Fake engine** (`internal/docker/dockertest`): `Distribution`, `PullImage` dengan auth/platform/batas, `InspectImage`, `RemoveImage`.
- **Integrasi/e2e** dengan Docker nyata dan `registry:2` lokal (dengan htpasswd untuk kasus privat): deploy, deploy ulang tanpa jeda, versi baru, rollback ke digest lama (termasuk setelah image-nya dihapus → pull ulang), penolakan di luar allowlist, image arm64-saja ditolak, image melewati batas ukuran ditolak, image yang butuh root gagal dengan diagnosis lalu berhasil setelah perintah start diisi.
- **Penerimaan manual** di server Ubuntu 26.04: `nineguard` dan `9router` (tabel di atas) jalan, dapat domain HTTPS, dan bertahan restart.
- **Panel:** smoke test pola `web/test/smoke-deploy.mjs` untuk pilihan Image, review, dan perintah start.

## Dokumentasi

`docs/spec.md` §4–§5, `docs/architecture.md` (tabel "What can run"), README dua bahasa, CHANGELOG dua bahasa, dan contoh `docs/examples/` berisi Dockerfile + workflow GitHub Actions yang "siap Runova" (non-root, tulis ke `/data`, baca `PORT`).

## Diserahkan ke pembuat

- Cara progres pull dilaporkan ke panel saat periksa (polling, SSE, atau WebSocket yang sudah ada), selama panel tidak terlihat macet.
- Nama dan letak fungsi, susunan file, bentuk pesan error persis (bahasa Indonesia, gaya pesan yang ada).
- Cara menghitung ukuran dari progress stream, selama layer yang sama tidak dihitung dua kali.

## Nanti (di luar fase 1)

- **Image yang benar-benar butuh root:** `userns-remap` di daemon Docker. Berlaku untuk seluruh daemon dan range UID bawaannya (mulai 100000) bentrok dengan skema `100000 + user.id`, jadi butuh keputusan dev Runova.
- Cek ukuran sebelum pull lewat client registry.
