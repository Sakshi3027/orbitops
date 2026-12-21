#!/usr/bin/env bash
# does the money survive losing a cloud? builds a balance on aws, freezes
# aws, and times how long until the same tenant can read and then move that
# money on gcp. then brings aws back and walks the primary home with
# ledger-db.sh, checking nothing was lost either way.
# needs: make up / gitops / router, router.yaml's ledger hook in place
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG=$PWD/kubeconfig
. scripts/local-secrets.sh
R=localhost:8080
now() { date +%s.%N; }
since() { echo "$(now) - $1" | bc | awk '{printf "%.1f", $1}'; }
H=(-H 'Host: ledger.orbit.local' -H 'content-type: application/json')

echo "== setup on aws"
# an earlier test may have lost all of aws and promoted gcp, which is correct, so bring the ledger home first
if ./scripts/ledger-db.sh status | grep -q '^gcp: primary'; then
  echo "   gcp is primary from an earlier test, moving the ledger back to aws"
  ./scripts/ledger-db.sh reseed aws
  ./scripts/ledger-db.sh switchover aws
  curl -s -X POST "localhost:9101/release?host=ledger.orbit.local" >/dev/null
fi
deadline=$(( $(date +%s) + 600 ))
until curl -s localhost:9101/routes | grep -q 'ledger.orbit.local -> aws' && \
  [ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: ledger.orbit.local' localhost:8081/actuator/health/readiness)" = 200 ]; do
  [ "$(date +%s)" -lt $deadline ] || { echo "ledger never came up on aws" >&2; curl -s localhost:9101/routes >&2; ./scripts/ledger-db.sh status >&2; exit 1; }
  sleep 3
done
kubectl --context orbit-aws -n ledger port-forward svc/ledger 18101:80 >/dev/null 2>&1 & pf=$!; sleep 3
KEY=$(curl -s localhost:18101/admin/tenants -H "Authorization: Bearer $LEDGER_ADMIN_TOKEN" \
  -H 'content-type: application/json' -d '{"name":"ledger failover"}' | jq -r .apiKey)
kill $pf
A=(-H "Authorization: Bearer $KEY")
BANK=$(curl -s $R/accounts "${H[@]}" "${A[@]}" -d '{"name":"bank","currency":"USD","type":"SYSTEM"}' | jq -r .id)
ALICE=$(curl -s $R/accounts "${H[@]}" "${A[@]}" -d '{"name":"alice","currency":"USD"}' | jq -r .id)
for i in $(seq 20); do
  curl -sf -o /dev/null $R/transfers "${H[@]}" "${A[@]}" -H "Idempotency-Key: pre-$i-$RANDOM" \
    -d "{\"from\":\"$BANK\",\"to\":\"$ALICE\",\"amount\":500,\"currency\":\"USD\"}"
done
balance() { curl -s "$R/accounts/$ALICE" "${H[@]}" "${A[@]}" -D /tmp/lf.h | jq -r '.balance // empty'; }
before=$(balance); echo "   alice has $before on aws after 20 transfers"
./scripts/ledger-db.sh status | sed 's/^/   /'

echo "== freeze aws"
t0=$(now); docker pause orbit-aws >/dev/null
until curl -s localhost:9101/routes | grep -q 'ledger.orbit.local -> gcp'; do sleep 0.2; done
moved=$(since $t0); echo "   router moved the ledger to gcp after ${moved}s"
until [ "$(balance)" = "$before" ]; do sleep 0.2; done
read_ok=$(since $t0); echo "   alice reads $before from $(grep -i x-orbit /tmp/lf.h | tr -d '\r' | cut -d' ' -f2) after ${read_ok}s"
until [ "$(curl -s -o /dev/null -w '%{http_code}' $R/transfers "${H[@]}" "${A[@]}" -H "Idempotency-Key: during-$RANDOM" \
  -d "{\"from\":\"$BANK\",\"to\":\"$ALICE\",\"amount\":700,\"currency\":\"USD\"}")" = 201 ]; do sleep 0.5; done
write_ok=$(since $t0); after_gcp=$(balance)
echo "   first transfer accepted on gcp after ${write_ok}s, alice now has $after_gcp"
./scripts/ledger-db.sh status | sed 's/^/   /'

echo "== aws comes back"
docker unpause orbit-aws >/dev/null
sleep 60
pinned=$(curl -s localhost:9101/routes | grep ledger)
echo "   a minute later: $pinned (pinned: aws's copy is stale)"

echo "== put the primary back on aws"
t1=$(now)
./scripts/ledger-db.sh reseed aws | sed 's/^/   /'
./scripts/ledger-db.sh switchover aws | sed 's/^/   /'
curl -s -X POST "localhost:9101/release?host=ledger.orbit.local" >/dev/null
until curl -s localhost:9101/routes | grep -q 'ledger.orbit.local -> aws'; do sleep 1; done
home=$(since $t1)
final=$(balance); final_cloud=$(grep -i x-orbit /tmp/lf.h | tr -d '\r' | cut -d' ' -f2)
echo "   back on aws after ${home}s, alice has $final from $final_cloud"
./scripts/ledger-db.sh status | sed 's/^/   /'

lost=no; [ "$final" = "$after_gcp" ] || lost=yes
cat > docs/ledger-failover-results.json <<JSON
{"traffic_moved_s": $moved, "reads_ok_s": $read_ok, "writes_ok_s": $write_ok, "back_on_aws_s": $home,
 "balance_before": $before, "balance_on_gcp": $after_gcp, "balance_back_on_aws": $final, "money_lost": "$lost"}
JSON
echo "== money lost: $lost"
