#!/usr/bin/env bash
# checks the network policies from inside the cluster: starts a throwaway
# pod in a namespace and tries connections that should and shouldn't work.
#   ./scripts/netpol-test.sh [aws|gcp]
set -uo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG=$PWD/kubeconfig
ctx=orbit-${1:-gcp}
# app namespaces only admit our own signed images (policies/), so the probe
# pod there is the raft-kv image (alpine, has nc); data namespaces get busybox
busybox=rancher/mirrored-library-busybox:1.36.1
appimg=ghcr.io/sakshi3027/raft-kv:$(yq '.image.tag' gitops/values/raft-kv/prod.yaml 2>/dev/null || echo 0.1.0)
img_for() { case "$1" in data*) echo "$busybox" ;; *) echo "$appimg" ;; esac; }
fail=0

# namespace | target host:port | expect (open|blocked) | why
cases=(
  "conveyor|postgres.data:5432|open|an app reaches its own env's postgres"
  "ledger|kafka.data:9092|open|the ledger reaches kafka"
  "conveyor|raft-kv.raft-kv:8000|blocked|apps can't talk to each other's pods"
  "conveyor|ledger.ledger:80|blocked|conveyor has no business with the ledger"
  "raft-kv|postgres.data:5432|blocked|raft-kv has no database"
  "conveyor|kubernetes.default:443|blocked|no kubernetes api from app pods"
  "conveyor|1.1.1.1:443|blocked|no egress to the internet"
  "data|ledger.ledger:80|blocked|the data tier never calls the apps"
)
if [ "${1:-gcp}" = gcp ]; then
  cases+=(
    "conveyor-staging|postgres.data-staging:5432|open|staging reaches staging data"
    "conveyor-staging|postgres.data:5432|blocked|staging can never touch prod data"
    "conveyor|postgres.data-staging:5432|blocked|and prod can't touch staging's"
  )
fi

for ns in $(printf '%s\n' "${cases[@]}" | cut -d'|' -f1 | sort -u); do
  img=$(img_for "$ns")
  kubectl --context "$ctx" -n "$ns" run netpol-test --image "$img" --image-pull-policy IfNotPresent --restart Never \
    --overrides '{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":10001,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"netpol-test","image":"'$img'","imagePullPolicy":"IfNotPresent","command":["sleep","300"],"resources":{"requests":{"cpu":"10m","memory":"16Mi"},"limits":{"memory":"32Mi"}},"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}' >/dev/null 2>&1
done
for ns in $(printf '%s\n' "${cases[@]}" | cut -d'|' -f1 | sort -u); do
  kubectl --context "$ctx" -n "$ns" wait --for=condition=Ready pod/netpol-test --timeout=90s >/dev/null
done

printf '%-18s %-28s %-8s %-8s %s\n' namespace target expect got why
for c in "${cases[@]}"; do
  IFS='|' read -r ns target expect why <<< "$c"
  if kubectl --context "$ctx" -n "$ns" exec netpol-test -- nc -z -w 3 "${target%:*}" "${target#*:}" >/dev/null 2>&1; then
    got=open
  else
    got=blocked
  fi
  mark=ok; [ "$got" = "$expect" ] || { mark=WRONG; fail=1; }
  printf '%-18s %-28s %-8s %-8s %s  %s\n' "$ns" "$target" "$expect" "$got" "$why" "$mark"
done

for ns in $(printf '%s\n' "${cases[@]}" | cut -d'|' -f1 | sort -u); do
  kubectl --context "$ctx" -n "$ns" delete pod netpol-test --wait=false >/dev/null 2>&1
done
exit $fail
