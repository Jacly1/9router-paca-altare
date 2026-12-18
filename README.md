# 9Router + Paca — satu app untuk Altare (runtime Node.js)

Repo gabungan supaya Paca bisa jalan di slot app Altare yang sekarang dipakai
9Router (plan Always Free: 1 slot, 1 port HTTP, 4 GiB RAM, 1.25 CPU).
**Altare tidak menjalankan Dockerfile** (runtime app yang ada hanya
Node.js/Static), jadi `setup.sh` melakukan apa yang dulu dilakukan
Dockerfile: mengunduh binary/asset Paca dari layer image resmi `pacaai/*`
di DockerHub (tanpa Docker, lewat registry API — lihat `fetch-paca.py`),
mengunduh Bun + Caddy, lalu clone + build 9Router. Dockerfile lama
tetap disertakan sebagai referensi, tidak dipakai Altare.
Satu app menjalankan: Caddy (gateway, port publik), 9Router (Next.js),
Paca API (Go), Paca realtime (Bun), Paca agent-runner (Go), Paca MCP (Node),
dan SPA Paca sebagai file statis. State eksternal: PostgreSQL + Valkey +
object storage S3 dari Altare.

## Strategi routing (satu port, tanpa prefix)

Kedua aplikasi **tidak mendukung path prefix**: Paca hardcode `/api/v1/*`,
`/ws/socket.io`, `/assets/*` di build web-nya (tidak ada `base` di
`vite.config.ts`, tidak ada basepath router), dan 9Router hardcode `/api/*`,
`/_next/*`, `/dashboard*`. Jadi routing-nya **namespace split di root**,
yang namespace-nya terverifikasi tidak tumpang tindih:

| Path | Ke |
|---|---|
| `/` dan semua route SPA lain (`/projects/*`, `/assets/*`, …) | Paca web (statis) |
| `/api/v1/*` kecuali subpath LLM di bawah | Paca API |
| `/ws/*`, `/storage/*`, `/plugins*/*`, `/oauth/*`, `/.well-known/oauth-*`, `/mcp*`, `/agent-bridge/ws`, `/environments/*/terminal/ws` | Paca |
| `/v1*`, `/v1beta*`, `/codex*`, `/responses` | 9Router (endpoint LLM) |
| `/api/v1/{chat,messages,models,embeddings,images,audio,videos,search,web,responses,systemone}*` | 9Router |
| `/api/*` sisanya (`providers`, `keys`, `combos`, `settings`, …) | 9Router |
| `/dashboard*`, `/login*`, `/landing*`, `/callback*`, `/_next/*` | 9Router |

Konsekuensi yang diterima:
- Root domain sekarang membuka **Paca**; dashboard 9Router pindah ke
  `https://<domain>/dashboard` (login di `/login`). Endpoint LLM tidak
  berubah: base URL klien tetap `https://<domain>/v1`.
- Favicon root milik Paca.
- Kalau 9Router upstream menambah subpath `/api/v1/<baru>` di luar daftar di
  atas, subpath itu akan salah masuk ke Paca sampai Caddyfile diperbarui.
  Sebaliknya resource Paca baru di `/api/v1/*` otomatis benar.
- Fitur sandbox agent Paca (spawn container per percakapan, static
  environment, terminal) **tidak jalan**: butuh Docker socket, tidak ada di
  Altare. Board, task, sprint, dokumen, realtime, MCP, dan ACP bridge lokal
  tetap jalan.

Alternatif yang lebih bersih kalau mau: beli **extra port (11,25 bolts,
sekali bayar)** di Altare lalu jalankan Paca di port kedua dengan domain
sendiri — tidak perlu namespace split. Repo ini tidak mengasumsikan itu.

## Env yang harus diisi di Altare

Env 9Router yang sudah ada **jangan diubah/dihapus** (termasuk `JWT_SECRET`,
`API_KEY_SECRET`, `INITIAL_PASSWORD`, `REQUIRE_API_KEY`, `AUTH_COOKIE_SECURE`,
`BASE_URL`, `NEXT_PUBLIC_BASE_URL`, `HOSTNAME`). Nama yang bentrok dengan
Paca dihindari dengan prefix `PACA_*`; `start.sh` memetakannya per proses.

Tambahkan env baru berikut (nilai rahasia dibuat sendiri, jangan commit):

| Env | Isi |
|---|---|
| `DATABASE_URL` | Connection string PostgreSQL Altare, mis. `postgres://user:pass@host:5432/db?sslmode=require` (sesuaikan dengan yang ditampilkan console) |
| `REDIS_URL` | Connection string Valkey Altare, mis. `redis://:pass@host:6379/0` |
| `PUBLIC_URL` | `https://9router-8zzd.go.altare.global` |
| `PACA_JWT_SECRET` | Acak ≥32 byte (`openssl rand -hex 32`) — **berbeda** dari `JWT_SECRET` 9Router |
| `PACA_ADMIN_USERNAME` | Username admin Paca pertama (default `admin`) |
| `PACA_ADMIN_PASSWORD` | Password admin Paca pertama |
| `PACA_ENCRYPTION_KEY` | Acak (`openssl rand -base64 48`) |
| `PACA_INTERNAL_KEY` | Acak (`openssl rand -hex 32`), dipakai API ↔ agent-runner |
| `STORAGE_PROVIDER` | `s3` |
| `STORAGE_ENDPOINT` | Endpoint S3 U3 Altare (host:port atau URL sesuai console) |
| `STORAGE_BUCKET` | Nama bucket U3 yang dibuat untuk Paca |
| `STORAGE_ACCESS_KEY_ID` | Access key U3 |
| `STORAGE_SECRET_ACCESS_KEY` | Secret key U3 |
| `STORAGE_REGION` | Region U3 (default `us-east-1`) |
| `STORAGE_USE_SSL` | `true` bila endpoint https |
| `STORAGE_PUBLIC_URL` | Kosongkan untuk presigned URL langsung ke U3, atau `https://9router-8zzd.go.altare.global/storage` bila mau lewat gateway (set juga `STORAGE_UPSTREAM=host:port` endpoint S3) |
| `PLUGINS_STORE` | `s3` (disarankan; disk container mungkin tidak persisten) |

Opsional: `PACA_COOKIE_SECURE` (default `true`), `PACA_WORKER_CONCURRENCY`
(default `2`, diturunkan dari 10 demi RAM 4 GiB).

Catatan data 9Router: `DATA_DIR` default-nya folder `data/` di repo ini
(bisa dioverride lewat env `DATA_DIR`). Kalau app Altare yang sekarang
menyimpan data 9Router (SQLite provider/combo) di path lain dan path itu
persisten, data lama **tidak otomatis ikut** — periksa dulu di console
apakah ada volume/persistent storage dan di path apa, lalu set env
`DATA_DIR` ke path itu sebelum deploy. Kalau tidak ada storage persisten,
data 9Router memang sudah hilang tiap redeploy selama ini.

## Langkah deploy di Altare (lewat browser)

Command persis untuk app Altare (runtime Node.js 22, root directory `./`):

| Field | Isi |
|---|---|
| Install command | `bash setup.sh install` |
| Build command | `bash setup.sh build` |
| Start command | `bash start.sh` |

`setup.sh` idempoten: unduhan Paca (~108 MB) dan Bun (~35 MB) dilewati
bila `vendor/` sudah ada, clone/npm install 9Router dilewati bila
`ninerouter/` sudah ada, `next build` dilewati bila `.next/BUILD_ID`
sudah ada. Apakah disk app Altare bertahan antar-deploy belum terverifikasi;
kalau tidak, setiap deploy mengunduh + build ulang dari nol (lama, dan
9Router down selama itu).

1. Di console Altare, buat dulu resource gratisnya: **PostgreSQL** (1×),
   **Valkey** (1×), **Object storage U3** + 1 bucket. Catat connection
   string/endpoint/key-nya.
2. Buka app `9router` yang Live → catat/screenshot semua env + command
   saat ini sebagai cadangan rollback.
3. Tambahkan env baru dari tabel di atas ke app yang sama. Jangan ubah env
   9Router yang sudah ada.
4. Ganti source app ke repo ini (`Jacly1/9router-paca-altare`, branch
   `main`), lalu set install/build/start command sesuai tabel di atas.
   Port publik tetap 26057; Caddy membaca `$PORT`.
5. Deploy. Build akan lama (unduh Paca/Bun + clone + npm install + build
   Next.js 9Router) dan 9Router down selama proses. Pantau log: urutan
   sehatnya `[start] starting paca-api`, `paca-realtime`,
   `paca-agent-runner`, `paca-mcp`, `9router`, `starting caddy gateway`.
6. Verifikasi:
   - `https://9router-8zzd.go.altare.global/` → halaman login Paca.
   - `https://9router-8zzd.go.altare.global/dashboard` → dashboard 9Router.
   - `https://9router-8zzd.go.altare.global/v1/models` → respons 9Router
     (401 tanpa API key itu normal bila `REQUIRE_API_KEY` aktif).
   - Login Paca dengan `PACA_ADMIN_USERNAME`/`PACA_ADMIN_PASSWORD`, buat
     project + task, cek realtime (buka dua tab, ubah task).
7. Rollback bila gagal: kembalikan source app ke repo `decolua/9router`
   master, install `npm install --include=dev`, build
   `npx next build --turbopack`, start `node custom-server.js --port 26057`,
   env lama (env `PACA_*` boleh dibiarkan, tidak mengganggu), redeploy.

## Risiko tersisa

- **RAM 4 GiB untuk 6 proses.** 9Router dibatasi heap Node 1 GiB
  (`--max-old-space-size=1024`). Di bawah beban LLM + Paca bersamaan bisa
  OOM; gejala: container restart, log `[start] FATAL: process ... exited`.
- **Deploy di Altare belum teruji.** Yang sudah divalidasi lokal:
  `setup.sh install` benar-benar mengunduh layer image Paca 0.23.0 dari
  DockerHub (~108 MB) + Bun 1.3.4; binary API/agent-runner/Caddy statis
  dan jalan; `caddy validate` lolos dengan binary hasil unduhan;
  `start.sh`/`setup.sh` lolos `sh -n` dan fail-fast env bekerja.
  Belum teruji: clone + npm install + `next build` 9Router lewat
  `setup.sh` (butuh waktu/RAM besar), batas waktu build Altare, apakah
  `python3`/`git`/`curl` tersedia di runtime Node Altare, dan apakah
  disk app bertahan antar-deploy.
- PostgreSQL gratis Altare hanya 256 MB RAM / 1 GB storage; Valkey 64 MB.
  Cukup untuk pemakaian pribadi, bukan tim besar.
- Migrasi database Paca dijalankan API saat start (perilaku upstream);
  backup PostgreSQL sebelum upgrade versi Paca.
- Update Paca = naikkan `PACA_VERSION` (env atau default di `setup.sh`); update 9Router =
  redeploy (clone master terbaru) — keduanya sekaligus menguji ulang
  namespace split di Caddyfile.
