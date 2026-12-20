# gitops

argo cd runs on every cluster and pulls the apps from this folder. terraform
installs argo and one `root` application per cluster (cluster-baseline
module, `argocd` variable). everything after that comes from git.

```
root (gitops/root)                 one per cluster, made by terraform
└── apps (gitops/apps)             app of apps, rendered for this cloud
    ├── data             wave 0    local clusters only, rds / cloud sql in the cloud
    ├── raft-kv          wave 1
    ├── conveyor         wave 2
    └── payments-ledger  wave 2
```

each app is a chart from `charts/` plus two values files, layered:

- `values/<app>/common.yaml` for every cloud
- `values/<app>/<aws|gcp>.yaml` for one cloud (missing is fine)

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

`./scripts/gitops-render.sh aws` prints exactly what argo applies on aws. ci
runs it for both clouds through kubeconform.
