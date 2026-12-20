#!/usr/bin/env bash
# renders what argo would apply on each cloud: the app of apps, then every
# chart with its gitops values on top. ci pipes this into kubeconform, so a
# bad values file fails on the pull request instead of in argo
#   ./scripts/gitops-render.sh aws | kubeconform -strict -ignore-missing-schemas
set -euo pipefail
cd "$(dirname "$0")/.."
cloud=${1:?usage: gitops-render.sh aws|gcp}

helm template root gitops/root --set cloud="$cloud"
helm template apps gitops/apps --set cloud="$cloud"

# app name, chart, namespace, release, straight from gitops/apps/values.yaml
helm template apps gitops/apps --set cloud="$cloud" --show-only templates/apps.yaml \
  | awk '/^  name:/{n=$2} /^      path:/{p=$2} /releaseName:/{r=$2} /^    namespace:/{print n, p, $2, r}' \
  | while read -r name path ns release; do
      args=()
      for f in common "$cloud"; do
        [ -f "gitops/values/$name/$f.yaml" ] && args+=(-f "gitops/values/$name/$f.yaml")
      done
      echo "---"
      helm template "$release" "$path" -n "$ns" "${args[@]}"
    done
