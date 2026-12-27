#!/usr/bin/env bash
#
# Storage for the Apple container cluster — called by 00-up-apple.sh and
# 80-kagent-classic.sh (no-op under CLUSTER_PROVIDER=kind, which has its own
# storage story).
#
# Apple container clusters (kindest/node VMs) ship no StorageClass, so the
# kagent chart's bundled postgres PVC would stay Pending forever. Serve it
# with a static hostPath PV on the storage worker:
#   1. label the storage worker (first non-control-plane node)
#   2. pre-create + chown the hostPath dir inside the node VM (postgres runs
#      as uid 999 and cannot initdb in a root-owned dir)
#   3. apply the PV pinned to that node via nodeAffinity — scheduling
#      follows the PV, no workload patch needed
#
# Idempotent — safe to re-run any time.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

is_apple || { ok "CLUSTER_PROVIDER=kind — nothing to do (kind manages its own storage)"; exit 0; }
require kubectl container jq

PV_NAME=${KAGENT_PG_PV:-kagent-postgresql-pv}
PV_SIZE=${KAGENT_PG_SIZE:-500Mi}
PV_PATH=${KAGENT_PG_PATH:-/var/local/kagent-postgresql}

storage_node="$(kctl get nodes -o json | jq -r '
  [.items[] | select((.metadata.labels | has("node-role.kubernetes.io/control-plane")) | not)
   | .metadata.name][0] // empty')"
[[ -n "$storage_node" ]] || die "no worker node found for storage"

say "Preparing storage on worker '${storage_node}' (${PV_PATH})..."
kctl label node "$storage_node" kind-infra.dev/storage=true --overwrite >/dev/null

# The PV's hostPath dir lives in the node VM, not in any container — postgres
# (uid 999) cannot mkdir or chown a root-owned path by itself.
node_exec "$storage_node" mkdir -p "$PV_PATH"
node_exec "$storage_node" chown -R 999:999 "$PV_PATH"

if kctl get pv "$PV_NAME" >/dev/null 2>&1; then
  ok "PV ${PV_NAME} already exists"
else
  say "Creating static hostPath PV ${PV_NAME} (${PV_SIZE}, pinned to ${storage_node})..."
  kctl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolume
metadata:
  name: ${PV_NAME}
spec:
  accessModes: ["ReadWriteOnce"]
  capacity:
    storage: ${PV_SIZE}
  persistentVolumeReclaimPolicy: Retain
  hostPath:
    path: ${PV_PATH}
    type: DirectoryOrCreate
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - key: kubernetes.io/hostname
          operator: In
          values: ["${storage_node}"]
EOF
fi

pvc_state="$(kctl -n "$KAGENT_NS" get pvc kagent-postgresql -o jsonpath='{.status.phase}' 2>/dev/null || true)"
case "$pvc_state" in
  Bound|"") ok "kagent postgres storage ready (PVC: ${pvc_state:-not-created-yet})" ;;
  *) warn "PVC kagent-postgresql is ${pvc_state} — binds once the chart creates it and the PV matches" ;;
esac
