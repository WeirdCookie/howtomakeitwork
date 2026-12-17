#!/usr/bin/env bash
# Pull the latest main branch into the server clone and apply it.
#
# Installed as a systemd timer (auto-deploy.timer).  The clone in REPO_DIR is
# a deploy target: edits made directly on the VPS are overwritten.
#
#   website/                    nginx serves it straight from the clone, so
#                               the pull itself is the whole deploy
#   esp2d app files             docker compose rebuilds the container
#   deploy/host-nginx.conf      installed, tested and nginx reloaded
#
# Everything else (README, docs, tests, this script) needs no rebuild.

set -uo pipefail

REPO_DIR="${REPO_DIR:-/opt/howtomakeitwork}"
BRANCH="${BRANCH:-main}"
APP_DIR="${APP_DIR:-$REPO_DIR/src/julia/esp2d}"
NGINX_SITE="${NGINX_SITE:-/etc/nginx/sites-available/howtomakeit.conf}"
STATE_DIR="${STATE_DIR:-/var/lib/auto-deploy}"
LOG_TAG="auto-deploy"

mkdir -p "$STATE_DIR"

# A slow build must not overlap the next timer tick.
exec 9>"$STATE_DIR/lock"
flock -n 9 || exit 0

cd "$REPO_DIR" || { echo "$LOG_TAG: $REPO_DIR missing" >&2; exit 1; }

if ! git fetch --quiet --prune origin "$BRANCH"; then
    echo "$LOG_TAG: git fetch failed" >&2
    exit 1
fi

old=$(git rev-parse HEAD)
new=$(git rev-parse "origin/$BRANCH")

[ "$old" = "$new" ] && exit 0

changed=$(git diff --name-only "$old" "$new")
echo "$LOG_TAG: updating ${old:0:7} -> ${new:0:7}"
echo "$changed" | sed 's/^/  /'

# The VPS clone is a deploy target, not a workspace.
if ! git reset --hard --quiet "origin/$BRANCH"; then
    echo "$LOG_TAG: git reset failed" >&2
    exit 1
fi

if echo "$changed" | grep -qx 'src/julia/esp2d/deploy/host-nginx.conf'; then
    install -m 644 "$APP_DIR/deploy/host-nginx.conf" "$NGINX_SITE"
    if nginx -t && systemctl reload nginx; then
        echo "$LOG_TAG: host nginx reloaded"
    else
        echo "$LOG_TAG: host nginx config failed" >&2
        exit 1
    fi
fi

# Anything baked into the container image, or its compose definition, needs a
# rebuild.  Documentation, tests and deploy helpers do not.
if echo "$changed" | grep -qE '^src/julia/esp2d/(Containerfile|\.dockerignore|Project\.toml|Manifest\.toml|docker-compose\.yml|src/|bin/|config/|public/|deploy/nginx\.conf|deploy/entrypoint\.sh)'; then
    echo "$LOG_TAG: rebuilding esp2d container"
    if (cd "$APP_DIR" && docker compose up -d --build); then
        echo "$LOG_TAG: container updated"
    else
        echo "$LOG_TAG: container build failed" >&2
        exit 1
    fi
fi

if echo "$changed" | grep -q '^website/'; then
    echo "$LOG_TAG: website updated"
fi

exit 0
