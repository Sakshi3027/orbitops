# orbitops

**The same three services on AWS and GCP, and they keep serving when one cloud goes away.** orbitops is the platform under my [raft-kv](https://github.com/Sakshi3027/raft-kv), [payments-ledger](https://github.com/Sakshi3027/payments-ledger) and [conveyor](https://github.com/Sakshi3027/conveyor) projects: Terraform for both clouds, Kubernetes and Helm for the apps, Argo CD for delivery, signed images from CI, monitoring across both clouds, and a global router that moves traffic when a cloud or a single app breaks.

It starts from the question every on-call engineer eventually gets asked: *if AWS has a bad day, what do our users see?* Here the answer is measured, not guessed.

**Runs free on one machine.** Two k3s clusters in Docker stand in for EKS and GKE, so the whole platform, failover included, runs locally without a cloud bill. The real EKS, GKE and Route 53 Terraform is written, tested with mocked providers and checked in CI, ready to apply.

![Grafana across both clouds](docs/img/grafana.png)

| | |
|---|---|
| ![Router timeline during the failover test](docs/img/router-failover.png) | ![Alert rules on the central Prometheus](docs/img/prometheus-alerts.png) |
| Where each app's traffic went while the failover test broke things. Green is AWS, orange is GCP. | Alerts evaluated over both clouds, including the ones only a central view can see. |

![Argo CD app of apps on the GCP cluster](docs/img/argocd-root.png)

*Argo CD on the GCP cluster: one root app, then prod and staging copies of every service, all synced from git.*

## What it does

| Problem | How orbitops handles it |
|---|---|
| Two clouds, two sets of infrastructure | Terraform modules for each: VPC and EKS with IRSA on AWS, VPC-native GKE with Workload Identity on GCP, managed Postgres on both |
| Getting the apps onto every cluster the same way | Argo CD app of apps per cluster, Helm charts, values layered by cloud and environment |
| Staging and prod without them touching | Separate namespaces, Argo projects fenced to their namespaces, network policies that stop staging reaching prod data |
| Shipping new versions safely | CI builds images from pinned commits, signs them, puts them on staging first. Prod moves with one click |
| Knowing what is happening in two places at once | A Prometheus per cluster ships to one central Prometheus, so every panel and alert splits by cloud |
| A cloud, or one app in it, going down | A global router health checks every app in every cloud and moves just the broken app's traffic |

## Results

**Failover** (measured with `scripts/failover-test.sh` under steady traffic, full write-up in [docs/failover-results.md](docs/failover-results.md))

| Scenario | Traffic moved | Failed requests | Back on AWS |
|---|---|---|---|
| Whole AWS cluster frozen | 5.5s | 0 of 14 reads | 32.4s |
| Only the ledger down in AWS | 8.4s, conveyor stayed on AWS | 0 of 21 reads | 52.5s |
| AWS flapping, five outages in 100s | moved twice, out and back once | writes in the first 5s | 31.9s |
| An app down in both clouds | fast 503s after 5.7s, no hanging | every request, nothing to fail to | 9.5s |

The first run lost every request in the seconds before the router noticed. Retrying failed reads on the other cloud took that to zero. Writes are not retried, on purpose.

**Security** (details in [docs/security.md](docs/security.md))

| Check | Result |
|---|---|
| Network paths tested from inside the clusters (8 on AWS, 11 on GCP) | All match: apps reach only their own environment's data, nothing reaches the internet or the Kubernetes API |
| Privileged or root pods in app namespaces | Rejected by Pod Security admission |
| Secrets in the repo, whole history | None, gitleaks runs on every push |

**Infrastructure checks in CI:** 34 Terraform tests with mocked providers, checkov with 0 failed checks (every skip has a written reason), tflint, kubeconform on every chart and on everything Argo would apply in each cloud and environment.

## Architecture

```mermaid
flowchart TB
    U["users"] --> R["global router<br/>(Route 53 failover in the cloud)"]
    R -->|primary| AI["AWS ingress"]
    R -.->|on failure| GI["GCP ingress"]

    subgraph AWS["AWS / EKS (local: k3s)"]
        AI --> AP["prod: conveyor, ledger, raft-kv"]
        AP --> AD[("postgres, kafka")]
        AA["Argo CD"] --> AP
        APR["Prometheus"]
        C["central Prometheus + Grafana"]
    end

    subgraph GCP["GCP / GKE (local: k3s)"]
        GI --> GP["prod: conveyor, ledger, raft-kv"]
        GP --> GD[("postgres, kafka")]
        GS["staging copies"] --> GSD[("staging data")]
        GA["Argo CD"] --> GP
        GA --> GS
        GPR["Prometheus"]
    end

    GIT["this repo"] --> AA
    GIT --> GA
    CI["GitHub Actions<br/>build, sign, push"] --> GHCR["ghcr.io"]
    CI -->|new tags| GIT
    APR --> C
    GPR -->|remote write| C
```

## Key design decisions

- **Health is per app, not per cloud.** The router checks each app's own readiness in each cloud. A broken ledger in AWS moves ledger traffic and nothing else.
- **Leave fast, come back slowly.** Three failed checks take a cloud out in about six seconds. Going back waits until the primary has been healthy for 30 seconds straight, so a flapping cloud can't drag users back and forth.
- **Reads ride through the gap, writes don't.** A failed read is retried once on the other cloud. A job enqueued twice is worse than an error the client can retry with an idempotency key.
- **Staging can't touch prod, by construction.** Every namespace is labelled with its environment, network policies match on it, and staging apps live in an Argo project that can only deploy to staging namespaces.
- **Git holds settings, never secrets.** Charts only reference existing secrets. Locally a script generates them. In the cloud the apps reach their databases through IAM: RDS IAM auth with an RDS-managed password, Cloud SQL IAM users with no password at all.
- **Images are built once and promoted, not rebuilt.** One workflow builds from pinned commits, attaches an SBOM and provenance, signs with cosign through GitHub's OIDC identity, and moves staging. Prod gets the exact same digest when someone promotes it.
- **One place to look.** Every cluster ships its metrics to a central Prometheus with a `cloud` label, so Grafana has one datasource and alerts like "no metrics from GCP for five minutes" are possible at all.

## Tech stack

Terraform, AWS (VPC, EKS, RDS, KMS, IAM, Route 53), GCP (VPC, GKE, Cloud SQL, Cloud KMS), Kubernetes, k3s, Helm, Argo CD, Prometheus, Grafana, ingress-nginx, Go, Docker Buildx, cosign, GitHub Actions, GHCR, checkov, tflint, kubeconform, gitleaks, Playwright. The apps themselves are Rust, Java (Spring Boot, Kafka) and Go.

## Repository map

| Folder | Contents |
|---|---|
| `terraform/modules/` | aws-network, aws-eks (with IRSA), aws-postgres, gcp-network, gcp-gke (with Workload Identity), gcp-postgres, cluster-baseline, global-dns, each with mock-provider tests |
| `terraform/envs/` | aws-prod, gcp-prod and global (written and validated, not applied), local (what runs on the two local clusters) |
| `terraform/bootstrap/` | State buckets and the lock table for both clouds |
| `charts/` | Helm charts for conveyor, payments-ledger, raft-kv, and data (local Postgres and Kafka) |
| `gitops/` | Root app, app of apps, Argo projects and the values layers ([gitops/README.md](gitops/README.md)) |
| `images/` | Which commit of each app gets built ([images/README.md](images/README.md)) |
| `monitoring/` | Alert rules and the Grafana dashboard ([monitoring/README.md](monitoring/README.md)) |
| `router/` | The global router and the failover test ([router/README.md](router/README.md)) |
| `clusters/` | The local clouds: k3s in Docker, image lists, the in-cluster git server |
| `scripts/` | Cluster lifecycle, GitOps hand-off, failover and network policy tests |
| `docs/` | Failover results, security, screenshots |

## Run it locally

Requires Docker, kubectl, Helm, Terraform 1.9+ and Go 1.24+. About 8 GB of RAM and 40 GB of disk. No cloud account.

```bash
git clone https://github.com/Sakshi3027/orbitops.git
cd orbitops
make up         # two k3s clusters in Docker: "aws" on :8081, "gcp" on :8082
make platform   # Terraform: namespaces, quotas, policies, ingress, Argo CD, monitoring
make gitops     # secrets, then Argo CD deploys everything from git
make router     # the global router on :8080, admin on :9101
```

Then send traffic through the router and watch it move:

```bash
curl -H 'Host: conveyor.orbit.local' -H 'content-type: application/json' \
  -d '{"kind":"noop","queue":"default","payload":{}}' localhost:8080/jobs -i   # X-Orbit-Cloud: aws
curl localhost:9101/routes
```

Grafana is at `grafana.orbit.local:8081` with that host pointed at 127.0.0.1.

## Tests

```bash
./scripts/tf-check.sh                 # fmt, validate and the Terraform tests
./scripts/gitops-render.sh gcp prod,staging | kubeconform -strict -ignore-missing-schemas
cd router && go test -race ./...      # router failover logic
./scripts/netpol-test.sh gcp          # network policies, from inside the cluster
./scripts/failover-test.sh            # the four failover scenarios, about 12 minutes
```

## Notes from building it

- **kind wouldn't start in my environment.** Its nested runc refused a negative OOM score. The local clouds became k3s in Docker with a tiny runc wrapper that zeroes that one setting.
- **Images kept disappearing from the clusters.** The kubelet counted the whole disk, decided it was full, and garbage collected images that can't be pulled again locally. Image GC is off now.
- **The first failover run failed every request in the gap.** Health checks need a few seconds to be sure. Retrying reads on the other cloud closed that gap without making the checks twitchy.
- **A staging rollout stalled on its own quota.** Old and new pods have to fit side by side for a moment, and the first quota didn't leave room. The quota now does.

## Known limitations

- **Data doesn't fail over, traffic does.** Each cloud has its own Postgres and Kafka. During failover, a ledger tenant created in AWS gets a 401 from GCP, and conveyor jobs queued in AWS wait for AWS. A real payments setup needs one writable database that fails over with the traffic (Aurora Global Database, a promoted Cloud SQL replica, or CockroachDB or Spanner across both). [router/README.md](router/README.md) has the details.
- **The cloud Terraform has never been applied.** It is validated, tested with mocked providers and scanned, but a real apply would surface things mocks can't, like quotas and IAM propagation delays.
- **DNS failover is slower than the local router.** Route 53 needs about 30 seconds of failed checks plus resolver TTLs, and it can't do the slow failback.
- **Two cores and 8 GB.** Locally everything shares one small machine, so CPU requests are scaled down and load tests are kept light.

## License

MIT
