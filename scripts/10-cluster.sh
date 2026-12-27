#!/usr/bin/env bash
#
# Kubernetes cluster via Apple container — `make create` (step 1).
#
# Creates (if missing) a VM-per-node cluster with `container cluster create`:
#   - control-plane + 2 workers on kindest/node:v${K8S_VERSION}
#   - --shared-image-store: nodes see the Mac's image store, so `container
#     build` output runs in pods directly — no registry VM needed
# Then labels the first worker ingress-ready (the gateway proxy pins itself
# there and serves hostPorts 80/443 on the VM).
#
# Idempotent — re-run to converge.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require container kubectl jq

if cluster_exists; then
  ok "Cluster '${CLUSTER_NAME}' already exists; skipping create"
else
  say "Creating Apple container cluster '${CLUSTER_NAME}' (kubernetes v${K8S_VERSION}, ${CLUSTER_WORKERS} workers)..."
  # ~1GB node-image pull on first create; later creates are VM boots only.
  # The context written to ~/.kube/config is named after the cluster.
  container cluster create \
    --name "$CLUSTER_NAME" \
    --node-image "kindest/node:v${K8S_VERSION}" \
    --workers "$CLUSTER_WORKERS" \
    --shared-image-store
fi

say "Waiting for all nodes to be Ready..."
kctl wait --for=condition=Ready node --all --timeout=600s >/dev/null

ingress_node="$(kctl get nodes -o json | jq -r '
  [.items[] | select((.metadata.labels | has("node-role.kubernetes.io/control-plane")) | not)
   | .metadata.name][0] // empty')"
[[ -n "$ingress_node" ]] || die "no worker node found to host the gateway"
kctl label node "$ingress_node" ingress-ready=true --overwrite >/dev/null
ok "Ingress node: ${ingress_node} ($(ingress_node_ip))"
