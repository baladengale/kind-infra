#!/usr/bin/env bash
#
# Post-restart recovery — `make recover`.
#
# A host reboot (or `container system stop/start`) can leave the stack in
# three states, all healed here:
#   1. the container service is not running            (started)
#   2. node VMs not Ready yet                          (waited)
#   3. the ingress node VM IP changed -> *.internal
#      DNS zone stale                                  (sync_dns_zone)
#
# Idempotent — safe to run any time.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require kubectl container curl

if ! container system status >/dev/null 2>&1; then
  say "Apple container service not responding — starting it..."
  container system start >/dev/null
fi
ok "container service up"

cluster_exists || die "Cluster '${CLUSTER_NAME}' does not exist — run 'make all' first."

say "Waiting for the Kubernetes API and all nodes..."
for _ in $(seq 1 60); do
  kctl get nodes >/dev/null 2>&1 && break
  sleep 5
done
kctl wait --for=condition=Ready node --all --timeout=300s >/dev/null || true
# Capture-then-match, NOT `| grep -q`: grep exits early on a match, kubectl
# eats SIGPIPE, and pipefail turns the pipeline into a spurious failure.
nodes_out="$(kctl get nodes 2>/dev/null || true)"
[[ "$nodes_out" == *" Ready "* ]] || die "nodes never became Ready."
ok "nodes Ready"

sync_dns_zone || warn "DNS zone not synced — routes may resolve to a stale IP."

say "Probing routes..."
fail=0
# Echo the http code; 000 when curl got nothing. The response code and the
# exit status are kept separate: the gateway sometimes resets the connection
# right after serving (curl exits non-zero on a perfectly good 200).
probe_route() {
  local c
  c="$(curl -s --cacert "$ROOT_DIR/certs/rootCA.pem" -o /dev/null -w '%{http_code}' \
    --max-time 8 "$1" || true)"
  [[ -n "$c" ]] && echo "$c" || echo 000
}
for h in kagent "$SITE_HOST"; do
  code="$(probe_route "https://$h.${DOMAIN}/")"
  if [ "$code" = "200" ]; then
    ok "https://$h.${DOMAIN} -> $code"
  else
    warn "https://$h.${DOMAIN} -> $code"
    fail=1
  fi
done
# The controller serves MCP, not HTML — a protocol rejection (400/404) still
# proves the whole DNS -> gateway -> route -> controller chain works.
code="$(probe_route "https://kagent-api.${DOMAIN}/mcp")"
case "$code" in
  000) warn "https://kagent-api.${DOMAIN}/mcp -> $code"; fail=1 ;;
  *)   ok "https://kagent-api.${DOMAIN}/mcp -> $code (controller reachable, MCP validates the request)" ;;
esac

[ "$fail" = "0" ] && ok "recovery complete" || die "one or more routes unhealthy — see warnings above."
