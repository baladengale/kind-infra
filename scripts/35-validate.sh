#!/usr/bin/env bash
#
# End-to-end validation — `make validate` / final step of `make all`.
#
# Verifies every layer of the stack, then invokes the kubernetes agent for
# real: a session is created against the controller API and the task
# "How many nodes are in this cluster?" must come back answered (the answer
# must mention the node count). That single call exercises DNS -> gateway ->
# kagent controller -> substrate actor (gVisor harness runtime) -> LLM
# (AgentGateway -> Z.AI) -> k8s tools -> response.
#
# Exits non-zero if any layer fails; `make all` runs it last.
#
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

ATE="${SUBSTRATE_ATE:-$ROOT_DIR/tools/kubectl-ate-v${SUBSTRATE_VERSION}}"
KAGENT_CLI="${SUBSTRATE_KAGENT_CLI:-$ROOT_DIR/tools/kagent-cli-v${KAGENT_VERSION}}"
# The gRPC CLI dialer requires an explicit port; bare hostnames fail with
# "missing port in address" even though curl reaches the same URL.
API_URL="https://kagent-api.${DOMAIN}:443"
fail=0

require kubectl container curl

step_fail() { warn "$*"; fail=1; }

# Self-heal: recycle any pod that came up with dead networking before judging.
sweep_pod_connectivity "$SUBSTRATE_NS" "$PODCERT_NS" "$KAGENT_NS" "$GW_NS" "$SITE_NS"

# 1. Substrate platform.
say "1/4 substrate platform (ate-system)..."
bad="$(kctl -n "$SUBSTRATE_NS" get pods -o json 2>/dev/null \
  | jq -r '[.items[] | select(.status.phase != "Running" and .status.phase != "Succeeded") | .metadata.name] | join(" ")' || true)"
ready="$(kctl -n "$SUBSTRATE_NS" get pods -o json 2>/dev/null \
  | jq -r '[.items[] | select(.status.phase == "Running") | select([.status.containerStatuses[]?.ready] | all)] | length' || true)"
if [[ -n "$bad" ]]; then step_fail "substrate pods not Running: $bad"; else ok "substrate pods Running ($ready ready)"; fi

for s in service-dns-ca-pool pod-identity-ca-pool postgres-ca-pool; do
  kctl -n "$PODCERT_NS" get secret "$s" >/dev/null 2>&1 || step_fail "missing pool secret $PODCERT_NS/$s"
done
for s in actor-id-jwt-pool actor-id-ca-pool egress-mitm-ca-pool; do
  kctl -n "$SUBSTRATE_NS" get secret "$s" >/dev/null 2>&1 || step_fail "missing pool secret $SUBSTRATE_NS/$s"
done
[[ "$fail" = 0 ]] && ok "CA/JWT pools present"

# 2. WorkerPool + kagent core.
say "2/4 WorkerPool + kagent core..."
if kctl -n "$KAGENT_NS" get workerpool kagent-default >/dev/null 2>&1; then
  ok "WorkerPool kagent-default exists"
else
  step_fail "WorkerPool kagent-default missing"
fi
for dep in kagent-controller kagent-ui; do
  if kctl -n "$KAGENT_NS" rollout status "deploy/$dep" --timeout=60s >/dev/null 2>&1; then
    ok "deploy/$dep rolled out"
  else
    step_fail "deploy/$dep not ready"
  fi
done

mc_state="$(kctl -n "$KAGENT_NS" get modelconfig default-model-config \
  -o jsonpath='{.status.conditions[?(@.type=="Accepted")].status}' 2>/dev/null || true)"
if [[ "$mc_state" == "True" ]]; then
  ok "ModelConfig default-model-config Accepted"
else
  step_fail "ModelConfig not Accepted (state: ${mc_state:-none})"
fi

# 3. The agent.
say "3/4 kubernetes agent..."
agent_state="$(kctl -n "$KAGENT_NS" get agent kubernetes \
  -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
if [[ "$agent_state" == "True" ]]; then
  ok "Agent kubernetes Ready"
else
  # Not fatal on a first converge — the instance may still be compiling.
  warn "Agent kubernetes not Ready yet (state: ${agent_state:-none})"
fi

# 4. End-to-end invoke through the whole chain.
say "4/4 end-to-end invoke (controller -> substrate actor -> LLM -> k8s tools)..."
if [[ ! -x "$KAGENT_CLI" ]]; then
  mkdir -p "$(dirname "$KAGENT_CLI")"
  say "Downloading kagent CLI v${KAGENT_VERSION}..."
  curl -fsSL -o "$KAGENT_CLI" \
    "https://github.com/kagent-dev/kagent/releases/download/v${KAGENT_VERSION}/kagent-darwin-arm64" \
    || die "kagent CLI download failed"
  chmod +x "$KAGENT_CLI"
fi

# Both flags are required: agent list goes to the API, but agent invoke
# dispatches through the A2A gateway URL — which otherwise defaults to
# localhost:8083 and only "works" when a stray port-forward happens to exist.
cli() { "$KAGENT_CLI" --api-url "$API_URL" --gateway-url "$API_URL" \
  --ca-file "$ROOT_DIR/certs/rootCA.pem" "$@"; }
if ! cli agent list >/dev/null 2>&1; then
  step_fail "kagent API unreachable at ${API_URL} — is the kagent-api route up?"
elif ! cli agent list 2>/dev/null | grep -q "kubernetes"; then
  step_fail "agent 'kubernetes' not listed by the API"
else
  ok "API lists agent 'kubernetes'"
  session="$(cli agent session create --agent kubernetes 2>/dev/null \
    | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1 || true)"
  if [[ -z "$session" ]]; then
    step_fail "could not create a session for the kubernetes agent"
  else
    ok "session ${session} created"
    answer="$(cli agent invoke --session "$session" \
      --task "How many nodes are in this Kubernetes cluster? Reply with just the number." 2>&1 || true)"
    if echo "$answer" | grep -qw "3"; then
      ok "agent invoked successfully — it counted the cluster's 3 nodes"
    else
      step_fail "agent response did not answer the node count"
      warn "response was: ${answer:0:400}"
    fi
  fi
fi

echo ""
if [[ "$fail" = 0 ]]; then
  ok "validation passed — the full chain works end to end"
else
  die "validation failed — see the warnings above"
fi
