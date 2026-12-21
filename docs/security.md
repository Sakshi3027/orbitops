# security

three layers: what a pod may run as, who a pod may talk to, and where the
secrets come from. each one is enforced by the cluster or by ci, not by
convention.

## pod security

every namespace carries a pod security admission level, set by terraform
(`cluster-baseline`):

| namespaces | level | why |
|---|---|---|
| conveyor, ledger, raft-kv (and their `-staging` copies) | restricted | the apps need nothing: non root, no privilege escalation, all capabilities dropped, read only root filesystem, seccomp on |
| data, data-staging, argocd | baseline | postgres and kafka images want their own uids and writable paths |
| ingress-nginx, monitoring | privileged | host ports for the local ingress, node metrics |

the charts already run as uid 10001 with every capability dropped, so the
restricted level costs them nothing. the api server turns away anything
that doesn't:

```
$ kubectl -n ledger run pss-root --image busybox -- sleep 1
Error from server (Forbidden): pods "pss-root" is forbidden: violates PodSecurity
"restricted:latest": allowPrivilegeEscalation != false ...

$ kubectl -n data run pss-priv --image busybox --overrides '{... "privileged": true ...}'
Error from server (Forbidden): pods "pss-priv" is forbidden: violates PodSecurity
"baseline:latest": privileged (container "x" must not set securityContext.privileged=true)
```

## network policies

app and data namespaces start from deny all, in and out
(`terraform/modules/cluster-baseline/network.tf`), then get exactly what
they use:

```
ingress-nginx ─┐
prometheus ────┼──► app pods ──► dns
               │       │
               │       └──► postgres / kafka, own env only, only the ports
               │            the app uses (raft-kv gets none)
               └──► data pods ──► dns, each other
raft-kv pod ◄──► raft-kv pod      peer and client ports, from the raft-kv chart
```

every namespace is labelled with its environment, and the data policies
match on it, so staging apps can't reach prod's postgres even though they
share a cluster. the one policy that's about an app's insides (raft peers)
ships in the raft-kv chart so argo owns it.

`scripts/netpol-test.sh` checks it from inside the cluster with throwaway
pods. results on the gcp cluster, which runs both envs:

| from | to | expect | got |
|---|---|---|---|
| conveyor | postgres.data:5432 | open | open |
| ledger | kafka.data:9092 | open | open |
| conveyor | raft-kv:8000 | blocked | blocked |
| conveyor | ledger:80 | blocked | blocked |
| raft-kv | postgres.data:5432 | blocked | blocked |
| conveyor | kubernetes api | blocked | blocked |
| conveyor | 1.1.1.1:443 | blocked | blocked |
| data | ledger:80 | blocked | blocked |
| conveyor-staging | postgres.data-staging:5432 | open | open |
| conveyor-staging | postgres.data:5432 | blocked | blocked |
| conveyor | postgres.data-staging:5432 | blocked | blocked |

before the policies every "blocked" row was open. with them in place the
apps, metrics and the router still work: argo shows every app healthy,
every scrape target is up in both clouds, a ledger transfer still reaches
the activity service through kafka, raft-kv still replicates, and the
`aws-down` failover scenario gave the same result as before (traffic moved
in 5.8s, 0 of 14 reads failed).

platform namespaces (ingress, monitoring, argo) are left open on purpose:
they exist to talk to everything. the next thing to lock down there is
argo's egress (git only) and prometheus's (scrape ports only).

## secrets

nothing secret is in this repo, and ci checks: `secrets.yml` runs gitleaks
over the full history on every push and weekly.

| where | database credentials | other secrets |
|---|---|---|
| local clusters | `scripts/local-secrets.sh` generates random passwords once into `.cache/` (gitignored), `scripts/gitops.sh` turns them into kubernetes secrets; charts only ever reference `existingSecret` | ledger admin token, same way |
| eks | rds with iam auth and a master password rds manages in secrets manager (`manage_master_user_password`); the apps' service accounts assume iam roles through irsa, scoped to one service account each | external-secrets operator syncing from secrets manager |
| gke | cloud sql iam database users, no passwords at all; workload identity binds each kubernetes service account to one google service account | external-secrets from secret manager |
| ci | nothing long lived: images are pushed and signed with the workflow's own short lived token and oidc identity | |

argo never sees a password: the values in git name a secret, the secret is
made outside git. kubernetes secrets on eks are encrypted at rest with a
kms key, on gke with a cloud kms key (both in the terraform).

## images

images are built in ci from pinned commits, carry an sbom and build
provenance, and are signed keylessly with cosign (`images/README.md` has
the verify command). the cluster checks that on the way in: kyverno's
admission controller runs two policies on every pod in an app namespace
(`policies/`):

- **images only from `ghcr.io/sakshi3027`**. anything else is refused
  before it's scheduled
- **signed by this repo's images workflow**, verified against the sigstore
  transparency log. kyverno fetches the signature from ghcr when the pod is
  created

what that looks like (server side dry runs in `raft-kv` on the aws cluster):

| image | result |
|---|---|
| `docker.io/library/busybox:1.36` | refused: app namespaces only run images from ghcr.io/sakshi3027/* |
| `ghcr.io/sakshi3027/raft-kv:0.1.0` (built on a laptop, never signed) | refused: no signature to verify, the tag was never pushed |
| `ghcr.io/sakshi3027/raft-kv:sha-77691ca27ef5` (built and signed by ci) | admitted (150ms, kyverno caches a verified signature) |

two local compromises, both written into the terraform:

- **aws only.** kyverno on both clusters, next to everything else, pushed
  both k3s nodes out of memory and one of them crashed. in the cloud every
  cluster runs it
- **no digest pinning locally.** in the cloud kyverno rewrites each image to
  the digest it verified, so a tag moved later can't change what runs.
  locally the nodes can't pull, images are loaded by tag, and a digest
  reference sends kubelet to a registry it can't reach. that broke the first
  test pods, so `pin_digest` is off for the local clusters only

kyverno runs with failure policy ignore: if it's down, pods are admitted.
a policy engine that can stop a cluster from recovering is a bigger risk
than one that's briefly not enforcing.

this only works because prod runs what ci built: the first local builds
are gone, and every app in every env now runs a signed image promoted from
staging with the promote workflow.
