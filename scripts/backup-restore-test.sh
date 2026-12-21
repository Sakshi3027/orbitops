#!/usr/bin/env bash
# a backup nobody has restored is a hope. this runs the nightly backup job
# now, restores the ledger's dump into a brand new postgres, and checks the
# restored books against the live ones taken at the same moment.
#   ./scripts/backup-restore-test.sh [aws|gcp]
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG=$PWD/kubeconfig
ctx=orbit-${1:-aws}
k() { kubectl --context "$ctx" -n data "$@"; }
now() { date +%s.%N; }
since() { echo "$(now) - $1" | bc | awk '{printf "%.1f", $1}'; }

# the double entry invariants, plus a fingerprint of every entry
books="select count(*) || ' transfers' from transfers;
select count(*) || ' entries' from entries;
select 'entries sum to ' || coalesce(sum(amount), 0) from entries;
select 'accounts whose balance disagrees with their entries: ' || count(*) from (
  select a.id, a.balance + coalesce((select sum(s.balance) from account_shards s where s.account_id = a.id), 0) as held,
         coalesce((select sum(e.amount) from entries e where e.account_id = a.id), 0) as booked
  from accounts a) x where held <> booked;
select 'fingerprint ' || md5(coalesce(string_agg(id || ':' || account_id || ':' || amount, ',' order by id), '')) from entries;"

echo "== live books on $ctx"
live=$(k exec ledgerdb-0 -c postgres -- psql -U postgres -d ledger -Atc "$books")
echo "$live" | sed 's/^/   /'

echo "== backup"
job=backup-test-$(date +%s)
t=$(now)
k create job "$job" --from=cronjob/backups >/dev/null
k wait --for=condition=complete "job/$job" --timeout=600s >/dev/null
echo "   took $(since $t)s"
k logs "job/$job" | sed 's/^/   /'

echo "== restore into a fresh postgres"
k delete pod restore-test --ignore-not-found --wait >/dev/null
k apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: restore-test
  labels: { app.kubernetes.io/name: restore-test }
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    runAsUser: 999
    runAsGroup: 999
    fsGroup: 999
    seccompProfile: { type: RuntimeDefault }
  containers:
    - name: postgres
      image: postgres:16
      imagePullPolicy: IfNotPresent
      env:
        - { name: POSTGRES_PASSWORD, value: restore-only }
        - { name: PGDATA, value: /var/lib/postgresql/data/pgdata }
      securityContext:
        allowPrivilegeEscalation: false
        capabilities: { drop: ["ALL"] }
      resources:
        requests: { cpu: 10m, memory: 64Mi }
        limits: { memory: 512Mi }
      volumeMounts:
        - { name: data, mountPath: /var/lib/postgresql/data }
        - { name: run, mountPath: /var/run/postgresql }
        - { name: backups, mountPath: /backups, readOnly: true }
  volumes:
    - { name: data, emptyDir: {} }
    - { name: run, emptyDir: {} }
    - { name: backups, persistentVolumeClaim: { claimName: backups, readOnly: true } }
YAML
k wait --for=condition=ready pod/restore-test --timeout=300s >/dev/null
until k exec restore-test -- pg_isready -q -U postgres 2>/dev/null; do sleep 1; done
t=$(now)
k exec restore-test -- sh -c 'createdb -U postgres ledger && pg_restore -U postgres -d ledger --no-owner --no-acl /backups/latest/ledgerdb-ledger.dump'
echo "   restored in $(since $t)s"
restored=$(k exec restore-test -- psql -U postgres -d ledger -Atc "$books")
echo "$restored" | sed 's/^/   /'
k delete pod restore-test --wait=false >/dev/null

echo "== verdict"
if [ "$live" = "$restored" ]; then echo "   restored books match the live ones exactly"; else
  echo "   MISMATCH"; diff <(echo "$live") <(echo "$restored") || true; exit 1; fi
