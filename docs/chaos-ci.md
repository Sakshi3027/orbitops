# Chaos in CI

Every night at 07:23 UTC, and on demand, `.github/workflows/chaos.yml` builds the whole platform on a fresh GitHub runner and breaks it. Nothing is cached between runs: two k3s clusters, Terraform, Argo CD syncing every app from git, the router, then the failover tests.

The build fails if any of these slip:

| Check | Bar |
|---|---|
| Whole of AWS down | no failed reads, traffic moved within 10s |
| Only the ledger down in AWS | no failed reads, the job queue stays on AWS |
| Ledger money test | no money lost, either direction |

## First green run

[Run 50772989820](https://github.com/Sakshi3027/orbitops/actions/runs/50772989820), about 18 minutes from an empty runner to all checks passed.

| Ledger money test on the runner | Result |
|---|---|
| Router moved the ledger to GCP | 5.7s |
| Customer reads their balance from GCP | 5.7s |
| Primary back on AWS | 26.9s |
| Money lost | none |

The runner has more room than my laptop, so the times are better than the ones in [ledger-replication.md](ledger-replication.md).

## What it caught before it went green

Each of these passed on my machine and failed on a clean one.

- **The money test waited forever.** The whole-cloud-down test before it legitimately promoted GCP's database, and the money test expected AWS to be primary. It now brings the ledger home first, and every wait has a deadline so nothing can hang silently.
- **A volume nobody had used yet.** The backups volume binds when the first nightly job mounts it. Argo read that Pending state as "still coming up" and held the data app forever. Locally a backup had already run. Argo now treats an unbound volume as healthy and a lost one as degraded.
- **Onboarded apps had no staging namespace.** Staging is off on my laptop, so `hello-staging` never had to land anywhere. Terraform now gives onboarded apps a staging namespace like the core apps.
- **Staging and prod asked for the same host.** Both copies of `hello` claimed `hello.orbit.local` on GCP and the ingress refused whichever came second. New apps get `staging.<host>`.
- **Self heal fought the rebuild.** Rebuilding a database scales it to zero; Argo put it straight back to one, which kept the old volume open. Argo now leaves StatefulSet replicas to `ledger-db.sh`.
