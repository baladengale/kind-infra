#!/usr/bin/env bash
#
# Port-free registry access: kind-registry.internal (443, TLS) through the
# Gateway — no :5001 needed from the machine.
#
# Modes:
#   (none)  install everything (Service/Endpoints, route, containerd wiring)
#   sync    refresh only the Endpoints IP — run after the registry container
#           was recreated (docker restart) so gateway pushes stop failing
#
# Pieces:
#   1. Service + manual Endpoints pointing at the kind-registry container's
#      IP on the kind network, so the Gateway can proxy it like any backend
#   2. HTTPRoute kind-registry.${DOMAIN} -> that Service
#   3. containerd certs.d entry on every node for kind-registry.${DOMAIN},
#      pulling straight from the internal endpoint (nodes never pay the
#      TLS/Gateway hop) — same trick as the localhost:${REG_PORT} wiring
#
# Host-side pushes:
#   kind:  docker push kind-registry.internal/img:tag (mkcert CA lives in the
#          macOS keychain and Docker Desktop syncs host roots into its VM)
#   apple: container image push localhost:5001/img:tag — nodes pull the same
#          name via their certs.d bypass
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

if is_apple; then
  require kubectl container jq
else
  require kubectl "$CONTAINER_RUNTIME"
fi
cluster_exists || die "Cluster '${KIND_CLUSTER_NAME}' does not exist — run 'make create' first."
kctl -n "$GW_NS" get gateway "$GW_NAME" >/dev/null 2>&1 \
  || die "Gateway '${GW_NAME}' not found — run 'bash scripts/30-gateway.sh' first."

CERT_DIR="$ROOT_DIR/certs"
[[ -f "$CERT_DIR/rootCA.pem" ]] || die "Missing $CERT_DIR/rootCA.pem — run 'bash scripts/30-gateway.sh' first."

# ---------------------------------------------------------------------------
# 1. Registry container IP on the kind network -> Service + Endpoints
# ---------------------------------------------------------------------------
# The Endpoints point at the registry container's IP on the kind network,
# which changes whenever the container is recreated (a Docker Desktop
# restart does it) — the Gateway then refuses every push/pull through
# kind-registry.${DOMAIN}:443. `bash scripts/50-registry.sh sync` refreshes
# just this; deploys that push to ${REG_HOST} run it automatically.
sync_registry_endpoint() {
  reg_ip="$(registry_ip)"
  [[ -n "$reg_ip" ]] || die "Could not read the cluster-network IP of '${REG_NAME}' — is it running?"

  have_ip="$(kctl -n default get endpoints kind-registry \
    -o jsonpath='{.subsets[0].addresses[0].ip}' 2>/dev/null || true)"
  [[ "$have_ip" = "$reg_ip" ]] && return 0

  say "Exposing registry ${reg_ip}:5000 as Service default/kind-registry (manifests/registry-service.yaml)..."
  apply_manifest registry-service.yaml

  say "Pointing Endpoints default/kind-registry at ${reg_ip}:5000..."
  kctl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Endpoints
metadata:
  name: kind-registry
  namespace: default
  labels:
    app.kubernetes.io/managed-by: kind-infra
subsets:
- addresses:
  - ip: ${reg_ip}
  ports:
  - name: registry
    port: 5000
EOF
}

# ---------------------------------------------------------------------------
# 0. Node-side containerd wiring (runs before `sync` exits under apple —
#    the internal endpoint there is the registry VM's IP, which changes when
#    the container is recreated).
# ---------------------------------------------------------------------------
wire_node_containerd() {
  local endpoint dir node reg_ip
  reg_ip="$(registry_ip)"
  [[ -n "$reg_ip" ]] || die "Registry '${REG_NAME}' has no cluster-network IP — is it running?"
  if is_apple; then
    # No shared docker network/DNS inside the VMs — use the registry's IP.
    endpoint="${REG_SCHEME}://${reg_ip}:${REG_INTERNAL_PORT}"
  else
    endpoint="${REG_SCHEME}://${REG_NAME}:${REG_INTERNAL_PORT}"
  fi
  say "Wiring containerd for kind-registry.${DOMAIN} on every node (endpoint: ${endpoint})..."
  dir="/etc/containerd/certs.d/kind-registry.${DOMAIN}"
  for node in $(kctl get nodes -o jsonpath='{.items[*].metadata.name}'); do
    node_exec "$node" mkdir -p "$dir"
    printf 'server = "https://kind-registry.%s"\n\n[host."%s"]\n  skip_verify = true\n' \
      "$DOMAIN" "$endpoint" \
      | node_exec_i "$node" cp /dev/stdin "${dir}/hosts.toml"
  done
}

wire_node_containerd

sync_registry_endpoint

if [[ "${1:-}" = "sync" ]]; then
  ok "registry endpoint in sync"
  exit 0
fi

# ---------------------------------------------------------------------------
# 2. Route kind-registry.${DOMAIN} (443/80) through the Gateway
# ---------------------------------------------------------------------------
say "Routing kind-registry.${DOMAIN} -> default/kind-registry:5000 (manifests/registry-route.yaml)..."
apply_manifest registry-route.yaml

# Explicit SAN for the new hostname (strict clients need it; the wildcard
# *.${DOMAIN} alone is not matched by macOS curl/LibreSSL).
refresh_gateway_cert

# ---------------------------------------------------------------------------
# 4. Verify over real TLS (works regardless of DNS state via --resolve)
# ---------------------------------------------------------------------------
if is_apple; then
  resolve_ip="$(gateway_node_ip)"
else
  resolve_ip="127.0.0.1"
fi
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
  --resolve "kind-registry.${DOMAIN}:443:${resolve_ip:-127.0.0.1}" \
  --cacert "$CERT_DIR/rootCA.pem" \
  "https://kind-registry.${DOMAIN}/v2/" || true)"
case "$code" in
  200) ok "https://kind-registry.${DOMAIN}/v2/ answered 200 — registry is live on 443" ;;
  000) warn "No response from kind-registry.${DOMAIN}:443 — check the Gateway proxy pods" ;;
  *)   warn "Unexpected HTTP ${code} from the registry — check: kubectl -n ${GW_NS} get pods" ;;
esac

if is_apple; then
  cat <<EOF
Push/pull without ports:
  container image push localhost:${REG_PORT}/myimage:tag
Nodes pull the same names directly (certs.d bypass); browse via
https://kind-registry.${DOMAIN} (read-only v2 API).
EOF
else
  cat <<EOF
Push/pull without ports:
  docker push kind-registry.${DOMAIN}/myimage:tag
Nodes pull the same names directly (certs.d bypass).
EOF
fi
