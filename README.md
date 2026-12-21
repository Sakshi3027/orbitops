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
| The money has to come along | The ledger's Postgres streams to a standby in the other cloud, promoted only when the old primary's database is really gone |
| A bad release reaching everyone | Canaries through Argo Rollouts: 20% of traffic, Prometheus judges the error rate, automatic rollback |
| Something that isn't ours running in prod | Kyverno admits only images from our registry, signed by our CI, checked against the transparency log |
| Knowing whether users are actually fine | SLOs measured at the router, with multiwindow burn rate alerts |
| Adding the next service | One command gives a new app its namespace, policies, Argo app, router entry, dashboard and image build |
| Losing data anyway | Nightly dumps of every database, and a test that restores one and checks the books still balance |
| Knowing what it would cost | Infracost on every pull request that touches Terraform, plus a hand count |
| Proving it still works next week | The whole platform comes up on a GitHub runner nightly and the failover tests have to pass |

## Results

**Failover** (measured with `scripts/failover-test.sh` under steady traffic, full write-up in [docs/failover-results.md](docs/failover-results.md))

| Scenario | Traffic moved | Failed requests | Back on AWS |
|---|---|---|---|
| Whole AWS cluster frozen | 5.5s | 0 of 14 reads | 32.4s |
| Only the ledger down in AWS | 8.4s, conveyor stayed on AWS | 0 of 21 reads | 52.5s |
| AWS flapping, five outages in 100s | moved twice, out and back once | writes in the first 5s | 31.9s |
| An app down in both clouds | fast 503s after 5.7s, no hanging | every request, nothing to fail to | 9.5s |

The first run lost every request in the seconds before the router noticed. Retrying failed reads on the other cloud took that to zero. Writes are not retried, on purpose.

**The ledger's money** ([docs/ledger-replication.md](docs/ledger-replication.md))

| With all of AWS frozen | Result |
|---|---|
| Same customer reads their balance on GCP | after 7.0s |
| First transfer accepted on GCP | after 38.7s, once AWS's database had been unreachable for 20s |
| Primary moved back to AWS, deliberately | 108.5s, writes paused only for the switchover |
| Money lost, either direction | none |

**Releases** ([docs/canary-results.md](docs/canary-results.md))

| Release | Outcome | Requests that failed for users |
|---|---|---|
| Fails half its requests | rolled back by itself at 20% after 73s | 4.9% |
| Healthy | promoted to 100% | 0 |
| Fails half, with a canary that couldn't see (first attempt) | promoted | 38.8% |

**Everything else**

| Check | Result |
|---|---|
| Image from Docker Hub, unsigned image, CI-signed image ([docs/security.md](docs/security.md)) | refused, refused, admitted |
| SLO burn alert with conveyor down in both clouds ([docs/slos.md](docs/slos.md)) | 34x burn, page fired, ledger untouched |
| Ledger backup restored into a fresh Postgres ([docs/backups.md](docs/backups.md)) | identical books: counts, zero sum, every balance, entry fingerprint |
| New app onboarded with one command ([docs/onboarding.md](docs/onboarding.md)) | built, signed, deployed to both clouds, failed over on its own |
| Two prod clouds as written ([docs/costs.md](docs/costs.md)) | about $1,740 a month before storage and traffic |
| Nightly chaos run on a fresh GitHub runner ([docs/chaos-ci.md](docs/chaos-ci.md)) | whole platform up and every failover check passing in about 18 minutes |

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
- **Promote only when the database is really gone.** The router says when the ledger stops answering. A separate check asks the old primary's database directly and waits 20 seconds before promoting the standby. The first version trusted the router alone and split the ledger in two during an ordinary release.
- **Who is primary is runtime state, not config.** It lives in the database and a configmap the failover script owns. Git only says what an empty volume starts as.
- **"No data" is not "no errors".** The canary analysis treats no traffic as "can't judge yet", never as a pass.
- **One place to look.** Every cluster ships its metrics to a central Prometheus with a `cloud` label, so Grafana has one datasource and alerts like "no metrics from GCP for five minutes" are possible at all.

## Tech stack

Terraform, AWS (VPC, EKS, RDS, KMS, IAM, Route 53), GCP (VPC, GKE, Cloud SQL, Cloud KMS), Kubernetes, k3s, Helm, Argo CD, Argo Rollouts, Kyverno, Prometheus, Grafana, ingress-nginx, PostgreSQL streaming replication, Go, Docker Buildx, cosign, Sigstore, GitHub Actions, GHCR, Infracost, checkov, tflint, kubeconform, gitleaks, Playwright. The apps themselves are Rust, Java (Spring Boot, Kafka) and Go.

## Repository map

| Folder | Contents |
|---|---|
| `terraform/modules/` | aws-network, aws-eks (with IRSA), aws-postgres, gcp-network, gcp-gke (with Workload Identity), gcp-postgres, cluster-baseline, global-dns, each with mock-provider tests |
| `terraform/envs/` | aws-prod, gcp-prod and global (written and validated, not applied), local (what runs on the two local clusters) |
| `terraform/bootstrap/` | State buckets and the lock table for both clouds |
| `charts/` | Helm charts for conveyor, payments-ledger, raft-kv, data (local Postgres, Kafka, the ledger's replicated database, backups), and `service`, the default for new apps |
| `apps/` | `hello`, the smallest real service, onboarded with `new-app.sh` |
| `policies/` | Kyverno admission policies: our registry only, signed by CI |
| `gitops/` | Root app, app of apps, Argo projects and the values layers ([gitops/README.md](gitops/README.md)) |
| `images/` | Which commit of each app gets built ([images/README.md](images/README.md)) |
| `monitoring/` | Alert rules and the Grafana dashboard ([monitoring/README.md](monitoring/README.md)) |
| `router/` | The global router and the failover test ([router/README.md](router/README.md)) |
| `clusters/` | The local clouds: k3s in Docker, image lists, the in-cluster git server |
| `scripts/` | Cluster lifecycle, GitOps hand-off, ledger database operations, onboarding, and every test |
| `docs/` | Results for failover, ledger replication, canaries, SLOs, backups, costs, security and onboarding |

## Run it locally

Requires Docker, kubectl, Helm, Terraform 1.9+ and Go 1.24+, 40 GB of disk and no cloud account. With 16 GB of RAM everything runs. On 8 GB, set `TF_VAR_staging=false` to leave out the staging copies.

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
./scripts/ledger-failover-test.sh     # freeze aws, move the money, bring it home
./scripts/canary-test.sh 0.5          # ship a release that fails half its requests
./scripts/backup-restore-test.sh aws  # back up, restore into a fresh postgres, compare
```

The same failover tests run nightly on a GitHub runner (`.github/workflows/chaos.yml`), and the build fails if a read fails during failover, traffic takes over 10 seconds to move, or any money goes missing.

## Notes from building it

- **kind wouldn't start in my environment.** Its nested runc refused a negative OOM score. The local clouds became k3s in Docker with a tiny runc wrapper that zeroes that one setting.
- **Images kept disappearing from the clusters.** The kubelet counted the whole disk, decided it was full, and garbage collected images that can't be pulled again locally. Image GC is off now.
- **The first failover run failed every request in the gap.** Health checks need a few seconds to be sure. Retrying reads on the other cloud closed that gap without making the checks twitchy.
- **The failover hook promoted on a false alarm.** A routine release left the ledger unready for a few seconds under load, the router called it down, and the standby was promoted. Two primaries, nothing actually broken. Promotion now waits for the database itself to be unreachable.
- **The first canary was blind.** Its query looked for the wrong label, got nothing back, and read nothing as zero errors. A release failing half its requests went to 100%.
- **A clean machine finds what a warm one hides.** The first nightly runs failed five different ways that never showed up locally, from a volume no job had used yet to staging and prod claiming the same host. [docs/chaos-ci.md](docs/chaos-ci.md) has all five.
- **Everything at once didn't fit.** Adding Kyverno to both clusters next to everything else ran the 8 GB machine out of memory and one k3s node crashed. Locally Kyverno runs on AWS only, and anything that can run as one copy does.
- **A staging rollout stalled on its own quota.** Old and new pods have to fit side by side for a moment, and the first quota didn't leave room. The quota now does.

## Known limitations

- **Replication is asynchronous, and only the ledger's database moves.** The ledger's Postgres streams to GCP and is promoted on failover, so balances survive (measured: nothing lost). A crash under heavy load could still lose the last fraction of a second of commits, and conveyor's jobs and the activity feed stay per cloud. [docs/ledger-replication.md](docs/ledger-replication.md) has the details.
- **The cloud Terraform has never been applied.** It is validated, tested with mocked providers and scanned, but a real apply would surface things mocks can't, like quotas and IAM propagation delays.
- **DNS failover is slower than the local router.** Route 53 needs about 30 seconds of failed checks plus resolver TTLs, and it can't do the slow failback.
- **Two cores and 8 GB.** Locally everything shares one small machine: CPU requests are scaled down, staging is optional, Kyverno runs on AWS only and load tests are kept light. The nightly CI run has the room to run all of it.

## License

MIT
