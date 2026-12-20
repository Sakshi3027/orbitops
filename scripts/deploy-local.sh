#!/usr/bin/env bash
# installs data services and the three apps on both local clusters with helm.
# argo cd takes this over later; this is the by-hand path and what the demo
# scripts use. passwords are generated once per checkout into .cache (gitignored)
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG=$PWD/kubeconfig

secrets=.cache/local-secrets.env
if [ ! -f "$secrets" ]; then
  mkdir -p .cache
  gen() { head -c 18 /dev/urandom | base64 | tr -d '/+=' ; }
  {
    echo "PG_ADMIN=$(gen)"; echo "PG_CONVEYOR=$(gen)"; echo "PG_LEDGER=$(gen)"; echo "LEDGER_ADMIN_TOKEN=$(gen)"
  } > "$secrets"
  chmod 600 "$secrets"
fi
# shellcheck disable=SC1090
. "$secrets"

images=(
  ghcr.io/sakshi3027/conveyor:0.1.0
  ghcr.io/sakshi3027/payments-ledger:0.1.0
  ghcr.io/sakshi3027/payments-ledger-activity:0.1.0
  ghcr.io/sakshi3027/raft-kv:0.1.0
  postgres:16
  apache/kafka:3.9.0
)

for cloud in ${CLOUDS:-aws gcp}; do
  ctx=orbit-$cloud
  echo "== $ctx"
  [ "${SKIP_IMAGES:-}" = 1 ] || ./scripts/clusters.sh load "$cloud" "${images[@]}"
  h() { helm --kube-context "$ctx" upgrade --install --wait --timeout 5m "$@" >/dev/null; }

  h data charts/data -n data \
    --set postgres.passwords.postgres="$PG_ADMIN" \
    --set postgres.passwords.conveyor="$PG_CONVEYOR" \
    --set postgres.passwords.ledger="$PG_LEDGER"
  echo "   data ok"

  h conveyor charts/conveyor -n conveyor \
    --set database.url="postgres://conveyor:$PG_CONVEYOR@postgres.data:5432/conveyor"
  echo "   conveyor ok"

  h ledger charts/payments-ledger -n ledger \
    --set database.url=jdbc:postgresql://postgres.data:5432/ledger \
    --set activity.database.url=jdbc:postgresql://postgres.data:5432/activity \
    --set database.username=ledger --set database.password="$PG_LEDGER" \
    --set kafka.bootstrap=kafka.data:9092 \
    --set adminToken.value="$LEDGER_ADMIN_TOKEN"
  echo "   ledger ok"

  # one node per cluster locally, so anti affinity can only be a preference
  h raft-kv charts/raft-kv -n raft-kv --set antiAffinity=preferred
  echo "   raft-kv ok"
done
