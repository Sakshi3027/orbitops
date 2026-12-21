#!/usr/bin/env bash
# ships a bad conveyor release to staging and watches argo rollouts catch
# it: sets CONVEYOR_FAULT_RATE through git, drives traffic at the staging
# api, and reports what the canary analysis saw, what users saw, and how
# the rollout ended. then reverts the release the same way.
#   ./scripts/canary-test.sh [fault rate, default 0.5]
#   ./scripts/canary-test.sh 0      a healthy release, which should go all the way
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG=$PWD/kubeconfig
rate=${1:-0.5}
ctx=orbit-gcp ns=conveyor-staging vals=gitops/values/conveyor/staging.yaml
YQ=$(command -v ~/go/bin/yq || command -v yq)
ro() { kubectl --context $ctx -n $ns get rollout conveyor-api -o jsonpath="$1"; }

traffic() {
  local ok=0 bad=0
  while [ ! -f .cache/canary.stop ]; do
    code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: staging.conveyor.orbit.local' \
      -H 'content-type: application/json' -d '{"kind":"noop","queue":"default","payload":{}}' localhost:8082/jobs)
    [ "$code" -ge 500 ] && bad=$((bad+1)) || ok=$((ok+1))
    echo "$ok $bad" > .cache/canary.counts
    sleep 0.25
  done
}

echo "== release with CONVEYOR_FAULT_RATE=$rate"
rm -f .cache/canary.stop; traffic & tp=$!
"$YQ" -i ".extraEnv = [{\"name\": \"CONVEYOR_FAULT_RATE\", \"value\": \"$rate\"}]" "$vals"
git add "$vals" && git -c user.name="Sakshi Chavan" -c user.email=sakshchavan30@gmail.com commit -qm "staging: conveyor release with fault rate $rate (canary test)"
SKIP_IMAGES=1 ./scripts/gitops.sh push >/dev/null
start=$(date +%s)
kubectl --context $ctx -n argocd annotate application conveyor-staging argocd.argoproj.io/refresh=hard --overwrite >/dev/null
seen=no
while [ $(( $(date +%s) - start )) -lt 400 ]; do
  phase=$(ro '{.status.phase}')
  [ "$phase" = Degraded ] && break
  [ "$phase" = Paused ] && seen=yes
  [ "$phase" = Healthy ] && [ $seen = yes ] && break
  printf '   %3ss  %-11s step %s  canary weight %s%%\n' $(( $(date +%s) - start )) "$(ro '{.status.phase}')" \
    "$(ro '{.status.currentStepIndex}')" "$(ro '{.status.canary.weights.canary.weight}')"
  sleep 10
done
end=$(date +%s)
touch .cache/canary.stop; wait $tp 2>/dev/null || true
read -r ok bad < .cache/canary.counts
run=$(kubectl --context $ctx -n $ns get analysisrun --sort-by=.metadata.creationTimestamp -o name | tail -1)
echo "   rollout: $(ro '{.status.phase}'), $(ro '{.status.message}')"
echo "   analysis: $(kubectl --context $ctx -n $ns get $run -o jsonpath='{.status.phase}: {range .status.metricResults[0].measurements[*]}{.value} {end}')"
echo "   users: $bad of $((ok+bad)) requests failed while the canary was live, over $((end-start))s"

echo "== revert"
"$YQ" -i 'del(.extraEnv)' "$vals"
git add "$vals" && git -c user.name="Sakshi Chavan" -c user.email=sakshchavan30@gmail.com commit -qm "staging: revert the canary test release"
SKIP_IMAGES=1 ./scripts/gitops.sh push >/dev/null
echo "   reverted in git; the rollout goes back to the stable version"
