#!/usr/bin/env bash
#
# Post-restart recovery on the Apple container runtime — `make apple-recover`.
#
# A host reboot (or `container system stop/start`) can invalidate the stack
# in four known ways, all healed here:
#   1. the container service or the registry VM is not running
#      (10-create-cluster.sh revives both)
#   2. node VMs came back with the dead host-gateway resolver
#      (apple_fix_node_dns re-asserts the public-resolver fix)
#   3. the registry VM's IP changed -> Endpoints + node certs.d stale
#      (50-registry.sh sync)
#   4. the ingress node VM IP changed -> *.internal DNS zone stale
#      (sync_dns_zone)
#
# Everything is idempotent; safe to run any time. Route probes treat the
# best-effort extras (research/hub/strata) as warnings, core routes as fatal.
#
set -euo pipefail
# Exported: every numbered script re-sources common.sh, and a plain shell
# variable would not reach the child processes.
export CLUSTER_PROVIDER=apple
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require kubectl container curl

# 1. Container service.
if ! container system status >/dev/null 2>&1; then
  say "Apple container service not responding — starting it..."
  container system start >/dev/null
fi
ok "container service up"

cluster_exists || die "Cluster '${KIND_CLUSTER_NAME}' does not exist — run 'make apple-all' first."

# 2. Kubernetes API + nodes Ready (VM boots can take a moment after reboot).
say "Waiting for the Kubernetes API and all nodes..."
for _ in $(seq 1 60); do
  kctl get nodes >/dev/null 2>&1 && break
  sleep 5
done
kctl wait --for=condition=Ready node --all --timeout=300s >/dev/null || true
kctl get nodes 2>/dev/null | grep -q " Ready " || die "nodes never became Ready."
ok "nodes Ready"

# 3. Idempotent re-apply: registry VM revive + VM DNS fix + certs.d wiring +
#    ingress label + hosting ConfigMap.
bash "$ROOT_DIR/scripts/10-create-cluster.sh"

# 4. Registry Endpoints + node containerd wiring against the current IP.
bash "$ROOT_DIR/scripts/50-registry.sh" sync

# 5. *.internal zone -> current ingress node IP.
sync_dns_zone || warn "DNS zone not synced — routes may resolve to a stale IP."

# 6. Route probes: core routes must answer, extras may be down.
say "Probing routes..."
fail=0
for h in kagent kagent-api baladengale kind-registry; do
  code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 "https://$h.${DOMAIN}/" || echo 000)"
  if [ "$code" = "200" ]; then
    ok "https://$h.${DOMAIN} -> $code"
  else
    warn "https://$h.${DOMAIN} -> $code"
    fail=1
  fi
done
for h in research hub strata; do
  code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 8 "https://$h.${DOMAIN}/" || echo 000)"
  if [ "$code" = "200" ]; then
    ok "https://$h.${DOMAIN} -> $code"
  else
    warn "https://$h.${DOMAIN} -> $code (best-effort route — run its deploy step if wanted)"
  fi
done

[ "$fail" = "0" ] && ok "recovery complete" || die "one or more core routes unhealthy — see warnings above."
