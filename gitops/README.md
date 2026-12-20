# gitops

argo cd runs on every cluster and pulls the apps from this folder. terraform
installs argo and one `root` application per cluster (cluster-baseline
module, `argocd` variable). everything after that comes from git.

```
root (gitops/root)                 one per cluster, made by terraform
└── apps (gitops/apps)             app of apps, rendered for this cloud and its envs
    ├── project prod / staging     an argo project per env, fenced to its namespaces
    ├── data             wave 0    local clusters only, rds / cloud sql in the cloud
    ├── raft-kv          wave 1
    ├── conveyor         wave 2
    └── payments-ledger  wave 2
```

## environments

prod runs on both clouds, because they fail over to each other. staging
runs on gcp only, next to prod, in its own namespaces (`conveyor-staging`,
`ledger-staging`, `raft-kv-staging`) with its own postgres and kafka in
`data-staging`, so test events never reach the prod activity feed. which
envs a cluster runs is set in terraform (`argocd.envs` in envs/local).

| | prod | staging |
|---|---|---|
| conveyor | 2 api, workers 2 to 10 | 1 api, workers 1 to 2, debug logs |
| payments-ledger | 2 to 6 with hpa, pdb | 1 replica, no hpa, smaller heap |
| raft-kv | 3 voters | 3 voters, smaller limits and disks |
| data | postgres + kafka | own postgres + kafka, single partition |
| hosts | `conveyor.orbit.local` | `staging.conveyor.orbit.local` |

staging apps live in the `staging` argo project, which can only deploy to
`-staging` namespaces. a values file copied to the wrong place gets refused
instead of overwriting prod.

## values layers

each app is a chart from `charts/` plus values files, applied in order
(any of them can be missing):

1. `values/<app>/common.yaml` everywhere
2. `values/<app>/<aws|gcp>.yaml` one cloud
3. `values/<app>/<prod|staging>.yaml` one environment
4. `values/<app>/local.yaml` only on the laptop clusters: everything shares
   two cores there, so cpu requests shrink. eks and gke never see it

sync is automated with prune and self heal. a deleted service comes back in
seconds, and a values change rolls out on the cloud it was made for and
nowhere else. deployment replicas are left to the hpa.

## secrets

nothing secret is in git. the charts take `existingSecret`, and the secrets
are made outside argo: `scripts/gitops.sh` locally, and in the cloud the
apps log in with iam (irsa / workload identity) instead of passwords.

## locally

pods in the local clusters can't reach github, so each cluster runs a small
git server (`clusters/gitserver.yaml`) and argo reads from that. to ship a
change: commit, then push it into the clusters.

```
make up platform gitops     # clusters, argo, secrets, first push
git commit -am "..."
./scripts/gitops.sh push    # argo picks it up within a minute
```

`./scripts/gitops-render.sh gcp prod,staging` prints exactly what argo applies
on the local gcp cluster, `LOCAL=0` what a real gke cluster would get. ci runs
both through kubeconform.
