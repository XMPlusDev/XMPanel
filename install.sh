#!/usr/bin/env bash
# XMPanel installer: Docker, the panel (API, website, MariaDB, Redis, phpMyAdmin), nginx and HTTPS.
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/XMPlusDev/XMPanel/main/install.sh)
#
# Running it again keeps your .env, database and uploads, and refreshes the compose and nginx files
# (the old ones are copied to backups/). 

set -euo pipefail

DIR="${XMPANEL_DIR:-/opt/xmpanel}"
API_IMAGE="xmplusdev/xmpanel-api:latest"
CLI="/usr/bin/XMPanel"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; RESET='\033[0m'
step() { echo -e "${GREEN}==> $*${RESET}"; }
warn() { echo -e "${YELLOW}! $*${RESET}"; }
die()  { echo -e "${RED}Error: $*${RESET}" >&2; exit 1; }

# ask VAR "question" [default] [secret]
ask() {
  local __var=$1 __text=$2 __def=${3:-} __secret=${4:-} __in=""
  local __prompt="${__text}${__def:+ [$__def]}: "
  if [[ -n "$__secret" ]]; then
    read -rsp "$(echo -e "${CYAN}${__prompt}${RESET}")" __in </dev/tty; echo
  else
    read -rp "$(echo -e "${CYAN}${__prompt}${RESET}")" __in </dev/tty
  fi
  printf -v "$__var" '%s' "${__in:-$__def}"
}

secret() { openssl rand -hex "${1:-16}"; }

valid_host() { [[ "$1" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]]; }

install_packages() {
  step "Installing required packages"
  if command -v apt-get >/dev/null; then
    apt-get update -y && apt-get install -y curl openssl ca-certificates nano
  elif command -v dnf >/dev/null; then
    dnf install -y curl openssl ca-certificates nano
  elif command -v yum >/dev/null; then
    yum install -y curl openssl ca-certificates nano
  else
    die "unsupported system: apt, dnf or yum is needed"
  fi
}

install_docker() {
  if ! command -v docker >/dev/null; then
    step "Installing Docker"
    local script; script=$(mktemp)
    curl -fsSL https://get.docker.com -o "$script"
    sh "$script"
    rm -f "$script"
  fi
  command -v systemctl >/dev/null && systemctl enable --now docker >/dev/null 2>&1 || true
  docker compose version >/dev/null 2>&1 || die "the Docker Compose plugin is missing: https://docs.docker.com/compose/install/linux/"
}

# the value of a key in .env ("" when it is not there)
env_get() { [[ -f "$DIR/.env" ]] && grep -m1 "^$1=" "$DIR/.env" | cut -d= -f2- || true; }

# replace one line of .env, or add it; every other line stays. Written into the same file (the API
# container has it mounted).
env_set() {
  local tmp; tmp=$(mktemp)
  K="$1" V="$2" awk '
    index($0, ENVIRON["K"] "=") == 1 { print ENVIRON["K"] "=" ENVIRON["V"]; found = 1; next }
    { print }
    END { if (!found) print ENVIRON["K"] "=" ENVIRON["V"] }' "$DIR/.env" > "$tmp"
  cat "$tmp" > "$DIR/.env"
  rm -f "$tmp"
}

# a password or key is only made when there is none: replacing one in use would lock the panel out of
# its database, or leave its encrypted data unreadable
env_keep() { [[ -n "$(env_get "$1")" ]] || env_set "$1" "$2"; }

write_env() {
  if [[ -f "$DIR/.env" ]]; then
    local reply=""
    ask reply "$DIR/.env exists. Update the installer's settings in it (other lines stay)? [y/N]" "n"
    [[ "${reply,,}" == y* ]] || { step "Keeping $DIR/.env as it is"; return; }
    cp -p "$DIR/.env" "$DIR/.env.$(date +%Y%m%d-%H%M%S).bak"
  elif command -v docker >/dev/null && docker volume ls -q 2>/dev/null | grep -qx "$(basename "$DIR")_mariadb_data"; then
    die "a database from an earlier install exists but $DIR/.env is gone. Restore that .env: a new one has different passwords."
  fi

  step "Settings (press Enter to keep a value shown in brackets)"
  local api_host ui_host email cf_token app_port old_token
  ask ui_host  "Website domain (for example panel.example.com)" "$(env_get UI_HOST)"
  ask api_host "API domain (for example api.example.com)" "$(env_get API_HOST)"
  ui_host=${ui_host,,}; api_host=${api_host,,}
  valid_host "$ui_host"  || die "not a domain name: $ui_host"
  valid_host "$api_host" || die "not a domain name: $api_host"
  [[ "$ui_host" != "$api_host" ]] || die "the website and the API need two different domains"
  ask email "Email for Let's Encrypt" "$(env_get CERT_EMAIL)"
  [[ "$email" == *@*.* ]] || die "not an email address: $email"
  local mode
  mode=$(env_get CERT_MODE)
  ask mode "Certificate check: dns (Cloudflare token) or http (port 80)" "${mode:-dns}"
  mode=${mode,,}
  [[ "$mode" == dns || "$mode" == http ]] || die "enter dns or http"
  if [[ "$mode" == dns ]]; then
    old_token=$(env_get CERT_PROVIDER_ENV_CF_DNS_API_TOKEN)
    ask cf_token "Cloudflare API token (Zone - DNS - Edit), input hidden${old_token:+, Enter keeps it}" "" secret
    cf_token=${cf_token:-$old_token}
    [[ -n "$cf_token" ]] || die "the token is needed for dns mode"
  else
    warn "${ui_host}, www.${ui_host} and ${api_host} must already point here, with port 80 open"
  fi
  app_port=$(env_get APP_PORT)
  ask app_port "Internal API port" "${app_port:-9000}"
  [[ "$app_port" =~ ^[0-9]+$ ]] || die "not a port: $app_port"

  umask 077
  if [[ ! -f "$DIR/.env" ]]; then
    # a new install starts from the sample that ships in the API image, so every setting the panel
    # knows is there with its comment; the values below are then written over it. The image is
    # pulled if it is not here yet.
    step "Creating $DIR/.env from the image's .env.example"
    if ! { docker run --rm --entrypoint cat "$API_IMAGE" /app/.env.example > "$DIR/.env" 2>/dev/null && [[ -s "$DIR/.env" ]]; }; then
      warn "the image has no .env.example: starting from an empty .env"
      : > "$DIR/.env"
    fi
  fi
  touch "$DIR/.env"
  env_set APP_NAME "$(env_get APP_NAME | grep . || echo XMPlus)"
  env_set APP_URL "https://${api_host}"
  env_set APP_PORT "$app_port"
  #env_keep APP_KEY "base64:$(openssl rand -base64 32)"
  env_keep APP_LOCALE en
  env_set API_HOST "$api_host"
  env_set UI_HOST "$ui_host"

  env_set DB_CONNECTION mysql
  env_set DB_HOST xmpanel_mariadb
  env_set DB_PORT 3306
  env_keep DB_DATABASE xmpanel
  env_keep DB_USERNAME xmpanel
  env_keep DB_PASSWORD "$(secret 16)"
  env_keep DB_ROOT_PASSWORD "$(secret 24)"
  
  env_keep ADMIN_SETUP_TOKEN "$(secret 24)"

  env_set ENABLE_REDIS true
  env_set REDIS_HOST xmpanel_redis
  env_set REDIS_PORT 6379
  env_keep REDIS_PASSWORD "$(secret 24)"
  env_set REDIS_MAX_MEMORY 512mb

  env_keep REVERB_APP_ID 10000
  env_keep REVERB_APP_KEY "$(secret 16)"
  env_keep REVERB_APP_SECRET "$(secret 24)"
  env_set REVERB_HOST "$api_host"
  env_set REVERB_PORT 443
  env_set REVERB_SCHEME https

  env_keep DEBUG_PASSWORD "$(secret 12)"

  env_set CERT_ENABLED true
  env_set CERT_MODE "$mode"
  env_set CERT_DOMAIN "${api_host},${ui_host},www.${ui_host}"
  env_set CERT_EMAIL "$email"
  if [[ "$mode" == dns ]]; then
    env_set CERT_DNS_PROVIDER cloudflare
    env_set CERT_PROVIDER_ENV_CF_DNS_API_TOKEN "$cf_token"
  fi
  env_set ACCOUNT_CERTS true
  env_keep REDIS_TLS true
  umask 022
}

# the files that belong to the installer: replaced on every run, the old ones kept in backups/
write_files() {
  local stamp f
  stamp=$(date +%Y%m%d-%H%M%S)
  mkdir -p "$DIR/nginx" "$DIR/storage"
  for f in docker-compose.yml ecosystem.config.cjs nginx/api.conf nginx/ui.conf nginx/accounts.conf nginx/acme.conf; do
    if [[ -f "$DIR/$f" ]]; then
      mkdir -p "$DIR/backups/$stamp/$(dirname "$f")"
      cp "$DIR/$f" "$DIR/backups/$stamp/$f"
    fi
  done

  cat > "$DIR/docker-compose.yml" <<'XM_EOF'
services:
  # nginx with the config files in nginx/; ${API_HOST}, ${UI_HOST} and ${APP_PORT} come from .env
  xmpanel_nginx-proxy:
    image: nginx:alpine
    container_name: xmpanel_nginx-proxy
    ports:
      - "80:80"
      - "443:443"
    environment:
      - API_HOST=${API_HOST}
      - UI_HOST=${UI_HOST}
      - APP_PORT=${APP_PORT}
      - NGINX_ENVSUBST_FILTER=^(API_HOST|UI_HOST|APP_PORT)$$
    volumes:
      - ./nginx/api.conf:/etc/nginx/templates/api.conf.template:ro
      - ./nginx/ui.conf:/etc/nginx/templates/ui.conf.template:ro
      - ./nginx/accounts.conf:/etc/nginx/conf.d/accounts.conf:ro
      - ./nginx/acme.conf:/etc/nginx/templates/acme.conf.template:ro
      - ./storage/app/certs:/etc/nginx/certs:ro
    depends_on:
      xmpanel_api:
        condition: service_healthy
    networks:
      - app_network
    restart: ${RESTART_POLICY:-unless-stopped}

  # restarts nginx when the panel's certificate is new or renewed
  xmpanel_certwatch:
    container_name: xmpanel_certwatch
    image: xmplusdev/xmpanel-certwatch:latest
    environment:
      - CERT_PRIMARY=${API_HOST}
      - CERTS_DIR=/certs/certificates
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - ./storage/app/certs:/certs
    depends_on:
      - xmpanel_nginx-proxy
    restart: ${RESTART_POLICY:-unless-stopped}

  xmpanel_api:
    container_name: xmpanel_api
    image: xmplusdev/xmpanel-api:latest
    expose:
      - "${APP_PORT}"
    env_file: .env
    environment:
      - HOST_ETC=/host/etc
      - XMPLUS_ENV_FILE_OVERRIDES=true
      - ACCOUNT_CERTS=${ACCOUNT_CERTS}
    networks:
      - app_network
    volumes:
      - ./storage:/app/storage
      - ./.env:/app/.env
      - /etc/os-release:/host/etc/os-release:ro
    depends_on:
      xmpanel_mariadb:
        condition: service_healthy
      xmpanel_redis:
        condition: service_healthy
    restart: ${RESTART_POLICY:-unless-stopped}
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:${APP_PORT}/api/health && test -s /app/storage/app/certs/certificates/${API_HOST}.crt && test -s /app/storage/app/certs/certificates/${API_HOST}.key"]
      interval: 10s
      timeout: 10s
      retries: 30
      start_period: 120s

  xmpanel_ui:
    container_name: xmpanel_ui
    image: xmplusdev/xmpanel-ui:latest
    expose:
      - "3000"
    volumes:
      - ./ecosystem.config.cjs:/app/ecosystem.config.cjs
    networks:
      - app_network
    depends_on:
      xmpanel_api:
        condition: service_healthy
    restart: ${RESTART_POLICY:-unless-stopped}

  xmpanel_mariadb:
    container_name: xmpanel_mariadb
    image: mariadb:12.2
    environment:
      MYSQL_ROOT_PASSWORD: ${DB_ROOT_PASSWORD}
      MYSQL_DATABASE: ${DB_DATABASE}
      MYSQL_USER: ${DB_USERNAME}
      MYSQL_PASSWORD: ${DB_PASSWORD}
      MYSQL_TCP_PORT: ${DB_PORT:-3306}
    networks:
      - app_network
    volumes:
      - mariadb_data:/var/lib/mysql
    restart: ${RESTART_POLICY:-unless-stopped}
    ports:
      - "127.0.0.1:${DB_PORT:-3306}:${DB_PORT:-3306}"
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 15s
      timeout: 15s
      retries: 10
      start_period: 30s

  xmpanel_phpmyadmin:
    container_name: xmpanel_phpmyadmin
    image: phpmyadmin:latest
    environment:
      PMA_HOST: xmpanel_mariadb
      PMA_PORT: ${DB_PORT:-3306}
      MYSQL_ROOT_PASSWORD: ${DB_ROOT_PASSWORD}
      PMA_ARBITRARY: 0
      UPLOAD_LIMIT: 128M
    networks:
      - app_network
    ports:
      - "127.0.0.1:8082:80"
    depends_on:
      xmpanel_mariadb:
        condition: service_healthy
    restart: ${RESTART_POLICY:-unless-stopped}

  xmpanel_redis:
    container_name: xmpanel_redis
    # REDIS_TLS=true in .env adds a TLS port for the nodes (built from docker/redis)
    image: xmplusdev/xmpanel-redis:latest
    environment:
      - REDIS_TLS=${REDIS_TLS:-false}
      - REDIS_PASSWORD=${REDIS_PASSWORD}
      - API_HOST=${API_HOST}
    command: >
      redis-server
      --requirepass ${REDIS_PASSWORD}
      --port 6379
      --maxmemory ${REDIS_MAX_MEMORY:-512mb}
      --maxmemory-policy allkeys-lru
      --appendonly yes
      --appendfsync everysec
      --save 60 1
      --save 300 100
      --bind 0.0.0.0
      --protected-mode yes
    networks:
      - app_network
    ports:
      - "${REDIS_BIND:-127.0.0.1}:${REDIS_PORT:-6379}:6379"
      - "${REDIS_TLS_PORT:-6380}:6380"
    volumes:
      - redis_data:/data
      - ./storage/app/certs:/certs:ro
    restart: ${RESTART_POLICY:-unless-stopped}
    healthcheck:
      test: ["CMD-SHELL", "redis-cli -p ${REDIS_PORT:-6379} -a ${REDIS_PASSWORD} ping"]
      interval: 10s
      timeout: 5s
      retries: 5
      start_period: 10s

volumes:
  mariadb_data:
  redis_data:

networks:
  app_network:
    driver: bridge
XM_EOF
  cat > "$DIR/ecosystem.config.cjs" <<'XM_EOF'
module.exports = {
  apps: [
    {
      name: 'XMPanelUI',
      script: '.output/server/index.mjs',
      instances: 'max',
      exec_mode: 'cluster',
      watch: false,
      env: {
        API_URL: 'http://xmpanel_api:9000',
        PORT: 3000,
        DEBUG: false,
        SESSION_HTTPONLY: true,
        SESSION_SECURE: true,
        SESSION_SAME_SITE: 'lax',
        TRUSTED_PROXIES: '127.0.0.0/8,::1/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7'
      }
    }
  ]
}
XM_EOF
  cat > "$DIR/nginx/api.conf" <<'XM_EOF'
# The panel's API (API_HOST). ${API_HOST} and ${APP_PORT} are filled in from .env when nginx starts.

# The API answers with data, and a page of its own in few places: the docs, the debug dashboard, the
# error pages, and the pages of plugins, which come with a policy of their own (a plugin's is a sandbox).
# So the Content-Security-Policy below is sent only on an answer that has none, and what it allows is
# nothing but a page that is the docs.
map $uri $api_csp_default {
    default   "default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
    /api/docs "default-src 'none'; script-src https://cdn.jsdelivr.net; style-src 'unsafe-inline' https:; font-src https: data:; img-src 'self' data: https:; connect-src 'self' https:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
}

map $upstream_http_content_security_policy $api_csp {
    ""      $api_csp_default;
    default "";
}

server {
    listen 443 ssl;
    http2 on;
    server_name ${API_HOST};

    # the certificate the panel issues; it is saved under the first name in CERT_DOMAIN
    ssl_certificate     /etc/nginx/certs/certificates/${API_HOST}.crt;
    ssl_certificate_key /etc/nginx/certs/certificates/${API_HOST}.key;
    ssl_protocols TLSv1.2 TLSv1.3;

    client_max_body_size 120m;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "geolocation=(), microphone=(), camera=()" always;

    # empty (so not sent) when the API has sent a policy of its own, which then stands
    add_header Content-Security-Policy $api_csp always;

    # looked up when a request arrives, so a restarted container is found again
    resolver 127.0.0.11 valid=30s;
    set $api http://xmpanel_api:${APP_PORT};

    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-Host $host;
    proxy_set_header X-Forwarded-Port $server_port;

    location /api/health {
        access_log off;
        proxy_pass $api;
    }

    # web sockets
    location ~ ^/(api/reverb/|app) {
        access_log off;
        proxy_pass $api;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port $server_port;
        proxy_cache_bypass $http_upgrade;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        proxy_connect_timeout 5s;
        proxy_buffering off;
        proxy_request_buffering off;
    }

    # images and fonts served by the API can be kept by the browser
    location ~* ^/api/.*\.(?:jpg|jpeg|gif|png|ico|svg|webp|woff|woff2|ttf|eot|otf)$ {
        access_log off;
        proxy_pass $api;
        expires 1y;
        add_header Cache-Control "public, immutable";
        add_header X-Content-Type-Options "nosniff" always;
    }

    location / {
        access_log off;
        proxy_pass $api;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_connect_timeout 60s;
        proxy_send_timeout 60s;
        proxy_read_timeout 60s;
        proxy_buffer_size 16k;
        proxy_buffers 4 16k;
        proxy_busy_buffers_size 32k;
    }

    location ~ /\.ht {
        return 404;
    }
}
XM_EOF
  cat > "$DIR/nginx/ui.conf" <<'XM_EOF'
# The website (UI_HOST), and www.UI_HOST sent on to it. ${UI_HOST} and ${API_HOST} are filled in
# from .env when nginx starts.

# The website puts a nonce (X-CSP-Nonce) on the scripts it carries inline, and it changes with every
# page. It is written into script-src below, in place of 'unsafe-inline'. A response without one (a
# file, an error page of nginx's own) gets none, and has no inline script to allow.
map $upstream_http_x_csp_nonce $ui_script_nonce {
    ""      "";
    default "'nonce-$upstream_http_x_csp_nonce'";
}

server {
    listen 443 ssl;
    http2 on;
    server_name www.${UI_HOST};

    # one certificate covers these names: list them all in CERT_DOMAIN
    ssl_certificate     /etc/nginx/certs/certificates/${API_HOST}.crt;
    ssl_certificate_key /etc/nginx/certs/certificates/${API_HOST}.key;
    ssl_protocols TLSv1.2 TLSv1.3;

    return 301 https://${UI_HOST}$request_uri;
}

server {
    listen 443 ssl;
    http2 on;
    server_name ${UI_HOST};

    ssl_certificate     /etc/nginx/certs/certificates/${API_HOST}.crt;
    ssl_certificate_key /etc/nginx/certs/certificates/${API_HOST}.key;
    ssl_protocols TLSv1.2 TLSv1.3;

    # the file manager takes videos up to 100 MB
    client_max_body_size 120m;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Permissions-Policy "geolocation=(), microphone=(), camera=()" always;
    add_header Content-Security-Policy "default-src 'self'; script-src 'self' https: $ui_script_nonce 'unsafe-eval'; style-src 'self' 'unsafe-inline' https:; img-src 'self' data: https:; font-src 'self' https: data:; connect-src 'self' https: wss:; frame-src 'self' https://challenges.cloudflare.com https://js.stripe.com https://hooks.stripe.com https://checkout.paystack.com https://*.flutterwave.com https://www.paypal.com https://www.sandbox.paypal.com https://openapi.alipay.com/gateway.do https://www.coinpayments.net https://api-m.paypal.com https://api-m.sandbox.paypal.com https://api.plisio.net/api/v1 https://api.zarinpal.com/pg/v4/payment https://embed.tawk.to; object-src 'none'; base-uri 'self'; frame-ancestors 'self'" always;

    resolver 127.0.0.11 valid=30s;
    set $ui http://xmpanel_ui:3000;

    location / {
        access_log off;
        proxy_pass $ui;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Port $server_port;
        proxy_set_header Connection "";
        # for this server only: the nonce is not passed on to the browser as a header
        proxy_hide_header X-CSP-Nonce;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_buffer_size 16k;
        proxy_buffers 4 16k;
        proxy_busy_buffers_size 32k;
    }
}
XM_EOF
  cat > "$DIR/nginx/acme.conf" <<'XM_EOF'
server {
    listen 80;
    server_name ${API_HOST} ${UI_HOST} www.${UI_HOST};

    # http mode renewals: nginx holds port 80 by then, so pass the check to the API
    location ^~ /.well-known/acme-challenge/ {
        resolver 127.0.0.11 valid=10s;
        set $acme http://xmpanel_api:80;
        proxy_pass $acme;
        proxy_set_header Host $host;
    }

    location / {
        return 301 https://$host$request_uri;
    }
}
XM_EOF
  cat > "$DIR/nginx/accounts.conf" <<'XM_EOF'
# Sellers' and resellers' own domains, and the Custom Sublink hosts: subscription links only.
# Each is a name pointed at this server. Mounted into nginx-proxy as
# /etc/nginx/conf.d/accounts.conf.
#
# nginx picks an exact server_name first, so the panel's own hosts (the ones nginx-proxy
# generates) are never taken by these: the pattern only catches names nothing else serves.
# The certificate is chosen by the name the visitor asks for, from the files the API writes, so a
# new or renewed one is used without a reload. A name with no certificate fails the handshake.

# The website puts a nonce (X-CSP-Nonce) on the scripts it carries inline, and it changes with every
# page. It is written into script-src below, in place of 'unsafe-inline'. A response without one (a
# file, an error page of nginx's own) gets none, and has no inline script to allow. Named apart from
# the ones in ui.conf, so that this file stands on its own.
map $upstream_http_x_csp_nonce $account_script_nonce {
    ""      "";
    default "'nonce-$upstream_http_x_csp_nonce'";
}

# What the website needs on these domains: no payment pages here, so no payment frames.
map $host $account_csp {
    default "default-src 'self'; script-src 'self' https: $account_script_nonce 'unsafe-eval'; style-src 'self' 'unsafe-inline' https:; img-src 'self' data: https:; font-src 'self' https: data:; connect-src 'self' https: wss:; frame-src 'self' https://challenges.cloudflare.com https://embed.tawk.to; object-src 'none'; base-uri 'self'; frame-ancestors 'self'";
}

server {
    listen 80;
    server_name ~^.+$;

    # Let's Encrypt's proof that the name points here (the API writes the token)
    location ^~ /.well-known/acme-challenge/ {
        root /etc/nginx/certs/acme;
        default_type text/plain;
    }

    location / {
        return 301 https://$host$request_uri;
    }
}

server {
    listen 443 ssl;
    server_name ~^.+$;

    ssl_certificate     /etc/nginx/certs/domains/$ssl_server_name.crt;
    ssl_certificate_key /etc/nginx/certs/domains/$ssl_server_name.key;
    ssl_protocols TLSv1.2 TLSv1.3;

    # looked up when a request arrives, so nginx starts even while the UI is still starting
    resolver 127.0.0.11 valid=30s;
    set $account_upstream http://xmpanel_ui:3000;

    proxy_http_version 1.1;
    proxy_set_header Host $host;
    # set here, never passed through from the visitor: the panel serves a seller's
    # subscriptions on their own domain only
    proxy_set_header X-Forwarded-Host $host;
    proxy_set_header X-Forwarded-Proto https;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Real-IP $remote_addr;
    # the nonce is for the policy below, and is not passed on to the browser as a header
    proxy_hide_header X-CSP-Nonce;

    # A location that sets a header of its own (the two below) takes none from here: it repeats this one.
    add_header Content-Security-Policy $account_csp always;

    # These domains are for subscriptions only: no sign-in, panel or other pages here.

    # the subscription links
    location ~ ^/(link|api/subscribe)/[A-Za-z0-9_-]+/?$ {
        proxy_pass $account_upstream;
    }

    # what the apps ask for on the domain their link came from
    location ~ ^/api/client/(subscription/(info|servers|stats)|update|download)$ {
        proxy_pass $account_upstream;
    }

    # The subscription information page (a link opened in a browser lands on it), with only what it
    # loads: its files, the public settings and texts, the logo and the lookup itself. Nothing that
    # signs in: every other /api path stays closed, so a sign-in form reached from it cannot be used.
    location = /subscription/lookup {
        # tells the website this domain is for subscriptions only (no moving to other pages)
        add_header Set-Cookie "XMPlus-Sub-Only=1; Path=/; Secure; SameSite=Lax" always;
        add_header Content-Security-Policy $account_csp always;
        proxy_pass $account_upstream;
    }
    location ~ ^/(maintainance|restricted)$ {
        proxy_pass $account_upstream;
    }
    location ^~ /_nuxt/ {
        proxy_pass $account_upstream;
    }
    location ^~ /api/_nuxt_icon/ {
        proxy_pass $account_upstream;
    }
    location ~ ^/(icons\.css|favicon\.ico|logo\.svg)$ {
        proxy_pass $account_upstream;
    }
    location ~ ^/api/(config|lang|access|subscription/info)$ {
        proxy_pass $account_upstream;
    }
    location ~ ^/api/file/uploads/(logos|favicons|images)/[A-Za-z0-9_.-]+$ {
        proxy_pass $account_upstream;
    }

    # Anything else in a browser is sent to an address the website has no page at, so the visitor
    # sees the website's own "page not found". (Showing it at the address asked for would let the
    # website's scripts draw the page that address has, such as the sign-in form.)
    location = /subscription/not-found {
        # tells the website this domain is for subscriptions only (no moving to other pages)
        add_header Set-Cookie "XMPlus-Sub-Only=1; Path=/; Secure; SameSite=Lax" always;
        add_header Content-Security-Policy $account_csp always;
        proxy_pass $account_upstream;
    }
    location / {
        if ($request_method ~ ^(GET|HEAD)$) {
            return 302 /subscription/not-found;
        }
        return 404;
    }
    # no page for API calls: a plain refusal
    location /api/ {
        return 404;
    }
}
XM_EOF
}

# the storage folder is mounted over the one in the image, so it starts as a copy of it
seed_storage() {
  step "Preparing storage"
  docker run --rm -u 0 --entrypoint sh -v "$DIR/storage:/out" "$API_IMAGE" -c '
    set -e
    cp -a -n /app/storage/. /out/ 2>/dev/null || true
    # API messages and UI locales come with the release: refresh them, keeping the previous ones
    for d in lang i18n; do
      if [ -d /app/storage/app/$d ]; then
        mkdir -p /out/app/$d.previous /out/app/$d
        cp -a /out/app/$d/. /out/app/$d.previous/ 2>/dev/null || true
        cp -a -u /app/storage/app/$d/. /out/app/$d/
      fi
    done
    # the IP database comes with the release too; profiles are edited in the panel, so only
    # missing ones are added
    mkdir -p /out/app/ip2location /out/app/profiles
    cp -a -u /app/storage/app/ip2location/. /out/app/ip2location/
    for f in /app/storage/app/profiles/*; do [ -e "/out/app/profiles/${f##*/}" ] || cp -a "$f" /out/app/profiles/; done
    # the folders of the sellers and resellers domain certificates: the panel (user 10001) makes them
    # itself at start, but cannot when the certs folder was first made by another user (the certificate
    # service runs as root). They are open to read, as the proxy workers read the files as another user.
    mkdir -p /out/app/certs/acme /out/app/certs/domains
    chmod 755 /out/app/certs /out/app/certs/acme /out/app/certs/domains
    chown -R 10001 /out'
  chown 10001 "$DIR/.env"
  chmod 600 "$DIR/.env"
}

install_cli() {
  cat > "$CLI" <<'XM_CLI'
#!/usr/bin/env bash
# XMPanel management: run without arguments for the menu.

DIR="__DIR__"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()   { echo -e "${GREEN}[✔]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
info()  { echo -e "${BLUE}[i]${NC} $*"; }
error() { echo -e "${RED}[✘]${NC} $*"; }
line()  { echo "————————————————"; }

[[ $EUID -eq 0 ]] || { error "This script must be run with the root user!"; exit 1; }

dc() { docker compose "$@"; }

installed() {
  [[ -f "$DIR/docker-compose.yml" && -f "$DIR/.env" ]] && cd "$DIR" && return 0
  error "Panel is not installed. Please run the installer first"
  return 1
}

# 0 running and healthy, 1 not running, 2 not installed
state() {
  [[ -f "$DIR/docker-compose.yml" ]] || return 2
  [[ "$(docker inspect --format='{{.State.Health.Status}}' xmpanel_api 2>/dev/null)" == healthy ]]
}

env_get() { grep -m1 "^$1=" "$DIR/.env" 2>/dev/null | cut -d= -f2-; }

# written in place (not sed -i): the file is mounted into the API container, which must keep seeing it
env_set() {
  local tmp; tmp=$(mktemp)
  grep -v "^$1=" "$DIR/.env" > "$tmp"
  echo "$1=$2" >> "$tmp"
  cat "$tmp" > "$DIR/.env"
  rm -f "$tmp"
}

wait_healthy() {
  local i
  for i in $(seq 1 24); do state && return 0; sleep 5; done
  return 1
}

cert_file() { echo "storage/app/certs/certificates/$(env_get API_HOST).crt"; }

# the certificate exists and covers the API, website and www names now in .env
cert_ok() {
  local f h api ui
  f=$(cert_file); api=$(env_get API_HOST); ui=$(env_get UI_HOST)
  [[ -s "$f" && -s "${f%.crt}.key" ]] || return 1
  for h in "$api" "$ui" "www.$ui"; do
    openssl x509 -in "$f" -noout -checkhost "$h" | grep -q "does match" || return 1
  done
}

# settings that follow from API_HOST and UI_HOST
sync_domains() {
  local api ui
  api=$(env_get API_HOST); ui=$(env_get UI_HOST)
  [[ -n "$api" && -n "$ui" ]] || { error "API_HOST and UI_HOST must be set in .env"; return 1; }
  env_set APP_URL "https://$api"
  env_set REVERB_HOST "$api"
  env_set CERT_DOMAIN "$api,$ui,www.$ui"
}

# "up -d" (with any extra options), issuing a new certificate first when the domains have changed
apply() {
  sync_domains || return 1
  if cert_ok; then dc up -d "$@"; return; fi

  warn "No certificate for these domains yet: issuing a new one"
  local host dir old i
  host=$(env_get API_HOST)
  dir=storage/app/certs/certificates
  old="backups/certs-$(date +%Y%m%d-%H%M%S)"
  dc stop xmpanel_certwatch xmpanel_nginx-proxy
  # moved away so the API cannot reuse it
  mkdir -p "$old" && chmod 700 "$old"
  mv "$dir/$host".* "$old/" 2>/dev/null

  if [[ "$(env_get CERT_MODE)" == http ]]; then
    dc -f docker-compose.yml -f - up -d --force-recreate xmpanel_api <<'XM_HTTP'
services:
  xmpanel_api:
    ports:
      - "80:80"
      - "443:443"
XM_HTTP
  else
    dc up -d --force-recreate xmpanel_api
  fi

  for i in $(seq 1 30); do cert_ok && break; sleep 10; done
  if ! cert_ok; then
    error "No new certificate. Check DNS and 'xmpanel api', then run 'xmpanel restart'"
    cp -a "$old/." "$dir/" 2>/dev/null
    dc up -d --force-recreate
    return 1
  fi
  log "New certificate issued"
  dc up -d --force-recreate
}

start() {
  apply || return 1
  if wait_healthy; then log "Panel started successfully"; else error "Panel failed to start. Please check the log information"; return 1; fi
}

stop() {
  if dc stop; then log "Panel successfully stopped"; else error "The panel could not be stopped"; return 1; fi
}

restart() {
  apply --force-recreate || return 1
  if wait_healthy; then log "Panel restarted successfully. Use 'xmpanel log' to view the operation log"
  else error "Panel may have failed to start. Use 'xmpanel log' to check the log information"; return 1; fi
}

status() { dc ps; }

# whether the containers come back after a reboot
enable() {
  env_set RESTART_POLICY unless-stopped && dc up -d && log "Auto-start panel on system boot enabled successfully" ||
    { error "Failed to enable panel auto-start on system boot"; return 1; }
}

disable() {
  env_set RESTART_POLICY '"no"' && dc up -d && log "Auto-start panel on system boot disabled successfully" ||
    { error "Failed to disable panel auto-start on system boot"; return 1; }
}

# follow logs; Ctrl+C comes back to the menu
logs() {
  trap ':' INT
  dc logs -f --tail 200 "$@"
  trap - INT
}

backup() {
  local out="backups/$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$out" && chmod 700 "$out"
  if dc exec -T xmpanel_mariadb sh -c 'mariadb-dump --single-transaction -uroot -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"' > "$out/database.sql" &&
     cp .env "$out/.env" && tar -czf "$out/storage.tar.gz" storage; then
    log "Backup saved to $DIR/$out"
  else
    error "Backup failed"; return 1
  fi
}

update() {
  backup || { error "Update cancelled: nothing was changed"; return 1; }
  warn "Pulling latest Docker images..."
  dc pull || { error "Failed to pull latest images. Please check your network or image registry"; return 1; }
  # API messages, UI locales and the IP database come with the release. Profiles are edited in the
  # panel, so only missing ones are added.
  docker run --rm -u 0 --entrypoint sh -v "$DIR/storage:/out" xmplusdev/xmpanel-api:latest -c '
    set -e
    cd /app/storage/app
    mkdir -p /out/app/lang /out/app/i18n /out/app/ip2location /out/app/profiles
    cp -a -u lang/. /out/app/lang/
    cp -a -u i18n/. /out/app/i18n/
    cp -a -u ip2location/. /out/app/ip2location/
    for f in profiles/*; do [ -e "/out/app/$f" ] || cp -a "$f" /out/app/profiles/; done
    chown -R 10001 /out/app/lang /out/app/i18n /out/app/ip2location /out/app/profiles' \
    || { error "Failed to copy the release files into storage"; return 1; }
  dc up -d
  docker image prune -f >/dev/null
  if wait_healthy; then log "Panel updated and restarted successfully"; else error "Updated, but the panel is not healthy yet"; return 1; fi
}

# secrets are hidden: this is often copied into a support message
config() {
  info "Current configuration ($DIR/.env), secrets hidden:"
  line
  sed -E 's/^([A-Z0-9_]*(KEY|SECRET|PASSWORD|TOKEN)[A-Z0-9_]*=).+/\1********/' .env
  line
}

edit() { "${EDITOR:-nano}" .env && apply; }

admin() { dc exec xmpanel_api ./XMPanel create-admin; }

# images left without a name by updates; images in use and data are never touched
clean() {
  local count
  count=$(docker images -f dangling=true -q | wc -l)
  if [[ "$count" -eq 0 ]]; then log "No dangling images to remove"; return 0; fi
  info "Removing $count dangling image(s)..."
  if docker image prune -f; then log "Dangling images removed"; else error "Could not remove the dangling images"; return 1; fi
}

uninstall() {
  local a b
  read -rp "Are you sure you want to uninstall XMPanel? [n]: " a
  [[ "$a" == [yY] ]] || return 0
  read -rp "ALSO delete the database, uploads and .env? This cannot be undone. Type DELETE: " b
  if [[ "$b" == DELETE ]]; then
    dc down -v --rmi all
    cd / && rm -rf "$DIR" /usr/bin/XMPanel /usr/bin/xmpanel
    log "Panel and its data removed"
    exit 0
  fi
  dc down
  log "Containers removed. Data is kept in $DIR and in Docker volumes"
}

api()     { logs xmpanel_api; }
ui()      { logs xmpanel_ui; }
mariadb_logs() { logs xmpanel_mariadb; }
redis()   { logs xmpanel_redis; }
nginx_logs()   { logs xmpanel_nginx-proxy; }

show_status() {
  state
  case $? in
    0) echo -e "Panel Status: ${GREEN}Running${NC}" ;;
    1) echo -e "Panel Status: ${YELLOW}Not Running${NC}" ;;
    *) echo -e "Panel Status: ${RED}Not Installed${NC}"; return ;;
  esac
  if [[ "$(env_get RESTART_POLICY)" == *no* ]]; then echo -e "Automatically start on boot: ${RED}No${NC}"
  else echo -e "Automatically start on boot: ${GREEN}Yes${NC}"; fi
}

menu() {
  local n item
  while true; do
    echo
    echo -e "  ${GREEN}XMPanel Management${NC}"
    line
    n=0
    for item in "Show Configuration" "Update Panel" "Uninstall Panel" - \
                "Start Panel" "Stop Panel" "Restart Panel" "View Panel Status" "View Panel Log" - \
                "Enable Panel Auto-Start" "Disable Panel Auto-Start" - \
                "View API Docker Logs" "View UI Docker Logs" "View MariaDB Docker Logs" "View Redis Docker Logs" "View Nginx Docker Logs" - \
                "Edit Configuration" "Create Administrator" "Backup Panel" "Clean Dangling Images" "Exit"; do
      if [[ "$item" == - ]]; then line; else echo -e "  ${GREEN}${n}.${NC} ${item}"; n=$((n + 1)); fi
    done
    line
    show_status
    echo
    read -rp "Please enter selection [0-19]: " n || exit 0
    case "$n" in
      0) installed && config ;;
      1) installed && update ;;
      2) installed && uninstall ;;
      3) installed && start ;;
      4) installed && stop ;;
      5) installed && restart ;;
      6) installed && status ;;
      7) installed && logs ;;
      8) installed && enable ;;
      9) installed && disable ;;
      10) installed && api ;;
      11) installed && ui ;;
      12) installed && mariadb_logs ;;
      13) installed && redis ;;
      14) installed && nginx_logs ;;
      15) installed && edit ;;
      16) installed && admin ;;
      17) installed && backup ;;
      18) installed && clean ;;
      19) exit 0 ;;
      *) echo -e "${RED}Please enter the correct number [0-19]${NC}" ;;
    esac
    echo
    read -rp "$(echo -e "${YELLOW}Press enter to return to the main menu: ${NC}")" _ || exit 0
  done
}

case "${1:-}" in
  "")      menu ;;
  start|stop|restart|status|enable|disable|update|config|uninstall|api|ui|redis|edit|admin|backup|clean)
           installed && "$1" ;;
  log)     installed && logs ;;
  mariadb) installed && mariadb_logs ;;
  nginx|npm) installed && nginx_logs ;;
  *)       menu ;;
esac
XM_CLI
  sed -i "s|__DIR__|$DIR|" "$CLI"
  chmod 755 "$CLI"
  ln -sf "$CLI" /usr/bin/xmpanel
}

start_panel() {
  cd "$DIR"
  step "Downloading images"
  docker compose pull
  seed_storage
  local host waited=0
  host=$(grep -m1 '^API_HOST=' .env | cut -d= -f2)
  if [[ "$(env_get CERT_MODE)" == http && ! -s "storage/app/certs/certificates/${host}.crt" ]]; then
    step "Issuing the certificate: the API takes ports 80 and 443, nginx stays off"
    docker compose stop xmpanel_nginx-proxy >/dev/null 2>&1 || true
    docker compose -f docker-compose.yml -f - up -d xmpanel_api <<'XM_HTTP'
services:
  xmpanel_api:
    ports:
      - "80:80"
      - "443:443"
XM_HTTP
  else
    step "Starting the panel (the first start issues the certificate, which takes a few minutes)"
    docker compose up -d || warn "not everything started yet"
  fi

  while [[ ! -s "storage/app/certs/certificates/${host}.crt" ]] && (( waited < 300 )); do sleep 10; waited=$((waited + 10)); done
  if [[ ! -s "storage/app/certs/certificates/${host}.crt" ]]; then
    docker compose logs --tail 30 xmpanel_api
    die "no certificate yet. Check DNS, port 80 (http mode) or the Cloudflare token (dns mode) in $DIR/.env, then run the installer again"
  fi
  docker compose up -d
  docker compose restart xmpanel_nginx-proxy >/dev/null
}

main() {
  [[ $EUID -eq 0 ]] || die "run this as root"
  [[ -r /dev/tty ]] || die "an interactive terminal is needed"
  install_packages
  install_docker
  mkdir -p "$DIR"
  write_env
  write_files
  install_cli
  start_panel

  local reply=""
  ask reply "Create an administrator account now? [Y/n]" "y"
  [[ "${reply,,}" == y* ]] && "$CLI" admin || true

  local ui api
  ui=$(grep -m1 '^UI_HOST=' "$DIR/.env" | cut -d= -f2)
  api=$(grep -m1 '^API_HOST=' "$DIR/.env" | cut -d= -f2)
  echo
  step "Installed"
  echo "  Website:  https://${ui}"
  echo "  API:      https://${api}"
  echo "  Files:    ${DIR}   (passwords are in .env: back it up)"
  echo "  Manage:   xmpanel   (menu), or: xmpanel start|stop|restart|status|log|update|clean"
  echo
  warn "Point ${ui}, www.${ui} and ${api} at this server, and open ports 80 and 443."
  warn "Port 6379 (Redis) is for your nodes: allow it from their IP addresses only."
}

[[ -n "${XMPANEL_SOURCE_ONLY:-}" ]] || main "$@"