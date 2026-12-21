#!/usr/bin/env bash
# breaks things in front of real traffic and measures what users saw.
#   ./scripts/failover-test.sh              all scenarios, about 12 minutes
#   ./scripts/failover-test.sh ledger-down-in-aws
# needs: make up, make gitops (apps healthy on both clouds), make router.
# results land in docs/failover-results.json and as a table on stdout
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG=$PWD/kubeconfig
. scripts/local-secrets.sh

curl -sf localhost:9101/healthz >/dev/null || { echo "router isn't running: make router" >&2; exit 1; }

# a tenant with one account in aws's ledger, to see what that tenant gets
# once its traffic lands on gcp
if [ ! -f .cache/failtest.env ]; then
  kubectl --context orbit-aws -n ledger port-forward svc/ledger 18101:80 >/dev/null 2>&1 &
  pf=$!; sleep 3
  key=$(curl -s localhost:18101/admin/tenants -H "Authorization: Bearer $LEDGER_ADMIN_TOKEN" \
    -H 'content-type: application/json' -d '{"name":"failover test"}' | jq -r .apiKey)
  kill $pf
  acc=$(curl -s -H 'Host: ledger.orbit.local' localhost:8081/accounts -H "Authorization: Bearer $key" \
    -H 'content-type: application/json' -d '{"name":"alice","currency":"USD"}' | jq -r .id)
  printf 'LEDGER_KEY=%s\nLEDGER_ACCOUNT=%s\n' "$key" "$acc" > .cache/failtest.env
fi
set -a; . .cache/failtest.env; set +a

mkdir -p docs
(cd router && go build -o ../.cache/failtest ./cmd/failtest)
./.cache/failtest -out docs/failover-results.json ${1:+-only "$1"}
