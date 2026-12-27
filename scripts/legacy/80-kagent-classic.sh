#!/usr/bin/env bash
#
# Classic kagent (OSS 0.x line) for the Apple container cluster —
# `make apple-kagent` / called by 00-up-apple.sh.
#
# Why the classic chart and not the locally built fork (scripts/80-kagent.sh)?
# The substrate line (v1.0.0-alpha+) needs k8s 1.37+ plus the
# ClusterTrustBundle/PodCertificateRequest feature gates, and `container
# cluster create` offers no kubeadm/feature-gate control (kindest/node
# v1.35.5, fixed). The classic chart is self-contained (bundled postgres) and
# is what the earlier apple-container session validated on this runtime.
#
# Modes:
#   (none)  install/upgrade (idempotent — helm upgrade converges)
#   delete  uninstall both releases + their routes
#
# Steps:
#   1. static PV for the bundled postgres (12-apple-storage.sh)
#   2. helm upgrade -i kagent-crds from the local tarball
#   3. helm upgrade -i kagent from the local tarball — NO --wait: agents
#      reference ModelConfigs that only exist after step 5, so helm's
#      readiness gate would deadlock (the earlier session hit exactly this;
#      the release converges once ModelConfigs land)
#   4. secret kagent-anthropic from .env — a placeholder for the controller;
#      AgentGateway injects the real per-backend keys
#   5. scripts/35-agentgateway-llm.sh — apiVersion-normalized ModelConfigs
#      through the gateway (v1alpha2 group here; field names match)
#   6. wait core pods, apply kagent/kagent-api routes, cert refresh, probe
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

CHART_DIR=${KAGENT_CLASSIC_CHART_DIR:-$ROOT_DIR/../apple-container-install/charts}
CRDS_TGZ=${KAGENT_CLASSIC_CRDS:-$CHART_DIR/kagent-crds-0.10.7.tgz}
MAIN_TGZ=${KAGENT_CLASSIC_CHART:-$CHART_DIR/kagent-0.10.7.tgz}
HELM_TIMEOUT=${KAGENT_CLASSIC_TIMEOUT:-15m}

is_apple || die "80-kagent-classic.sh targets CLUSTER_PROVIDER=apple (kind uses 80-kagent.sh — the locally built fork)."
require kubectl helm
cluster_exists || die "Cluster '${KIND_CLUSTER_NAME}' does not exist — run 'make apple-create' first."
kctl -n "$GW_NS" get gateway "$GW_NAME" >/dev/null 2>&1 \
  || die "Gateway '${GW_NAME}' not found — run 'make apple-create' first."

if [[ "${1:-}" = "delete" ]]; then
  say "Uninstalling classic kagent..."
  kctl -n "$GW_NS" delete httproute kagent kagent-api --ignore-not-found >/dev/null 2>&1 || true
  helm uninstall kagent kagent-crds --namespace "$KAGENT_NS" --kube-context "$KUBE_CONTEXT" >/dev/null 2>&1 || true
  ok "classic kagent removed (postgres PV/data retained — delete pv/pvc manually if wanted)"
  exit 0
fi

[[ -f "$CRDS_TGZ" ]] || die "CRDs chart not found: $CRDS_TGZ (set KAGENT_CLASSIC_CHART_DIR)"
[[ -f "$MAIN_TGZ" ]] || die "kagent chart not found: $MAIN_TGZ (set KAGENT_CLASSIC_CHART_DIR)"

# 1. Storage must exist before the bundled postgres PVC can bind.
bash "$ROOT_DIR/scripts/12-apple-storage.sh"

# 2. CRDs.
say "Installing kagent CRDs (${CRDS_TGZ##*/})..."
helm upgrade -i kagent-crds "$CRDS_TGZ" \
  --namespace "$KAGENT_NS" --create-namespace \
  --kube-context "$KUBE_CONTEXT" >/dev/null

# 3. Main chart. No --wait (see header) — rollout waits happen in step 6.
say "Installing kagent (${MAIN_TGZ##*/}) — first run pulls images from ghcr.io inside the node VMs..."
helm upgrade -i kagent "$MAIN_TGZ" \
  --namespace "$KAGENT_NS" \
  --kube-context "$KUBE_CONTEXT" \
  --timeout "$HELM_TIMEOUT" >/dev/null

# 4-5. Secret + ModelConfigs through the gateway. Also converges the
#      helm-rendered default ModelConfig to the Z.AI-via-gateway setup, and
#      normalizes apiVersions to whatever CRD group this chart serves.
say "Provisioning LLM configs (35-agentgateway-llm.sh)..."
bash "$ROOT_DIR/scripts/35-agentgateway-llm.sh"

# 6. Wait for the core workloads (postgres -> controller -> ui). Sample
#    agents stuck in CreateContainerConfigError from before the secret
#    existed get a fresh scheduling attempt (Pending only — Running pods are
#    left alone).
say "Waiting for core kagent pods..."
kctl -n "$KAGENT_NS" delete pod --field-selector=status.phase=Pending --wait=false >/dev/null 2>&1 || true
kctl -n "$KAGENT_NS" rollout status deploy/kagent-postgresql --timeout=300s >/dev/null
kctl -n "$KAGENT_NS" rollout status deploy/kagent-controller --timeout=600s >/dev/null
kctl -n "$KAGENT_NS" rollout status deploy/kagent-ui --timeout=600s >/dev/null

# 7. Expose the UI + API through the gateway.
say "Exposing kagent.${DOMAIN} (kagent-route.yaml)..."
apply_manifest kagent-route.yaml
if kctl -n "$KAGENT_NS" get svc kagent-controller >/dev/null 2>&1; then
  apply_manifest kagent-api-route.yaml
fi
refresh_gateway_cert

# 8. Probe over real TLS through the gateway.
code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
  --cacert "$ROOT_DIR/certs/rootCA.pem" \
  "https://kagent.${DOMAIN}" || true)"
case "$code" in
  2*|3*) ok "kagent UI answering at https://kagent.${DOMAIN} (HTTP ${code})" ;;
  *)     warn "UI not answering yet (HTTP ${code}) — check: kubectl -n ${KAGENT_NS} get pods" ;;
esac
ok "Classic kagent ready (context ${KUBE_CONTEXT}, namespace ${KAGENT_NS})"
