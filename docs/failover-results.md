# failover results

measured on the two local clouds with `./scripts/failover-test.sh`, on
2026-12-20. steady traffic goes through the global router the whole time:
a conveyor enqueue (a write), a ledger read and an activity read, each
every 400ms. the test breaks something, waits, fixes it, and reads the
router's own metrics every 250ms to time what happened.

- **detect / traffic moved**: from the break until the router marks aws down
  for that host and sends it to gcp. the router checks every 2s and needs
  three misses in a row, so this is about 6s by design.
- **failed requests**: 5xx or errors for the timed host between the break
  and the move (for the last row, for the whole outage).
- **back on aws**: from the fix until traffic returns. aws must pass two
  checks and then stay healthy for 30s.
- **moves**: how many times the host's traffic changed cloud. two is a clean
  out and back.

## results

| scenario | what broke | host timed | traffic moved | failed requests | back on aws | moves | meanwhile |
|---|---|---|---|---|---|---|---|
| aws-down | whole aws cluster frozen for 30s | ledger | 5.5s | 0 of 14 | 32.4s | 2 | conveyor and activity on gcp too |
| ledger-down-in-aws | only the ledger in aws, scaled to zero | ledger | 8.4s | 0 of 21 | 52.5s | 2 | conveyor and activity stayed on aws |
| flapping-aws | aws frozen 10s, back 10s, five times | conveyor | 5.3s | 13 of 13 | 31.9s | 2 | ledger and activity on gcp |
| conveyor-down-everywhere | conveyor api gone in both clouds | conveyor | 5.7s to 503s | 75 of 76 | 9.5s | 2 | ledger and activity stayed on aws |

![router during the test](img/router-failover.png)

the left half of the timeline is the first run, the right half the run in
the table.

## what changed between the two runs

the first run, without retries, lost every request in the gap before the
router noticed:

| scenario | failed before | failed after |
|---|---|---|
| aws-down (ledger reads) | 15 of 15 | 0 of 14 |
| ledger-down-in-aws (ledger reads) | 14 of 18 | 0 of 21 |
| flapping-aws (conveyor writes) | 14 of 14 | 13 of 13 |

six seconds of errors is the health checks doing exactly what they were
told. the fix was in the router, not the checks: a read that fails, times
out after 2s (`upstream_timeout`), or comes back 502/503/504 is retried once
on the other cloud. reads went to zero failures. writes are still lost in
that window, on purpose: retrying a POST could enqueue the same job twice,
and the client is in a better position to retry with an idempotency key
(the ledger already takes one).

## reading the numbers

- **the ledger moved on its own.** with only the aws ledger gone, conveyor
  and activity kept using aws. per host health checks are the point of the
  router; a single "is aws up" check would have moved everything.
- **flapping didn't drag traffic around.** five outages in 100 seconds and
  conveyor moved exactly twice, out on the first freeze and back once aws
  had been up for 30s straight.
- **failback for the ledger took 52s**, not 32s. the pods were recreated
  and spring needs about 20s to become ready before the 30s clock starts.
- **with nothing healthy the router says so.** after the checks failed in
  both clouds requests got a fast 503 instead of hanging, and traffic came
  back 9.5s after the fix. no hold off there: anything is better than
  nothing.

## what failover does not fix

the test also used a ledger tenant created in aws. while the ledger was on
gcp, that tenant's request got **401 from gcp**: gcp's ledger had never
heard of it. that was the biggest gap in this setup, and it's closed now:
the ledger's database replicates to gcp and is promoted on failover, and the
same freeze now leaves the tenant reading and moving its money on gcp. see
[ledger-replication.md](ledger-replication.md). conveyor jobs queued in aws
during an outage still wait in aws's database until aws comes back.

raw numbers: [failover-results.json](failover-results.json), and the first
run in [failover-results-before-retry.json](failover-results-before-retry.json).
