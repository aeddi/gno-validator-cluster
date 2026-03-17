SHELL := /bin/bash

# ---- Variables

N        ?= 2
TOPOLOGY ?= star
REMOTE   ?=
STACK    ?= gno-cluster

# Image resolution (mirrors scripts/setup.sh logic)
ifdef GNOLAND_IMAGE
  IMAGE := $(GNOLAND_IMAGE)
else ifdef GNO_BRANCH
  _REPO  := $(or $(GNO_REPO),gnolang/gno)
  _TAG   := $(subst /,-,$(GNO_BRANCH))
  IMAGE  := ghcr.io/$(_REPO)/gnoland:$(_TAG)
else
  IMAGE  := gno-cluster/gnoland:latest
endif

ifdef REGISTRY
  PUSH_IMAGE := $(REGISTRY)/gnoland:latest
else
  PUSH_IMAGE := $(IMAGE)
endif

.PHONY: help setup build push deploy down status \
        swarm-init swarm-join-token swarm-undrain \
        print-endpoints print-valset logs logs-val reset \
        .check-compose .check-swarm

help: ## Show this help
	@awk 'BEGIN{FS=":.*##"} /^[a-zA-Z_-]+:.*##/{printf "  %-20s %s\n",$$1,$$2}' $(MAKEFILE_LIST)

# ---- Setup

setup: ## Init node configs and generate docker-compose.yml (N=2, TOPOLOGY=star, REMOTE=)
	@./scripts/setup.sh --nodes $(N) --topology $(TOPOLOGY) $(if $(REMOTE),--remote)

print-endpoints: ## Print RPC and P2P endpoints for all validators
	@for dir in nodes/val-*/; do \
	  moniker=$$(basename "$$dir"); \
	  idx=$$(echo "$$moniker" | tr -dc '0-9'); \
	  host=localhost; \
	  if [ -f nodes/hosts.env ]; then \
	    entry=$$(grep "^$$moniker=" nodes/hosts.env 2>/dev/null); \
	    [ -n "$$entry" ] && host=$${entry#*=}; \
	    rpc_port=26657; \
	    p2p_port=26656; \
	  else \
	    rpc_port=$$((26657 + ($$idx - 1) * 10)); \
	    p2p_port=$$((26656 + ($$idx - 1) * 10)); \
	  fi; \
	  printf "  %-8s  RPC %-30s  P2P %s\n" "$$moniker" "$$host:$$rpc_port" "$$host:$$p2p_port"; \
	done

print-valset: ## Re-print INITIAL_VALSET from existing nodes/ (no re-init)
	@echo "INITIAL_VALSET=("
	@for dir in nodes/val-*/; do \
	  moniker=$$(basename "$$dir"); \
	  addr=$$(docker run --rm \
	    -v "$$(pwd)/$$dir/gnoland-data:/gnoland-data" \
	    --entrypoint gnoland "$(IMAGE)" \
	    secrets get validator_key.address --raw -data-dir /gnoland-data/secrets); \
	  pub=$$(docker run --rm \
	    -v "$$(pwd)/$$dir/gnoland-data:/gnoland-data" \
	    --entrypoint gnoland "$(IMAGE)" \
	    secrets get validator_key.pub_key --raw -data-dir /gnoland-data/secrets); \
	  echo "  \"$$moniker 1 $$addr $$pub\""; \
	done
	@echo ")"

# ---- Image

build: ## Build gnoland image locally (mode 3 only)
	docker build \
	  --build-arg GNO_VERSION=$(or $(GNO_VERSION),master) \
	  --build-arg GNO_REPO=$(or $(GNO_REPO),gnolang/gno) \
	  -t gno-cluster/gnoland:latest .

push: ## Tag and push locally built image to REGISTRY
ifndef REGISTRY
	$(error REGISTRY is not set. Example: make push REGISTRY=ghcr.io/you)
endif
	docker tag gno-cluster/gnoland:latest $(PUSH_IMAGE)
	docker push $(PUSH_IMAGE)

# ---- Swarm

swarm-init: ## Init a single-node Docker Swarm on this machine
	@if docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null | grep -qx active; then \
	  echo "Already in a swarm — skipping init."; \
	else \
	  docker swarm init; \
	fi

swarm-join-token: ## Print the worker join command for remote servers
	@docker swarm join-token worker

swarm-undrain: ## Re-enable workloads on the local manager (undo remote-setup.sh drain)
	docker node update --availability active $$(docker node ls --filter role=manager --format "{{.ID}}" | head -1)

# ---- Deploy

.check-compose:
	@if [ ! -f docker-compose.yml ]; then \
	  echo "Error: docker-compose.yml not found. Run 'make setup' first." >&2; \
	  exit 1; \
	fi

.check-swarm:
	@if ! docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null | grep -qx active; then \
	  echo "Error: not in a swarm. Run 'make swarm-init' first." >&2; \
	  exit 1; \
	fi

deploy: .check-compose .check-swarm ## Deploy the stack (docker stack deploy)
	docker stack deploy -c docker-compose.yml $(STACK)

# ---- Observability

logs: ## Follow logs for all validator services
	@docker stack services $(STACK) --format '{{.Name}}' | \
	  grep gnoland | xargs -I{} docker service logs -f --tail 50 {}

logs-val: ## Follow logs for one validator (VAL=val-N)
ifndef VAL
	$(error VAL is not set. Example: make logs-val VAL=val-1)
endif
	docker service logs -f --tail 100 $(STACK)_gnoland-$(VAL)

status: ## Show stack service status
	docker stack ps $(STACK)

# ---- Teardown

down: ## Remove the stack
	docker stack rm $(STACK)

reset: ## Wipe db/wal and reset priv_validator_state for one node (VAL=val-N)
ifndef VAL
	$(error VAL is not set. Example: make reset VAL=val-1)
endif
	@echo "WARNING: This will erase node state for $(VAL). Ensure it is stopped first."
	@read -p "Are you sure? [y/N] " confirm && [ "$$confirm" = "y" ] || exit 1
	rm -rf nodes/$(VAL)/gnoland-data/db nodes/$(VAL)/gnoland-data/wal
	printf '{\n  "height": "0",\n  "round": "0",\n  "step": 0\n}\n' \
	  > nodes/$(VAL)/gnoland-data/secrets/priv_validator_state.json
