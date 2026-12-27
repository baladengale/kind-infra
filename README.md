# kind-infra

Local Kubernetes + agents infrastructure on **Apple container**, managed with make:

- **cluster** — VM-per-node Kubernetes via `container cluster create`
  (kindest/node v1.37.0, control-plane + 2 workers, shared image store)
- **AgentGateway** (Gateway API) — hostnames to services on standard ports,
  locally-trusted wildcard TLS; the proxy serves hostPorts 80/443 on the
  ingress node VM (Apple container cannot publish ports). Also the LLM
  gateway: one Z.AI backend, keys injected server-side
- **local DNS** (dnsmasq, root LaunchDaemon) — `*.internal` resolves to the
  ingress node IP, and the Mac also answers DNS on the vmnet gateway
  (192.168.64.1) so the node VMs resolve with their default config
- **Agent Substrate** (ate-system) — gVisor actor platform that runs agent
  runtimes (kubernetes 1.37 serves the PodCertificate/ClusterTrustBundle APIs
  as GA v1, so no feature gates are needed)
- **kagent** (substrate line, v1.1.1) — controller + UI + postgres, wired to
  the gateway LLM (glm-5.3-flash via Z.AI); deploys exactly one agent — a
  Kubernetes specialist on the substrate WorkerPool
- **validation** — `make all` ends with a live agent invoke: the agent must
  count the cluster's nodes through the whole chain
- **site** — baladengale.internal built locally and run straight from the
  shared image store (no registry)

Hostnames are short: `kagent.internal`, `kagent-api.internal`, `baladengale.internal`.

## Quickstart

```bash
container --version          # Apple container 1.8.0+ must be installed and running
cp kagent/env.example .env   # set ANTHROPIC_ZAI_AUTH_TOKEN (the agent's model key)
make dns-install             # ONE-TIME machine setup (sudo)
make all                     # cluster + gateway + substrate + kagent + validation + site
make status                  # verify each layer
```

Then:

- kagent UI (chat with the `kubernetes` agent): https://kagent.internal
- kagent API (CLI/TUI): http://kagent-api.internal
- site: https://baladengale.internal

## Targets

| target | what it does |
|---|---|
| `make all` | everything, idempotent — ends with end-to-end validation |
| `make create` | cluster + AgentGateway + DNS (steps 1-2) |
| `make substrate` | Agent Substrate platform (step 3; also `substrate-delete`) |
| `make kagent` | kagent + gateway LLM + the kubernetes agent (step 4; also `kagent-delete`) |
| `make validate` | end-to-end validation incl. a live agent invoke (step 5) |
| `make site` | the site (step 6) |
| `make recover` | after a host/container-service restart (re-syncs node-IP DNS) |
| `make delete` | remove the cluster |
| `make expose HOST=x NS=y SVC=z PORT=n` | route any Service to https://x.internal |
| `make status` | cluster, gateway, workloads, DNS |

Variables: `K8S_VERSION` (1.37.0), `CLUSTER_WORKERS` (`count=2`),
`KAGENT_VERSION` (1.1.1), `SUBSTRATE_VERSION` (1.1.0), `DOMAIN` (`internal`).

## How it fits together

1. `container cluster create --name kagent --node-image kindest/node:v1.37.0
   --workers count=2 --shared-image-store` — context `kagent`. The shared
   image store means `container build` output and pre-pulled images run in
   pods directly; everything else pulls from ghcr (the VMs resolve DNS
   through dnsmasq on 192.168.64.1).
2. The first worker gets `ingress-ready=true`; the agentgateway proxy pins
   there with hostPorts `80->8080` / `443->8443`. dnsmasq answers `*.internal`
   with that node's IP; `make recover` re-syncs it after host restarts.
3. Substrate installs from the upstream OCI charts (substrate-podcert,
   substrate-crds, substrate) into ate-system: CA/JWT pools are bootstrapped
   once with kubectl-ate, postgres is a dedicated deployment on a static PV,
   and the controller gets a SPIFFE-based API grant.
4. kagent v1.1.1 (from the GitHub release tarballs) deploys controller, UI,
   tool server, its own postgres, the substrate WorkerPool + the
   `kagent-default` Harness, and one `kubernetes` agent
   (`manifests/kagent-k8s-agent.yaml`) — the chart's example catalog
   (argo/cilium/istio agents) is disabled.
5. LLM: the ModelConfig points at the gateway service; the gateway routes to
   a single Z.AI backend and injects the API key from `agw-zai-secret`.
6. Validation: `make validate` invokes the agent ("How many nodes...") and
   requires the answer — controller -> substrate actor -> gateway -> Z.AI ->
   k8s tools, all green.

## Layout

```
scripts/
  10-cluster.sh   cluster create + ingress label
  20-gateway.sh   Gateway API + agentgateway + cert + DNS zone
  25-substrate.sh substrate platform (pools, podcert, postgres, convergence)
  30-kagent.sh    kagent + postgres + gateway LLM + the kubernetes agent
  35-validate.sh  end-to-end validation (substrate -> agent invoke)
  40-site.sh      site build + manifests + route
  90-up.sh        orchestrator (make all)
  91-recover.sh   post-restart healing
  40-dns-install.sh / 41-dns-remove.sh   machine-level DNS (sudo once)
  60-register.sh  expose/sync arbitrary Services as hostnames
  common.sh       shared helpers
  legacy/         the old kind/branching/registry flows (kept, not wired)
manifests/        gateway + routes + LLM gateway + the kubernetes agent
```

## Requirements

- macOS 26+ on Apple Silicon, Apple container 1.8.0+ (`container system start`)
- kubectl, helm, jq, curl, brew (dnsmasq, mkcert installed automatically)
- a Z.AI API key (`ANTHROPIC_ZAI_AUTH_TOKEN` in `.env` or `~/.balarc_zai`)
- one-time `sudo brew services restart dnsmasq` after node-IP changes (the
  scripts print exactly this when the zone is stale)
