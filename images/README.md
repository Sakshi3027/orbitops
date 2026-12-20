# images

the four app images are built here, not in the app repos, so one place
decides what runs where.

```
images/sources.yaml   repo + pinned ref per image
        │  push to main
        ▼
images workflow       buildx (amd64, arm64 where it's cheap), push to
                      ghcr.io/sakshi3027/<image>:sha-<12>, plus the
                      version for vX.Y.Z refs, sbom + provenance
                      attestations, keyless cosign signature
        │
        ▼
staging values        commits the new tags into gitops/values/<app>/staging.yaml,
                      argo rolls staging on gcp
        │  promote workflow (run by hand)
        ▼
prod values           same tags into prod.yaml, argo rolls prod on both clouds
```

a tag that's already in ghcr is skipped, so a run that only touched one ref
only builds that image. `force` on a manual run rebuilds everything.

check a signature:

```
cosign verify ghcr.io/sakshi3027/raft-kv:sha-<12> \
  --certificate-identity-regexp 'https://github.com/Sakshi3027/orbitops/.github/workflows/images.yml@.*' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

locally the clusters can't pull from ghcr, so `scripts/gitops.sh push`
renders what argo is about to run, pulls any image it doesn't have and
loads it into the nodes before pushing git.
