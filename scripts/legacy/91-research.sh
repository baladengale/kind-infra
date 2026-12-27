#!/usr/bin/env bash
#
# GPT Researcher — `make research-deploy`.
#
# Builds from source (../gpt-researcher), publishes to the internal registry,
# and deploys into the cluster with an HTTPRoute on research.internal:
#   1. build + push the fullstack image via the core repo's
#      cluster/push-image.sh (image ref comes back on stdout)
#   2. create/update the `gpt-researcher` secret from the core repo's .env
#      (OPENAI_API_KEY, OPENAI_BASE_URL, model ids, retriever, ...)
#   3. apply cluster/deploy manifests: namespace -> deployment -> service,
#      then manifests/research-route.yaml (research.internal)
#   4. rollout restart (:local tag), refresh the Gateway cert SAN, verify
#      https://research.internal
#
# Idempotent — re-run after changing source or .env to converge.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

RESEARCH_DIR="${RESEARCH_DIR:-$ROOT_DIR/../gpt-researcher}"
NS="research"
NAME="gpt-researcher"
HOST="research"

if is_apple; then
  require kubectl container
else
  require kubectl kind "$CONTAINER_RUNTIME"
fi
cluster_exists || die "Cluster '${KIND_CLUSTER_NAME}' does not exist — run the create step for this provider first."
kctl -n "$GW_NS" get gateway "$GW_NAME" >/dev/null 2>&1 \
  || die "Gateway '${GW_NAME}' not found — run the create step for this provider first."
[[ -f "$RESEARCH_DIR/.env" ]] \
  || die "Missing ${RESEARCH_DIR}/.env — set OPENAI_API_KEY (z.ai) there first."
grep -q 'PASTE_YOUR_ZAI_KEY_HERE' "$RESEARCH_DIR/.env" \
  && warn "OPENAI_API_KEY is still the placeholder in ${RESEARCH_DIR}/.env — the UI will boot but research runs will fail until you set a real key and re-run."

if is_apple; then
  # Apple container: no kind side-load and the shared push-image.sh targets
  # the TLS registry host — build + push to the local registry directly
  # (plain HTTP on the published loopback port).
  [[ -f "$RESEARCH_DIR/Dockerfile.fullstack" ]] \
    || die "Dockerfile.fullstack missing in ${RESEARCH_DIR}."
  IMAGE="localhost:${REG_PORT}/gpt-researcher:local"
  say "Building + pushing ${IMAGE} from ${RESEARCH_DIR} (first build is slow)..."
  "$CONTAINER_RUNTIME" build -f "$RESEARCH_DIR/Dockerfile.fullstack" -t "$IMAGE" "$RESEARCH_DIR" >&2
  "$CONTAINER_RUNTIME" image push --scheme http "$IMAGE" >&2
  # kind gets /mnt/gpt-researcher-outputs via extraMounts; under apple the
  # hostPath lives inside the node VMs — pre-create it so the pod can mount.
  for node in $(kctl get nodes -o jsonpath='{.items[*].metadata.name}'); do
    node_exec "$node" mkdir -p /mnt/gpt-researcher-outputs || true
  done
  warn "Reports land inside the node VMs (/mnt/gpt-researcher-outputs), NOT the Mac's gpt-researcher/outputs folder — Apple container has no extraMounts."
else
  [[ -x "$RESEARCH_DIR/cluster/push-image.sh" ]] \
    || die "Core repo not found at ${RESEARCH_DIR} (needs cluster/push-image.sh) — set RESEARCH_DIR=..."
  # kind needs the experimental flag when the runtime is podman.
  [[ "$CONTAINER_RUNTIME" == "podman" ]] && export KIND_EXPERIMENTAL_PROVIDER=podman
  say "Building + publishing the image from ${RESEARCH_DIR}..."
  IMAGE="$(bash "$RESEARCH_DIR/cluster/push-image.sh")"
  [[ -n "$IMAGE" ]] || die "push-image.sh returned no image ref."
fi
ok "Image ready: ${IMAGE}"

say "Applying ${RESEARCH_DIR}/cluster/deploy/namespace.yaml..."
kctl apply -f "$RESEARCH_DIR/cluster/deploy/namespace.yaml"

say "Creating/updating secret ${NAME} from ${RESEARCH_DIR}/.env..."
kctl -n "$NS" create secret generic "$NAME" \
  --from-env-file="$RESEARCH_DIR/.env" \
  --dry-run=client -o yaml | kctl apply -f -

for manifest in deployment.yaml service.yaml; do
  say "Applying ${RESEARCH_DIR}/cluster/deploy/${manifest}..."
  # Piped rewrite, not <(...): kctl is a shell function and its kubectl child
  # would see a closed process-substitution fd.
  if [[ "$manifest" = "deployment.yaml" && "$IMAGE" != "kind-registry.internal/gpt-researcher:local" ]]; then
    sed "s|image: kind-registry.internal/gpt-researcher:local|image: ${IMAGE}|" \
      "$RESEARCH_DIR/cluster/deploy/$manifest" | kctl apply -f -
  else
    kctl apply -f "$RESEARCH_DIR/cluster/deploy/$manifest"
  fi
done
say "Applying route (${HOST}.${DOMAIN})..."
apply_manifest research-route.yaml

say "Restarting rollout (pick up the new :local image + secret)..."
kctl -n "$NS" rollout restart "deploy/${NAME}"
kctl -n "$NS" rollout status "deploy/${NAME}" --timeout=300s

# Explicit SAN for the hostname (strict clients need it; the wildcard
# *.${DOMAIN} alone is not matched by macOS curl/LibreSSL).
refresh_gateway_cert

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
  --cacert "$ROOT_DIR/certs/rootCA.pem" \
  "https://${HOST}.${DOMAIN}" || true)"
case "$code" in
  2*|3*) ok "GPT Researcher answering at https://${HOST}.${DOMAIN} (HTTP ${code})" ;;
  *)     warn "Not answering yet (HTTP ${code}) — check: kubectl -n ${NS} get pods,logs" ;;
esac
