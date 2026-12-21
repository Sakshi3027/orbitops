#!/usr/bin/env bash
# the ledger's database across the two clouds: one primary, one standby
# streaming from it. this script is the operator for it.
#
#   ledger-db.sh status               role, wal position and lag on both sides
#   ledger-db.sh promote <cloud>      make <cloud> the primary now (failover)
#   ledger-db.sh reseed <cloud>       wipe <cloud> and rebuild it as a standby of the other
#   ledger-db.sh switchover <cloud>   planned move of the primary to <cloud>, no lost writes
#   ledger-db.sh peer-addr <cloud>    where the other cloud reaches <cloud>'s ledgerdb
#
# the router calls `promote gcp` when aws's ledger stops answering.
set -euo pipefail
cd "$(dirname "$0")/.."
export KUBECONFIG=$PWD/kubeconfig
T=--request-timeout=8s

other() { [ "$1" = aws ] && echo gcp || echo aws; }
sql() { kubectl $T --context "orbit-$1" -n data exec ledgerdb-0 -c postgres -- psql -U postgres -Atc "$2"; }
role() {
  case "$(sql "$1" 'select pg_is_in_recovery()' 2>/dev/null)" in
    f) echo primary ;; t) echo standby ;; *) echo unreachable ;;
  esac
}
set_role() { # cloud mode [upstream]
  kubectl $T --context "orbit-$1" -n data create configmap ledgerdb-role --save-config --from-literal=MODE="$2" \
    ${3:+--from-literal=UPSTREAM="$3"} --dry-run=client -o yaml | kubectl $T --context "orbit-$1" apply -f - >/dev/null
}
ledger_app() { # cloud replicas
  kubectl $T --context "orbit-$1" -n ledger scale deploy/ledger --replicas="$2" >/dev/null
}
wait_ready() {
  kubectl --context "orbit-$1" -n data rollout status sts/ledgerdb --timeout=300s >/dev/null
}

case "${1:-status}" in
  peer-addr)
    ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "orbit-$2")
    [ "$2" = aws ] && echo "$ip:30432" || echo "$ip:30433"
    ;;

  status)
    for c in aws gcp; do
      r=$(role $c)
      case $r in
        primary) pos=$(sql $c 'select pg_current_wal_lsn()')
                 lag=$(sql $c "select max(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) from pg_stat_replication")
                 if [ -n "$lag" ]; then lag="standby $lag bytes behind"; else lag="no standby connected"; fi
                 echo "$c: primary at $pos, $lag" ;;
        standby) pos=$(sql $c 'select pg_last_wal_replay_lsn()')
                 age=$(sql $c "select coalesce(round(extract(epoch from now() - pg_last_xact_replay_timestamp())), -1)")
                 echo "$c: standby, replayed to $pos, last transaction ${age}s ago" ;;
        *)       echo "$c: unreachable" ;;
      esac
    done
    ;;

  promote)
    to=$2 from=$(other "$2")
    [ "$(role "$to")" = standby ] || { echo "$to is not a standby ($(role "$to")), nothing to promote"; exit 0; }
    # fence first, best effort: if the old primary is still up, stop its
    # ledger from writing to it, or both sides take money
    if ledger_app "$from" 0 2>/dev/null; then echo "fenced: $from ledger scaled to zero"
    else echo "couldn't reach $from to fence it; run '$0 reseed $from' before it serves again"; fi
    sql "$to" 'select pg_promote(wait => true, wait_seconds => 30)' >/dev/null
    set_role "$to" primary
    echo "$to promoted: $(role "$to")"
    ;;

  reseed)
    c=$2 up=$(other "$2")
    [ "$(role "$up")" = primary ] || { echo "$up isn't a primary, refusing to wipe $c" >&2; exit 1; }
    echo "rebuilding $c as a standby of $up"
    ledger_app "$c" 0
    set_role "$c" standby "$($0 peer-addr "$up")"
    kubectl --context "orbit-$c" -n data scale sts/ledgerdb --replicas=0 >/dev/null
    kubectl --context "orbit-$c" -n data wait --for=delete pod/ledgerdb-0 --timeout=120s >/dev/null 2>&1 || true
    kubectl --context "orbit-$c" -n data delete pvc data-ledgerdb-0 --wait=true >/dev/null
    kubectl --context "orbit-$c" -n data scale sts/ledgerdb --replicas=1 >/dev/null
    wait_ready "$c"
    ledger_app "$c" 2
    echo "$c: $(role "$c")"
    ;;

  switchover)
    to=$2 from=$(other "$2")
    [ "$(role "$from")" = primary ] && [ "$(role "$to")" = standby ] || { echo "need $from primary and $to standby" >&2; exit 1; }
    start=$(date +%s.%N)
    ledger_app "$from" 0                        # writes stop here
    target=$(sql "$from" 'select pg_current_wal_lsn()')
    until [ "$(sql "$to" "select pg_last_wal_replay_lsn() >= '$target'")" = t ]; do sleep 0.5; done
    sql "$to" 'select pg_promote(wait => true, wait_seconds => 30)' >/dev/null
    set_role "$to" primary
    echo "$to is primary, writes were stopped for $(echo "$(date +%s.%N) - $start" | bc | cut -c1-4)s"
    "$0" reseed "$from"
    ;;

  *) sed -n 2,12p "$0"; exit 2 ;;
esac
