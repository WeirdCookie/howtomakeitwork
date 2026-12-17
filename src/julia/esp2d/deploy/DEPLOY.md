# Deploying ESP2D + the portfolio on one VPS

Target: a Debian 13 VPS with 4 vCPU / 4 GB RAM. The server clones the public
repository and builds the container itself — no prebuilt image is uploaded.
Docker Compose is the primary path; a tested Podman/Quadlet alternative is at
the end.

Replace `SERVER_IP` with the real address.

## 0. Push the repository first

The server can only build what is on GitHub. On the local machine:

```bash
cd /home/ole/howtomakeitwork
git add .
git commit -m "Container deployment"
git push
```

`docker-compose.yml`, `Containerfile`, `.dockerignore` and the files in
`src/julia/esp2d/deploy/` must all be committed.

## 1. DNS at Cloudflare

| Type | Name | Content | Proxy |
| --- | --- | --- | --- |
| A | `@` | `SERVER_IP` | proxied (orange) |
| CNAME | `www` | `howtomakeit.work` | proxied |
| A | `esp2d` | `SERVER_IP` | proxied |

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
roughly **4–6 minutes** on 4 vCPU. Later builds reuse the layer cache and are
much faster. The container warms up for ~17 s before it reports healthy, so a
cold start takes ~30–35 s.

Smoke test:

```bash
curl -s http://127.0.0.1:8088/api/health
```

The app is bound to loopback only; it is not reachable from outside yet.

## 4. Enable the host nginx

```bash
install -m 644 /opt/howtomakeitwork/src/julia/esp2d/deploy/host-nginx.conf \
        /etc/nginx/sites-available/howtomakeit.conf
ln -sf /etc/nginx/sites-available/howtomakeit.conf \
       /etc/nginx/sites-enabled/howtomakeit.conf
rm -f /etc/nginx/sites-enabled/default

nginx -t && systemctl reload nginx
```

The portfolio is served directly from the clone
(`/opt/howtomakeitwork/website`), so a `git pull` updates the site as well.

Local smoke test:

```bash
curl -I -H 'Host: howtomakeit.work' http://127.0.0.1/
curl -s -H 'Host: esp2d.howtomakeit.work' http://127.0.0.1/api/health
```

## 5. Test from outside

```bash
# from the local machine, not from the VPS
curl -I https://howtomakeit.work/
curl -s https://esp2d.howtomakeit.work/api/health
```

Then open both in a browser, and open `https://esp2d.howtomakeit.work/` on a
phone **in the mobile network** (not the school Wi-Fi). That URL is also what
the QR code on the slides must point to.

If Cloudflare still shows the old page, purge the cache:
Cloudflare → Caching → Purge Everything.

## 6. Updating later

```bash
ssh root@SERVER_IP
cd /opt/howtomakeitwork
git pull --ff-only
cd src/julia/esp2d
docker compose up -d --build
```

Compose rebuilds the image from the new commit and recreates the container.
The nginx result cache lives in the `esp2d-nginx-cache` volume and survives
restarts. The portfolio updates automatically because nginx serves it from the
clone.

## 7. Podman / Quadlet alternative (tested locally)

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
from step 4 is identical.

## 8. Optional hardening

- Cloudflare → Security → WAF → Rate limiting (free plan: one rule):
  `POST` on `/api/jobs`, 10 requests/minute per IP, action *Block*. The app
  already limits itself to two concurrent jobs; this keeps the queue from
  being flooded.
- Cloudflare → SSL/TLS → Origin Server → create an Origin Certificate, store
  it on the VPS, add `listen 443 ssl;` with `ssl_certificate` /
  `ssl_certificate_key` to both server blocks, then switch SSL mode to
  **Full (Strict)**. Do this after the first deploy works, not before.
- Disable SSH password login once the key works:
  `PasswordAuthentication no` in `/etc/ssh/sshd_config`, then
  `systemctl reload ssh`.

## 9. Troubleshooting

| Symptom | Check |
| --- | --- |
| `502` from host nginx | `docker compose ps` — container still warming up, wait ~35 s |
| Build killed / OOM | `docker compose stop`, build again, then `docker compose up -d` |
| Port 8088 already used | `ss -ltnp \| grep 8088` |
| Old page still visible | Cloudflare cache purge, then hard reload |
| `permission denied` on `/opt/...` | `chmod o+x /opt/howtomakeitwork`, files must be world-readable |
