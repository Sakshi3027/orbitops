# global router

the piece in front of both clouds that decides which one gets traffic.

```
                      clients
                         │
              ┌──────────▼───────────┐
              │ orbit-router         │  local: this go service, :8080
              │ (route53 in the      │  cloud: route53 failover records
              │  cloud)              │         (terraform/modules/global-dns)
              └───┬─────────────┬────┘
   primary, while │             │ when aws fails
   healthy        ▼             ▼ a host's check
          ┌──────────────┐ ┌──────────────┐
          │ aws ingress  │ │ gcp ingress  │
          └──────────────┘ └──────────────┘
```

every two seconds it asks each cloud's ingress whether each app is ready,
using the app's own readiness: `/health` for conveyor, spring's
`/actuator/health/readiness` for the ledger and the activity service (that
one includes the database). per host, traffic goes to the first cloud in
the list that's healthy.

- **failover** is quick: three failed checks in a row (about six seconds)
  take a cloud out for that host, and the next request goes to gcp.
- **failback** is slow on purpose: aws has to pass two checks and then stay
  healthy for 30 seconds before traffic goes back, so a primary that keeps
  falling over doesn't drag users back and forth.
- **hosts are independent**: a broken ledger in aws moves only ledger
  traffic, conveyor keeps running on aws.
- **reads don't wait for the checks**: a GET that errors, times out after
  2s, or gets a 502/503/504 is retried once on the other cloud, so reads
  ride through the few seconds before failover. writes aren't retried.
- nothing healthy anywhere: 503 rather than guessing.

measured numbers for all of this are in
[docs/failover-results.md](../docs/failover-results.md).

every response carries `X-Orbit-Cloud`, so you can see who answered.
`/routes` and `/metrics` on the admin port show where each host is going;
prometheus scrapes it and the dashboard has a "global router" row with a
timeline of which cloud served each host.

```
make router                                   # build and run on this machine
curl localhost:9101/routes
curl -H 'Host: conveyor.orbit.local' localhost:8080/jobs -d '{"kind":"noop","queue":"default","payload":{}}' -H 'content-type: application/json'
```

## in the cloud

`terraform/envs/global` puts route53 in this role: a health check per app
per cloud against a name that only ever points at that cloud
(`ledger.aws.<domain>`, `ledger.gcp.<domain>`), and a failover pair per app
(`ledger.<domain>`: aws primary, gcp secondary). dns failover is slower than
this router, about 30 seconds of checks plus whatever ttl resolvers are
holding, and it can't do the failback delay. a global load balancer in front
of both (cloudflare, or gcp's global external lb with an aws backend) would
close that gap if it ever matters.

## what failover does not do

each cloud has its own postgres and kafka. failing over moves traffic, not
data:

- **conveyor**: jobs queued in aws stay in aws's database until aws comes
  back. new jobs go to gcp and run there. nothing is lost, but nothing moves
  either, and a job with a unique key could exist once in each cloud.
- **ledger**: the money is in aws's ledger. on gcp a tenant sees gcp's
  ledger, which doesn't have those accounts. for a payments system that's
  the wrong answer, and the router can't fix it.

a real setup would keep one writable ledger and fail over the database with
it: an aurora global database or cloud sql cross region replica promoted on
failover, or a database built for it (cockroachdb, spanner) across both. the
apps already read their database from configuration, so that's a change in
terraform and values, not in code. conveyor is fine as it is if jobs are
idempotent, which they need to be anyway.
