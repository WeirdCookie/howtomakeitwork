#!/usr/bin/env bash
# Run nginx in front of the Julia server and keep both alive.
#
# If either process exits the other is stopped as well, so the container
# restarts as one unit instead of limping along with a dead backend or a dead
# proxy.  tini wraps this script as PID 1 and handles zombie reaping.

set -uo pipefail

APP_DIR="${APP_DIR:-/app/src/julia/esp2d}"
JULIA_BIN="${JULIA_BIN:-julia}"

mkdir -p /tmp/nginx-client-body /tmp/nginx-proxy /tmp/nginx-fastcgi \
         /tmp/nginx-uwsgi /tmp/nginx-scgi /var/cache/nginx/esp2d 2>/dev/null || true

pids=()

shutdown() {
    trap - TERM INT EXIT
    for p in "${pids[@]:-}"; do
        [ -n "$p" ] && kill -TERM "$p" 2>/dev/null
    done
    # Give them up to ten seconds to exit cleanly, then force the issue.
    for _ in $(seq 1 10); do
        alive=0
        for p in "${pids[@]:-}"; do
            [ -n "$p" ] && kill -0 "$p" 2>/dev/null && alive=1
        done
        [ "$alive" = "0" ] && break
        sleep 1
    done
    for p in "${pids[@]:-}"; do
        [ -n "$p" ] && kill -KILL "$p" 2>/dev/null
    done
    exit 0
}
trap shutdown TERM INT EXIT

nginx -c /etc/nginx/nginx.conf &
pids+=($!)

"$JULIA_BIN" --project="$APP_DIR" --threads=auto "$APP_DIR/bin/server.jl" 127.0.0.1 8081 &
pids+=($!)

echo "esp2d: nginx on :8080 -> julia on 127.0.0.1:8081" >&2

while true; do
    for p in "${pids[@]}"; do
        if ! kill -0 "$p" 2>/dev/null; then
            echo "esp2d: process $p exited, shutting the rest down" >&2
            shutdown
        fi
    done
    sleep 1
done
