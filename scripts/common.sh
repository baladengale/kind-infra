#!/usr/bin/env bash
#
# Shared helpers for the local Apple container stack.
# Sourced by the numbered scripts — not executed directly.
#
# Apple container (github.com/apple/container) only: the cluster is a
# `container cluster create` VM-per-node Kubernetes, the runtime CLI is
# `container`, and the gateway is reached via the ingress node VM's IP
# (*.internal DNS points there — Apple container cannot publish ports).
#
# All values can be overridden via environment variables.

CLUSTER_NAME=${CLUSTER_NAME:-kagent}
K8S_VERSION=${K8S_VERSION:-1.37.0}          # kindest/node tag (container cluster node image)
CLUSTER_WORKERS=${CLUSTER_WORKERS:-count=2}
# Hostnames look like <name>.$DOMAIN — e.g. kagent.internal. Do NOT use
# "local": macOS reserves it for Bonjour/mDNS and /etc/resolver is unreliable.
DOMAIN=${DOMAIN:-internal}
# Gateway layer (AgentGateway, Gateway API)
GWAPI_VERSION=${GWAPI_VERSION:-1.6.0}
AGW_VERSION=${AGW_VERSION:-0.0.0-latest-dev}
GW_NS=${GW_NS:-agentgateway-system}
GW_NAME=${GW_NAME:-kind-infra}
# kagent (substrate line) + the substrate platform it runs on
KAGENT_NS=${KAGENT_NS:-kagent}
SUBSTRATE_NS=${SUBSTRATE_NS:-ate-system}
PODCERT_NS=${PODCERT_NS:-podcertificate-controller-system}
KAGENT_VERSION=${KAGENT_VERSION:-1.1.1}            # helm chart tag (release assets)
SUBSTRATE_VERSION=${SUBSTRATE_VERSION:-1.1.0}      # substrate platform + worker image tag
SUBSTRATE_CHART_DIR=${SUBSTRATE_CHART_DIR:-"$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/../apple-container-install/charts"}
SUBSTRATE_WORKER_IMAGE=${SUBSTRATE_WORKER_IMAGE:-ghcr.io/kagent-dev/substrate/ateworker-gvisor:v${SUBSTRATE_VERSION}}
KAGENT_CHART_TGZ=${KAGENT_CHART_TGZ:-$SUBSTRATE_CHART_DIR/kagent-${KAGENT_VERSION}.tgz}
KAGENT_CRDS_TGZ=${KAGENT_CRDS_TGZ:-$SUBSTRATE_CHART_DIR/kagent-crds-${KAGENT_VERSION}.tgz}
# Apple container's default vmnet network gateway — the Mac's IP as seen
# from the node VMs. dnsmasq listens here so the VMs resolve DNS at all.
VMNET_GW=${VMNET_GW:-192.168.64.1}
# baladengale site
SITE_DIR=${SITE_DIR:-"$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/../baladengale.github.io"}
SITE_NS=${SITE_NS:-baladengale}
SITE_NAME=${SITE_NAME:-baladengale-site}
SITE_HOST=${SITE_HOST:-baladengale}

KUBE_CONTEXT=${KUBE_CONTEXT:-$CLUSTER_NAME}

export ENVSUBST=${ENVSUBST:-$(command -v envsubst || echo /opt/homebrew/opt/gettext/bin/envsubst)}
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

say()  { printf '\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m ✓  %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m !  %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m ✗  %s\033[0m\n' "$*" >&2; exit 1; }

require() {
  local missing=()
  local t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  ((${#missing[@]})) && die "Missing dependencies: ${missing[*]} (install and re-run)."
  return 0
}

cluster_exists() {
  container cluster list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$CLUSTER_NAME"
}

# kubectl for this cluster. Falls back to the ambient context when ours is
# not in the effective kubeconfig (e.g. under temporary test kubeconfigs).
kctl() {
  if kubectl config get-contexts -o name 2>/dev/null | grep -qx "$KUBE_CONTEXT"; then
    kubectl --context "$KUBE_CONTEXT" "$@"
  else
    kubectl "$@"
  fi
}

apply_manifest() { kctl apply -f "$ROOT_DIR/manifests/$1" >/dev/null; }

# Static hostPath PV on the first worker, with the dir pre-created inside the
# node VM (the node images ship no StorageClass, and a root-owned dir breaks
# postgres uid 999). Idempotent. Callers pair it with a PVC of the same size.
ensure_worker_pv() { # <pv-name> <size> <host-path> <uid>
  # uid=0 means "any user may write" — chmod 777 (the caller doesn't know the
  # image's uid; RustFS e.g. runs non-root). Any other uid is chowned.
  local name="$1" size="$2" path="$3" uid="$4"
  local node
  node="$(kctl get nodes -o json | jq -r '
    [.items[] | select((.metadata.labels | has("node-role.kubernetes.io/control-plane")) | not)
     | .metadata.name][0] // empty')"
  [[ -n "$node" ]] || die "no worker node for storage"
  container exec "$node" mkdir -p "$path"
  if [[ "$uid" == "0" ]]; then
    container exec "$node" chmod 777 "$path"
  else
    container exec "$node" chown -R "$uid:$uid" "$path"
  fi
  kctl get pv "$name" >/dev/null 2>&1 && return 0
  say "Creating static hostPath PV ${name} (${size} on ${node}:${path})..."
  kctl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolume
metadata:
  name: ${name}
spec:
  accessModes: ["ReadWriteOnce"]
  capacity:
    storage: ${size}
  persistentVolumeReclaimPolicy: Retain
  hostPath:
    path: ${path}
    type: DirectoryOrCreate
  nodeAffinity:
    required:
      nodeSelectorTerms:
      - matchExpressions:
        - key: kubernetes.io/hostname
          operator: In
          values: ["${node}"]
EOF
}

# The node the gateway proxy pins itself to (labeled by 10-cluster.sh).
ingress_node_ip() {
  kctl get node -l ingress-ready=true \
    -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null || true
}

# Write the dnsmasq drop-in. Two macOS constraints shape this:
#   1. dnsmasq CANNOT run as a normal user: it binds port 53 per-address and
#      any port-53 bind is EACCES for non-root (even 127.0.0.1:53). It must
#      be started with `sudo brew services start dnsmasq` (root LaunchDaemon
#      — which also brings VM DNS up at boot, before login); it then drops
#      to `nobody` after binding.
#   2. dnsmasq never re-reads address= lines at runtime — the zone IP needs
#      a restart (one sudo line, see sync_dns_zone).
# No listen-address/bind-interfaces/except-interface options: they only
# change bind semantics, and per-address binds are what root already allows.
# zone_ip may be empty → keep the previous answer (or 127.0.0.1).
_write_dnsmasq_conf() {
  local zone_ip="$1" conf prev
  conf="$(brew --prefix 2>/dev/null)/etc/dnsmasq.d/kind-infra.conf"
  prev="$(grep -oE "^address=/${DOMAIN}/.*$" "$conf" 2>/dev/null | awk -F/ '{print $3}' | tail -1)"
  {
    printf '# Managed by kind-infra (scripts/40-dns-install.sh + sync_dns_zone)\n'
    printf '# Covers 127.0.0.1 + the vmnet gateway (%s) for cluster VM DNS.\n' "$VMNET_GW"
    printf '# Run dnsmasq as a root LaunchDaemon: sudo brew services start dnsmasq\n'
    printf 'local=/%s/\n' "$DOMAIN"
    printf 'address=/%s/%s\n' "$DOMAIN" "${zone_ip:-${prev:-127.0.0.1}}"
  } > "$conf"
  brew services restart dnsmasq >/dev/null 2>&1 || brew services start dnsmasq >/dev/null 2>&1 || true
}

dns_running() {
  pgrep -x dnsmasq >/dev/null 2>&1 \
    && dig +short example.com @127.0.0.1 >/dev/null 2>&1
}

# Activate dnsmasq for the cluster VMs BEFORE the cluster exists (kubeadm
# inside the node VMs needs working DNS for its image pulls).
# /etc/resolver/${DOMAIN} (installed once by `make dns-install`, sudo) must
# exist for host-side name resolution to reach dnsmasq.
ensure_dns_listener() {
  [[ -f "/etc/resolver/$DOMAIN" ]] || {
    warn "/etc/resolver/${DOMAIN} missing — run 'make dns-install' once (needs sudo)."
    return 1
  }
  if dns_running; then
    return 0  # already serving
  fi
  say "Configuring dnsmasq for *.${DOMAIN} + cluster VM DNS..."
  _write_dnsmasq_conf ""
  sleep 2
  if dns_running; then
    ok "dnsmasq up — cluster VMs resolve via ${VMNET_GW}"
  else
    warn "dnsmasq is not running — it must start as root to bind port 53. Run:"
    warn "  sudo brew services restart dnsmasq"
    return 1
  fi
}

# Point the *.${DOMAIN} dnsmasq zone at the ingress node VM (after
# 20-gateway). dnsmasq needs a restart to re-read the record, and a
# root-started instance needs the restart to be root too — this prints the
# exact sudo line when that is the case.
sync_dns_zone() {
  local ip got
  if [[ ! -f "/etc/resolver/$DOMAIN" ]]; then
    warn "/etc/resolver/${DOMAIN} missing — run 'make dns-install' once (needs sudo)."
    return 1
  fi
  ip="$(ingress_node_ip)"
  if [[ -z "$ip" ]]; then
    warn "No ingress-ready node yet — zone stays at its previous answer; re-run after 20-gateway."
    return 1
  fi
  local conf
  conf="$(brew --prefix 2>/dev/null)/etc/dnsmasq.d/kind-infra.conf"
  if grep -q "^address=/${DOMAIN}/${ip}\$" "$conf" 2>/dev/null \
     && [[ "$(dig +short "$DOMAIN" @127.0.0.1 2>/dev/null | head -1 || true)" == "$ip" ]]; then
    return 0  # already correct, on disk AND in the running process
  fi
  say "Pointing *.${DOMAIN} at ${ip} (dnsmasq)..."
  _write_dnsmasq_conf "$ip"
  for _ in 1 2 3 4 5; do
    got="$(dig +short "$DOMAIN" @127.0.0.1 2>/dev/null | head -1 || true)"
    [[ "$got" == "$ip" ]] && { ok "*.${DOMAIN} -> ${ip} (cluster VMs resolve via ${VMNET_GW})"; return 0; }
    sleep 1
  done
  if dns_running; then
    warn "dnsmasq answered '${got:-none}' instead of ${ip} — the running instance needs a root restart. Run:"
    warn "  sudo brew services restart dnsmasq"
  else
    warn "dnsmasq is not running. Start it as root (binds port 53, also starts at boot):"
    warn "  sudo brew services start dnsmasq"
  fi
  return 1
}

# Recycle pods that arrived with dead pod networking. Under pod churn the
# kindnet CNI occasionally wires a pod's veth dead (node cannot reach the
# pod IP, the pod cannot reach anything); deleting the pod gives it a fresh
# netns, which fixes it. From each node, dial every local Running pod on its
# declared TCP ports; a pod where ALL ports fail is recycled. Two rounds.
sweep_pod_connectivity() { # <namespace>...
  local round ns pod node ip bad ports p cmd
  local -a nss=("$@")
  [[ ${#nss[@]} -eq 0 ]] && return 0
  for round in 1 2; do
    bad=0
    while IFS=$'\t' read -r ns pod node ip ports; do
      [[ -n "$ns" && -n "$pod" && -n "$node" && -n "$ip" && -n "$ports" ]] || continue
      cmd="ok=0;"
      for p in $ports; do
        cmd+="(echo > /dev/tcp/$ip/$p) 2>/dev/null && ok=1;"
      done
      cmd+='[ "$ok" = 1 ] || exit 9'
      if ! container exec "$node" sh -c "$cmd" >/dev/null 2>&1; then
        say "Recycling $ns/$pod (dead pod networking on $node)..."
        kctl -n "$ns" delete pod "$pod" --wait=false >/dev/null 2>&1 || true
        bad=1
      fi
    done < <(kctl get pods -A -o json 2>/dev/null | jq -r --arg nss "$(IFS=,; echo "${nss[*]}")" '
      .items[]
      | select(.status.phase == "Running")
      | select(.spec.nodeName != null)
      | select(.metadata.namespace == ($nss | split(",")[]))
      | select(.metadata.deletionTimestamp == null)
      | [.metadata.namespace, .metadata.name, .spec.nodeName, .status.podIP,
         ([.spec.containers[].ports[]? | ((.protocol // "TCP") == "TCP") | .containerPort] | unique | join(" "))]
      | @tsv')
    [[ "$bad" = 0 ]] && break
    sleep 20
  done
}

# Regenerate the gateway TLS cert when the registered hostnames are missing
# from its SANs (strict macOS clients don't match bare-suffix wildcards).
# Updates the TLS secret and restarts the proxy only when the cert changed.
refresh_gateway_cert() {
  local cert_dir="$ROOT_DIR/certs"
  local cert_file="$cert_dir/_wildcard.${DOMAIN}.pem"
  local key_file="$cert_dir/_wildcard.${DOMAIN}-key.pem"
  mkdir -p "$cert_dir"

  [[ -f "$cert_dir/rootCA.pem" ]] || cp "$(mkcert -CAROOT)/rootCA.pem" "$cert_dir/rootCA.pem"

  local -a sans=("*.${DOMAIN}" "kagent.${DOMAIN}" "${SITE_HOST}.${DOMAIN}")
  local h
  while IFS= read -r h; do
    [[ -n "$h" ]] && sans+=("$h")
  done < <(kctl get httproute -A -o json 2>/dev/null \
    | jq -r '.items[].spec.hostnames[]?' | sort -u)

  local want have
  want="$(printf '%s\n' "${sans[@]}" | sort -u)"
  if [[ -f "$cert_file" ]]; then
    have="$(openssl x509 -in "$cert_file" -noout -ext subjectAltName 2>/dev/null \
      | grep -o 'DNS:[^ ,]*' | sed 's/^DNS://' | sort -u)"
  fi

  if [[ "$want" != "${have:-}" ]]; then
    say "Issuing certificate for: ${sans[*]}"
    (cd "$cert_dir" && mkcert --cert-file "$cert_file" --key-file "$key_file" "${sans[@]}" >/dev/null)
  fi

  local fp_file fp_secret
  fp_file="$(openssl x509 -in "$cert_file" -noout -fingerprint 2>/dev/null || true)"
  fp_secret="$(kctl -n "$GW_NS" get secret kind-infra-wildcard \
    -o jsonpath='{.data.tls\.crt}' 2>/dev/null | base64 -d 2>/dev/null \
    | openssl x509 -noout -fingerprint 2>/dev/null || true)"

  if [[ "$fp_file" != "$fp_secret" ]]; then
    kctl -n "$GW_NS" create secret tls kind-infra-wildcard \
      --cert "$cert_file" --key "$key_file" \
      --dry-run=client -o yaml | kctl apply -f - >/dev/null
    if kctl -n "$GW_NS" get deploy "$GW_NAME" >/dev/null 2>&1; then
      say "Restarting proxy to pick up the new certificate..."
      kctl -n "$GW_NS" rollout restart deploy "$GW_NAME"
      kctl -n "$GW_NS" rollout status deploy "$GW_NAME" --timeout=180s
    fi
  fi
}
