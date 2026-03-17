#!/usr/bin/env bash
# Onboard remote servers into the Docker Swarm cluster.
#
# Usage:
#   ./scripts/remote-setup.sh <user@host> <validator-label> [<user@host> <validator-label> ...]
#
# Example:
#   ./scripts/remote-setup.sh root@192.168.1.10 val-1 root@192.168.1.11 val-2
#
# Prerequisites:
#   - SSH key access to each remote host
#   - 'make swarm-init' already run on the local machine (manager)
#   - 'make setup N=... REMOTE=true' already run (nodes/ and genesis.json present)
#
# What this script does:
#   - Per host: installs Docker if missing, copies node data + genesis.json,
#               joins the host to the swarm, labels it as validator=<label>
#   - First host only: also copies telemetry/ and grafana/ configs,
#                      labels it as monitoring=true (runs the monitoring stack)
#   - At the end: drains the local swarm manager so no workloads run locally
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ---- Validate arguments

if [ $# -lt 2 ] || [ $(($# % 2)) -ne 0 ]; then
  echo "Usage: $0 <user@host> <validator-label> [<user@host> <validator-label> ...]" >&2
  exit 1
fi

# ---- Check prerequisites

if ! docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null | grep -qx "active"; then
  echo "Error: local Docker is not part of a swarm. Run 'make swarm-init' first." >&2
  exit 1
fi

if [ ! -f "$REPO_ROOT/genesis.json" ]; then
  echo "Error: genesis.json not found. Copy it to the repo root before running this script." >&2
  exit 1
fi

# ---- Resolve swarm join token and manager address

printf "=== Resolving swarm join token ===\n"

JOIN_TOKEN=$(docker swarm join-token worker -q)
MANAGER_ADDR=$(docker info --format '{{range .Swarm.RemoteManagers}}{{.Addr}}{{end}}' | head -1)

if [ -z "$MANAGER_ADDR" ]; then
  echo "Error: could not determine manager address from 'docker info'." >&2
  echo "Set MANAGER_ADDR manually: MANAGER_ADDR=<ip:port> $0 ..." >&2
  exit 1
fi

printf "  Manager: %s\n" "$MANAGER_ADDR"
printf "  Token:   %s\n\n" "$JOIN_TOKEN"

# ---- Process each host

# Reset hosts file so re-runs don't leave stale entries
HOSTS_FILE="$REPO_ROOT/nodes/hosts.env"
: >"$HOSTS_FILE"

IS_FIRST=true

while [ $# -ge 2 ]; do
  TARGET="$1"
  LABEL="$2"
  shift 2

  printf "=== Setting up %s as %s ===\n" "$TARGET" "$LABEL"

  DATA_DIR="$REPO_ROOT/nodes/${LABEL}/gnoland-data"
  if [ ! -d "$DATA_DIR" ]; then
    echo "Error: $DATA_DIR not found. Run 'make setup REMOTE=true' first." >&2
    exit 1
  fi

  # ---- 1. Install Docker if missing
  # Record the host (strip user@ prefix) for print-endpoints
  SSH_HOST="${TARGET#*@}"
  echo "${LABEL}=${SSH_HOST}" >>"$HOSTS_FILE"

  printf "  [1/4] Checking Docker installation...\n"
  if ! ssh "$TARGET" "docker info > /dev/null 2>&1"; then
    printf "        Installing Docker...\n"
    ssh "$TARGET" "curl -fsSL https://get.docker.com | sh"
    printf "        Docker installed.\n"
  else
    printf "        Docker already installed.\n"
  fi

  # ---- 2. Copy node data and config files
  printf "  [2/4] Copying files to remote host...\n"
  ssh "$TARGET" "mkdir -p '$DATA_DIR'"
  rsync -az --delete "$DATA_DIR/" "${TARGET}:${DATA_DIR}/"
  rsync -az "$REPO_ROOT/genesis.json" "${TARGET}:${REPO_ROOT}/genesis.json"

  if [ "$IS_FIRST" = true ]; then
    # First host also receives monitoring configs (bind-mounted by otelcol, prometheus, tempo, grafana)
    rsync -az --delete "$REPO_ROOT/telemetry/" "${TARGET}:${REPO_ROOT}/telemetry/"
    rsync -az --delete "$REPO_ROOT/grafana/"   "${TARGET}:${REPO_ROOT}/grafana/"
    printf "        Copied node data, genesis.json, telemetry/, grafana/.\n"
  else
    printf "        Copied node data, genesis.json.\n"
  fi

  # ---- 3. Join swarm
  printf "  [3/4] Joining swarm...\n"
  ALREADY_JOINED=$(ssh "$TARGET" "docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null || echo inactive")
  if [ "$ALREADY_JOINED" = "active" ]; then
    printf "        Already in a swarm, skipping join.\n"
  else
    ssh "$TARGET" "docker swarm join --token '$JOIN_TOKEN' '$MANAGER_ADDR'"
    printf "        Joined.\n"
  fi

  # ---- 4. Label the node
  printf "  [4/4] Labelling swarm node...\n"
  NODE_ID=$(docker node ls --filter "name=$(ssh "$TARGET" hostname)" --format "{{.ID}}" | head -1)
  if [ -z "$NODE_ID" ]; then
    echo "Warning: could not find swarm node for host '$TARGET'. Label it manually:" >&2
    echo "  docker node update --label-add validator=${LABEL} <NODE-ID>" >&2
    if [ "$IS_FIRST" = true ]; then
      echo "  docker node update --label-add monitoring=true <NODE-ID>" >&2
    fi
  else
    docker node update --label-add "validator=${LABEL}" "$NODE_ID"
    if [ "$IS_FIRST" = true ]; then
      docker node update --label-add "monitoring=true" "$NODE_ID"
      printf "        Node %s labelled validator=%s, monitoring=true.\n" "$NODE_ID" "$LABEL"
    else
      printf "        Node %s labelled validator=%s.\n" "$NODE_ID" "$LABEL"
    fi
  fi

  IS_FIRST=false
  printf "  Done: %s\n\n" "$TARGET"
done

# ---- Drain local manager so no workloads are scheduled locally

printf "=== Draining local manager ===\n"
LOCAL_NODE_ID=$(docker node ls --filter "role=manager" --format "{{.ID}}" | head -1)
docker node update --availability drain "$LOCAL_NODE_ID"
printf "  Local node %s set to drain (no workloads will run locally).\n\n" "$LOCAL_NODE_ID"

printf "=== All hosts configured ===\n"
printf "  Next steps:\n"
printf "    make push    # if using a locally built image\n"
printf "    make deploy  # deploy the stack\n"
