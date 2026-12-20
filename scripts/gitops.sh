#!/usr/bin/env bash
# hands the apps on the local clusters to argo cd.
#   ./scripts/gitops.sh          secrets + git server + push, on both clusters
#   ./scripts/gitops.sh push     just push this checkout again (after a commit)
# argo itself and the root app come from terraform (make platform). this
# script does the two things that can't live in git: the passwords, and the
# git server argo reads from (see clusters/gitserver.yaml for why)
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG=$PWD/kubeconfig
. scripts/local-secrets.sh

ports=(aws:19418 gcp:19419)
# environments per cluster, same as terraform/envs/local (argocd.envs)
declare -A ENVS=([aws]="prod" [gcp]="prod staging")
# pods can't pull, so the app images go in first (same list as deploy-local)
images=(
  ghcr.io/sakshi3027/conveyor:0.1.0
  ghcr.io/sakshi3027/payments-ledger:0.1.0
  ghcr.io/sakshi3027/payments-ledger-activity:0.1.0
  ghcr.io/sakshi3027/raft-kv:0.1.0
  postgres:16
  apache/kafka:3.9.0
)

push() {
  local cloud=$1 port=$2 pf
  kubectl --context "orbit-$cloud" -n argocd port-forward svc/gitserver "$port:9418" >/dev/null 2>&1 &
  pf=$!
  for _ in $(seq 30); do (echo >/dev/tcp/127.0.0.1/"$port") 2>/dev/null && break; sleep 0.5; done
  # port-forward can take a moment to really accept, so try a few times
  for try in 1 2 3; do
    git -c push.negotiate=false push -q --force "git://127.0.0.1:$port/orbitops.git" HEAD:refs/heads/main && break
    [ "$try" = 3 ] && { kill "$pf"; return 1; }
    sleep 2
  done
  kill "$pf"
  echo "   pushed $(git rev-parse --short HEAD) to orbit-$cloud"
}

secret() {
  local ctx=$1 ns=$2 name=$3; shift 3
  kubectl --context "$ctx" -n "$ns" create secret generic "$name" "$@" \
    --dry-run=client -o yaml | kubectl --context "$ctx" apply -f - >/dev/null
}

# the same passwords layout for every env, from its own set of variables.
# connection strings point at that env's data namespace
app_secrets() {
  local ctx=$1 sfx=$2 p=$3 admin conv ledg tok
  admin=${p}_ADMIN conv=${p}_CONVEYOR ledg=${p}_LEDGER
  tok=${p%PG}LEDGER_ADMIN_TOKEN
  secret "$ctx" "data$sfx" data-postgres \
    --from-literal=POSTGRES_PASSWORD="${!admin}" \
    --from-literal=conveyor="${!conv}" --from-literal=ledger="${!ledg}"
  secret "$ctx" "conveyor$sfx" conveyor-db \
    --from-literal=DATABASE_URL="postgres://conveyor:${!conv}@postgres.data$sfx:5432/conveyor"
  secret "$ctx" "ledger$sfx" ledger-db --from-literal=username=ledger --from-literal=password="${!ledg}"
  secret "$ctx" "ledger$sfx" ledger-admin --from-literal=token="${!tok}"
}

for entry in "${ports[@]}"; do
  cloud=${entry%%:*} port=${entry##*:} ctx=orbit-${entry%%:*}
  case " ${CLOUDS:-aws gcp} " in *" $cloud "*) ;; *) continue ;; esac
  echo "== $ctx"
  if [ "${1:-}" != push ]; then
    [ "${SKIP_IMAGES:-}" = 1 ] || ./scripts/clusters.sh load "$cloud" "${images[@]}"
    # the by-hand helm releases go first; the data volumes stay
    for r in data:data conveyor:conveyor ledger:ledger raft-kv:raft-kv; do
      helm --kube-context "$ctx" -n "${r%%:*}" uninstall "${r##*:}" --wait >/dev/null 2>&1 || true
    done
    app_secrets "$ctx" "" PG
    case " ${ENVS[$cloud]} " in *" staging "*) app_secrets "$ctx" -staging STG_PG ;; esac
    echo "   secrets ok"
    kubectl --context "$ctx" apply -f clusters/gitserver.yaml >/dev/null
    kubectl --context "$ctx" -n argocd rollout status deploy/gitserver --timeout=120s >/dev/null
  fi
  push "$cloud" "$port"
  # don't wait for the next poll
  kubectl --context "$ctx" -n argocd annotate applications --all argocd.argoproj.io/refresh=normal --overwrite >/dev/null 2>&1 || true
done
