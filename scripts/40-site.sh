#!/usr/bin/env bash
#
# baladengale site — `make site` / step 4 of `make all`.
#
# Builds the site image locally (multi-stage: markdown render -> nginx) and
# serves it in-cluster at https://baladengale.internal. The cluster runs with
# --shared-image-store, so the locally built image runs in pods directly —
# no registry, no side-load.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require kubectl container
cluster_exists || die "Cluster '${CLUSTER_NAME}' does not exist — run 'make create' first."
kctl -n "$GW_NS" get gateway "$GW_NAME" >/dev/null 2>&1 \
  || die "Gateway '${GW_NAME}' not found — run 'make create' first."
[[ -f "$SITE_DIR/Dockerfile" ]] || die "Site checkout not found at ${SITE_DIR} — set SITE_DIR=..."

SITE_IMAGE="baladengale-site:latest"
say "Building ${SITE_IMAGE} from ${SITE_DIR}..."
container build -t "$SITE_IMAGE" "$SITE_DIR"

# Apply in sequence: namespace, workload, service, route. The manifest keeps
# the plain image name — nodes resolve it from the shared image store.
for manifest in namespace.yaml deployment.yaml service.yaml route.yaml; do
  say "Applying ${SITE_DIR}/deploy/${manifest}..."
  kctl apply -f "$SITE_DIR/deploy/$manifest"
done

# :latest never rolls on a content-only change — restart to pick it up.
say "Restarting rollout..."
kctl -n "$SITE_NS" rollout restart "deploy/${SITE_NAME}"
kctl -n "$SITE_NS" rollout status "deploy/${SITE_NAME}" --timeout=120s

refresh_gateway_cert

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
  --cacert "$ROOT_DIR/certs/rootCA.pem" \
  "https://${SITE_HOST}.${DOMAIN}" || true)"
case "$code" in
  2*|3*) ok "Site answering at https://${SITE_HOST}.${DOMAIN} (HTTP ${code})" ;;
  *)     warn "Site not answering yet (HTTP ${code}) — check: kubectl -n ${SITE_NS} get pods" ;;
esac
