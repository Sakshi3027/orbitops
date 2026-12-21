# what this would cost

the local clusters are free. this is what the same platform would cost on
the real clouds, from the terraform in `terraform/envs/aws-prod`,
`gcp-prod` and `global` as written, at on-demand list prices in us-east-1
and us-central1, 730 hours a month. it's a floor: storage, load balancers,
data transfer and logs come on top and depend on traffic.

the exact number comes from infracost: `.github/workflows/cost.yml` prices
every pull request that touches terraform and comments the difference
against main. it needs a free `INFRACOST_API_KEY` repo secret, and skips
politely until one is set. the hand count below is what to expect from it.

## aws, prod

| item | count | $/hour each | $/month |
|---|---|---|---|
| eks control plane | 1 cluster | 0.100 | 73 |
| general nodes, m6i.large | 3 (one per az, scales to 9) | 0.096 | 210 |
| stateful nodes, r6i.large | 3 | 0.126 | 276 |
| nat gateways | 3 (one per az) | 0.045 | 99 |
| postgres, db.m6g.large multi-az | 1 | 0.318 | 232 |
| **aws total** | | | **890** |

## gcp, prod

| item | count | $/hour each | $/month |
|---|---|---|---|
| gke cluster fee | 1 regional cluster | 0.100 | 73 |
| general nodes, e2-standard-4 | 3 (one per zone, scales to 9) | 0.134 | 293 |
| stateful nodes, n2-highmem-2 | 3 (one per zone) | 0.131 | 287 |
| cloud sql, 2 vcpu / 7.5 gb, ha | 1 | 0.270 | 197 |
| **gcp total** | | | **850** |

the gke regional cluster pays its management fee: the free tier covers
one zonal cluster per billing account. cloud sql is priced per vcpu and
gb, doubled for high availability; that line is the least precise here.

## together

about **$1,740 a month** before storage and traffic, or roughly
$20,884 a year, to keep two production clouds warm for a set of
services that a single cluster could run. that's the honest price of the
failover in `docs/failover-results.md`, and the reason the project runs
locally.

## where the money goes, and what would cut it

- **the second cloud is most of the bill.** an active/passive setup that
  keeps gcp at one small node and the standby database, scaling up only on
  failover, would cut the gcp half to a fraction, at the price of a slower
  and riskier failover
- **six always-on stateful nodes** (three per cloud) exist so a zone
  outage can't take two raft voters. at this scale a single stateful pool
  per cloud on spot or committed-use pricing is the next lever
- **nat gateways** are cheap per hour and expensive per gb. the s3 gateway
  endpoint is already in the network module; image pulls through nat are
  the next thing to look at
- **savings plans and committed use discounts** take roughly a third off
  compute for a one year commitment, once the shape is stable

prices from the providers' public pricing and price trackers, checked in
december 2026.
