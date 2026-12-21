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

1. runs its `on_primary_down` hook, `scripts/ledger-db.sh promote gcp`,
   which tries to fence aws (scale its ledger to zero, so a half alive aws
   can't take writes too) and promotes the gcp standby to primary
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
| router moved ledger traffic to gcp | 7.1s |
| alice reads 10000 from gcp, same tenant, same key | 7.2s |
| first transfer accepted on gcp | 15.8s |
| balance after that transfer | 10700 |
| ledger traffic a minute after aws came back | still gcp, pinned |
| primary back on aws, traffic back on aws | 69.8s, writes paused 3.9s for the switchover |
| balance read from aws at the end | 10700 |
| money lost | none |

before this, the same freeze left that tenant with a 401 on gcp.

reads come back as soon as traffic moves, because gcp's ledger was already
reading from the standby. writes take longer: about 8 of the 15.8 seconds is
the fence attempt timing out against a frozen aws before the promotion.
cutting that timeout trades a faster failover for less certainty that the
old primary is really gone.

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
