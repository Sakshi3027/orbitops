# monitoring

```
 aws cluster                                   gcp cluster
 ┌─────────────────────────────┐               ┌────────────────────────┐
 │ prometheus (cloud=aws)      │               │ prometheus (cloud=gcp) │
 │  scrapes pods, ingress      │               │  scrapes pods, ingress │
 │        │ remote write       │  remote write │                        │
 │        ▼                    │◄──────────────┤  node port 30090       │
 │ prometheus-central          │               └────────────────────────┘
 │  receiver, both clouds,     │
 │  cross cloud alerts         │
 │        ▲                    │
 │ grafana (one datasource)    │
 └─────────────────────────────┘
```

every cluster runs its own prometheus. it scrapes any pod with
`prometheus.io/scrape` annotations (conveyor, the ledger and its activity
service, raft-kv, ingress-nginx), stamps `cloud=aws|gcp` on everything, and
remote writes it to one central prometheus on aws. grafana reads only from
that one, so every panel can split by cloud without juggling datasources.

each cluster still evaluates `alerts.yaml` on its own data, so a cluster
cut off from the central one still knows it's unhealthy. the central one
runs the same rules over both clouds plus `alerts-central.yaml`, the alerts
only it can see: a whole cloud going quiet.

| alert | fires when |
|---|---|
| TargetDown | a scraped pod stops answering for 5m |
| RaftNoLeader | every raft-kv node in a namespace reports no leader for a group |
| RaftElectionStorm | terms keep changing, the leader is flapping |
| ConveyorDeadLetters | jobs sitting in dead for 5m |
| ConveyorBacklog | the oldest ready job has waited over 5m |
| Ledger5xx | over 1% of ledger requests fail |
| RemoteWriteFailing | a cluster can't ship to the central prometheus |
| CloudMissing | no metrics from a cloud for 5m (central only) |

no alertmanager locally: firing alerts show on the prometheus alerts page
and the dashboard's firing alerts tile. everything is installed by
terraform (cluster-baseline `monitoring`), the dashboard json and rules are
read from this folder.

locally: `http://grafana.orbit.local:8081` and
`http://prometheus.orbit.local:8081` (central), with the hosts pointed at
127.0.0.1.

![grafana](../docs/img/grafana.png)
![alerts](../docs/img/prometheus-alerts.png)

the alerts in the screenshot are real: a few `flaky` demo jobs ran out of
retries, and raft-kv on gcp went through a burst of elections while the two
core laptop clusters were pegged by a load test.
