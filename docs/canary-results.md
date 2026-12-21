# canary releases

the conveyor api ships through argo rollouts instead of a plain rolling
update. a new version gets 20% of real traffic through the nginx ingress,
then 50%, a minute each, while an analysis asks this cluster's prometheus
what share of the canary's requests came back 5xx. above 5% twice and the
rollout aborts: traffic goes back to the stable pods and the new ones are
scaled away, with nobody paging anybody.

the test (`scripts/canary-test.sh`) ships a release through git the normal
way. to make a release that's really broken, conveyor got a fault injection
switch (`CONVEYOR_FAULT_RATE`, off unless set) that fails a share of api
requests while health checks keep passing, so kubernetes thinks the pods are
fine and only users would notice. that's the failure a canary exists for.

## results, staging on gcp, ~4 requests a second

| release | analysis (5xx share per 20s check) | outcome | requests that failed for users |
|---|---|---|---|
| fails 50% of requests | NaN, NaN, 0.23, 0.44 | aborted at 20% after 73s, back on stable | 14 of 283 (4.9%) |
| healthy | NaN, NaN, 0, 0, 0, 0, 0 | promoted to 100% after 136s | 0 of 513 |
| fails 50%, analysis not matching (first attempt) | 0, 0, 0, 0, 0, 0, 0 | promoted to 100% | 591 of 1525 (38.8%) |

NaN means no traffic had reached the canary yet, which the analysis treats
as "not enough to judge" rather than a failure.

## the first attempt

the third row is real, and it's the most useful one. the first time this
ran, the bad release sailed through: the analysis query matched nginx's
`canary` label as just the service name, but nginx writes
`<namespace>-<service>-<port>`. the query returned nothing, `or vector(0)`
turned nothing into "zero errors", and every check passed. users got 39%
errors once it reached 100%.

two lessons went into the chart: match the label nginx actually writes, and
keep "no data" (NaN) separate from "no errors" instead of papering over it
with a default. a canary that can't see is worse than no canary, because
it looks like a safety net.

## the cost

the canary isn't free: 4.9% of requests failed in the 73 seconds before the
abort, against 38.8% for the same release without a working canary, and
100% of users seeing it. smaller first steps or a shorter first check would
cut that further, at the price of slower healthy releases.
