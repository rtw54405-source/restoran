#!/bin/bash
# docker-entrypoint.sh — inisialisasi Laravel sebelum start proses utama
# Mode: "web" (default), "queue", "scheduler", "migrate"
#
# Fly.io process groups:
#   web       -> entrypoint web (init + supervisord nginx+php-fpm)
#   queue     -> entrypoint queue (init + php artisan queue:work)
#   scheduler -> cron -f (foreground)
#   migrate   -> init + php artisan migrate --force, lalu exit

set -e

: "${APP_ENV:=production}"
: "${APP_KEY:=}"
: "${DB_CONNECTION:=mysql}"

# Tentukan mode dari argumen pertama
MODE="${1:-web}"
if [[ "$MODE" == "web" || "$MODE" == "queue" || "$MODE" == "scheduler" || "$MODE" == "migrate" ]]; then
    shift
fi

cd /var/www/html

# Function: jalankan inisialisasi Laravel (sekali per container startup)
init_laravel() {
    echo "[entrypoint] APP_ENV=$APP_ENV, DB_CONNECTION=$DB_CONNECTION, MODE=$MODE"

    # Pastikan direktori storage writable (mount volume mungkin kosong)
    mkdir -p storage/framework/cache/data \
             storage/framework/sessions \
             storage/framework/views \
             storage/logs \
             storage/app/public \
             bootstrap/cache

    # Storage symlink (idempotent — tidak error jika sudah ada)
    if [ ! -L public/storage ]; then
        su www-data -s /bin/bash -c "php artisan storage:link" || true
    fi

    # Generate APP_KEY jika kosong (hanya sekali; user harus set permanent via fly secrets)
    if [ -z "$APP_KEY" ]; then
        echo "[entrypoint] APP_KEY kosong — generate sementara (SET PERMANENT VIA: fly secrets set APP_KEY=...)"
        php artisan key:generate
    fi

    # Cache config & routes untuk performance (production only)
    if [ "$APP_ENV" = "production" ]; then
        su www-data -s /bin/bash -c "php artisan config:cache" || true
        su www-data -s /bin/bash -c "php artisan route:cache" || true
        su www-data -s /bin/bash -c "php artisan view:cache" || true
        su www-data -s /bin/bash -c "php artisan event:cache" || true
    fi
}

# Function: jalankan migrasi database (idempotent, aman untuk retry)
run_migrations() {
    echo "[entrypoint] Running database migrations..."
    su www-data -s /bin/bash -c "php artisan migrate --force --graceful" || {
        echo "[entrypoint] WARNING: migration gagal — lanjut untuk process group non-web"
    }
}

case "$MODE" in
    web)
        init_laravel
        # Migration dijalankan sekali di web process (sebelum start server)
        # Process group lain (queue, scheduler) akan menerima schema yang sudah ada
        run_migrations
        echo "[entrypoint] Starting supervisord (nginx + php-fpm)..."
        exec /usr/bin/supervisord -c /etc/supervisor/conf.d/web.conf
        ;;

    queue)
        init_laravel
        echo "[entrypoint] Starting queue worker..."
        # --tries=3: retry 3x sebelum fail
        # --backoff=60: tunggu 60s antara retry
        # --max-time=3600: restart worker tiap jam untuk memory leak mitigation
        # --memory=128: limit memory 128MB per worker
        exec su www-data -s /bin/bash -c "exec php artisan queue:work --tries=3 --backoff=60 --max-time=3600 --memory=128"
        ;;

    scheduler)
        init_laravel
        echo "[entrypoint] Starting cron daemon for Laravel scheduler..."
        # Cron -f = foreground mode
        exec cron -f
        ;;

    migrate)
        init_laravel
        run_migrations
        echo "[entrypoint] Migration done."
        exit 0
        ;;

    *)
        # Mode lain: jalankan command yang diberikan (mis. "php artisan tinker")
        exec "$@"
        ;;
esac
