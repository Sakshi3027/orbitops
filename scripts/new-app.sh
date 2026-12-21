#!/usr/bin/env bash
# onboards a stateless http service onto the platform in one go:
#
#   ./scripts/new-app.sh <name> --tag <image tag> [--port 8080] [--health /health]
#                        [--repo Sakshi3027/<repo> --ref <commit> --dockerfile <path> --context <dir>]
#
# what it writes, all of it reviewable in one commit:
#   terraform/envs/local/apps.yaml   namespace with pod security, quota, default deny policies
#   gitops/apps/values.yaml          an argo application per cloud, from charts/service
#   gitops/values/<name>/            image, port, health check, host, per cloud and local settings
#   router/router.yaml               the global router health checks it in both clouds
#   monitoring/dashboards/<name>.json  requests, errors, latency, by cloud
#   images/sources.yaml              (with --repo) ci builds, signs and pushes the image
#
# then: make platform, ./scripts/gitops.sh push, make router
set -euo pipefail
cd "$(dirname "$0")/.."
YQ=$(command -v ~/go/bin/yq || command -v yq)

name=${1:?usage: new-app.sh <name> --tag <tag> [options]}; shift
port=8080 health=/health tag="" repo="" ref="" dockerfile=Dockerfile context=.
while [ $# -gt 0 ]; do
  case $1 in
    --tag) tag=$2 ;; --port) port=$2 ;; --health) health=$2 ;;
    --repo) repo=$2 ;; --ref) ref=$2 ;; --dockerfile) dockerfile=$2 ;; --context) context=$2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift 2
done
[[ $name =~ ^[a-z][a-z0-9-]{1,30}$ ]] || { echo "name: lowercase letters, digits and dashes" >&2; exit 2; }
[ -n "$tag" ] || { echo "--tag is required (sha-<12> from the images workflow)" >&2; exit 2; }
"$YQ" -e ".apps.\"$name\"" gitops/apps/values.yaml >/dev/null 2>&1 && { echo "$name is already onboarded" >&2; exit 1; }
host=$name.orbit.local

echo "namespace and quota"
"$YQ" -i ".apps.\"$name\" = {\"cpu\": \"500m\", \"memory\": \"512Mi\", \"pods\": 10}" terraform/envs/local/apps.yaml

echo "argo application"
"$YQ" -i ".apps.\"$name\" = {\"path\": \"charts/service\", \"namespace\": \"$name\", \"release\": \"$name\", \"wave\": 2}" gitops/apps/values.yaml

echo "values"
mkdir -p "gitops/values/$name"
cat > "gitops/values/$name/common.yaml" <<YAML
# onboarded with scripts/new-app.sh
image:
  repository: ghcr.io/sakshi3027/$name
  tag: $tag
port: $port
health: $health
ingress:
  host: $host
YAML
for cloud in aws gcp; do
  printf 'env:\n  CLOUD: %s\n' "$cloud" > "gitops/values/$name/$cloud.yaml"
done
# staging shares the ingress with prod on gcp, so it needs its own host
printf 'ingress:\n  host: staging.%s\n' "$host" > "gitops/values/$name/staging.yaml"
cat > "gitops/values/$name/local.yaml" <<YAML
# laptop sized clusters: one copy is enough
autoscaling:
  minReplicas: 1
podDisruptionBudget:
  minAvailable: 0
resources:
  requests: { cpu: 10m }
YAML

echo "router"
"$YQ" -i ".hosts.\"$host\" = \"$health\"" router/router.yaml

echo "dashboard"
python3 - "$name" "$host" > "monitoring/dashboards/$name.json" <<'PY'
import json, sys
name, host = sys.argv[1], sys.argv[2]
ds = {"type": "prometheus", "uid": "central"}
sel = f'host="{host}"'
def ts(i, title, expr, legend, unit, x):
    return {"type": "timeseries", "title": title, "id": i, "datasource": ds,
            "gridPos": {"h": 8, "w": 8, "x": x, "y": 0},
            "fieldConfig": {"defaults": {"unit": unit, "custom": {"lineWidth": 2, "fillOpacity": 10}}, "overrides": []},
            "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi"}},
            "targets": [{"datasource": ds, "refId": "A", "expr": expr, "legendFormat": legend}]}
print(json.dumps({
  "title": name, "uid": f"app-{name}", "tags": ["orbitops", "app"], "schemaVersion": 39,
  "refresh": "30s", "time": {"from": "now-1h", "to": "now"},
  "panels": [
    ts(1, "requests / s", f'sum by (cloud) (rate(nginx_ingress_controller_requests{{{sel}}}[2m]))', "{{cloud}}", "reqps", 0),
    ts(2, "5xx share", f'sum by (cloud) (rate(nginx_ingress_controller_requests{{{sel},status=~"5.."}}[5m])) / sum by (cloud) (rate(nginx_ingress_controller_requests{{{sel}}}[5m]))', "{{cloud}}", "percentunit", 8),
    ts(3, "p99 latency", f'histogram_quantile(0.99, sum by (cloud, le) (rate(nginx_ingress_controller_request_duration_seconds_bucket{{{sel}}}[5m])))', "{{cloud}}", "s", 16),
  ]}, indent=2))
PY

if [ -n "$repo" ]; then
  echo "image build"
  "$YQ" -i ".\"$name\" = {\"repo\": \"$repo\", \"ref\": \"$ref\", \"dockerfile\": \"$dockerfile\", \"context\": \"$context\", \"platforms\": \"linux/amd64,linux/arm64\", \"app\": \"$name\", \"values\": \".image.tag\"}" images/sources.yaml
fi

echo
echo "$name onboarded. next: make platform && ./scripts/gitops.sh push && make router"
echo "then: curl -H 'Host: $host' localhost:8080/"
