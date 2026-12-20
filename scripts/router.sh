#!/usr/bin/env bash
# runs the global router on this machine, in front of both local clouds.
#   ./scripts/router.sh start | stop | status
# traffic: curl -H 'Host: ledger.orbit.local' localhost:8080/...
# where each host goes: curl localhost:9101/routes
set -euo pipefail
cd "$(dirname "$0")/.."
bin=.cache/orbit-router pid=.cache/orbit-router.pid log=.cache/orbit-router.log

case "${1:-status}" in
  start)
    mkdir -p .cache
    (cd router && CGO_ENABLED=0 go build -o "../$bin" .)
    "$0" stop >/dev/null 2>&1 || true
    nohup "$bin" -config router/router.yaml >"$log" 2>&1 &
    echo $! > "$pid"
    for _ in $(seq 20); do curl -sf localhost:9101/healthz >/dev/null && break; sleep 0.3; done
    curl -s localhost:9101/routes
    ;;
  stop)
    [ -f "$pid" ] && kill "$(cat "$pid")" 2>/dev/null || true
    rm -f "$pid"
    ;;
  status)
    curl -s localhost:9101/routes || echo "not running"
    ;;
  *) echo "usage: $0 start|stop|status" >&2; exit 2 ;;
esac
