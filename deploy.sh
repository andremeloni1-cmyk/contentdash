#!/usr/bin/env bash
#
# deploy.sh — one-command production deploy for BrightBean Studio on a VPS.
#
# Two modes:
#   • Bundled Caddy (default)  — this stack owns ports 80/443 and provisions
#                                its own HTTPS certificate. Best for a VPS
#                                dedicated to this app.
#   • Reverse-proxy (--proxy)  — no bundled Caddy; the app is published on a
#                                host port and YOUR existing proxy (nginx,
#                                Caddy, Traefik, NPM, Coolify, a load balancer)
#                                terminates HTTPS and routes to it. Best when
#                                the server already runs other apps on 80/443.
#
# What it does either way (idempotently — safe to re-run to update):
#   1. Verifies Docker + the Compose plugin (offers to install Docker on
#      Debian/Ubuntu if missing and running interactively).
#   2. Creates .env from .env.example on first run.
#   3. Generates SECRET_KEY and ENCRYPTION_KEY_SALT once (never rotated on
#      re-run — rotating ENCRYPTION_KEY_SALT would make already-stored,
#      encrypted platform tokens undecryptable).
#   4. Wires the production settings (DEBUG=false, ALLOWED_HOSTS, APP_URL,
#      DATABASE_URL, and either APP_DOMAIN for Caddy or APP_HOST_* for the
#      published port in reverse-proxy mode).
#   5. Builds and starts the stack and waits for the app to report healthy.
#
# Usage:
#   ./deploy.sh <domain>                       bundled Caddy on 80/443
#   ./deploy.sh <domain> --proxy <port>        behind your own proxy on <port>
#   ./deploy.sh <domain> --proxy <port> --bind 127.0.0.1
#
# Examples:
#   ./deploy.sh studio.example.com
#   ./deploy.sh studio.example.com --proxy 3012
#
# Optional environment variables:
#   ADMIN_EMAIL, ADMIN_PASSWORD    if both are set, a Django superuser is
#                                  created non-interactively after deploy.
#   APP_PORT, APP_HOST_BIND        alternative to --proxy/--bind flags.
#
# Run this from the repository root, on the VPS, as a user that can talk to
# Docker (root, or a member of the `docker` group).

set -euo pipefail

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
BOLD=$(printf '\033[1m'); GREEN=$(printf '\033[32m'); YELLOW=$(printf '\033[33m')
RED=$(printf '\033[31m'); DIM=$(printf '\033[2m'); RESET=$(printf '\033[0m')

info()  { printf '%s==>%s %s\n' "$GREEN$BOLD" "$RESET" "$*"; }
warn()  { printf '%s==>%s %s\n' "$YELLOW$BOLD" "$RESET" "$*"; }
err()   { printf '%s==>%s %s\n' "$RED$BOLD" "$RESET" "$*" >&2; }
die()   { err "$*"; exit 1; }

usage() {
  sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
}

# Generate an alphanumeric secret of length $1 (default 50). Alphanumeric only
# so the value is always safe to splice into .env with sed below.
gen_secret() {
  local n="${1:-50}"
  LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c "$n" || true
}

# set_env KEY VALUE — set (or replace, un-commenting if needed) KEY in .env.
# VALUEs here are domains, URLs, ports, booleans and alphanumeric secrets —
# none of which contain sed's replacement metacharacters (| & \), so safe.
set_env() {
  local key="$1" val="$2"
  if grep -qE "^[#[:space:]]*${key}=" .env; then
    sed -i -E "s|^[#[:space:]]*${key}=.*|${key}=${val}|" .env
  else
    printf '%s=%s\n' "$key" "$val" >> .env
  fi
}

# Current value of KEY in .env (empty if unset).
get_env() { grep -E "^${1}=" .env 2>/dev/null | head -n1 | cut -d= -f2- || true; }

# True if KEY is unset, empty, or still the .env.example placeholder.
needs_secret() {
  local v; v="$(get_env "$1")"
  [ -z "$v" ] || [ "$v" = "change-me-to-a-random-string" ]
}

# ----------------------------------------------------------------------------
# Parse arguments
# ----------------------------------------------------------------------------
cd "$(dirname "$0")"
[ -f manage.py ] && [ -f docker-compose.yml ] || die "Run this from the repository root."

DOMAIN=""
MODE=""
APP_PORT="${APP_PORT:-}"
BIND="${APP_HOST_BIND:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    --proxy)
      MODE="proxy"
      if [ -n "${2:-}" ] && printf '%s' "${2:-}" | grep -qE '^[0-9]+$'; then
        APP_PORT="$2"; shift
      fi
      ;;
    --port)  MODE="proxy"; APP_PORT="${2:-}"; shift ;;
    --bind)  BIND="${2:-}"; shift ;;
    --caddy) MODE="caddy" ;;
    -h|--help) usage; exit 0 ;;
    -*)  die "Unknown option: $1 (see --help)" ;;
    *)   if [ -z "$DOMAIN" ]; then DOMAIN="$1"; else die "Unexpected argument: $1"; fi ;;
  esac
  shift
done

# APP_PORT (set via env or --port) implies reverse-proxy mode.
[ -z "$MODE" ] && [ -n "$APP_PORT" ] && MODE="proxy"
MODE="${MODE:-caddy}"

DOMAIN="${DOMAIN:-${APP_DOMAIN:-}}"
if [ -z "$DOMAIN" ] && [ -t 0 ]; then
  printf '%sDomain for this deployment%s (e.g. studio.example.com): ' "$BOLD" "$RESET"
  read -r DOMAIN
fi
[ -n "$DOMAIN" ] || die "No domain given. Pass it as the first argument: ./deploy.sh studio.example.com"

if [ "$MODE" = "proxy" ]; then
  APP_PORT="${APP_PORT:-8000}"
  BIND="${BIND:-0.0.0.0}"
  COMPOSE_FILES="-f docker-compose.yml -f docker-compose.proxy.yml"
else
  COMPOSE_FILES="-f docker-compose.yml -f docker-compose.prod.yml"
fi

# ----------------------------------------------------------------------------
# Docker
# ----------------------------------------------------------------------------
if ! command -v docker >/dev/null 2>&1; then
  warn "Docker is not installed."
  if [ -t 0 ]; then
    printf 'Install Docker now via https://get.docker.com? [Y/n] '
    read -r reply
    case "${reply:-Y}" in
      [Nn]*) die "Install Docker, then re-run this script. See DEPLOY.md." ;;
      *) info "Installing Docker…"; curl -fsSL https://get.docker.com | sh ;;
    esac
  else
    die "Install Docker first (curl -fsSL https://get.docker.com | sh). See DEPLOY.md."
  fi
fi

if docker compose version >/dev/null 2>&1; then
  DC="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
  DC="docker-compose"
else
  die "The Docker Compose plugin is missing. Install it, then re-run. See DEPLOY.md."
fi

docker info >/dev/null 2>&1 || die "Cannot talk to the Docker daemon. Is it running, and can this user reach it (root or 'docker' group)?"

# ----------------------------------------------------------------------------
# .env
# ----------------------------------------------------------------------------
if [ ! -f .env ]; then
  info "Creating .env from .env.example"
  cp .env.example .env
fi

# Secrets — generate once, never rotate on re-run.
if needs_secret SECRET_KEY; then
  info "Generating SECRET_KEY"
  set_env SECRET_KEY "$(gen_secret 50)"
else
  info "Keeping existing SECRET_KEY"
fi

if needs_secret ENCRYPTION_KEY_SALT; then
  info "Generating ENCRYPTION_KEY_SALT"
  set_env ENCRYPTION_KEY_SALT "$(gen_secret 50)"
else
  warn "Keeping existing ENCRYPTION_KEY_SALT (rotating it would orphan already-encrypted tokens)"
fi

# Common production wiring.
info "Configuring production environment for ${BOLD}${DOMAIN}${RESET} (${MODE} mode)"
set_env DEBUG "false"
set_env ALLOWED_HOSTS "${DOMAIN},localhost,127.0.0.1"
# App/worker/migrate reach Postgres over the Docker network — the host must be
# the compose service name `postgres`, NOT localhost (the .env.example default,
# which only works when Django runs on the same host as the DB).
set_env DATABASE_URL "postgres://postgres:postgres@postgres:5432/brightbean"
# Default media storage to the local Docker volume; leave any existing value
# (e.g. s3) untouched so an operator's S3 choice is preserved on re-run.
[ -n "$(get_env STORAGE_BACKEND)" ] || set_env STORAGE_BACKEND "local"

if [ "$MODE" = "proxy" ]; then
  # HTTPS is terminated by the operator's upstream proxy; the app is reached
  # over plain HTTP on the published port. APP_URL still uses https because
  # that's the public origin the browser sees.
  set_env APP_URL "https://${DOMAIN}"
  set_env APP_HOST_BIND "$BIND"
  set_env APP_HOST_PORT "$APP_PORT"
  HEALTH_PORT="$APP_PORT"
else
  if [ "$DOMAIN" = "localhost" ] || [ "$DOMAIN" = "127.0.0.1" ]; then
    set_env APP_URL "https://localhost"
    warn "Deploying for local testing — Caddy will use a self-signed internal cert for localhost."
  else
    set_env APP_URL "https://${DOMAIN}"
  fi
  set_env APP_DOMAIN "$DOMAIN"
  HEALTH_PORT="8000"
fi

# ----------------------------------------------------------------------------
# Build & start
# ----------------------------------------------------------------------------
info "Building images and starting the stack (first build takes a few minutes)…"
# shellcheck disable=SC2086
$DC $COMPOSE_FILES up -d --build

# ----------------------------------------------------------------------------
# Wait for health
# ----------------------------------------------------------------------------
info "Waiting for the app to become healthy on 127.0.0.1:${HEALTH_PORT}…"
healthy=""
for _ in $(seq 1 60); do
  if command -v curl >/dev/null 2>&1; then
    code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${HEALTH_PORT}/health/" 2>/dev/null || true)"
  elif command -v wget >/dev/null 2>&1; then
    code="$(wget -q -O /dev/null -S "http://127.0.0.1:${HEALTH_PORT}/health/" 2>&1 | awk '/HTTP\//{print $2; exit}' || true)"
  else
    code=""
  fi
  if [ "$code" = "200" ]; then healthy="yes"; break; fi
  sleep 3
done

if [ -n "$healthy" ]; then
  info "${GREEN}App is healthy.${RESET}"
else
  warn "Could not confirm health via /health/ within the timeout."
  # shellcheck disable=SC2086
  warn "Check logs:  $DC $COMPOSE_FILES logs -f app migrate"
fi

# ----------------------------------------------------------------------------
# Optional: non-interactive superuser
# ----------------------------------------------------------------------------
if [ -n "${ADMIN_EMAIL:-}" ] && [ -n "${ADMIN_PASSWORD:-}" ]; then
  info "Creating superuser ${ADMIN_EMAIL} (if it doesn't already exist)…"
  # shellcheck disable=SC2086
  $DC $COMPOSE_FILES exec -T \
      -e DJANGO_SUPERUSER_EMAIL="$ADMIN_EMAIL" \
      -e DJANGO_SUPERUSER_PASSWORD="$ADMIN_PASSWORD" \
      app python manage.py createsuperuser --noinput --email "$ADMIN_EMAIL" \
    && info "Superuser created." \
    || warn "Superuser not created (it may already exist). Create one manually — see below."
fi

# ----------------------------------------------------------------------------
# Done
# ----------------------------------------------------------------------------
printf '\n%s%sDeployment complete.%s\n\n' "$GREEN" "$BOLD" "$RESET"
printf '  URL:    %shttps://%s%s\n' "$BOLD" "$DOMAIN" "$RESET"

if [ "$MODE" = "proxy" ]; then
  cat <<EOF
  Mode:   reverse-proxy — app published on ${BOLD}${BIND}:${APP_PORT}${RESET} (plain HTTP)
  Stack:  app · worker · postgres · migrate (one-shot) — no bundled Caddy

${BOLD}Point your existing reverse proxy at this app${RESET}
  Route https://${DOMAIN}  ->  http://<this-server>:${APP_PORT}
  and forward the Host header + X-Forwarded-Proto=https. nginx example:

    ${DIM}server {
        server_name ${DOMAIN};
        # ... your listen 443 ssl + certificate lines ...
        client_max_body_size 1024m;                 # large video uploads
        location / {
            proxy_pass http://127.0.0.1:${APP_PORT};   # or this server's LAN IP
            proxy_set_header Host              \$host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For   \$proxy_add_x_forwarded_for;
            proxy_set_header X-Real-IP         \$remote_addr;
        }
    }${RESET}

  If your proxy runs on this same host, set ${BOLD}--bind 127.0.0.1${RESET} and use
  proxy_pass http://127.0.0.1:${APP_PORT}. If it's on another server, keep
  --bind 0.0.0.0 and firewall port ${APP_PORT} to the proxy's IP only.
EOF
else
  cat <<EOF
  Mode:   bundled Caddy — automatic HTTPS on ports 80/443
  Stack:  app · worker · postgres · caddy · migrate (one-shot)

${BOLD}Next${RESET}
  Point an A record for ${DOMAIN} at this server's public IP and open ports
  80 + 443 so Caddy can issue a TLS certificate.
EOF
fi

cat <<EOF

${BOLD}Create your admin account${RESET} (skip if ADMIN_EMAIL/ADMIN_PASSWORD were set)
  ${DIM}$DC $COMPOSE_FILES exec app python manage.py createsuperuser${RESET}

${BOLD}Handy commands${RESET}
  Logs:    ${DIM}$DC $COMPOSE_FILES logs -f${RESET}
  Status:  ${DIM}$DC $COMPOSE_FILES ps${RESET}
  Update:  ${DIM}git pull && $0 ${DOMAIN}$([ "$MODE" = proxy ] && echo " --proxy ${APP_PORT}$([ "$BIND" = 127.0.0.1 ] && echo ' --bind 127.0.0.1')")${RESET}
  Stop:    ${DIM}$DC $COMPOSE_FILES down${RESET}

Then sign in and add each platform's API credentials (README → Platform Credentials).
EOF
