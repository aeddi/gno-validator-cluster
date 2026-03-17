#!/usr/bin/env bash
# Onboard remote servers into the Docker Swarm cluster.
#
# Usage:
#   ./scripts/remote-setup.sh <user@host> <validator-label> [<user@host> <validator-label> ...]
#
# Example:
#   ./scripts/remote-setup.sh root@192.168.1.10 val-2 root@192.168.1.11 val-3
#
# Prerequisites:
#   - SSH key access to each remote host
#   - 'make swarm-init' already run on the manager (this machine)
#   - nodes/<label>/gnoland-data/ already populated by 'make setup'
#
# What this script does per host:
#   1. Installs Docker if missing
#   2. Copies nodes/<label>/gnoland-data/ to the remote host (same path)
#   3. Joins the host to the swarm as a worker
#   4. Labels the swarm node so placement constraints resolve correctly
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ---- Validate arguments

if [ $# -lt 2 ] || [ $(($# % 2)) -ne 0 ]; then
  echo "Usage: $0 <user@host> <validator-label> [<user@host> <validator-label> ...]" >&2
  exit 1
fi

# ---- Resolve swarm join token and manager address

printf "=== Resolving swarm join token ===\n"

if ! docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null | grep -q "active"; then
  echo "Error: local Docker is not part of a swarm. Run 'make swarm-init' first." >&2
  exit 1
fi

JOIN_TOKEN=$(docker swarm join-token worker -q)
MANAGER_ADDR=$(docker info --format '{{.Swarm.RemoteManagers}}' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+' | head -1)

if [ -z "$MANAGER_ADDR" ]; then
  echo "Error: could not determine manager address from 'docker info'." >&2
  echo "Set MANAGER_ADDR manually: MANAGER_ADDR=<ip:port> $0 ..." >&2
  exit 1
fi

printf "  Manager: %s\n" "$MANAGER_ADDR"
printf "  Token:   %s\n\n" "$JOIN_TOKEN"

# ---- Process each host

while [ $# -ge 2 ]; do
  TARGET="$1"
  LABEL="$2"
  shift 2

  printf "=== Setting up %s as %s ===\n" "$TARGET" "$LABEL"

  DATA_DIR="$REPO_ROOT/nodes/${LABEL}/gnoland-data"
  if [ ! -d "$DATA_DIR" ]; then
    echo "Error: $DATA_DIR not found. Run 'make setup' first." >&2
    exit 1
  fi

  # ---- 1. Install Docker if missing
  printf "  [1/4] Checking Docker installation...\n"
  # shellcheck disable=SC2029
  if ! ssh "$TARGET" "docker info > /dev/null 2>&1"; then
    printf "        Installing Docker...\n"
    ssh "$TARGET" "curl -fsSL https://get.docker.com | sh"
    printf "        Docker installed.\n"
  else
    printf "        Docker already installed.\n"
  fi

  # ---- 2. Copy node data to remote host (same path)
  printf "  [2/4] Copying node data to remote host...\n"
  REMOTE_DATA_DIR="$DATA_DIR"  # same absolute path on remote
  ssh "$TARGET" "mkdir -p '$REMOTE_DATA_DIR'"
  rsync -az --delete "$DATA_DIR/" "${TARGET}:${REMOTE_DATA_DIR}/"
  printf "        Copied.\n"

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
  else
    docker node update --label-add "validator=${LABEL}" "$NODE_ID"
    printf "        Node %s labelled validator=%s.\n" "$NODE_ID" "$LABEL"
  fi

  printf "  Done: %s\n\n" "$TARGET"
done

printf "=== All hosts configured ===\n"
printf "  Next steps:\n"
printf "    make push    # if using a locally built image\n"
printf "    make deploy  # redeploy the stack\n"
