#!/usr/bin/env bash
#
# kagent (substrate line) — `make kagent` / step 4 of `make all`.
#
# Installs kagent ${KAGENT_VERSION} from the release-asset chart tarballs and
# wires it to the substrate platform (25-substrate.sh):
#
#   1. kagent postgres (dedicated; the chart consumes connection-string
#      secrets, it does not bundle a database)
#   2. secret kagent-anthropic — the real Z.AI key, used directly by the
#      controller (no gateway hop for LLM traffic)
#   3. helm upgrade -i kagent-crds + kagent:
#      - providers.default=anthropic -> glm-5.3-flash direct at Z.AI
#        (providers.anthropic.config.baseUrl, chart-native — no custom YAML)
#      - substrateWorkerPool.create=true (workers pull the gVisor image from
#        ghcr; pre-pulled on the Mac so the shared image store has it)
#      - harnesses enabled (kagent-default Harness for the worker pool)
#      - examples.enabled=false — NO example agents (argo/cilium/istio/...);
#        exactly one agent is deployed in step 5
#   4. routes kagent.internal (UI) + kagent-api.internal (API), cert refresh
#   5. a single `kubernetes` Agent on the kagent-default Harness
#      (manifests/kagent-k8s-agent.yaml)
#
# Modes: (none) install/upgrade · delete — uninstall kagent
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

require kubectl helm container jq openssl
cluster_exists || die "Cluster '${CLUSTER_NAME}' does not exist — run 'make create' first."
kctl get ns "$SUBSTRATE_NS" >/dev/null 2>&1 \
  || die "substrate not installed — run 'bash scripts/25-substrate.sh' first."

if [[ "${1:-}" = "delete" ]]; then
  say "Uninstalling kagent..."
  kctl -n "$GW_NS" delete httproute kagent kagent-api --ignore-not-found >/dev/null 2>&1 || true
  helm uninstall kagent kagent-crds --namespace "$KAGENT_NS" --kube-context "$KUBE_CONTEXT" >/dev/null 2>&1 || true
  ok "kagent removed (postgres PVs retained)"
  exit 0
fi

[[ -f "$KAGENT_CRDS_TGZ" ]] || {
  mkdir -p "$(dirname "$KAGENT_CRDS_TGZ")"
  say "Downloading kagent-crds ${KAGENT_VERSION} chart..."
  curl -fsSL -o "$KAGENT_CRDS_TGZ" \
    "https://github.com/kagent-dev/kagent/releases/download/v${KAGENT_VERSION}/kagent-crds-${KAGENT_VERSION}.tgz" \
    || die "chart download failed — check https://github.com/kagent-dev/kagent/releases"
}
[[ -f "$KAGENT_CHART_TGZ" ]] || {
  mkdir -p "$(dirname "$KAGENT_CHART_TGZ")"
  say "Downloading kagent ${KAGENT_VERSION} chart..."
  curl -fsSL -o "$KAGENT_CHART_TGZ" \
    "https://github.com/kagent-dev/kagent/releases/download/v${KAGENT_VERSION}/kagent-${KAGENT_VERSION}.tgz" \
    || die "chart download failed — check https://github.com/kagent-dev/kagent/releases"
}

# 1. kagent postgres (uid 70 — postgres:18-ALPINE; pre-chowned dir, static
#    PV; the chart's database.*.role names match the init SQL below).
say "Bootstrapping kagent postgres..."
ensure_worker_pv kagent-postgresql-pv 1Gi /var/local/kagent-postgresql 70

# 2. kagent postgres (uid 999 — pre-chowned dir, static PV; the chart's
#    database.*.role names match the init SQL below).
say "Bootstrapping kagent postgres..."
ensure_worker_pv kagent-postgresql-pv 1Gi /var/local/kagent-postgresql 70
if ! kctl -n "$KAGENT_NS" get secret kagent-postgres-readwrite >/dev/null 2>&1 \
   || ! kctl -n "$KAGENT_NS" get deploy kagent-postgresql >/dev/null 2>&1; then
  pg_image="postgres:18-alpine@sha256:9a8afca54e7861fd90fab5fdf4c42477a6b1cb7d293595148e674e0a3181de15"
  owner_pw="$(openssl rand -hex 16)"
  rw_pw="$(openssl rand -hex 16)"
  pg_host="kagent-postgresql.${KAGENT_NS}.svc.cluster.local"
  kctl create namespace "$KAGENT_NS" --dry-run=client -o yaml | kctl apply -f - >/dev/null
  kctl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: kagent-postgres-auth
  namespace: $KAGENT_NS
type: Opaque
stringData:
  ownerPassword: "$owner_pw"
  readWritePassword: "$rw_pw"
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: kagent-postgresql
  namespace: $KAGENT_NS
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
  volumeName: kagent-postgresql-pv
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: kagent-postgresql
  namespace: $KAGENT_NS
  labels: &kpgLabels
    app.kubernetes.io/name: kagent-postgresql
    app.kubernetes.io/component: database
    app.kubernetes.io/managed-by: kind-infra
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels: *kpgLabels
  template:
    metadata:
      labels: *kpgLabels
    spec:
      containers:
      - name: postgres
        image: "$pg_image"
        env:
        - name: POSTGRES_DB
          value: kagent
        - name: POSTGRES_USER
          value: kagent_owner_user
        - name: POSTGRES_PASSWORD
          valueFrom:
            secretKeyRef:
              name: kagent-postgres-auth
              key: ownerPassword
        ports:
        - name: postgres
          containerPort: 5432
        readinessProbe:
          exec:
            command: [sh, -c, 'pg_isready -U kagent_owner_user -d kagent']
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
          # postgres 18+ images keep data in /var/lib/postgresql/<major>/
          mountPath: /var/lib/postgresql
      volumes:
      - name: data
        persistentVolumeClaim:
          claimName: kagent-postgresql
---
apiVersion: v1
kind: Secret
metadata:
  name: kagent-postgres-init
  namespace: $KAGENT_NS
type: Opaque
stringData:
  # initdb runs once on the empty volume. The controller SET ROLEs to the
  # kagent_owner / kagent_readwrite group roles (chart's database.*.role);
  # the owner group must own the database or migrations can't create schemas.
  01-roles.sql: |
    CREATE ROLE kagent_owner NOLOGIN;
    CREATE ROLE kagent_readwrite NOLOGIN;
    CREATE ROLE kagent_owner_user LOGIN SUPERUSER PASSWORD '$owner_pw';
    CREATE ROLE kagent_readwrite_user LOGIN SUPERUSER PASSWORD '$rw_pw';
    GRANT kagent_owner TO kagent_owner_user;
    GRANT kagent_readwrite TO kagent_readwrite_user;
    ALTER DATABASE kagent OWNER TO kagent_owner;
    GRANT ALL ON DATABASE kagent TO kagent_readwrite;
    GRANT ALL ON SCHEMA public TO kagent_owner, kagent_readwrite;
    GRANT kagent_owner TO kagent_readwrite;
---
apiVersion: v1
kind: Service
metadata:
  name: kagent-postgresql
  namespace: $KAGENT_NS
spec:
  selector:
    app.kubernetes.io/name: kagent-postgresql
  ports:
    - name: postgres
      port: 5432
      targetPort: 5432
EOF
  kctl -n "$KAGENT_NS" create secret generic kagent-postgres-owner \
    --from-literal=ownerConnectionString="postgres://kagent_owner_user:${owner_pw}@${pg_host}:5432/kagent?sslmode=disable" \
    --dry-run=client -o yaml | kctl apply -f - >/dev/null
  kctl -n "$KAGENT_NS" create secret generic kagent-postgres-readwrite \
    --from-literal=readWriteConnectionString="postgres://kagent_readwrite_user:${rw_pw}@${pg_host}:5432/kagent?sslmode=disable" \
    --dry-run=client -o yaml | kctl apply -f - >/dev/null
  kctl -n "$KAGENT_NS" rollout status deploy/kagent-postgresql --timeout=180s >/dev/null
else
  ok "kagent postgres + connection secrets already present"
fi

# Reconcile the login roles (the init SQL runs only on an EMPTY data
# directory — a replaced pod after a partial init would silently miss roles
# and the controller would fail auth forever; same pattern as 25-substrate).
say "Reconciling kagent postgres login roles..."
# Pure-bash parse (no sed) — see the same helper in 25-substrate.sh.
parse_pw() { # <namespace> <secret> <key>
  local conn tmp
  conn="$(kctl -n "$1" get secret "$2" -o "jsonpath={.data.$3}" | base64 --decode || true)"
  tmp="${conn#*://}"; tmp="${tmp%%@*}"; echo "${tmp#*:}"
}
ow_pw="$(parse_pw "$KAGENT_NS" kagent-postgres-owner ownerConnectionString)"
rw_pw="$(parse_pw "$KAGENT_NS" kagent-postgres-readwrite readWriteConnectionString)"
ensure_pg_role() { # <role> <password>
  kctl -n "$KAGENT_NS" exec deploy/kagent-postgresql -- \
    env PGPASSWORD="$2" psql -h 127.0.0.1 -U kagent_owner_user -d kagent -tAc \
    "SELECT 1 FROM pg_roles WHERE rolname='$1'" 2>/dev/null | grep -q 1 && return 0
  kctl -n "$KAGENT_NS" exec deploy/kagent-postgresql -- \
    env PGPASSWORD="$2" psql -h 127.0.0.1 -U kagent_owner_user -d kagent -c \
    "CREATE ROLE $1 LOGIN SUPERUSER PASSWORD '$2'" >/dev/null
}
ensure_pg_role kagent_owner_user "$ow_pw"
ensure_pg_role kagent_readwrite_user "$rw_pw"
# The NOLOGIN group roles may also be missing when the init SQL didn't run
# (secret mount race on first boot) — create them before the grants.
ensure_pg_group() { # <role>
  kctl -n "$KAGENT_NS" exec deploy/kagent-postgresql -- \
    psql -U kagent_owner_user -d kagent -tAc \
    "SELECT 1 FROM pg_roles WHERE rolname='$1'" 2>/dev/null | grep -q 1 && return 0
  kctl -n "$KAGENT_NS" exec deploy/kagent-postgresql -- \
    psql -U kagent_owner_user -d kagent -c "CREATE ROLE $1 NOLOGIN" >/dev/null
}
ensure_pg_group kagent_owner
ensure_pg_group kagent_readwrite
# The controller assumes the group roles after connecting (config.database.
# *.role) — the database + schema rights must belong to them. Idempotent.
kubectl --context "$KUBE_CONTEXT" -n "$KAGENT_NS" exec deploy/kagent-postgresql -- \
  psql -U kagent_owner_user -d kagent -c \
  "ALTER DATABASE kagent OWNER TO kagent_owner;
   GRANT ALL ON DATABASE kagent TO kagent_readwrite;
   GRANT ALL ON SCHEMA public TO kagent_owner, kagent_readwrite;
   GRANT kagent_owner TO kagent_readwrite;" >/dev/null
ok "kagent postgres login roles present"

# 3. The model key — the real Z.AI key, used directly by the controller
#    (chart-native: providers.anthropic.baseUrl points straight at Z.AI).
say "Reading the Z.AI key..."
zai_key="${ANTHROPIC_ZAI_AUTH_TOKEN:-}"
if [[ -z "$zai_key" && -f "$HOME/.balarc_zai" ]]; then
  zai_key="$(grep -E '^export ANTHROPIC_AUTH_TOKEN=' "$HOME/.balarc_zai" | head -1 \
    | sed 's/^export ANTHROPIC_AUTH_TOKEN=//' | sed "s/^[\"']//;s/[\"']$//")"
fi
[[ -n "$zai_key" ]] || die "No Z.AI key — set ANTHROPIC_ZAI_AUTH_TOKEN in .env or ~/.balarc_zai."
say "Creating secret kagent-anthropic..."
kctl -n "$KAGENT_NS" create secret generic kagent-anthropic \
  --from-literal=ANTHROPIC_API_KEY="$zai_key" \
  --dry-run=client -o yaml | kctl apply -f - >/dev/null

# Pull the gVisor worker image on the Mac — the shared image store makes it
# visible to the node VMs, so the WorkerPool pod doesn't wait on ghcr.
say "Pre-pulling the substrate worker image (${SUBSTRATE_WORKER_IMAGE##*/})..."
container image inspect "$SUBSTRATE_WORKER_IMAGE" >/dev/null 2>&1 \
  || container image pull --platform linux/arm64 "$SUBSTRATE_WORKER_IMAGE" >/dev/null

# 4. CRDs + chart. The model secret must exist before agents compile.
say "Installing kagent CRDs v${KAGENT_VERSION}..."
helm upgrade --install kagent-crds "$KAGENT_CRDS_TGZ" \
  --namespace "$KAGENT_NS" --create-namespace \
  --kube-context "$KUBE_CONTEXT" >/dev/null
say "Installing kagent v${KAGENT_VERSION} (substrate + gateway LLM, no example agents)..."
helm upgrade --install kagent "$KAGENT_CHART_TGZ" \
  --namespace "$KAGENT_NS" \
  --kube-context "$KUBE_CONTEXT" \
  --timeout 15m \
  --set providers.default=anthropic \
  --set providers.anthropic.provider=Anthropic \
  --set providers.anthropic.model=glm-5.3-flash \
  --set providers.anthropic.apiKeySecretRef=kagent-anthropic \
  --set providers.anthropic.apiKeySecretKey=ANTHROPIC_API_KEY \
  --set providers.anthropic.config.baseUrl=https://api.z.ai/api/anthropic \
  --set substrateWorkerPool.create=true \
  --set substrateWorkerPool.workerImage="$SUBSTRATE_WORKER_IMAGE" \
  --set substrateWorkerPool.sandboxClass=gvisor \
  --set harnesses.enabled=true \
  --set harnesses.kagent.enabled=true \
  --set harnesses.codex.enabled=false \
  --set harnesses.claude.enabled=false \
  --set examples.enabled=false \
  --set examples.platformAgent.enabled=false \
  --set controller.substrateClientCertificate.enabled=true \
  >/dev/null

# 5. Wait for the core workloads, then expose UI + API.
say "Waiting for core kagent pods..."
kctl -n "$KAGENT_NS" rollout status deploy/kagent-postgresql --timeout=180s >/dev/null
# The controller dials ate-api over mTLS with its podCertificate-projected
# client bundle. The kubelet writes that bundle only after the signer issues
# the cert, which can take longer than the controller's 10s dial deadline —
# a livelock (empty bundle -> dial deadline -> restart -> new request...).
# An init container gated on a non-empty bundle breaks the race deterministically.
say "Adding the TLS-bundle wait gate to the controller..."
kctl -n "$KAGENT_NS" patch deploy kagent-controller --type=strategic -p '
spec:
  template:
    spec:
      initContainers:
      - name: wait-for-servicedns-bundle
        image: docker.io/library/busybox:1.36
        command: ["sh", "-c", "until [ -s /tls/credential-bundle.pem ]; do echo waiting-for-servicedns-bundle; sleep 2; done"]
        volumeMounts:
        - name: controller-tls
          mountPath: /tls
        securityContext:
          runAsNonRoot: true
          runAsUser: 65534
          runAsGroup: 65534
        resources:
          requests:
            cpu: 10m
            memory: 16Mi' >/dev/null
kctl -n "$KAGENT_NS" rollout status deploy/kagent-controller --timeout=300s >/dev/null 2>&1 || true
# The chart ships a default-deny NetworkPolicy over the WorkerPool pods; this
# cluster's kindnet enforces policies via an nftables QUEUE whose verdict
# agent wedges under policy churn and blackholes queued pods (same root as
# 25-substrate). Remove it and bounce the kindnet agents for a clean state,
# then give the controller a fresh start.
kctl -n "$KAGENT_NS" delete networkpolicies --all >/dev/null 2>&1 || true
kctl -n kube-system delete pod -l k8s-app=kindnet >/dev/null 2>&1 || true
sleep 20
kctl -n "$KAGENT_NS" rollout restart deploy/kagent-controller >/dev/null 2>&1 || true
kctl -n "$KAGENT_NS" rollout status deploy/kagent-controller --timeout=600s >/dev/null
kctl -n "$KAGENT_NS" rollout status deploy/kagent-ui --timeout=600s >/dev/null
sweep_pod_connectivity "$KAGENT_NS" "$GW_NS"

say "Exposing kagent.${DOMAIN} + kagent-api.${DOMAIN}..."
apply_manifest kagent-route.yaml
apply_manifest kagent-api-route.yaml
refresh_gateway_cert

# 6. The one agent: a Kubernetes specialist on the substrate Harness.
say "Deploying the kubernetes agent (manifests/kagent-k8s-agent.yaml)..."
kctl apply -f "$ROOT_DIR/manifests/kagent-k8s-agent.yaml" >/dev/null

code="$(curl -s --cacert "$ROOT_DIR/certs/rootCA.pem" -o /dev/null -w '%{http_code}' \
  --max-time 8 "https://kagent.${DOMAIN}" || true)"
case "$code" in
  200) ok "kagent UI answering at https://kagent.${DOMAIN} (HTTP ${code})" ;;
  *)   warn "UI not answering yet (HTTP ${code:-none}) — check: kubectl -n ${KAGENT_NS} get pods" ;;
esac
ok "kagent v${KAGENT_VERSION} ready (context ${KUBE_CONTEXT}, namespace ${KAGENT_NS})"
