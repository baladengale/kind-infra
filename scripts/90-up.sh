#!/usr/bin/env bash
#
# One-command bootstrap — `make all`.
#
# The full stack on Apple container, in order:
#
#  1. cluster (kindest/node vK8S_VERSION, control-plane + 2 workers,
#     shared image store)                     (10-cluster.sh)
#  2. AgentGateway + *.internal DNS           (20-gateway.sh)
#  3. Agent Substrate platform (ate-system)   (25-substrate.sh)
#  4. kagent (substrate line) + gateway LLM
#     + the kubernetes agent                  (30-kagent.sh)
#  5. end-to-end validation                   (35-validate.sh)
#  6. baladengale site                        (40-site.sh)
#
# Every step is idempotent — re-run to converge. The one-time sudo step
# (`make dns-install`, machine-level resolver wiring) is NOT run here;
# 20-gateway keeps the zone synced and tells you if it's missing.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# The kagent ModelConfig needs a Z.AI key.
[[ -f "$HOME/.balarc_zai" || -n "${ANTHROPIC_ZAI_AUTH_TOKEN:-}" ]] \
  || { [[ -f "$ROOT_DIR/.env" ]] && set -a && . "$ROOT_DIR/.env" && set +a; }
if [[ -z "${ANTHROPIC_ZAI_AUTH_TOKEN:-}" && ! -f "$HOME/.balarc_zai" ]]; then
  die "No Z.AI key — set ANTHROPIC_ZAI_AUTH_TOKEN in $ROOT_DIR/.env or ~/.balarc_zai."
fi

total=6
step=0
next() { step=$((step + 1)); say "Step $step/$total: $*"; }

# The node VMs resolve DNS through dnsmasq on the vmnet gateway — the
# listener must be live BEFORE cluster create (kubeadm pulls images inside
# the VMs). Zone record sync happens later, in 20-gateway.
ensure_dns_listener || warn "proceeding without the VM DNS listener — cluster create may fail on image pulls"

next "cluster (v${K8S_VERSION}, shared image store)..."
bash "$ROOT_DIR/scripts/10-cluster.sh"
next "AgentGateway + *.internal DNS..."
bash "$ROOT_DIR/scripts/20-gateway.sh"
next "Agent Substrate platform (ate-system)..."
bash "$ROOT_DIR/scripts/25-substrate.sh"
next "kagent (substrate line + gateway LLM + kubernetes agent)..."
bash "$ROOT_DIR/scripts/30-kagent.sh"
next "baladengale site..."
bash "$ROOT_DIR/scripts/40-site.sh"
next "end-to-end validation..."
bash "$ROOT_DIR/scripts/35-validate.sh"

echo ""
say "All up:"
ok "kagent UI + API    https://kagent.${DOMAIN}"
ok "kagent CLI API     http://kagent-api.${DOMAIN}"
ok "kubernetes agent   on the substrate WorkerPool (validated end to end)"
ok "personal site      https://${SITE_HOST}.${DOMAIN}"
ok "cluster            ${CLUSTER_NAME} on kubernetes v${K8S_VERSION} (kubectl --context ${KUBE_CONTEXT})"

if [[ -z "$(dig +short "up-check.${DOMAIN}" @127.0.0.1 2>/dev/null)" ]]; then
  warn "DNS not answering for *.${DOMAIN} — run: make dns-install (one-time, sudo)"
fi
