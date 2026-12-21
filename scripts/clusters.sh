#!/usr/bin/env bash
# two local "clouds", each a single node k3s cluster running in docker.
# kubeconfig contexts: orbit-aws and orbit-gcp (merged into ./kubeconfig).
#
#   ./scripts/clusters.sh up | down | status | load <image>...
set -euo pipefail
cd "$(dirname "$0")/.."

K3S_IMAGE=${K3S_IMAGE:-rancher/k3s:v1.31.2-k3s1}
export KUBECONFIG=$PWD/kubeconfig

clouds() { grep -v '^#' clusters/clouds.conf | awk 'NF'; }

load() {
  # load: <cluster> <image>...  copy images from the host into a node
  local cluster=$1; shift
  # after a restart the api can answer before containerd inside the node does
  for _ in $(seq 60); do
    docker exec "orbit-$cluster" ctr version >/dev/null 2>&1 && break
    sleep 1
  done
  for img in "$@"; do
    docker image inspect "$img" >/dev/null 2>&1 || docker pull -q "$img" >/dev/null
    # --platform: multi arch images otherwise export an index whose other
    # platforms were never pulled, and the import fails on the missing layers
    # where the nodes can pull for themselves (ci), a failed copy is only a
    # missed shortcut, so carry on
    if ! docker save --platform linux/amd64 "$img" 2>/dev/null | docker exec -i "orbit-$cluster" ctr -n k8s.io images import - >/dev/null 2>&1 &&
       ! docker save "$img" | docker exec -i "orbit-$cluster" ctr -n k8s.io images import - >/dev/null 2>&1; then
      echo "couldn't copy $img into orbit-$cluster, the node will have to pull it" >&2
    fi
  done
}

up() {
  # the real runc lives in the k3s image; pull it out once so the shim can call it
  if [ ! -f .cache/runc ]; then
    mkdir -p .cache
    id=$(docker create "$K3S_IMAGE")
    docker cp "$id:/bin/runc" .cache/runc
    docker rm "$id" >/dev/null
  fi
  rm -f "$KUBECONFIG"
  while read -r name api http region _; do
    # restarting docker stops the nodes; bring an existing one back instead of recreating it
    if docker inspect "orbit-$name" >/dev/null 2>&1; then
      docker start "orbit-$name" >/dev/null
    else
      docker run -d --name "orbit-$name" --hostname "orbit-$name" --privileged \
        -p "$api:6443" -p "$http:80" \
        -v "$PWD/clusters/runc-shim.sh:/bin/runc:ro" -v "$PWD/.cache/runc:/bin/runc.real:ro" \
        "$K3S_IMAGE" server \
          --disable traefik --disable metrics-server \
          --tls-san 127.0.0.1 \
          '--kubelet-arg=eviction-hard=nodefs.available<3%,imagefs.available<3%' \
          `# no image gc: nothing can be pulled again, so a collected image is gone` \
          --kubelet-arg=image-gc-high-threshold=100 --kubelet-arg=image-gc-low-threshold=99 \
          --node-label "orbitops/cloud=$name" \
          --node-label "topology.kubernetes.io/region=$region" >/dev/null
    fi
    # wait for the api, then seed the images k3s needs to start its own pods
    until docker exec "orbit-$name" kubectl get --raw /readyz >/dev/null 2>&1; do sleep 2; done
    load "$name" $(grep -v '^#' clusters/system-images.txt | awk 'NF')
    docker exec "orbit-$name" cat /etc/rancher/k3s/k3s.yaml \
      | sed -e "s#127.0.0.1:6443#127.0.0.1:$api#" -e "s#: default\$#: orbit-$name#" \
      > ".cache/kubeconfig-$name"
  done < <(clouds)
  KUBECONFIG=$(ls .cache/kubeconfig-* | paste -sd:) kubectl config view --flatten > "$KUBECONFIG"
  chmod 600 "$KUBECONFIG"
  kubectl config use-context orbit-aws >/dev/null
  echo "export KUBECONFIG=$KUBECONFIG"
  status
}

images() {
  # everything the platform layer runs, loaded into both clouds
  local list
  list=$(grep -v '^#' clusters/platform-images.txt | awk 'NF')
  while read -r name _; do
    echo "loading platform images into orbit-$name"
    load "$name" $list
  done < <(clouds)
}

down() {
  while read -r name _; do docker rm -f "orbit-$name" >/dev/null 2>&1 || true; done < <(clouds)
  rm -f "$KUBECONFIG" .cache/kubeconfig-*
}

status() {
  while read -r name _ http region what; do
    printf '%-10s %-12s %-4s ' "orbit-$name" "$region" "$what"
    kubectl --context "orbit-$name" get nodes --no-headers 2>/dev/null | awk '{print $2, $5}' || echo down
  done < <(clouds)
}

cmd=${1:-status}; shift || true
"$cmd" "$@"
