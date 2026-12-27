#!/usr/bin/env bash
#
# AgentGateway + DNS — `make create` (step 2).
#
# Installs Gateway API CRDs + the agentgateway control plane, mints the
# wildcard TLS cert, creates the Gateway, pins the proxy to the ingress node
# with hostPorts 80->8080 / 443->8443 on the VM (Apple container cannot
# publish ports), and points *.internal DNS at the node IP.
#
# From the machine everything stays plain: http://name.internal and
# https://name.internal.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require kubectl helm jq curl
cluster_exists || die "Cluster '${CLUSTER_NAME}' does not exist — run 'make create' first."

command -v mkcert >/dev/null 2>&1 || brew install mkcert
say "Ensuring the mkcert CA is installed (may prompt for your password)..."
mkcert -install >/dev/null

# 1. Gateway API CRDs.
if ! kctl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
  say "Installing Gateway API CRDs (v${GWAPI_VERSION})..."
  kctl apply --server-side --force-conflicts -f \
    "https://github.com/kubernetes-sigs/gateway-api/releases/download/v${GWAPI_VERSION}/standard-install.yaml"
fi

# 2. agentgateway control plane (helm, OCI).
say "Installing agentgateway ${AGW_VERSION} (helm, OCI)..."
helm upgrade -i agentgateway-crds "oci://cr.agentgateway.dev/charts/agentgateway-crds" \
  --create-namespace --namespace "$GW_NS" --version "$AGW_VERSION" \
  --kube-context "$KUBE_CONTEXT" \
  --set controller.image.pullPolicy=Always >/dev/null
helm upgrade -i agentgateway "oci://cr.agentgateway.dev/charts/agentgateway" \
  --namespace "$GW_NS" --version "$AGW_VERSION" \
  --kube-context "$KUBE_CONTEXT" \
  --set controller.image.pullPolicy=Always --wait >/dev/null

# 3. TLS cert (*.internal wildcard + per-hostname SANs) + Gateway resource.
refresh_gateway_cert
say "Creating Gateway '${GW_NAME}' (manifests/gateway.yaml)..."
apply_manifest gateway.yaml

# 4. Pin the proxy to the ingress node with hostPorts 80/443. The proxy
#    Deployment is created by the controller once it wins leader election and
#    reconciles the Gateway — gate on the controller, then poll (kubectl
#    wait --for=exist errors instantly on a missing object).
say "Waiting for the proxy Deployment '${GW_NAME}'..."
kctl -n "$GW_NS" rollout status deploy/agentgateway --timeout=480s >/dev/null
dep_found=""
for _ in $(seq 1 60); do
  if kctl -n "$GW_NS" get deploy "$GW_NAME" >/dev/null 2>&1; then dep_found=1; break; fi
  sleep 10
done
[[ -n "$dep_found" ]] || die "proxy Deployment '${GW_NAME}' never appeared — check: kubectl -n ${GW_NS} logs deploy/agentgateway"

cname="$(kctl -n "$GW_NS" get deploy "$GW_NAME" \
  -o jsonpath='{.spec.template.spec.containers[0].name}')"
already="$(kctl -n "$GW_NS" get deploy "$GW_NAME" \
  -o jsonpath='{.spec.template.spec.containers[0].ports[0].hostPort}')"
if [[ "$already" != "80" ]]; then
  say "Patching ${GW_NAME} (ingress node + hostPorts 80/443 on the VM)..."
  # strategic merge merges containers/ports by name; Recreate because
  # hostPorts conflict during RollingUpdate on a single node.
  kctl -n "$GW_NS" patch deploy "$GW_NAME" --type strategic -p "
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
        - containerPort: 8080
          hostPort: 80
        - containerPort: 8443
          hostPort: 443"
fi

kctl -n "$GW_NS" rollout status deploy "$GW_NAME" --timeout=480s
kctl -n "$GW_NS" wait --for=condition=Programmed gateway "$GW_NAME" --timeout=180s

# 5. *.internal -> ingress node IP; also makes the Mac answer DNS for the
#    cluster VMs on the vmnet gateway (their default resolver).
sync_dns_zone || warn "DNS zone not synced — run again after checking dnsmasq."

# 6. Probe through the node VM.
probe_ip="$(ingress_node_ip)"
http_code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${probe_ip}" || true)"
https_code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://${probe_ip}" || true)"
if [[ "$http_code" != "000" && "$https_code" != "000" ]]; then
  ok "Gateway answering on ${probe_ip}:80 (HTTP ${http_code}) and :443 TLS (HTTP ${https_code}) — 404 is expected with no routes yet"
else
  die "Gateway deployed but ${probe_ip}:80/443 did not answer — check: kubectl -n ${GW_NS} get pods -o wide"
fi
