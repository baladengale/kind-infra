#!/usr/bin/env bash
#
# One-time machine DNS wiring — `make dns-install` (sudo required once).
#
# Installs dnsmasq (Homebrew) and points macOS's *.${DOMAIN} zone at it via
# /etc/resolver. The zone's A record is written by sync_dns_zone
# (scripts/common.sh) when the gateway comes up — this script only installs
# the plumbing.
#
# dnsmasq also listens on the Apple container vmnet gateway (192.168.64.1):
# the node VMs' default resolver is exactly that address, so cluster VMs
# resolve DNS without any per-node patching.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

[[ "$(uname -s)" = "Darwin" ]] || die "DNS install is macOS-only."
[[ $EUID -eq 0 ]] && die "Run as your normal user (sudo is prompted only where needed)."
[[ "$DOMAIN" != "local" ]] || die "Refusing .local — macOS reserves it for Bonjour/mDNS."

command -v brew >/dev/null 2>&1 || die "Homebrew not found — install from https://brew.sh"
BREW_PREFIX="$(brew --prefix)"
DNSMASQ_CONF="$BREW_PREFIX/etc/dnsmasq.conf"
DNSMASQ_D="$BREW_PREFIX/etc/dnsmasq.d"

command -v dnsmasq >/dev/null 2>&1 || { say "Installing dnsmasq (brew)..."; brew install dnsmasq; }
mkdir -p "$DNSMASQ_D"
touch "$DNSMASQ_CONF"
grep -qE "^conf-dir=${DNSMASQ_D}" "$DNSMASQ_CONF" 2>/dev/null || \
  printf "\n# kind-infra: drop-in directory\nconf-dir=%s\n" "$DNSMASQ_D" >> "$DNSMASQ_CONF"

say "Pointing macOS at dnsmasq for *.${DOMAIN} (sudo required)..."
sudo mkdir -p /etc/resolver
echo "nameserver 127.0.0.1" | sudo tee "/etc/resolver/${DOMAIN}" >/dev/null
sudo dscacheutil -flushcache
sudo killall -HUP mDNSResponder 2>/dev/null || true

# dnsmasq drop-in: pure wildcard bind. On macOS a non-root process cannot
# bind port 53 on specific addresses (even 127.0.0.1:53) — only the wildcard
# works, and any --interface/--except-interface/--listen-address option
# switches dnsmasq into per-address binding mode and kills it. Wildcard
# covers loopback + the Apple vmnet gateway (192.168.64.1) so cluster VMs
# resolve with their default config; it also answers on the LAN uplink
# (the trade-off for a passwordless user-level DNS service).
# sync_dns_zone fills in the zone A record when the gateway is up.
if grep -q "^local=/${DOMAIN}/" "$DNSMASQ_D/kind-infra.conf" 2>/dev/null \
   && brew services list 2>/dev/null | awk '{print $1, $2}' | grep -qx "dnsmasq started"; then
  ok "dnsmasq already serving *.${DOMAIN}"
else
  say "Writing dnsmasq drop-in (pure wildcard bind)..."
  {
    printf '# Managed by kind-infra (scripts/40-dns-install.sh + sync_dns_zone)\n'
    printf '# Pure wildcard bind — do NOT add listen-address/bind-interfaces/\n'
    printf '# except-interface here: per-address port-53 binds are EACCES for\n'
    printf '# non-root on macOS, and those options switch dnsmasq to that mode.\n'
    printf '# Covers 127.0.0.1 + the vmnet gateway (%s) for cluster VM DNS.\n' "$VMNET_GW"
    printf 'local=/%s/\n' "$DOMAIN"
  } > "${DNSMASQ_D}/kind-infra.conf"
  brew services restart dnsmasq >/dev/null || brew services start dnsmasq >/dev/null
fi

for _ in $(seq 1 10); do
  dig +short "${DOMAIN}" @127.0.0.1 >/dev/null 2>&1 && break
  sleep 1
done
dig +short "${DOMAIN}" @127.0.0.1 >/dev/null 2>&1 \
  || die "dnsmasq not answering on 127.0.0.1:53 — check 'brew services info dnsmasq' and 'sudo lsof -i :53'"
ok "dnsmasq serving *.${DOMAIN} (zone record synced when the gateway is up)"

sys_ip="$(dscacheutil -q host -a name "test.${DOMAIN}" | awk '/^ip_address/ {print $2}')"
if [[ -n "$sys_ip" ]]; then
  ok "System resolves test.${DOMAIN} -> ${sys_ip}"
else
  warn "System resolver not returning it yet — run:"
  warn "  sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder"
fi

echo
echo "Done. Bring the stack up with: make all"
