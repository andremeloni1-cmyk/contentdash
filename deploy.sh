#!/usr/bin/env bash
#
# deploy.sh — one-command production deploy for BrightBean Studio on a VPS.
#
# What it does (idempotently — safe to re-run to update):
#   1. Verifies Docker + the Compose plugin are installed (offers to install
#      Docker on Debian/Ubuntu if missing and running interactively).
#   2. Creates .env from .env.example on first run.
#   3. Generates SECRET_KEY and ENCRYPTION_KEY_SALT once (never rotated on
#      re-run — rotating ENCRYPTION_KEY_SALT would make already-stored,
#      encrypted platform tokens undecryptable).
#   4. Wires the production settings: DEBUG=false, ALLOWED_HOSTS, APP_URL,
#      APP_DOMAIN (for Caddy/HTTPS) and the in-cluster DATABASE_URL.
#   5. Builds and starts the full stack (app + worker + postgres + caddy +
#      one-shot migrate) and waits for the app to report healthy.
#
# Usage:
#   ./deploy.sh <domain>            e.g.  ./deploy.sh studio.example.com
#   APP_DOMAIN=studio.example.com ./deploy.sh
#   ./deploy.sh localhost          local test (Caddy uses its internal CA)
#
# Optional environment variables:
#   ADMIN_EMAIL, ADMIN_PASSWORD    if both are set, a Django superuser is
#                                  created non-interactively after deploy.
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

# Generate an alphanumeric secret of length $1 (default 50). Alphanumeric only
# so the value is always safe to splice into .env with sed below.
gen_secret() {
  local n="${1:-50}"
  LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c "$n" || true
}

# set_env KEY VALUE — set (or replace, un-commenting if needed) KEY in .env.
# VALUEs here are domains, URLs, booleans and alphanumeric secrets — none of
# which contain sed's replacement metacharacters (| & \), so this is safe.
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
# Preflight
# ----------------------------------------------------------------------------
cd "$(dirname "$0")"
[ -f manage.py ] && [ -f docker-compose.yml ] || die "Run this from the repository root."

DOMAIN="${1:-${APP_DOMAIN:-}}"
if [ -z "$DOMAIN" ]; then
  if [ -t 0 ]; then
    printf '%sDomain for this deployment%s (e.g. studio.example.com, or "localhost" to test): ' "$BOLD" "$RESET"
    read -r DOMAIN
  fi
fi
[ -n "$DOMAIN" ] || die "No domain given. Pass it as an argument: ./deploy.sh studio.example.com"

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

COMPOSE_FILES="-f docker-compose.yml -f docker-compose.prod.yml"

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

# Production wiring.
if [ "$DOMAIN" = "localhost" ] || [ "$DOMAIN" = "127.0.0.1" ]; then
  SCHEME="https"   # Caddy serves https://localhost with its internal CA
  APP_URL="https://localhost"
  ALLOWED="localhost,127.0.0.1"
  warn "Deploying for local testing — Caddy will use a self-signed internal cert for localhost."
else
  SCHEME="https"
  APP_URL="https://${DOMAIN}"
  ALLOWED="${DOMAIN},localhost,127.0.0.1"
fi

info "Configuring production environment for ${BOLD}${DOMAIN}${RESET}"
set_env DEBUG "false"
set_env ALLOWED_HOSTS "$ALLOWED"
set_env APP_URL "$APP_URL"
set_env APP_DOMAIN "$DOMAIN"
# App/worker/migrate reach Postgres over the Docker network — the host must be
# the compose service name `postgres`, NOT localhost (the .env.example default,
# which only works when Django runs on the same host as the DB).
set_env DATABASE_URL "postgres://postgres:postgres@postgres:5432/brightbean"
# Default media storage to the local Docker volume; leave any existing value
# (e.g. s3) untouched so an operator's S3 choice is preserved on re-run.
[ -n "$(get_env STORAGE_BACKEND)" ] || set_env STORAGE_BACKEND "local"

# ----------------------------------------------------------------------------
# Build & start
# ----------------------------------------------------------------------------
info "Building images and starting the stack (first build takes a few minutes)…"
# shellcheck disable=SC2086
$DC $COMPOSE_FILES up -d --build

# ----------------------------------------------------------------------------
# Wait for health
# ----------------------------------------------------------------------------
info "Waiting for the app to become healthy…"
healthy=""
for _ in $(seq 1 60); do
  if command -v curl >/dev/null 2>&1; then
    code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8000/health/ 2>/dev/null || true)"
  elif command -v wget >/dev/null 2>&1; then
    code="$(wget -q -O /dev/null -S http://127.0.0.1:8000/health/ 2>&1 | awk '/HTTP\//{print $2; exit}' || true)"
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
  warn "Check logs:  $DC $COMPOSE_FILES logs -f app migrate"
fi

# ----------------------------------------------------------------------------
# Optional: non-interactive superuser
# ----------------------------------------------------------------------------
if [ -n "${ADMIN_EMAIL:-}" ] && [ -n "${ADMIN_PASSWORD:-}" ]; then
  info "Creating superuser ${ADMIN_EMAIL} (if it doesn't already exist)…"
  # shellcheck disable=SC2086
  DJANGO_SUPERUSER_EMAIL="$ADMIN_EMAIL" DJANGO_SUPERUSER_PASSWORD="$ADMIN_PASSWORD" \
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
cat <<EOF

${GREEN}${BOLD}Deployment complete.${RESET}

  URL:            ${BOLD}${APP_URL}${RESET}
  Stack:          app · worker · postgres · caddy (auto-HTTPS) · migrate (one-shot)

${BOLD}Next steps${RESET}
  1. DNS: point an A record for ${DOMAIN} at this server's public IP, and make
     sure ports 80 and 443 are open, so Caddy can issue a TLS certificate.
  2. Create your admin account (skip if ADMIN_EMAIL/ADMIN_PASSWORD were set):
       ${DIM}$DC $COMPOSE_FILES exec app python manage.py createsuperuser${RESET}
  3. Sign in at ${APP_URL} and connect social accounts. To publish, add each
     platform's API credentials — see the README "Platform Credentials" section.

${BOLD}Handy commands${RESET}
  Logs:     ${DIM}$DC $COMPOSE_FILES logs -f${RESET}
  Status:   ${DIM}$DC $COMPOSE_FILES ps${RESET}
  Update:   ${DIM}git pull && ./deploy.sh ${DOMAIN}${RESET}
  Stop:     ${DIM}$DC $COMPOSE_FILES down${RESET}
EOF
