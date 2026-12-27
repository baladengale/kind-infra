#!/usr/bin/env bash
#
# Gateway layer: AgentGateway (Gateway API implementation) + wildcard TLS.
#
# - installs Gateway API CRDs and the agentgateway control plane (helm, OCI)
# - generates a local wildcard cert for *.${DOMAIN} with mkcert and installs
#   it as the Gateway's TLS certificate (trusted by macOS + Docker Desktop,
#   which syncs host roots into its VM)
# - creates the kind-infra Gateway with HTTP (:8080) and HTTPS (:8443)
#   listeners — kind maps host 80/443 to node 8080/8443, so from the machine
#   everything is plain http://name.internal and https://name.internal
# - pins the proxy dataplane to the ingress-ready node with hostPorts.
#   kind: 8080/8443 — extraPortMappings deliver host 80/443 traffic there.
#   apple: 80/443 as hostPorts directly on the node VM (Apple container
#   clusters cannot publish ports), and *.internal DNS points at the node IP.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require kubectl helm
cluster_exists || die "Cluster '${KIND_CLUSTER_NAME}' does not exist — run 'make create' first."

command -v mkcert >/dev/null 2>&1 || brew install mkcert
say "Ensuring the mkcert CA is installed (may prompt for your password)..."
mkcert -install >/dev/null

CERT_DIR="$ROOT_DIR/certs"

# ---------------------------------------------------------------------------
# 1. Gateway API CRDs + agentgateway control plane
# ---------------------------------------------------------------------------
if ! kctl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
  say "Installing Gateway API CRDs (v${GWAPI_VERSION})..."
  kctl apply --server-side --force-conflicts -f \
    "https://github.com/kubernetes-sigs/gateway-api/releases/download/v${GWAPI_VERSION}/standard-install.yaml"
fi

say "Installing agentgateway ${AGW_VERSION} (helm, OCI)..."
helm upgrade -i agentgateway-crds "oci://cr.agentgateway.dev/charts/agentgateway-crds" \
  --create-namespace --namespace "$GW_NS" --version "$AGW_VERSION" \
  --kube-context "$KUBE_CONTEXT" \
  --set controller.image.pullPolicy=Always >/dev/null
helm upgrade -i agentgateway "oci://cr.agentgateway.dev/charts/agentgateway" \
  --namespace "$GW_NS" --version "$AGW_VERSION" \
  --kube-context "$KUBE_CONTEXT" \
  --set controller.image.pullPolicy=Always --wait >/dev/null

# ---------------------------------------------------------------------------
# 2. TLS certificate: wildcard *.${DOMAIN} + an explicit SAN per registered
#    hostname (strict clients don't match bare-suffix wildcards). The mkcert
#    CA lands in the macOS keychain, which Docker Desktop syncs into its VM,
#    so `docker push` trusts the Gateway too.
# ---------------------------------------------------------------------------
refresh_gateway_cert

# ---------------------------------------------------------------------------
# 3. Gateway with HTTP + HTTPS listeners (any namespace may attach routes)
# ---------------------------------------------------------------------------
say "Creating Gateway '${GW_NAME}' (manifests/gateway.yaml)..."
apply_manifest gateway.yaml

# ---------------------------------------------------------------------------
# 4. Pin the proxy dataplane to the ingress-ready node with hostPorts.
#    The chart creates one proxy Deployment per Gateway, named after it.
#    Fall back to the newest non-controller deployment if that ever changes.
# ---------------------------------------------------------------------------
say "Waiting for the proxy Deployment '${GW_NAME}' (image pulls can take a while)..."
# The proxy Deployment is created by the controller once it wins leader
# election and reconciles the Gateway — on a cold bring-up that includes the
# controller's own image pull + startup probes, so gate on it first.
if kctl -n "$GW_NS" get deploy agentgateway >/dev/null 2>&1; then
  kctl -n "$GW_NS" rollout status deploy/agentgateway --timeout=480s >/dev/null
fi
# Poll rather than `kubectl wait --for=exist`: that form errors out instantly
# ("no matching resources found") when the object doesn't exist yet, instead
# of honoring --timeout.
dep_found=""
for _ in $(seq 1 60); do
  if kctl -n "$GW_NS" get deploy "$GW_NAME" >/dev/null 2>&1; then
    dep_found=1
    break
  fi
  sleep 10
done
if [[ -n "$dep_found" ]]; then
  dep_name="$GW_NAME"
else
  dep_name="$(kctl -n "$GW_NS" get deploy -o json | jq -r '
    .items
    | sort_by(.metadata.creationTimestamp)
    | .[] | select(.metadata.name != "agentgateway")
    | .metadata.name' | tail -1)"
fi
[[ -n "${dep_name:-}" ]] || die "No proxy Deployment found — check: kubectl -n ${GW_NS} get deploy,pods && kubectl -n ${GW_NS} logs deploy/agentgateway"
cname="$(kctl -n "$GW_NS" get deploy "$dep_name" \
  -o jsonpath='{.spec.template.spec.containers[0].name}')"

# Under apple the hostPorts are the standard 80/443 directly on the node VM
# (there is no port publishing); under kind they stay 8080/8443 because the
# kind config maps host 80/443 to those node ports.
if is_apple; then
  ports_block="        - containerPort: 8080
          hostPort: 80
        - containerPort: 8443
          hostPort: 443"
  port_summary="hostPorts 80/443 on the node VM"
else
  ports_block="        - containerPort: 8080
          hostPort: 8080
        - containerPort: 8443
          hostPort: 8443"
  port_summary="hostPorts 8080/8443 (node mappings deliver host 80/443)"
fi

say "Patching ${dep_name} (nodeSelector ingress-ready + ${port_summary})..."
# strategic merge: merges containers/ports by name instead of replacing them.
# Recreate strategy: hostPorts conflict during RollingUpdate on a single node.
kctl -n "$GW_NS" patch deploy "$dep_name" --type strategic -p "
spec:
  strategy:
    type: Recreate
    rollingUpdate: null
  template:
    spec:
      nodeSelector:
        ingress-ready: \"true\"
      containers:
      - name: ${cname}
        ports:
${ports_block}"

# 180s is not enough on a cold registry: the proxy image pulls from
# cr.agentgateway.dev on the very first bring-up.
kctl -n "$GW_NS" rollout status deploy "$dep_name" --timeout=480s
# Gateway API conditions are Accepted/Programmed (there is no Available).
kctl -n "$GW_NS" wait --for=condition=Programmed gateway "$GW_NAME" --timeout=180s

# Under apple, point the *.internal DNS zone at the ingress node VM now that
# its IP serves the gateway. (kind keeps 127.0.0.1 via extraPortMappings.)
if is_apple; then
  sync_dns_zone || warn "DNS zone not synced — *.${DOMAIN} still points at its previous target."
fi

# ---------------------------------------------------------------------------
# 5. Probe host ports 80/443 through the ingress entry point
# ---------------------------------------------------------------------------
if is_apple; then
  probe_addr="$(gateway_node_ip)"
  [[ -n "$probe_addr" ]] || probe_addr="127.0.0.1"
else
  probe_addr="127.0.0.1"
fi
http_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${probe_addr}" || true)"
https_code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://${probe_addr}" || true)"
if [[ "$http_code" != "000" && "$https_code" != "000" ]]; then
  ok "Gateway answering on ${probe_addr}:80 (HTTP ${http_code}) and :443 TLS (HTTP ${https_code}) — 404 is expected with no routes yet"
else
  warn "Gateway deployed but host ports 80/443 did not answer on ${probe_addr}."
  if is_apple; then
    warn "Check the proxy pod: kubectl --context ${KUBE_CONTEXT} -n ${GW_NS} get pods -o wide"
    warn "(the proxy must be on the ingress-ready node with hostPorts 80/443)"
  else
    warn "The cluster must be created with this repo's kind config (extraPortMappings 80->8080, 443->8443)."
    warn "Recreate with: make upgrade"
  fi
fi
