#!/usr/bin/env bash
#
# Agent Substrate platform — `make substrate` / step 3 of `make all`.
#
# kagent's agent runtimes (Harnesses) execute as gVisor actors on the
# substrate platform: ate-api/controller/atelet/atenet in ate-system, the
# podcertificate signers, RustFS snapshots, and a dedicated postgres.
#
# Compared with the legacy flow (scripts/legacy/85-substrate.sh) this is
# simpler on two fronts:
#   - kubernetes 1.37 serves PodCertificateRequest + ClusterTrustBundle as
#     certificates.k8s.io/v1 (GA) — no feature-gate live-patching
#   - the cluster shares the Mac image store — no registry mirroring; every
#     image is pulled straight from ghcr inside the VMs
#
# Steps (mirrors the substrate CI sequence; idempotent):
#   1. namespaces ate-system + podcertificate-controller-system
#   2. kubectl-ate ${SUBSTRATE_VERSION} download (CA/JWT pool admin CLI)
#   3. substrate-podcert chart (no --wait — its signers need the pools)
#   4. bootstrap CA/JWT pools (created only when missing)
#   5. substrate-crds chart (--wait)
#   6. substrate chart, first pass without --wait (pods need actor-id +
#      postgres bootstrap below)
#   7. actor-id CA secret + ate-api authentication config
#   8. substrate postgres (dedicated, static PV, connection secrets)
#   9. substrate --reuse-values --wait convergence
#
# Modes: (none) install/upgrade · delete — uninstall the platform
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

ATE="${SUBSTRATE_ATE:-$ROOT_DIR/tools/kubectl-ate-v${SUBSTRATE_VERSION}}"

require kubectl helm curl openssl base64 jq container
cluster_exists || die "Cluster '${CLUSTER_NAME}' does not exist — run 'make create' first."

if [[ "${1:-}" = "delete" ]]; then
  say "Uninstalling substrate platform..."
  helm uninstall substrate substrate-crds substrate-podcert \
    --namespace "$SUBSTRATE_NS" --kube-context "$KUBE_CONTEXT" >/dev/null 2>&1 || true
  helm uninstall substrate-podcert --namespace "$PODCERT_NS" --kube-context "$KUBE_CONTEXT" >/dev/null 2>&1 || true
  ok "substrate platform removed (ate-system/podcert namespaces kept)"
  exit 0
fi

# 1. Namespaces first: the podcert signers mount pools that live in ate-system.
for ns in "$PODCERT_NS" "$SUBSTRATE_NS"; do
  kctl create namespace "$ns" --dry-run=client -o yaml | kctl apply -f - >/dev/null
done

# 2. kubectl-ate — the substrate admin CLI (pool bootstrap).
if [[ ! -x "$ATE" ]]; then
  mkdir -p "$(dirname "$ATE")"
  say "Downloading kubectl-ate v${SUBSTRATE_VERSION}..."
  curl -fsSL -o "$ATE" \
    "https://github.com/kagent-dev/substrate/releases/download/v${SUBSTRATE_VERSION}/kubectl-ate-$(uname -s | tr '[:upper:]' '[:lower:]')-$(uname -m | sed 's/x86_64/amd64/')" \
    || die "kubectl-ate download failed — see https://github.com/kagent-dev/substrate/releases"
  chmod +x "$ATE"
fi

# 3. Podcertificate signers. Install BEFORE the pools exist and without
#    --wait: the signers mount the pools created in step 4.
say "Installing substrate-podcert ${SUBSTRATE_VERSION} (certificate signers)..."
helm upgrade --install substrate-podcert \
  oci://ghcr.io/kagent-dev/substrate/helm/substrate-podcert --version "$SUBSTRATE_VERSION" \
  --namespace "$PODCERT_NS" --create-namespace \
  --kube-context "$KUBE_CONTEXT" --timeout 5m >/dev/null

# 4. CA/JWT pools (each created only when missing — regenerating would
#    invalidate every certificate already issued).
pool() { # <secret-ns> <secret> <ca|jwt> <name>
  local secret_ns="$1" secret="$2" kind="$3" name="$4" idflag="--ca-id=1"
  [[ "$kind" == "jwt" ]] && idflag="--key-id=1"
  kctl -n "$secret_ns" get secret "$secret" >/dev/null 2>&1 && return 0
  say "Creating pool secret ${secret}..."
  "$ATE" --context "$KUBE_CONTEXT" admin "make-${kind}-pool" "$idflag" \
    --name="$name" --secret-namespace="$secret_ns" >/dev/null
}
pool "$PODCERT_NS" service-dns-ca-pool ca service-dns-ca-pool
pool "$PODCERT_NS" pod-identity-ca-pool ca pod-identity-ca-pool
pool "$PODCERT_NS" postgres-ca-pool ca postgres-ca-pool
pool "$SUBSTRATE_NS" actor-id-jwt-pool jwt actor-id-jwt-pool
pool "$SUBSTRATE_NS" actor-id-ca-pool ca actor-id-ca-pool
pool "$SUBSTRATE_NS" egress-mitm-ca-pool ca egress-mitm-ca-pool

# 5. CRDs.
say "Installing substrate-crds ${SUBSTRATE_VERSION}..."
helm upgrade --install substrate-crds \
  oci://ghcr.io/kagent-dev/substrate/helm/substrate-crds --version "$SUBSTRATE_VERSION" \
  --namespace "$SUBSTRATE_NS" \
  --kube-context "$KUBE_CONTEXT" --wait --timeout 5m >/dev/null

# RustFS snapshot storage: the chart renders a 1Gi PVC with no StorageClass
# on the node image. Create its static PV first and bind the PVC when a
# previous install pass already created it.
ensure_worker_pv rustfs-data-pv 1Gi /var/local/rustfs-data 0
if kctl -n "$SUBSTRATE_NS" get pvc rustfs-data >/dev/null 2>&1; then
  bound="$(kctl -n "$SUBSTRATE_NS" get pvc rustfs-data -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [[ "$bound" != "Bound" ]]; then
    kctl -n "$SUBSTRATE_NS" patch pvc rustfs-data --type merge \
      -p '{"spec":{"volumeName":"rustfs-data-pv"}}' >/dev/null
  fi
fi

# 6. Platform. First pass without --wait: pods wait on the actor-id config +
#    postgres that steps 7-8 provide. The controller (kagent) authenticates
#    to ate-api with its ServiceDNS SPIFFE identity and must own the actor
#    templates it compiles — the same grant upstream's `kagent install` makes.
say "Installing substrate ${SUBSTRATE_VERSION} (ate-system)..."
# kagent 1.1.1 compiles ActorTemplates with snapshot_config.storage_location
# and golden_egress_policy — substrate rejects the CreateActorTemplate RPC
# with InvalidArgument (Agent stuck Ready=False/ActorTemplateRejected)
# unless these preview gates are on (api-server + controller + atelet).
# The atenet router denies ALL actor ingress unless the controller's SPIFFE
# identity is allow-listed (ingressAllowedSPIFFEIDs): sends then fail fast
# with "input was not accepted" (connection reset after mTLS handshake,
# zero bytes tunneled — the empty value renders a deny-all CEL allow rule).
helm upgrade --install substrate \
  oci://ghcr.io/kagent-dev/substrate/helm/substrate --version "$SUBSTRATE_VERSION" \
  --namespace "$SUBSTRATE_NS" \
  --kube-context "$KUBE_CONTEXT" --timeout 5m \
  --set atelet.gcpAuthForImagePulls=false \
  --set-json 'credentialProvider.namespacePolicies=[{"atespace":"kagent","allowedNamespaces":["kagent"]}]' \
  --set 'ateApi.authorization.bootstrapOwners[0]=spiffe://cluster.local/ns/kagent/sa/kagent-controller' \
  --set 'preview={GoldenEgressPolicy,PerTemplateSnapshotLocation}' \
  --set 'atenetRouter.ingressAllowedSPIFFEIDs={spiffe://cluster.local/ns/kagent/sa/kagent-controller}' \
  >/dev/null

# 7. Actor identity: the ate-system trust bundle from the actor-id CA pool +
#    the ate-api authentication config (validates k8s-issued JWTs).
say "Bootstrapping actor-id trust + authentication..."
ca_root="$(kctl -n "$SUBSTRATE_NS" get secret actor-id-ca-pool \
  -o jsonpath='{.data.pool}' | base64 --decode \
  | jq -r '.CAs[0].RootCertificateDER' | base64 --decode \
  | openssl x509 -inform der -outform pem)"
[[ -n "$ca_root" ]] || die "could not read the actor-id CA from secret actor-id-ca-pool"
kctl -n "$SUBSTRATE_NS" create secret generic actor-id-ca-certs \
  --from-literal=ca.crt="$ca_root" \
  --dry-run=client -o yaml | kctl apply -f - >/dev/null
kctl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ate-api-authentication
  namespace: $SUBSTRATE_NS
data:
  authentication.yaml: |
    jwtProviders:
    - name: kubernetes
      issuer: https://kubernetes.default.svc
      audiences: [api.ate-system.svc]
      certificateAuthorityFile: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
      discoveryTokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token
EOF

# 8. Substrate postgres (dedicated; the chart only consumes connection-string
#    secrets). uid 70 (postgres:18-ALPINE) needs a pre-chowned dir — see ensure_worker_pv.
say "Bootstrapping substrate postgres..."
ensure_worker_pv substrate-postgres-pv 1Gi /var/local/substrate-postgresql 70
if ! kctl -n "$SUBSTRATE_NS" get secret substrate-postgres-readwrite >/dev/null 2>&1 \
   || ! kctl -n "$SUBSTRATE_NS" get deploy substrate-postgres >/dev/null 2>&1; then
  pg_image="postgres:18-alpine@sha256:9a8afca54e7861fd90fab5fdf4c42477a6b1cb7d293595148e674e0a3181de15"
  owner_pw="$(openssl rand -hex 16)"
  rw_pw="$(openssl rand -hex 16)"
  pg_host="substrate-postgres.${SUBSTRATE_NS}.svc.cluster.local"
  kctl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: substrate-postgres-auth
  namespace: $SUBSTRATE_NS
type: Opaque
stringData:
  ownerPassword: "$owner_pw"
  readWritePassword: "$rw_pw"
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: substrate-postgres-data
  namespace: $SUBSTRATE_NS
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
  volumeName: substrate-postgres-pv
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: substrate-postgres
  namespace: $SUBSTRATE_NS
  labels: &spgLabels
    app: postgres
    app.kubernetes.io/name: substrate-postgres
    app.kubernetes.io/managed-by: kind-infra
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels: *spgLabels
  template:
    metadata:
      labels: *spgLabels
    spec:
      containers:
      - name: postgres
        image: "$pg_image"
        env:
        - name: POSTGRES_DB
          value: substrate
        - name: POSTGRES_USER
          value: substrate_owner_user
        - name: POSTGRES_PASSWORD
          valueFrom:
            secretKeyRef:
              name: substrate-postgres-auth
              key: ownerPassword
        ports:
        - name: postgres
          containerPort: 5432
        readinessProbe:
          exec:
            command: [sh, -c, 'pg_isready -U substrate_owner_user -d substrate']
          initialDelaySeconds: 5
          periodSeconds: 5
        resources:
          requests:
            cpu: 100m
            memory: 128Mi
          limits:
            cpu: "1"
            memory: 512Mi
        volumeMounts:
        - name: data
          mountPath: /var/lib/postgresql
        - name: init
          mountPath: /docker-entrypoint-initdb.d
          readOnly: true
      volumes:
      - name: data
        persistentVolumeClaim:
          claimName: substrate-postgres-data
      - name: init
        secret:
          secretName: substrate-postgres-init
---
apiVersion: v1
kind: Secret
metadata:
  name: substrate-postgres-init
  namespace: $SUBSTRATE_NS
type: Opaque
stringData:
  01-roles.sql: |
    CREATE ROLE substrate_owner NOLOGIN;
    CREATE ROLE substrate_readwrite NOLOGIN;
    CREATE ROLE substrate_owner_user LOGIN SUPERUSER PASSWORD '$owner_pw';
    CREATE ROLE substrate_readwrite_user LOGIN SUPERUSER PASSWORD '$rw_pw';
    GRANT substrate_owner TO substrate_owner_user;
    GRANT substrate_readwrite TO substrate_readwrite_user;
    ALTER DATABASE substrate OWNER TO substrate_owner;
    GRANT ALL ON DATABASE substrate TO substrate_readwrite;
    GRANT ALL ON SCHEMA public TO substrate_owner, substrate_readwrite;
    GRANT substrate_owner TO substrate_readwrite;
---
apiVersion: v1
kind: Service
metadata:
  name: substrate-postgres
  namespace: $SUBSTRATE_NS
spec:
  selector:
    app.kubernetes.io/name: substrate-postgres
  ports:
    - name: postgres
      port: 5432
      targetPort: 5432
EOF
  kctl -n "$SUBSTRATE_NS" create secret generic substrate-postgres-owner \
    --from-literal=ownerConnectionString="postgres://substrate_owner_user:${owner_pw}@${pg_host}:5432/substrate?sslmode=disable" \
    --dry-run=client -o yaml | kctl apply -f - >/dev/null
  kctl -n "$SUBSTRATE_NS" create secret generic substrate-postgres-readwrite \
    --from-literal=readWriteConnectionString="postgres://substrate_readwrite_user:${rw_pw}@${pg_host}:5432/substrate?sslmode=disable" \
    --dry-run=client -o yaml | kctl apply -f - >/dev/null
  kctl -n "$SUBSTRATE_NS" rollout status deploy/substrate-postgres --timeout=180s >/dev/null
else
  ok "substrate postgres + connection secrets already present"
fi

# Reconcile the login roles: docker-entrypoint runs the init SQL only on an
# EMPTY data directory — a pod replaced after a partial init (or an upgrade
# against an existing volume) would silently miss roles, and the api would
# retry "password authentication failed" forever.
say "Reconciling postgres login roles..."
# Pure-bash parse (no sed) — the connection strings look like
# postgres://user:password@host:5432/db?sslmode=disable
parse_pw() { # <namespace> <secret> <key>
  local conn tmp
  conn="$(kctl -n "$1" get secret "$2" -o "jsonpath={.data.$3}" | base64 --decode || true)"
  tmp="${conn#*://}"; tmp="${tmp%%@*}"; echo "${tmp#*:}"
}
ow_pw="$(parse_pw "$SUBSTRATE_NS" substrate-postgres-owner ownerConnectionString)"
rw_pw="$(parse_pw "$SUBSTRATE_NS" substrate-postgres-readwrite readWriteConnectionString)"
ensure_pg_role() { # <role> <password>
  kctl -n "$SUBSTRATE_NS" exec deploy/substrate-postgres -- \
    env PGPASSWORD="$2" psql -h 127.0.0.1 -U substrate_owner_user -d substrate -tAc \
    "SELECT 1 FROM pg_roles WHERE rolname='$1'" 2>/dev/null | grep -q 1 && return 0
  kctl -n "$SUBSTRATE_NS" exec deploy/substrate-postgres -- \
    env PGPASSWORD="$2" psql -h 127.0.0.1 -U substrate_owner_user -d substrate -c \
    "CREATE ROLE $1 LOGIN SUPERUSER PASSWORD '$2'" >/dev/null
}
ensure_pg_role substrate_owner_user "$ow_pw"
ensure_pg_role substrate_readwrite_user "$rw_pw"
# The NOLOGIN group roles may also be missing when the init SQL didn't run
# (secret mount race on first boot) — create them before the grants.
ensure_pg_group() { # <role>
  kctl -n "$SUBSTRATE_NS" exec deploy/substrate-postgres -- \
    psql -U substrate_owner_user -d substrate -tAc \
    "SELECT 1 FROM pg_roles WHERE rolname='$1'" 2>/dev/null | grep -q 1 && return 0
  kctl -n "$SUBSTRATE_NS" exec deploy/substrate-postgres -- \
    psql -U substrate_owner_user -d substrate -c "CREATE ROLE $1 NOLOGIN" >/dev/null
}
ensure_pg_group substrate_owner
ensure_pg_group substrate_readwrite
# The controller assumes the group roles after connecting (config.database.
# *.role) — the database itself and schema rights must belong to them, not
# just the logins. Idempotent; re-runs cover partial inits.
kubectl --context "$KUBE_CONTEXT" -n "$SUBSTRATE_NS" exec deploy/substrate-postgres -- \
  psql -U substrate_owner_user -d substrate -c \
  "ALTER DATABASE substrate OWNER TO substrate_owner;
   GRANT ALL ON DATABASE substrate TO substrate_readwrite;
   GRANT ALL ON SCHEMA public TO substrate_owner, substrate_readwrite;
   GRANT substrate_owner TO substrate_readwrite;" >/dev/null
ok "postgres login roles present"

# 9. Convergence: pools + trust + postgres all exist now — wait for real.
kctl -n "$PODCERT_NS" rollout status deploy/podcertificate-controller \
  --timeout=180s >/dev/null 2>&1 || true
say "Waiting for the substrate platform to converge..."
helm upgrade substrate oci://ghcr.io/kagent-dev/substrate/helm/substrate --version "$SUBSTRATE_VERSION" \
  --namespace "$SUBSTRATE_NS" \
  --kube-context "$KUBE_CONTEXT" --reuse-values --wait --timeout 10m >/dev/null

# 10. NetworkPolicy cleanup. The chart ships default-deny + per-component
#     policies, and this cluster's kindnet enforces them via an nftables
#     QUEUE whose userspace verdict agent does not consume reliably here —
#     pods in ate-system become unreachable (kubelet probes time out, the
#     api cannot reach postgres). The upstream chart assumes a cluster
#     without policy enforcement (stock kind). Remove the policies after
#     every install so the platform stays reachable; re-added by helm
#     upgrades and removed again by this step.
kctl -n "$SUBSTRATE_NS" delete networkpolicies --all >/dev/null 2>&1 || true
kctl -n "$PODCERT_NS" delete networkpolicies --all >/dev/null 2>&1 || true
# Restart the kindnet agents so each node rebuilds its nftables policy state
# from scratch — the queue verdict consumer wedges after policy churn and
# leaves stale pod-IP entries that blackhole traffic into ate-system.
kctl -n kube-system delete pod -l k8s-app=kindnet >/dev/null 2>&1 || true
sleep 10
# Recycle the api so it re-reads secrets and reconnects cleanly.
kctl -n "$SUBSTRATE_NS" rollout restart deploy/ate-api-server >/dev/null 2>&1 || true
kctl -n "$SUBSTRATE_NS" rollout status deploy/ate-api-server --timeout=300s >/dev/null
sweep_pod_connectivity "$SUBSTRATE_NS" "$PODCERT_NS"

ok "substrate platform installed in '${SUBSTRATE_NS}'"
kctl -n "$SUBSTRATE_NS" get pods 2>/dev/null | head -12 || true
