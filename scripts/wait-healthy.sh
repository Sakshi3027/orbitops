#!/usr/bin/env bash
# waits until every argo application on both clusters is synced and healthy
#   ./scripts/wait-healthy.sh [timeout seconds, default 1200]
set -uo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG=$PWD/kubeconfig
deadline=$(( $(date +%s) + ${1:-1200} ))
while :; do
  bad=$(for c in aws gcp; do
    kubectl --request-timeout=15s --context "orbit-$c" -n argocd get applications --no-headers 2>/dev/null |
      awk -v c=$c '$2!="Synced" || $3!="Healthy" {print c"/"$1"("$2","$3")"}'
    [ "$(kubectl --request-timeout=15s --context "orbit-$c" -n argocd get applications --no-headers 2>/dev/null | wc -l)" -gt 1 ] || echo "$c/no-apps-yet"
  done)
  [ -z "$bad" ] && { echo "all applications synced and healthy"; exit 0; }
  [ "$(date +%s)" -gt "$deadline" ] && { echo "still not healthy: $bad"; exit 1; }
  echo "waiting: $(echo $bad | cut -c1-200)"
  sleep 20
done
