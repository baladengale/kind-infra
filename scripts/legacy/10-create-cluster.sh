#!/usr/bin/env bash
#
# Create the cluster (with a 80/443 ingress entry point) and a local container
# registry wired into every node's containerd.
#
#   CLUSTER_PROVIDER=kind   kind cluster; the config's extraPortMappings put
#                           the gateway on host 80/443. Adapted from the kind
#                           "local registry" guide and the kagent repo
#                           (scripts/kind/setup-kind.sh, Apache-2.0).
#   CLUSTER_PROVIDER=apple  Apple container cluster (VM per node, no port
#                           publishing): the gateway exposes hostPorts on the
#                           ingress worker VM and *.internal DNS points there.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

if is_apple; then
  require container kubectl jq
else
  require kind kubectl "$CONTAINER_RUNTIME"
fi

# ---------------------------------------------------------------------------
# 1. Registry container (localhost:${REG_PORT} on the host).
# ---------------------------------------------------------------------------
if is_apple; then
  reg_state="$(container inspect "$REG_NAME" 2>/dev/null | jq -r '.[0].status.state // empty' || true)"
  case "$reg_state" in
    running) ok "Registry ${REG_NAME} already running" ;;
    stopped|exited)
      say "Starting stopped registry ${REG_NAME}..."
      container start "$REG_NAME" >/dev/null
      ;;
    "")
      say "Starting local registry ${REG_NAME} on 127.0.0.1:${REG_PORT}..."
      # No restart policies on `container run` (1.8.0) — 05-recover-apple.sh
      # revives it after a host/container-service restart.
      container run -d \
        -p "127.0.0.1:${REG_PORT}:${REG_INTERNAL_PORT}" --name "$REG_NAME" \
        registry:2 >/dev/null
      ;;
    *) die "Registry ${REG_NAME} in unexpected state '$reg_state'" ;;
  esac
else
  if [ "$("$CONTAINER_RUNTIME" inspect -f '{{.State.Running}}' "$REG_NAME" 2>/dev/null || true)" != 'true' ]; then
    say "Starting local registry ${REG_NAME} on 127.0.0.1:${REG_PORT}..."
    "$CONTAINER_RUNTIME" run -d --restart=always \
      -p "127.0.0.1:${REG_PORT}:${REG_INTERNAL_PORT}" --network bridge --name "$REG_NAME" \
      registry:2
  else
    ok "Registry ${REG_NAME} already running"
  fi
fi

# ---------------------------------------------------------------------------
# 2. Cluster (skipped if it exists — delete + re-run to recreate).
# ---------------------------------------------------------------------------
if cluster_exists; then
  ok "Cluster '${KIND_CLUSTER_NAME}' already exists; skipping create"
else
  if is_apple; then
    say "Creating Apple container cluster '${KIND_CLUSTER_NAME}' (control-plane + ${APPLE_WORKERS:-count=2} workers)..."
    # ~1GB node-image pull on first create; later creates are VM boots only.
    container cluster create --name "$KIND_CLUSTER_NAME" --workers "${APPLE_WORKERS:-count=2}"
  else
    say "Creating kind cluster '${KIND_CLUSTER_NAME}' (Kubernetes v${KIND_IMAGE_VERSION})..."
    # When using podman, kind needs the experimental provider flag.
    export KIND_EXPERIMENTAL_PROVIDER="$CONTAINER_RUNTIME"
    kind create cluster \
      --name "$KIND_CLUSTER_NAME" \
      --config "$ROOT_DIR/$KIND_CONFIG" \
      --image "kindest/node:v${KIND_IMAGE_VERSION}"
  fi
fi

if is_apple; then
  say "Waiting for all nodes to be Ready..."
  kctl wait --for=condition=Ready node --all --timeout=600s >/dev/null

  # 3. The node VMs ship a resolver pointing at the Mac's closed port 53;
  #    fix before anything pulls an image (idempotent, bounces CoreDNS).
  apple_fix_node_dns

  # 4. Ingress node: the gateway proxy pins itself here and opens hostPorts
  #    80->8080 / 443->8443 on the VM (kind gets this via the cluster config).
  ingress_node="$(kctl get nodes -o json | jq -r '
    [.items[] | select((.metadata.labels | has("node-role.kubernetes.io/control-plane")) | not)
     | .metadata.name][0] // empty')"
  [[ -n "$ingress_node" ]] || die "no worker node found to host the gateway"
  kctl label node "$ingress_node" ingress-ready=true --overwrite >/dev/null
  ok "Ingress node: ${ingress_node} ($(gateway_node_ip))"

  # 5. Alias localhost:${REG_PORT} to the registry VM inside each node's
  #    containerd. Under apple there is no shared docker network/DNS, so the
  #    hosts entry points at the registry VM's own bridge IP.
  reg_ip="$(registry_ip)"
  [[ -n "$reg_ip" ]] || die "registry VM has no IP — is ${REG_NAME} running?"
  say "Wiring registry (${reg_ip}) into containerd on every node..."
  REGISTRY_DIR="/etc/containerd/certs.d/localhost:${REG_PORT}"
  for node in $(kctl get nodes -o jsonpath='{.items[*].metadata.name}'); do
    node_exec "$node" mkdir -p "$REGISTRY_DIR"
    printf '[host."%s://%s:%s"]\n  skip_verify = true\n' \
      "$REG_SCHEME" "$reg_ip" "$REG_INTERNAL_PORT" \
      | node_exec_i "$node" cp /dev/stdin "${REGISTRY_DIR}/hosts.toml"
  done
else
  # 3. Alias localhost:${REG_PORT} to the registry container inside each node.
  #    (localhost is network-namespace local, so nodes must be told where it is.)
  say "Wiring registry into containerd on every node..."
  REGISTRY_DIR="/etc/containerd/certs.d/localhost:${REG_PORT}"
  for node in $(kind get nodes --name "$KIND_CLUSTER_NAME"); do
    "$CONTAINER_RUNTIME" exec "$node" mkdir -p "$REGISTRY_DIR"
    cat <<EOF | "$CONTAINER_RUNTIME" exec -i "$node" cp /dev/stdin "${REGISTRY_DIR}/hosts.toml"
[host."${REG_SCHEME}://${REG_NAME}:${REG_INTERNAL_PORT}"]
  skip_verify = true
EOF
  done

  # 4. Attach the registry to the kind network.
  if [ "$("$CONTAINER_RUNTIME" inspect -f='{{json .NetworkSettings.Networks.kind}}' "$REG_NAME")" = 'null' ]; then
    "$CONTAINER_RUNTIME" network connect kind "$REG_NAME"
  fi
fi

# 6. Advertise the registry (https://kind.sigs.k8s.io/docs/user/local-registry/).
apply_manifest local-registry-hosting.yaml

ok "Cluster + registry ready (push/pull images via localhost:${REG_PORT})"
