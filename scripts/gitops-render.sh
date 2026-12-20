#!/usr/bin/env bash
# renders what argo would apply on a cluster: the app of apps, then every
# chart with its gitops values layered on top (common, cloud, env, local). ci pipes
# this into kubeconform, so a bad values file fails on the pull request
# instead of in argo
#   ./scripts/gitops-render.sh gcp prod,staging | kubeconform -strict -ignore-missing-schemas
set -euo pipefail
cd "$(dirname "$0")/.."
cloud=${1:?usage: gitops-render.sh aws|gcp [env,env]}
envs=${2:-prod}

# LOCAL=0 renders what a real eks / gke cluster gets
local=$([ "${LOCAL:-1}" = 1 ] && echo true || echo false)
set_args=(--set cloud="$cloud" --set "envs={$envs}" --set local="$local")
helm template root gitops/root "${set_args[@]}"
helm template apps gitops/apps "${set_args[@]}"

# one line per application: name, env, chart, namespace, release
helm template apps gitops/apps "${set_args[@]}" --show-only templates/apps.yaml \
  | awk '/^  name:/{n=$2} /orbitops\/env:/{e=$2} /^      path:/{p=$2} /releaseName:/{r=$2}
         /^    namespace:/{print n, e, p, $2, r}' \
  | while read -r name env path ns release; do
      app=${name%-"$env"}
      args=()
      layers=(common "$cloud" "$env"); [ "$local" = true ] && layers+=(local)
      for f in "${layers[@]}"; do
        [ -f "gitops/values/$app/$f.yaml" ] && args+=(-f "gitops/values/$app/$f.yaml")
      done
      echo "---"
      helm template "$release" "$path" -n "$ns" "${args[@]}"
    done
