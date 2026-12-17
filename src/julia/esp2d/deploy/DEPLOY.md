# Deploying howtomakeit.work (portfolio + projects + ESP2D)

Target: a Debian 13 VPS with 4 vCPU / 4 GB RAM. The server clones the public
repository and builds the container itself. One host nginx on port 80 sits
behind Cloudflare and serves everything:

| URL | Source |
| --- | --- |
| `https://howtomakeit.work/` | `website/index.html` from the clone |
| `https://howtomakeit.work/projects/` | `website/projects/index.html` |
| `https://howtomakeit.work/projects/foo.html` | `website/projects/foo.html` |
| `https://howtomakeit.work/projects/foo/` | `website/projects/foo/index.html` |
| `https://howtomakeit.work/projects/esp2d/` | ESP2D container on `127.0.0.1:8088` |

Docker Compose is the primary path; a tested Podman/Quadlet alternative is at
the end. Replace `SERVER_IP` with the real address.

## 0. Push the repository first

The server only sees what is on GitHub. On the local machine:

```bash
cd /home/ole/howtomakeitwork
git add .
git commit -m "Move projects under /projects, serve ESP2D at /projects/esp2d"
git push
```

### Updating an existing VPS

If the VPS already runs the previous deployment and the timer from step 6 is
installed, the push above is enough for the timer to reset the clone, rebuild
ESP2D (its `public/` changed) and install the new nginx config. Do these once
by hand:

1. Enable the site if that was never done: run the `ln -sf`, `rm` and
   `nginx -t && systemctl reload nginx` commands from step 4.
2. Remove the old `esp2d` A / CNAME record at Cloudflare (step 1).
3. Purge the Cloudflare cache and verify the new URLs (step 5).

`website/projects.html` is gone after the reset; `/projects.html` redirects to
`/projects/`.

## 1. DNS at Cloudflare

| Type | Name | Content | Proxy |
| --- | --- | --- | --- |
| A | `@` | `SERVER_IP` | proxied (orange) |
| CNAME | `www` | `howtomakeit.work` | proxied |

There is **no `esp2d` subdomain any more** — remove an existing `esp2d` A /
CNAME record if one was created earlier. ESP2D lives under `/projects/esp2d/`
on the main domain.

SSL/TLS → Overview → **Flexible** for the first deploy (Cloudflare terminates
TLS, the origin speaks HTTP on port 80). Turn on **Always Use HTTPS**.

## 2. Prepare the VPS

```bash
ssh root@SERVER_IP

apt update && apt upgrade -y
apt install -y docker.io docker-compose nginx git curl ufw

systemctl enable --now docker

ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable

git clone https://github.com/WeirdCookie/howtomakeitwork.git /opt/howtomakeitwork
```

Debian 13 ships Docker Compose v2. Depending on the package, the command is
`docker compose` (with a space) or the standalone `docker-compose`. The
repository is public, so the clone needs no credentials.

## 3. Build and start the container

```bash
cd /opt/howtomakeitwork/src/julia/esp2d
docker compose up -d --build

docker compose ps
docker compose logs -f esp2d        # Ctrl-C after "server listening"
```

The first build pulls the Julia base image and precompiles the project; expect
roughly **4–6 minutes** on 4 vCPU. Later builds reuse the layer cache. The
container warms up for ~17 s before it reports healthy, so a cold start takes
~30–35 s.

```bash
curl -s http://127.0.0.1:8088/api/health
```

The app is bound to `127.0.0.1:8088`; it is not reachable from outside
directly. The host nginx exposes it only under `/projects/esp2d/`.

## 4. Enable the host nginx

```bash
install -m 644 /opt/howtomakeitwork/src/julia/esp2d/deploy/host-nginx.conf \
        /etc/nginx/sites-available/howtomakeit.conf
ln -sf /etc/nginx/sites-available/howtomakeit.conf \
       /etc/nginx/sites-enabled/howtomakeit.conf
rm -f /etc/nginx/sites-enabled/default

nginx -t && systemctl reload nginx
```

The `install`, `ln -sf` and `rm` steps all matter: without the symlink and
`rm default`, nginx keeps serving the Debian "Welcome to nginx!" page (or
`nginx -t` complains about two `default_server` blocks).

Local smoke test:

```bash
curl -I -H 'Host: howtomakeit.work' http://127.0.0.1/
curl -I -H 'Host: howtomakeit.work' http://127.0.0.1/projects/
curl -s -H 'Host: howtomakeit.work' http://127.0.0.1/projects/esp2d/api/health
```

Expected: `200` for `/` and `/projects/`, and the health JSON with
`"status":"ok"` for ESP2D. If ESP2D returns `502`, the container is still in
its warm-up — wait ~35 s and retry.

## 5. Test from outside

```bash
# from the local machine, not from the VPS
curl -I https://howtomakeit.work/
curl -I https://howtomakeit.work/projects/
curl -s https://howtomakeit.work/projects/esp2d/api/health
```

Then open all three in a browser, and open
`https://howtomakeit.work/projects/esp2d/` on a phone **in the mobile network**
(not the school Wi-Fi). That URL is also what the QR code on the slides must
point to.

If Cloudflare still shows the old page, purge the cache:
Cloudflare → Caching → Purge Everything. If it still persists and the old site
ran on Cloudflare Pages, remove the custom domain from that Pages project.

## 6. Automatic deploys on every git push

A systemd timer checks GitHub every 30 seconds. Pushing to `main` is all you
do — no SSH, no manual pull:

| Changed in the push | What the timer does |
| --- | --- |
| anything under `website/` (incl. `website/projects/`) | `git reset --hard` updates the files nginx serves |
| `src/julia/esp2d/` app files or `public/` | rebuilds and recreates the Docker Compose container |
| `src/julia/esp2d/deploy/host-nginx.conf` | installs it, runs `nginx -t`, reloads nginx |
| docs, tests, this script | pulls, nothing else |

Install the timer once on the VPS:

```bash
install -m 644 /opt/howtomakeitwork/src/julia/esp2d/deploy/auto-deploy.service \
        /etc/systemd/system/auto-deploy.service
install -m 644 /opt/howtomakeitwork/src/julia/esp2d/deploy/auto-deploy.timer \
        /etc/systemd/system/auto-deploy.timer

systemctl daemon-reload
systemctl enable --now auto-deploy.timer

systemctl list-timers auto-deploy.timer --no-pager
```

Logs and a manual trigger:

```bash
journalctl -u auto-deploy -f          # live
journalctl -u auto-deploy -n 50       # recent
systemctl start auto-deploy.service   # check right now instead of waiting
```

Notes:

- The clone at `/opt/howtomakeitwork` is a **deploy target**. Do not edit files
  there by hand: the next run overwrites local changes with `origin/main`.
- The timer only reads from GitHub over HTTPS; no webhook port and no
  credentials are stored on the server. Pulls lag a push by at most ~30 s.
- HTML, CSS and JS are served with `Cache-Control: no-cache`, so the next page
  load revalidates. If Cloudflare still shows an old asset, purge the cache
  once.
- The timer script is written for the Docker Compose path. For Podman, replace
  the `docker compose up -d --build` line in `auto-deploy.sh` with
  `podman build --format docker -t localhost/esp2d:latest .` followed by
  `systemctl restart esp2d`.

### Manual update (still works)

```bash
ssh root@SERVER_IP
cd /opt/howtomakeitwork
git pull --ff-only
cd src/julia/esp2d
docker compose up -d --build
```

## 7. Adding more projects

Everything static lives in `website/projects/` and is published automatically
by a push:

- `website/projects/tool.html` → `https://howtomakeit.work/projects/tool.html`
  (and `.../projects/tool`)
- `website/projects/tool/index.html` (+ own CSS/JS/assets in that folder) →
  `https://howtomakeit.work/projects/tool/`

Add a link to the new tool on `website/projects/index.html` (and optionally on
the home page card list). For a tool in its own subfolder, use relative paths
inside it (`style.css`, `app.js`) so it works when later moved under another
prefix. `/projects` and `/projects.html` redirect to `/projects/`.

A tool that needs a backend gets its own container on a loopback port:

```nginx
location = /projects/calc {
    return 301 /projects/calc/$is_args$args;
}

# ^~ keeps the static-asset regex from matching inside this prefix.
location ^~ /projects/calc/ {
    proxy_pass          http://127.0.0.1:8089/;
    proxy_http_version  1.1;
    proxy_set_header    Host              $host;
    proxy_set_header    X-Real-IP         $remote_addr;
    proxy_set_header    X-Forwarded-For   $proxy_add_x_forwarded_for;
    proxy_set_header    X-Forwarded-Proto $scheme;
    proxy_set_header    Connection        "";
    proxy_read_timeout  300s;
    proxy_send_timeout  300s;
}
```

Put that block into `src/julia/esp2d/deploy/host-nginx.conf` (the one host
config file), publish the new container on `127.0.0.1:8089`, push, and the
timer installs the config and reloads nginx. The backend should use relative
asset/API URLs just like ESP2D does, because the prefix is stripped before the
request reaches it.

## 8. Podman / Quadlet alternative (tested locally)

If you prefer Podman instead of Docker Engine, do not run both on port 8088.
Stop Compose first (`docker compose down`), then:

```bash
apt install -y podman

cd /opt/howtomakeitwork/src/julia/esp2d
podman build --format docker -t localhost/esp2d:latest .

install -m 644 deploy/esp2d.container /etc/containers/systemd/esp2d.container
systemctl daemon-reload
systemctl start esp2d
```

The Quadlet unit publishes `127.0.0.1:8088`, caps the container at 2 GB and two
job slots, and keeps the nginx cache in a volume. The host nginx configuration
from step 4 is identical and still serves ESP2D at `/projects/esp2d/`.

## 9. Optional hardening

- Cloudflare → Security → WAF → Rate limiting (free plan: one rule):
  `POST` on `/api/jobs` (the path is `/projects/esp2d/api/jobs` on the public
  domain), 10 requests/minute per IP, action *Block*. The app already limits
  itself to two concurrent jobs; this keeps the queue from being flooded.
- Cloudflare → SSL/TLS → Origin Server → create an Origin Certificate, store
  it on the VPS, add `listen 443 ssl;` with `ssl_certificate` /
  `ssl_certificate_key` to the server block, then switch SSL mode to
  **Full (Strict)**. Do this after the first deploy works, not before.
- Disable SSH password login once the key works:
  `PasswordAuthentication no` in `/etc/ssh/sshd_config`, then
  `systemctl reload ssh`.

## 10. Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `Welcome to nginx!` on the domain | default site still enabled or symlink missing: redo step 4 (`ln -sf`, `rm default`, reload) |
| ESP2D page loads but CSS/JS 404 | proxy location missing `^~` or prefix stripped wrong; use the exact `host-nginx.conf` |
| ESP2D page loads but API calls 404 | app requests must be relative (`api/...`), current code is; rebuild container so new `public/` is baked in |
| `502` under `/projects/esp2d/` | container warming up (~35 s), or check `docker compose ps` / `docker compose logs esp2d` |
| Old page still visible | Cloudflare cache purge, then check for a Pages custom domain |
| Build killed / OOM | `docker compose stop`, build again, then `docker compose up -d` |
| Port 8088 already used | `ss -ltnp \| grep 8088` |
| `permission denied` on `/opt/...` | `chmod o+x /opt/howtomakeitwork`; files must be world-readable |
