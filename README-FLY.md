# Deploy ke Fly.io — Panduan Lengkap

Panduan deploy aplikasi POS Laravel (`restoran`) ke Fly.io dengan arsitektur:
- **Web** (nginx + php-fpm) — serve HTTP
- **Queue worker** (`php artisan queue:work`) — proses Job antrian
- **Scheduler** (cron daemon) — jalankan Laravel Scheduler
- **Persistent volume** — file upload user
- **Fly Postgres** (atau MySQL eksternal) — database

## Prasyarat

1. Akun Fly.io: https://fly.io (login via dashboard `warga-rt-01`)
2. `flyctl` CLI ter-install di mesin lokal Anda:
   ```bash
   # macOS
   brew install flyctl
   # Linux
   curl -L https://fly.io/install.sh | sh
   # Windows (PowerShell)
   pwsh -Command "irm https://fly.io/install.ps1 | iex"
   ```
3. Login:
   ```bash
   flyctl auth login
   ```
4. Repo GitHub `rtw54405-source/restoran` sudah ter-push (selesai di langkah sebelumnya)

## File yang sudah disiapkan di repo

```
Dockerfile                          # Multi-stage: Node build + PHP-FPM + Nginx + Supervisor
fly.toml                            # Konfigurasi Fly.io (process groups, volume, scaling)
.dockerignore                       # Exclude file yang tidak perlu di image
deploy/flyio/
  ├── docker-entrypoint.sh          # Init: storage link, migrate, cache config, start supervisor
  ├── nginx.conf                    # Nginx server block untuk Laravel
  ├── supervisor-web.conf           # Supervisor: manage nginx + php-fpm
  └── laravel-cron                  # Cron: jalankan schedule:run setiap menit
```

## Langkah Deploy

### Langkah 1: Inisialisasi Fly.io app (sekali saja)

Jika app `restoran` belum ada di akun Fly.io Anda:

```bash
cd point-of-sales
flyctl launch --no-deploy --name restoran --region sin
```

- `--no-deploy`: hanya setup app, belum deploy
- `--name restoran`: nama app (harus unik global di Fly.io; kalau `restoran` sudah dipakai, ganti dengan `restoran-rt` atau `restoran-pos`)
- `--region sin`: Singapore (terdekat untuk Indonesia). Alternatif: `hkg` (Hong Kong), `tyo` (Tokyo)

Jika `flyctl launch` menanyakan konfirmasi overwrite `fly.toml` atau `Dockerfile`, jawab **No** — pakai file yang sudah ada di repo.

Jika app sudah ada, skip langkah ini.

### Langkah 2: Buat database (PostgreSQL via Fly Postgres)

**Opsi A — Fly Postgres (direkomendasikan, paling simpel)**

```bash
# Buat Postgres cluster 1-node (cukup untuk production UMKM)
flyctl postgres create --name restoran-db --region sin --vm-size shared-cpu-1x --volume-size 1

# Attach database ke app restoran
flyctl postgres attach --postgres-app restoran-db --app restoran
```

Perintah attach otomatis set secret `DATABASE_URL` di app. Tapi Laravel default baca `DB_*` vars, jadi kita perlu map secara eksplisit:

```bash
# Set secret agar Laravel pakai PostgreSQL dengan koneksi yang benar
flyctl secrets set --app restoran \
  DB_CONNECTION=pgsql \
  DB_HOST=$(flyctl postgres list --json | jq -r '.[0].hostname') \
  DB_PORT=5432 \
  DB_DATABASE=restoran \
  DB_USERNAME=postgres \
  DB_PASSWORD=<password-yang-ditampilkan-saat-create>
```

**Opsi B — MySQL eksternal (PlanetScale, Aiven, RDS)**

```bash
flyctl secrets set --app restoran \
  DB_CONNECTION=mysql \
  DB_HOST=<mysql-host> \
  DB_PORT=3306 \
  DB_DATABASE=<dbname> \
  DB_USERNAME=<user> \
  DB_PASSWORD=<pass>
```

**Opsi C — Neon (PostgreSQL serverless, jika sudah punya akun)**

```bash
flyctl secrets set --app restoran \
  DB_CONNECTION=pgsql \
  DB_HOST=ep-xxx.us-east-2.aws.neon.tech \
  DB_PORT=5432 \
  DB_DATABASE=restoran \
  DB_USERNAME=<neon-user> \
  DB_PASSWORD=<neon-pass> \
  DB_SSLMODE=require
```

### Langkah 3: Set secret aplikasi (production values)

```bash
flyctl secrets set --app restoran \
  APP_KEY=base64:$(php -r "echo base64_encode(random_bytes(32));") \
  APP_URL=https://restoran.fly.dev \
  APP_DEBUG=false \
  APP_ENV=production \
  SENTRY_LARAVEL_DSN=<sentry-dsn-kalau-pakai> \
  # WhatsApp via Fonnte (kalau sudah migrate)
  WA_SERVICE_URL=https://api.fonnte.com \
  WA_SERVICE_TOKEN=<fonnte-token> \
  WA_ENABLED=true \
  # Mail (kalau pakai SMTP)
  MAIL_MAILER=smtp \
  MAIL_HOST=<smtp-host> \
  MAIL_PORT=587 \
  MAIL_USERNAME=<smtp-user> \
  MAIL_PASSWORD=<smtp-pass> \
  MAIL_ENCRYPTION=tls \
  # Sanctum stateful domains (kalau pakai mobile app)
  SANCTUM_STATEFUL_DOMAINS=restoran.fly.dev
```

Catatan:
- Generate APP_KEY di mesin lokal Anda (`php -r "echo base64_encode(random_bytes(32));"`) lalu prefix `base64:`. Atau biarkan entrypoint generate otomatis saat startup pertama (tapi disarankan set permanent).
- `WA_SERVICE_URL` & `WA_SERVICE_TOKEN` untuk Fonnte **perlu adaptasi `WhatsAppService.php` dulu** (lihat section "Migrasi WhatsApp ke Fonnte" di bawah).

### Langkah 4: Buat persistent volume untuk file upload

```bash
flyctl volumes create restoran_storage --region sin --size 1
```

Volume ini sudah di-map di `fly.toml` ke `/var/www/html/storage`. Ukuran 1GB cukup untuk awal; bisa di-scale up nanti via `flyctl volumes extend <id> --size 5`.

### Langkah 5: Deploy

```bash
flyctl deploy
```

Proses yang terjadi:
1. Build Docker image (multi-stage: Node build → Composer install → PHP-FPM image)
2. Push image ke Fly.io registry
3. **Release command** jalan dulu: `docker-entrypoint migrate` → `php artisan migrate --force`
4. Jika migration sukses, promote VM baru:
   - VM `web` mulai (nginx + php-fpm via supervisord)
   - VM `queue` mulai (`php artisan queue:work`)
   - VM `scheduler` mulai (cron daemon → schedule:run tiap menit)
5. HTTP healthcheck `GET /up` dicek, kalau 200 → traffic switch

### Langkah 6: Verifikasi

```bash
# Lihat status app
flyctl status

# Lihat logs real-time
flyctl logs

# SSH ke VM web untuk debugging
flyctl ssh console

# Cek proses yang jalan
flyctl machine list
```

Test akses: `https://restoran.fly.dev/up` → harus return 200 OK.

### Langkah 7: Setup custom domain (opsional)

```bash
flyctl certs add restoran.yourdomain.com
```

Fly.io akan berikan CNAME record untuk Anda arahkan dari DNS provider. Setelah DNS resolve, SSL otomatis aktif.

## Migrasi WhatsApp ke Fonnte (opsional, recommended)

Aplikasi saat ini memanggil Node.js service lokal (`whatsapp-service/server.js`). Untuk Fly.io, paling efisien pakai Fonnte (WhatsApp API SaaS) agar tidak perlu menjalankan Node daemon.

**Patch `app/Services/WhatsAppService.php`** agar memanggil Fonnte API:

```php
// Ganti method baseUrl() dan serviceToken() + send() dan status()
// Contoh minimal:

private function baseUrl(): string
{
    return rtrim(env('WA_SERVICE_URL', 'https://api.fonnte.com'), '/');
}

private function serviceToken(): ?string
{
    return env('WA_SERVICE_TOKEN'); // Fonnte API token
}

public function send(string $target, string $message, ?Outlet $outlet = null): bool
{
    try {
        $res = Http::withToken($this->serviceToken())
            ->timeout(15)
            ->post($this->baseUrl().'/send-message', [
                'target' => $target,
                'message' => $message,
                'countryCode' => '62', // Indonesia
            ]);

        return $res->successful() && ($res->json()['status'] ?? false);
    } catch (\Exception $e) {
        return false;
    }
}

public function status(?Outlet $outlet = null): array
{
    try {
        $res = Http::withToken($this->serviceToken())
            ->timeout(5)
            ->get($this->baseUrl().'/device');

        if ($res->successful()) {
            $data = $res->json();
            return ['connected' => ($data['status'] ?? false), 'raw' => $data];
        }
        return ['connected' => false, 'error' => 'unreachable'];
    } catch (\Exception $e) {
        return ['connected' => false, 'error' => $e->getMessage()];
    }
}

// Method start() dan disconnect() tidak ada di Fonnte — return dummy
// (device connect/disconnect manage via dashboard Fonnte)
public function start(?Outlet $outlet = null): array
{
    return ['status' => true, 'message' => 'Fonnte manages device via dashboard'];
}

public function disconnect(?Outlet $outlet = null): bool
{
    return true; // no-op
}
```

Setelah patch:
- Hapus folder `whatsapp-service/` (tidak perlu lagi)
- Tambahkan `WA_SERVICE_URL=https://api.fonnte.com` dan `WA_SERVICE_TOKEN=<token>` di Fly.io secrets
- Commit & deploy ulang

## Command yang berguna untuk operasional

```bash
# Run artisan command di Fly.io (tanpa SSH)
flyctl ssh console -C "php artisan migrate:status"
flyctl ssh console -C "php artisan db:seed --class=DemoSeeder"
flyctl ssh console -C "php artisan optimize:clear"
flyctl ssh console -C "php artisan tinker"

# Scale up/down process groups
flyctl scale count web=2 queue=1 scheduler=1   # web jadi 2 VM (high availability)

# Restart app
flyctl apps restart restoran

# Update secrets
flyctl secrets set --app restoran NEW_VAR=value

# Cek secret names (tidak menampilkan value)
flyctl secrets list --app restoran

# Hapus app (kalau perlu reset total)
flyctl apps destroy restoran
```

## Troubleshooting

### Migration gagal saat release command
```bash
flyctl logs --instance <release-instance-id>
# atau disable release_command sementara di fly.toml:
# [deploy]
#   release_command = ""
# lalu jalankan manual via SSH setelah deploy:
flyctl ssh console -C "php artisan migrate --force"
```

### 502 Bad Gateway setelah deploy
- Cek `flyctl logs` untuk error PHP-FPM
- Kemungkinan APP_KEY belum diset → `flyctl secrets set APP_KEY=base64:...`
- Kemungkinan storage tidak writable → cek volume mount

### Queue worker OOM (out of memory)
```bash
# Scale up memory VM queue
flyctl scale vm queue --memory 512mb
```

### File upload hilang setelah restart
- Volume hanya persistent di process `web`. Jika queue job write file, file hilang.
- Solusi: pindah storage ke S3/R2 (`FILESYSTEM_DISK=s3` + config `filesystems.php`)

### Cron scheduler tidak jalan
```bash
flyctl ssh console -C "crontab -l"        # harus show "* * * * * ... schedule:run"
flyctl ssh console -C "cat /var/log/laravel-scheduler.log"
flyctl ssh console -C "php artisan schedule:list"
```

### WhatsApp service tidak connect (kalau belum migrate ke Fonnte)
Node.js `whatsapp-service/server.js` **tidak otomatis jalan** di konfigurasi ini. Tambahkan process group baru di `fly.toml` jika tetap pakai Node:

```toml
[processes]
  web = "web"
  queue = "queue"
  scheduler = "scheduler"
  whatsapp = "whatsapp"

[[vm]]
  size = "shared-cpu-1x"
  memory = "512mb"
  processes = ["whatsapp"]

# Mount volume terpisah untuk WhatsApp session storage
[[mounts]]
  source = "whatsapp_session"
  destination = "/var/www/html/whatsapp-service/.wwebjs_auth"
  processes = ["whatsapp"]
```

Lalu update `docker-entrypoint.sh` untuk handle mode `whatsapp`:
```bash
whatsapp)
    init_laravel
    cd /var/www/html/whatsapp-service
    npm install --omit=dev
    exec node server.js
    ;;
```

**Tapi sangat disarankan migrate ke Fonnte** untuk avoid kompleksitas ini.

## Estimasi biaya bulanan di Fly.io

| Komponen | Spec | Biaya |
|---|---|---|
| Web VM | shared-cpu-1x, 512MB | $1.94 |
| Queue VM | shared-cpu-1x, 256MB | $1.29 |
| Scheduler VM | shared-cpu-1x, 256MB | $1.29 |
| Volume storage | 1GB | $0.15 |
| Fly Postgres | shared-cpu-1x, 256MB + 1GB vol | ~$1.94 |
| Bandwidth | 100GB free, lalu $0.02/GB | $0-2 |
| **Total** | | **~$6.6/bln** (Rp ~105rb) |

Lebih murah dari Vercel + Neon + external worker (~$23-59/bln).

## Sumber daya

- Fly.io Laravel docs: https://fly.io/docs/laravel/
- flyctl reference: https://fly.io/docs/flyctl/
- Fonnte API docs: https://docs.fonnte.com
- Laravel deployment best practices: https://laravel.com/docs/deployment
