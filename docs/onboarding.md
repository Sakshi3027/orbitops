# onboarding a new app

the platform is only as good as how easy it is to put the next service on
it. one command does the whole thing:

```
./scripts/new-app.sh hello --tag sha-404a6bbf5399 \
  --repo Sakshi3027/orbitops --ref 404a6bbf53993628bf796dd7db13f031358b2602 \
  --dockerfile apps/hello/Dockerfile --context apps/hello
```

and writes one reviewable commit:

| file | what the app gets |
|---|---|
| `terraform/envs/local/apps.yaml` | its namespace, with restricted pod security, a quota, default limits and the default deny network policies |
| `gitops/apps/values.yaml` | an argo application in every cloud, rendered from `charts/service` |
| `gitops/values/hello/` | image, port, health check and host, a `CLOUD` setting per cloud, one replica locally |
| `router/router.yaml` | the global router health checks it in both clouds and fails it over on its own |
| `monitoring/dashboards/hello.json` | a grafana dashboard: requests, 5xx share and p99 latency by cloud |
| `images/sources.yaml` | ci builds it for amd64 and arm64, signs it, and pushes it to ghcr |

`charts/service` is the default shape: a deployment running as non root
with a read only filesystem and no capabilities, a service, an ingress, an
hpa, a pdb, probes, and prometheus scrape annotations. an app that needs
more starts from it and grows its own chart, the way conveyor and the
ledger did.

## what happened with hello

[`apps/hello`](../apps/hello) is the smallest real service: it says which
cloud answered and counts its requests. onboarding it:

1. `new-app.sh` wrote the commit above
2. pushing it ran the images workflow: hello built for both architectures,
   signed, pushed (2m55s)
3. `make platform` created the namespace and its policies, `gitops.sh push`
   handed the app to argo, `make router` picked up the host
4. on aws, kyverno checked the signature before admitting the pod

```
$ curl -H 'Host: hello.orbit.local' localhost:8081/     # aws ingress
{"cloud":"aws","hello":"from orbitops"}
$ curl -H 'Host: hello.orbit.local' localhost:8082/     # gcp ingress
{"cloud":"gcp","hello":"from orbitops"}
$ curl -H 'Host: hello.orbit.local' localhost:8080/     # the router
{"cloud":"aws","hello":"from orbitops"}
```

then hello on aws was scaled to zero: twelve seconds later the router was
sending it to gcp, with no change to anything written for hello. failover,
network policies, pod security, signing, dashboards and the slo rules came
with the platform, not with the app.

## what it doesn't do yet

- **databases.** an app that needs postgres gets a namespace that can't
  reach one: the data ports are opened per app in
  `cluster-baseline`'s `data_ports`. adding `--db` would mean creating the
  database and role, the secret, and the port, the way the ledger's are
- **promotion.** the first tag goes straight into `common.yaml`. after
  that, new builds go through staging and the promote workflow like
  everything else
