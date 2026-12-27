# kind-infra — local Kubernetes base infrastructure on Apple container
#
# One runtime only: Apple container (github.com/apple/container), a
# VM-per-node Kubernetes via `container cluster create`. The gateway is
# reached via the ingress node VM's IP with *.internal DNS pointing there.
#
#   make all          ONE command: cluster + gateway + substrate + kagent
#                     (validated end to end) + site
#   make create       cluster + AgentGateway + DNS (no kagent/site)
#   make substrate    Agent Substrate platform (ate-system)
#   make kagent       kagent (substrate line) + gateway LLM + kubernetes agent
#   make validate     end-to-end validation incl. a live agent invoke
#   make site         build + deploy baladengale.internal
#   make dns-install  one-time machine setup: dnsmasq + /etc/resolver (sudo)
#   make recover      heal after a host/container-service restart
#   make status       show what is running and whether DNS works
#   make delete       remove the cluster
#   make expose       route HOST.$(DOMAIN) to a Service
#
# Override any variable on the command line, e.g.:
#   make all K8S_VERSION=1.37.0 CLUSTER_WORKERS=count=3 KAGENT_VERSION=1.1.1

CLUSTER_NAME       ?= kagent
K8S_VERSION        ?= 1.37.0
CLUSTER_WORKERS    ?= count=2
DOMAIN             ?= internal
GWAPI_VERSION      ?= 1.7.1
AGW_VERSION        ?= 1.8.1
KAGENT_VERSION     ?= 1.1.1
SUBSTRATE_VERSION  ?= 1.1.0

export CLUSTER_NAME K8S_VERSION CLUSTER_WORKERS DOMAIN GWAPI_VERSION AGW_VERSION \
       KAGENT_VERSION SUBSTRATE_VERSION

KUBE_CONTEXT := $(CLUSTER_NAME)
HOST ?=
NS   ?= default
SVC  ?=
PORT ?=

.DEFAULT_GOAL := help
.PHONY: help all create substrate kagent kagent-delete validate site \
        dns-install dns-remove recover delete expose unexpose sync status

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

all: ## Everything: cluster, gateway, substrate, kagent (validated), site
	@bash scripts/90-up.sh

create: ## Cluster + AgentGateway + *.internal DNS
	@bash scripts/10-cluster.sh
	@bash scripts/20-gateway.sh

substrate: ## Agent Substrate platform (ate-system) — agent runtimes live here
	@bash scripts/25-substrate.sh

substrate-delete: ## Uninstall the substrate platform (cluster stays)
	@bash scripts/25-substrate.sh delete

kagent: ## kagent (substrate line) + gateway LLM + the kubernetes agent
	@bash scripts/30-kagent.sh

kagent-delete: ## Uninstall kagent (cluster and everything else stay)
	@bash scripts/30-kagent.sh delete

validate: ## End-to-end validation incl. a live agent invoke
	@bash scripts/35-validate.sh

site: ## Build + deploy the site at https://baladengale.$(DOMAIN)
	@bash scripts/40-site.sh

dns-install: ## One-time machine wiring: dnsmasq + /etc/resolver (sudo)
	@bash scripts/40-dns-install.sh

dns-remove: ## Remove the machine DNS wiring
	@bash scripts/41-dns-remove.sh

recover: ## Heal after a host/container-service restart
	@bash scripts/91-recover.sh

delete: ## Delete the cluster (DNS machine wiring stays)
	@container cluster delete --name $(CLUSTER_NAME)

expose: ## Route HOST.$(DOMAIN) to a Service: make expose HOST=x NS=y SVC=z PORT=n
	@if [ -z "$(HOST)" ] || [ -z "$(SVC)" ]; then \
		echo "usage: make expose HOST=myapp NS=default SVC=myapp PORT=80"; exit 2; fi
	@bash scripts/60-register.sh expose "$(HOST)" "$(NS)" "$(SVC)" "$(PORT)"

unexpose: ## Remove a registration: make unexpose HOST=myapp
	@if [ -z "$(HOST)" ]; then \
		echo "usage: make unexpose HOST=myapp"; exit 2; fi
	@bash scripts/60-register.sh remove "$(HOST)"

sync: ## Sync annotated Services (kind-infra.dev/host) to hostnames (+ prune)
	@bash scripts/60-register.sh sync

status: ## Show cluster, gateway, workloads and DNS state
	@echo "== container clusters =="; container cluster list 2>/dev/null || echo "(container CLI unavailable)"
	@echo "== nodes =="; \
		kubectl --context $(KUBE_CONTEXT) get nodes 2>/dev/null || echo "(no cluster '$(CLUSTER_NAME)')"
	@echo "== gateway =="; \
		kubectl --context $(KUBE_CONTEXT) get pods,gateway -n agentgateway-system 2>/dev/null || true
	@echo "== kagent =="; \
		kubectl --context $(KUBE_CONTEXT) get pods -n kagent 2>/dev/null | head -8 || true
	@echo "== site =="; \
		kubectl --context $(KUBE_CONTEXT) get pods -n baladengale 2>/dev/null || true
	@echo "== dns (dig test.$(DOMAIN) @127.0.0.1) =="; \
		dig +short test.$(DOMAIN) @127.0.0.1 2>/dev/null || echo "(dnsmasq not answering)"
	@echo "== gateway probe (https://test.$(DOMAIN)) =="; \
		curl -sk -o /dev/null -w 'HTTP %{http_code}\n' --max-time 3 https://test.$(DOMAIN) 2>/dev/null || echo "(no response)"
