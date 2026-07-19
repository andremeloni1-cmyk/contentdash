# Deploying BrightBean Studio to a VPS

This guide takes you from a blank Linux server to a live, HTTPS BrightBean
Studio in a few minutes using Docker Compose and the included
[`deploy.sh`](deploy.sh) script.

The stack it runs (via `docker-compose.yml` + `docker-compose.prod.yml`):

| Container | Role |
|-----------|------|
| `app`     | Django served by Gunicorn |
| `worker`  | Background task worker (scheduling & publishing) |
| `postgres`| PostgreSQL 16 database |
| `caddy`   | Reverse proxy with automatic HTTPS (Let's Encrypt) |
| `migrate` | One-shot container that runs DB migrations on every start |

**Two modes**, depending on whether this server is dedicated to BrightBean:

- **Bundled Caddy (default)** — this stack owns ports 80/443 and gets its own
  HTTPS certificate automatically. Use this on a VPS dedicated to the app.
  → Follow steps 1–5 below.
- **Behind your own reverse proxy** — the server already runs other apps (or a
  panel) on 80/443, so this stack skips Caddy and just publishes the app on a
  host port your existing proxy routes to. → See
  [Running behind your own reverse proxy](#running-behind-your-own-reverse-proxy).

---

## Prerequisites

- A VPS running a recent **Ubuntu (22.04/24.04)** or **Debian** (any provider —
  Hetzner, DigitalOcean, Vultr, Linode, a Lightsail instance, etc.).
  1 vCPU / 2 GB RAM is enough to start; 2 vCPU / 4 GB is comfortable.
- **SSH access** to the server.
- A **domain name** you control (needed for HTTPS). A subdomain like
  `studio.yourdomain.com` is fine.

---

## Step 1 — Point your domain at the server

In your DNS provider, create an **A record** for the host you'll use, pointing
at the server's public IPv4 address:

```
Type   Name                     Value
A      studio.yourdomain.com    <your server's public IP>
```

(Add an `AAAA` record too if your server has an IPv6 address.) DNS must resolve
to the server **before** you deploy, otherwise Caddy can't obtain a TLS
certificate. Verify with `dig +short studio.yourdomain.com`.

Make sure inbound ports **80** and **443** are open (and **22** for SSH) in any
cloud firewall / security group. See [Firewall](#firewall) below for the host
firewall.

---

## Step 2 — Get the code onto the server

SSH in, then clone the repository:

```bash
ssh youruser@your-server-ip

git clone https://github.com/brightbeanxyz/brightbean-studio.git
cd brightbean-studio
```

> Deploying a fork or a branch? `git clone -b <branch> <your-fork-url>` instead.

---

## Step 3 — Deploy

Run the deploy script with your domain:

```bash
./deploy.sh studio.yourdomain.com
```

The script is idempotent and does everything for you:

1. Checks for Docker + the Compose plugin (offers to install Docker if missing).
2. Creates `.env` from `.env.example` on first run.
3. Generates a strong `SECRET_KEY` and `ENCRYPTION_KEY_SALT` **once** (it never
   rotates them on re-run — rotating `ENCRYPTION_KEY_SALT` would make any
   already-stored platform tokens undecryptable).
4. Sets the production values: `DEBUG=false`, `ALLOWED_HOSTS`, `APP_URL`,
   `APP_DOMAIN` (used by Caddy for HTTPS), and the in-cluster `DATABASE_URL`.
5. Builds the images and starts the whole stack, then waits until the app
   reports healthy at `/health/`.

First build takes a few minutes (installing dependencies and compiling
Tailwind). Subsequent runs are much faster.

> **Don't have Docker yet and prefer to install it yourself?**
> ```bash
> curl -fsSL https://get.docker.com | sh
> ```
> Then re-run `./deploy.sh`.

> **Server already running other apps on 80/443?** Skip to
> [Running behind your own reverse proxy](#running-behind-your-own-reverse-proxy)
> and use `./deploy.sh <domain> --proxy <port>` instead.

---

## Running behind your own reverse proxy

Use this when the server already has a reverse proxy / panel (nginx, Caddy,
Traefik, Nginx Proxy Manager, Coolify, a cloud load balancer, …) terminating
HTTPS for several apps. BrightBean then runs **without** the bundled Caddy and
just publishes the app on a host port your proxy forwards to.

```bash
git clone https://github.com/brightbeanxyz/brightbean-studio.git
cd brightbean-studio
./deploy.sh studio.yourdomain.com --proxy 3012
docker compose -f docker-compose.yml -f docker-compose.proxy.yml exec app python manage.py createsuperuser
```

This publishes the app on `0.0.0.0:3012` (all interfaces) and runs the
`app · worker · postgres · migrate` stack — no Caddy. It uses
`docker-compose.proxy.yml` instead of `docker-compose.prod.yml`.

- **Proxy on the *same* host?** Add `--bind 127.0.0.1` so the port isn't public,
  and point the proxy at `127.0.0.1:3012`.
- **Proxy on *another* server?** Keep the default `--bind 0.0.0.0` and restrict
  the port to the proxy's IP with the firewall, e.g.
  `sudo ufw allow from <proxy-ip> to any port 3012 proto tcp`.

### Configure your proxy

Route your domain to the app and forward the `Host` header plus
`X-Forwarded-Proto: https` — Django's production settings enforce an HTTPS
redirect and read that header to detect the original scheme. **Without it you'll
get an infinite redirect loop.**

**nginx**

```nginx
server {
    listen 443 ssl;
    server_name studio.yourdomain.com;

    ssl_certificate     /etc/letsencrypt/live/studio.yourdomain.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/studio.yourdomain.com/privkey.pem;

    client_max_body_size 1024m;                 # allow large video uploads

    location / {
        proxy_pass http://127.0.0.1:3012;       # or <this-server-ip>:3012
        proxy_set_header Host              $host;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Real-IP         $remote_addr;
    }
}
```

**Caddy** (as your shared front proxy)

```caddy
studio.yourdomain.com {
    reverse_proxy 127.0.0.1:3012
    request_body {
        max_size 1024MB
    }
}
```

Caddy sets `Host` and `X-Forwarded-Proto` automatically.

The rest of this guide (admin account, platforms, operations, backups) applies
unchanged — just remember your compose flags are
`-f docker-compose.yml -f docker-compose.proxy.yml` in this mode. To update:
`git pull && ./deploy.sh studio.yourdomain.com --proxy 3012`.

---

## Step 4 — Create your admin account

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml exec app \
  python manage.py createsuperuser
```

Enter an email and password (this app logs in by **email**, not username).

> You can also have `deploy.sh` create it automatically by exporting
> `ADMIN_EMAIL` and `ADMIN_PASSWORD` before running it.

---

## Step 5 — Sign in and connect platforms

Open **https://studio.yourdomain.com** and log in.

To actually publish, each social platform needs API credentials from its
developer portal. The full, per-platform walkthrough (Meta, LinkedIn, TikTok,
Google/YouTube, Pinterest, Bluesky, Mastodon, DEV.to) lives in the main
[README → Platform Credentials](README.md#platform-credentials).

Two things to remember when registering each app:

- **Redirect URI** is `https://studio.yourdomain.com/social-accounts/callback/{platform}/`
  (use the slug `social1` for TikTok).
- Put the credentials either in `.env` (then re-run `./deploy.sh`) or, per
  organization, in the Django admin at `/admin/` → **Platform credentials**
  (superuser only).

---

## Operations

All commands run from the repo directory on the server. The compose flags are
the same every time, so it helps to define:

```bash
alias dc='docker compose -f docker-compose.yml -f docker-compose.prod.yml'
```

| Task | Command |
|------|---------|
| **Update to latest** | `git pull && ./deploy.sh studio.yourdomain.com` |
| View logs (all) | `dc logs -f` |
| View logs (app only) | `dc logs -f app` |
| Container status | `dc ps` |
| Restart | `dc restart` |
| Stop | `dc down` |
| Stop **and wipe data** | `dc down -v`  ⚠️ deletes the DB & media volumes |
| Django shell | `dc exec app python manage.py shell` |
| Backfill inbox history | `dc exec app python manage.py backfill_inbox --days 7` |

### Backups

Everything persists in two named Docker volumes: the database and uploaded
media. Back them up regularly.

Database dump:

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml exec -T postgres \
  pg_dump -U postgres brightbean | gzip > brightbean-$(date +%F).sql.gz
```

Restore into a fresh stack:

```bash
gunzip -c brightbean-YYYY-MM-DD.sql.gz | \
  docker compose -f docker-compose.yml -f docker-compose.prod.yml exec -T postgres \
  psql -U postgres brightbean
```

Media files live in the `media_data` volume (or in S3 if you enabled it —
see below). Also keep a copy of your `.env`, since it holds `SECRET_KEY` and
especially `ENCRYPTION_KEY_SALT` — **without the original
`ENCRYPTION_KEY_SALT`, stored platform tokens in a restored database cannot be
decrypted.**

---

## Security notes

`deploy.sh` and the production compose files already harden the deployment:

- **Generated secrets.** `SECRET_KEY` and `ENCRYPTION_KEY_SALT` are random
  per-deployment; `DEBUG` is off; production settings enforce HTTPS redirects,
  HSTS, and secure cookies.
- **Database & app not publicly exposed.** The Postgres port (5432) and the
  Gunicorn port (8000) are published to **`127.0.0.1` only**, so they are not
  reachable from the internet. Public traffic reaches the app exclusively
  through Caddy on 80/443.

### Firewall

Restrict the host firewall to SSH + web:

```bash
sudo ufw allow OpenSSH
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw enable
```

> **Docker + UFW caveat:** Docker manages its own `iptables` rules and can
> bypass UFW for **published** container ports. This deployment avoids the
> problem by binding the database and app ports to `127.0.0.1` (above), so they
> are never published to the public interface in the first place. Only Caddy's
> 80/443 are public, which is what you want.

---

## Optional configuration

Set any of these in `.env`, then re-run `./deploy.sh` to apply. Full reference:
[`.env.example`](.env.example).

### Email (invitations, password resets, client magic links)

```
EMAIL_HOST=smtp.yourprovider.com
EMAIL_PORT=587
EMAIL_HOST_USER=...
EMAIL_HOST_PASSWORD=...
DEFAULT_FROM_EMAIL=noreply@yourdomain.com
```

Without SMTP configured, outgoing email is printed to the container logs
instead of sent.

### S3 / object storage (optional)

The default `local` storage keeps uploads in the `media_data` Docker volume,
which is perfect for a single VPS. Switch to S3/R2 only if you want offsite or
multi-server media:

```
STORAGE_BACKEND=s3
S3_ENDPOINT_URL=...
S3_ACCESS_KEY_ID=...
S3_SECRET_ACCESS_KEY=...
S3_BUCKET_NAME=...
```

### Google login, Unsplash, Sentry

`GOOGLE_AUTH_CLIENT_ID` / `GOOGLE_AUTH_CLIENT_SECRET` enable "Sign in with
Google"; `UNSPLASH_ACCESS_KEY` enables stock-photo search in the composer;
`SENTRY_DSN` enables error reporting. All optional.

---

## Troubleshooting

**Caddy isn't getting an HTTPS certificate.**
Confirm `dig +short studio.yourdomain.com` returns the server's IP, that ports
80 and 443 are open in the cloud firewall, and that `APP_DOMAIN` in `.env`
matches the domain. Watch Caddy's attempts: `dc logs -f caddy`.

**"redirect URI mismatch" when connecting a platform.**
The URI registered on the platform must exactly equal
`https://studio.yourdomain.com/social-accounts/callback/{platform}/`, including
the trailing slash and `https`. It must match `APP_URL` in `.env`.

**Posts aren't publishing / scheduling seems stuck.**
Check the worker: `dc logs -f worker`. It should be running and processing
tasks.

**A migration or the app fails to start.**
Check `dc logs migrate` and `dc logs app`. The `migrate` container must exit
successfully before `app` and `worker` start.

**CSRF "Origin checking failed" on forms.**
Ensure you're reaching the site via the exact `APP_URL` host over HTTPS. If you
front the stack with an additional proxy/CDN, that proxy must preserve the
`Host` header and set `X-Forwarded-Proto: https`.

---

For platform integration details, the REST/MCP API, and architecture notes, see
the main [README](README.md) and [`development_specs/architecture.md`](development_specs/architecture.md).
