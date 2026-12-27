#!/usr/bin/env bash
#
# One-command bootstrap on the Apple container runtime — `make apple-all`.
#
# Same stack as `make all`, but the cluster is an Apple container cluster
# (VM per node, `container cluster create`) and kagent is the classic OSS
# chart — the substrate line needs k8s 1.37+ and feature-gate control that
# `container cluster create` does not offer:
#
#  1. cluster (create if missing) + local registry VM   (10-create-cluster.sh)
#  2. static hostPath PV for the kagent postgres        (12-apple-storage.sh)
#  3. AgentGateway + Gateway API + wildcard TLS,
#     hostPorts 80/443 on the ingress node, *.internal
#     DNS zone -> node IP                               (30-gateway.sh)
#  4. port-free registry route + certs.d bypass         (50-registry.sh)
#  5. personal site: container build + push + route     (90-site.sh)
#  6. GPT Researcher (best effort)                      (91-research.sh)
#  7. OIE Hub route (best effort)                       (95-hub.sh)
#  8. Strata model-service route (best effort)          (96-strata.sh)
#  9. kagent classic chart + LLM ModelConfigs + routes  (80-kagent-classic.sh)
#
# Every step is idempotent — re-run to converge. DNS machine setup
# (`make dns-install`, sudo) is NOT run here; step 3 keeps the zone synced.
#
set -euo pipefail
# Exported: every numbered script re-sources common.sh, and a plain shell
# variable would not reach the child processes.
export CLUSTER_PROVIDER=apple
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# Fail fast, before the multi-minute cluster create, on a missing API key.
[[ -f "$ROOT_DIR/.env" ]] \
  || die "Missing $ROOT_DIR/.env — copy kagent/env.example to .env and fill in ANTHROPIC_API_KEY (see README)."
set -a; . "$ROOT_DIR/.env"; set +a
[[ -n "${ANTHROPIC_API_KEY:-}" ]] \
  || die "ANTHROPIC_API_KEY not set in $ROOT_DIR/.env — fill it in (see README)."

total=9
step=0
next() { step=$((step + 1)); say "Step $step/$total: $*"; }
# Best-effort extras: report and continue instead of killing the bring-up.
optional() {
  local name="$1"; shift
  if "$@"; then
    :
  else
    OPTIONAL_FAILED+=("$name")
    warn "$name failed — continuing (best-effort step; re-run it directly to retry)."
  fi
}
OPTIONAL_FAILED=()

next "cluster + local registry..."
bash "$ROOT_DIR/scripts/10-create-cluster.sh"
next "postgres storage PV (static hostPath)..."
bash "$ROOT_DIR/scripts/12-apple-storage.sh"
next "AgentGateway + TLS (*.internal -> ingress node)..."
bash "$ROOT_DIR/scripts/30-gateway.sh"
next "registry route + containerd wiring..."
bash "$ROOT_DIR/scripts/50-registry.sh"

# Fast, independent pieces next — usable while kagent pulls images below.
next "personal site (build, push, manifests, route)..."
bash "$ROOT_DIR/scripts/90-site.sh"
optional "GPT Researcher" bash "$ROOT_DIR/scripts/91-research.sh"
optional "OIE Hub route (Mac host bridge)" bash "$ROOT_DIR/scripts/95-hub.sh"
optional "Strata model-service route (Mac host bridge)" bash "$ROOT_DIR/scripts/96-strata.sh"

# The slow tail: kagent pulls its images inside the node VMs on first run.
# 80-kagent-classic.sh provisions the ModelConfigs (35-agentgateway-llm.sh)
# itself, after the CRDs — before agents compile.
next "kagent (classic chart, ModelConfigs, UI + API routes)..."
bash "$ROOT_DIR/scripts/80-kagent-classic.sh"

echo ""
say "All up:"
ok "kagent UI + API    https://kagent.${DOMAIN}"
ok "kagent API route   http://kagent-api.${DOMAIN}"
ok "personal site      https://baladengale.${DOMAIN}"
ok "registry           https://kind-registry.${DOMAIN}  (push: container image push localhost:${REG_PORT}/img:tag)"
ok "cluster            ${KIND_CLUSTER_NAME} (Apple container; kubectl --context ${KUBE_CONTEXT})"
if [[ "${#OPTIONAL_FAILED[@]}" -gt 0 ]]; then
  warn "best-effort steps failed: ${OPTIONAL_FAILED[*]} (see warnings above)"
fi

# Hostnames need the dnsmasq zone pointing at the ingress node; until then
# curl --resolve <node-ip> works.
if [[ -z "$(dig +short "up-check.${DOMAIN}" @127.0.0.1 2>/dev/null)" ]]; then
  warn "DNS not answering on 127.0.0.1 for *.${DOMAIN} — run: make dns-install (one-time, sudo)"
fi
