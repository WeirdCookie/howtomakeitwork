#!/usr/bin/env bash
# Run nginx in front of the Julia server and keep both alive.
#
# Order matters: Julia is started first and must answer /api/health before
# nginx starts accepting traffic.  That way a visitor never sees a page whose
# API is still compiling.  If either process exits, the other is stopped as
# well, so the container restarts as one unit instead of limping along with a
# dead backend or a dead proxy.  tini wraps this script as PID 1.

set -uo pipefail

APP_DIR="${APP_DIR:-/app/src/julia/esp2d}"
JULIA_BIN="${JULIA_BIN:-julia}"
HOST="${ESP2D_HOST:-127.0.0.1}"
PORT="${ESP2D_PORT:-8081}"
THREADS="${ESP2D_THREADS:-auto}"
HEAP_HINT="${ESP2D_HEAP_HINT:-1200M}"
START_TIMEOUT="${ESP2D_START_TIMEOUT:-120}"

mkdir -p /tmp/nginx-client-body /tmp/nginx-proxy /tmp/nginx-fastcgi \
         /tmp/nginx-uwsgi /tmp/nginx-scgi /var/cache/nginx/esp2d 2>/dev/null || true

# Fail fast with a readable message instead of a restart loop.
if ! nginx -t -c /etc/nginx/nginx.conf; then
    echo "esp2d: nginx configuration is invalid" >&2
    exit 1
fi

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

echo "esp2d: starting julia (threads=$THREADS, heap hint=$HEAP_HINT)" >&2
"$JULIA_BIN" --project="$APP_DIR" --threads="$THREADS" \
             --heap-size-hint="$HEAP_HINT" \
             "$APP_DIR/bin/server.jl" "$HOST" "$PORT" &
julia_pid=$!
pids+=("$julia_pid")

# Wait for the warm-up to finish.  Julia serves /api/health only once the
# server loop is up; the warm-up runs before that.
ready=0
for _ in $(seq 1 "$START_TIMEOUT"); do
    if curl -fsS "http://$HOST:$PORT/api/health" >/dev/null 2>&1; then
        ready=1
        break
    fi
    if ! kill -0 "$julia_pid" 2>/dev/null; then
        echo "esp2d: julia exited during start-up" >&2
        shutdown
    fi
    sleep 1
done

if [ "$ready" != "1" ]; then
    echo "esp2d: julia did not become healthy within ${START_TIMEOUT}s" >&2
    shutdown
fi

echo "esp2d: nginx on :8080 -> julia on $HOST:$PORT" >&2
nginx -c /etc/nginx/nginx.conf &
nginx_pid=$!
pids+=("$nginx_pid")

# Block until one of them dies; then take the whole container down.
wait -n "$julia_pid" "$nginx_pid"
echo "esp2d: a supervised process exited, shutting the rest down" >&2
shutdown
