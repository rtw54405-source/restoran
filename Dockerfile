# Multi-stage Dockerfile untuk Laravel 13 + React (Inertia) + Vite
# Optimal untuk Fly.io: PHP-FPM + Nginx + Supervisor + Cron dalam satu image
# Process groups via fly.toml: web (nginx+php-fpm), queue (worker), scheduler (cron)

###############################################################################
# Stage 1: Build frontend assets (Vite + React)
###############################################################################
FROM node:22-bookworm-slim AS frontend

WORKDIR /app

# Install hanya dependency yang dibutuhkan untuk build
COPY package.json package-lock.json ./
# Skip puppeteer download (tidak dibutuhkan untuk production build)
ENV PUPPETEER_SKIP_DOWNLOAD=true
RUN npm ci --no-audit --no-fund

# Copy source dan build aset (vite build + vite build --ssr)
COPY resources/ ./resources/
COPY public/ ./public/
COPY tsconfig.json vite.config.js vitest.config.js postcss.config.js tailwind.config.js ./

RUN npm run build

###############################################################################
# Stage 2: Install PHP dependencies (composer)
###############################################################################
FROM composer:2 AS composer

WORKDIR /app

COPY composer.json composer.lock ./
RUN composer install --no-interaction --no-plugins --no-scripts --prefer-dist --no-dev --optimize-autoloader

###############################################################################
# Stage 3: Production image dengan PHP-FPM + Nginx + Supervisor
###############################################################################
FROM php:8.3-fpm-bookworm AS production

# Default Fly.io app name; bisa di-override via build arg
ARG APP_NAME=restoran
ENV APP_NAME=${APP_NAME}

# Install system dependencies yang dibutuhkan Laravel + extensions PHP
# libpng, libzip, libxml2, libcurl untuk gd/zip/xml/curl
# libpq-dev untuk PostgreSQL (opsional, jika pakai Fly Postgres/Neon)
# default-mysql-client untuk debugging jika pakai MySQL
RUN apt-get update && apt-get install -y --no-install-recommends \
        nginx \
        supervisor \
        cron \
        libpng-dev \
        libjpeg62-turbo-dev \
        libfreetype6-dev \
        libzip-dev \
        libxml2-dev \
        libpq-dev \
        libonig-dev \
        libicu-dev \
        unzip \
        git \
        curl \
        default-mysql-client \
        postgresql-client \
    && docker-php-ext-configure gd --with-freetype --with-jpeg \
    && docker-php-ext-install -j$(nproc) \
        gd \
        pdo_mysql \
        pdo_pgsql \
        pgsql \
        mysqli \
        zip \
        bcmath \
        intl \
        opcache \
        pcntl \
        mbstring \
        exif \
    && rm -rf /var/lib/apt/lists/*

# Konfigurasi OPcache untuk production
ENV PHP_OPCACHE_ENABLE=1 \
    PHP_OPCACHE_MEMORY_CONSUMPTION=128 \
    PHP_OPCACHE_MAX_ACCELERATED_FILES=20000 \
    PHP_OPCACHE_VALIDATE_TIMESTAMPS=0

RUN echo "[opcache]\nopcache.enable=1\nopcache.memory_consumption=128\nopcache.max_accelerated_files=20000\nopcache.validate_timestamps=0\nopcache.revalidate_freq=2\nopcache.fast_shutdown=1" >> /usr/local/etc/php/conf.d/opcache-recommended.ini \
    && echo "memory_limit = 256M\nupload_max_filesize = 64M\npost_max_size = 64M\nmax_execution_time = 120\n" > /usr/local/etc/php/conf.d/custom.ini

WORKDIR /var/www/html

# Copy composer dependencies dari stage 2
COPY --from=composer /app/vendor ./vendor

# Copy aplikasi (exclude yang akan di-override)
COPY --chown=www-data:www-data . .

# Copy hasil build frontend dari stage 1
COPY --from=frontend --chown=www-data:www-data /app/public/build ./public/build

# Pastikan direktori storage & bootstrap/cache ada dan writable
RUN mkdir -p storage/framework/cache/data \
             storage/framework/sessions \
             storage/framework/views \
             storage/logs \
             storage/app/public \
             bootstrap/cache \
    && chown -R www-data:www-data storage bootstrap/cache \
    && chmod -R ug+rwX storage bootstrap/cache

# Setup nginx config
COPY deploy/flyio/nginx.conf /etc/nginx/nginx.conf

# Setup supervisor config (untuk web process: php-fpm + nginx)
COPY deploy/flyio/supervisor-web.conf /etc/supervisor/conf.d/web.conf

# Setup cron untuk scheduler
COPY deploy/flyio/laravel-cron /etc/cron.d/laravel
RUN chmod 0644 /etc/cron.d/laravel \
    && crontab /etc/cron.d/laravel

# Entrypoint script
COPY deploy/flyio/docker-entrypoint.sh /usr/local/bin/docker-entrypoint
RUN chmod +x /usr/local/bin/docker-entrypoint

# Expose HTTP
EXPOSE 8080

ENTRYPOINT ["docker-entrypoint"]
