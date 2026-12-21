# the ledger's data across clouds

the first failover results had an honest hole: traffic moved to gcp, the
money didn't. a tenant created in aws got a 401 from gcp, because each cloud
had its own ledger database. this closes it.

## how it works now

the ledger has a postgres of its own (`ledgerdb` in the data chart), apart
from the shared one conveyor and the activity service use. aws runs it as
the primary. gcp runs a hot standby that streams every change from aws as
it commits, and gcp's ledger pods read from that standby.

```
aws                                   gcp
ledger ──► ledgerdb (primary) ──wal──► ledgerdb (standby) ◄── ledger (reads)
```

when aws's ledger stops answering, the router does two things on its own:

1. runs its `on_primary_down` hook, `scripts/ledger-db.sh failover gcp`.
   that first asks aws's database directly, from the gcp side, whether it
   still answers. only if it stays unreachable for 20 seconds does it try to
   fence aws (scale its ledger to zero, so a half alive aws can't take
   writes too) and promote the gcp standby to primary
2. pins ledger traffic to gcp. it won't fail back by itself when aws
   recovers, because aws's copy is now behind

putting things back is deliberate, not automatic:

```
./scripts/ledger-db.sh reseed aws        # wipe aws's copy, rebuild it as a standby of gcp
./scripts/ledger-db.sh switchover aws    # stop writes on gcp, wait for aws to catch up, promote aws, rebuild gcp
curl -X POST localhost:9101/release?host=ledger.orbit.local
```

which side is primary is runtime state, not git: it lives in the data
directory (a standby has `standby.signal`) and in a `ledgerdb-role`
configmap the script owns. git only says what an empty volume starts as.
the same reason tools like patroni keep this in a consensus store, not in
deploy config.

## results

`scripts/ledger-failover-test.sh`: build a balance in aws, freeze the
whole aws cluster, use the same tenant through the router, bring aws back,
walk the primary home.

| | result |
|---|---|
| alice's balance on aws before the freeze | 10000 |
| router moved ledger traffic to gcp | 6.8s |
| alice reads 10000 from gcp, same tenant, same key | 7.0s |
| first transfer accepted on gcp | 38.7s |
| balance after that transfer | 10700 |
| ledger traffic a minute after aws came back | still gcp, pinned |
| primary back on aws, traffic back on aws | 108.5s, including waiting for aws's api to recover |
| balance read from aws at the end | 10700 |
| money lost | none |

before this, the same freeze left that tenant with a 401 on gcp.

reads come back as soon as traffic moves, because gcp's ledger was already
reading from the standby. writes take longer on purpose: 20 seconds of
asking whether aws's database is really gone, then the fence attempt timing
out against a frozen aws, then the promotion.

## the promotion that shouldn't have happened

the first version promoted on the router's word alone: aws's ledger fails
three checks, gcp becomes primary. that passed the freeze test (writes back
in 15.8s). then a routine release rolled new ledger pods on aws while the
node was busy, readiness dropped for a few seconds, and the hook fenced aws
and promoted gcp. both sides ended up primaries with nothing actually
broken, and the router pinned ledger traffic to gcp.

a ledger that stops answering isn't a database that's gone. the hook now
checks the database itself before promoting, and if it's still there it
hands the host back to the router instead (`/release`), so traffic returns
when aws's ledger does. scaling aws's ledger to zero now gives this:

```
primary down hook ... aws's database still answers, not promoting; traffic can come back when its ledger does
```

the freeze test pays for that with slower writes (38.7s instead of 15.8s).
that's the right trade for money: a slower failover beats a split ledger.

## the limits, said plainly

- **replication is asynchronous.** a commit returns once it's on disk in
  aws. in this test the standby was 0 bytes behind when aws froze, so
  nothing was lost, but a crash under heavy load can lose the last
  fraction of a second of commits. `synchronous_commit` with the standby
  as a synchronous replica would make that zero, at the price of every
  write waiting for a round trip to the other cloud.
- **fencing is best effort.** if aws is unreachable when gcp is promoted,
  aws's ledger isn't stopped. the router won't send it traffic (the host is
  pinned), but anything calling aws's ingress directly could still write to
  the stale copy until `reseed aws` runs. a real setup fences at the network
  or with a lease the old primary has to renew.
- **the activity feed doesn't follow.** activity is rebuilt from kafka, and
  each cloud has its own kafka. after failover, gcp's activity service sees
  new transfers made on gcp, not the history from aws. the ledger is the
  source of truth, so balances are right, but the feed is partial until it
  is replayed.
- **in the cloud** this would be a managed feature, not a script: an aurora
  global database or a cloud sql cross region replica, promoted by the same
  hook. the shape (async standby in the other cloud, promote on failover,
  deliberate switchover back) is the same.
