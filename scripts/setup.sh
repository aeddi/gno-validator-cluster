#!/usr/bin/env bash
# Generate node configs and docker-compose.yml for a gnoland validator cluster.
#
# Usage:
#   ./scripts/setup.sh [OPTIONS]
#
# Options:
#   -n, --nodes N           Number of validator nodes (default: 2)
#   --topology star|mesh    P2P topology (default: star)
#   --remote                Add per-validator placement constraints (pins each
#                           validator to a labeled swarm node)
#   --help                  Show this help
#
# Image source (read from .env or environment, in order of priority):
#   GNOLAND_IMAGE   Full image reference (e.g. ghcr.io/gnolang/gno/gnoland:master)
#   GNO_REPO + GNO_BRANCH  Derive ghcr.io/<GNO_REPO>/gnoland:<branch-sanitized>
#   (neither set)   Use locally built image gno-cluster/gnoland:latest
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# ---- Defaults

N=2
TOPOLOGY=star
REMOTE=false

# ---- Parse arguments

while [[ $# -gt 0 ]]; do
  case "$1" in
  -n | --nodes)
    N="$2"
    shift 2
    ;;
  --topology)
    TOPOLOGY="$2"
    shift 2
    ;;
  --remote)
    REMOTE=true
    shift
    ;;
  --help)
    sed -n '2,/^set /p' "$0" | grep '^#' | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *)
    echo "Unknown argument: $1" >&2
    exit 1
    ;;
  esac
done

if ! [[ "$N" =~ ^[0-9]+$ ]] || [ "$N" -lt 2 ]; then
  echo "Error: --nodes must be an integer >= 2" >&2
  exit 1
fi

if [[ "$TOPOLOGY" != "star" && "$TOPOLOGY" != "mesh" ]]; then
  echo "Error: --topology must be 'star' or 'mesh'" >&2
  exit 1
fi

# ---- Load .env if present (do not override existing env vars)

if [ -f "$REPO_ROOT/.env" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line// /}" ]] && continue
    key="${line%%=*}"
    [[ -z "${!key}" ]] && export "$line"
  done <"$REPO_ROOT/.env"
fi

# ---- Resolve image

if [ -n "${GNOLAND_IMAGE:-}" ]; then
  IMAGE="$GNOLAND_IMAGE"
elif [ -n "${GNO_BRANCH:-}" ]; then
  repo="${GNO_REPO:-gnolang/gno}"
  tag="${GNO_BRANCH//\//-}"
  IMAGE="ghcr.io/${repo}/gnoland:${tag}"
else
  IMAGE="gno-cluster/gnoland:latest"
fi

printf "=== gno-validator-cluster setup ===\n"
printf "  nodes:    %s\n" "$N"
printf "  topology: %s\n" "$TOPOLOGY"
printf "  remote:   %s\n" "$REMOTE"
printf "  image:    %s\n\n" "$IMAGE"

# ---- Step 1: Init secrets and config for each node

printf "=== Step 1/%s: Initialising node configs ===\n" "3"

declare -a MONIKERS
declare -a ADDRESSES
declare -a PUBKEYS
declare -a NODE_IDS

BASE_RPC_PORT=26657
BASE_P2P_PORT=26656
PORT_STEP=10
OVERRIDES_FILE="$REPO_ROOT/config.overrides"

for i in $(seq 1 "$N"); do
  moniker="val-${i}"
  data_dir="$REPO_ROOT/nodes/${moniker}/gnoland-data"
  if [ "$REMOTE" = true ]; then
    rpc_port=$BASE_RPC_PORT
    p2p_port=$BASE_P2P_PORT
  else
    rpc_port=$((BASE_RPC_PORT + (i - 1) * PORT_STEP))
    p2p_port=$((BASE_P2P_PORT + (i - 1) * PORT_STEP))
  fi

  MONIKERS[$i]="$moniker"

  printf "  [%s] initialising secrets and config...\n" "$moniker"
  mkdir -p "$data_dir"

  # Init secrets (idempotent: skip if validator_key already exists)
  if [ ! -f "$data_dir/secrets/priv_validator_key.json" ]; then
    docker run --rm \
      -v "$data_dir:/gnoland-data" \
      --entrypoint gnoland \
      "$IMAGE" \
      secrets init -data-dir /gnoland-data/secrets
  else
    printf "    secrets already exist, skipping\n"
  fi

  # Init config (idempotent: skip if config already exists)
  if [ ! -f "$data_dir/config/config.toml" ]; then
    docker run --rm \
      -v "$data_dir:/gnoland-data" \
      --entrypoint gnoland \
      "$IMAGE" \
      config init -config-path /gnoland-data/config/config.toml
  else
    printf "    config already exists, skipping\n"
  fi

  # Apply config.overrides if present
  if [ -f "$OVERRIDES_FILE" ]; then
    printf "    applying config.overrides...\n"
    while IFS= read -r line || [ -n "$line" ]; do
      [[ "$line" =~ ^[[:space:]]*# ]] && continue
      [[ -z "${line//[[:space:]]/}" ]] && continue
      key="${line%%=*}"
      value="${line#*=}"
      key="${key#"${key%%[![:space:]]*}"}"
      key="${key%"${key##*[![:space:]]}"}"
      value="${value#"${value%%[![:space:]]*}"}"
      value="${value%"${value##*[![:space:]]}"}"
      value="${value#\"}"
      value="${value%\"}"
      docker run --rm \
        -v "$data_dir:/gnoland-data" \
        --entrypoint gnoland \
        "$IMAGE" \
        config set "$key" "$value" -config-path /gnoland-data/config/config.toml
    done <"$OVERRIDES_FILE"
  fi

  # Validate config after overrides
  if ! docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config get -config-path /gnoland-data/config/config.toml >/dev/null; then
    printf "Error: invalid config for %s after applying overrides\n" "$moniker" >&2
    exit 1
  fi

  # Patch mandatory config: moniker, ports, telemetry, consensus
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set moniker "$moniker" -config-path /gnoland-data/config/config.toml
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set rpc.laddr "tcp://0.0.0.0:${rpc_port}" -config-path /gnoland-data/config/config.toml
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set p2p.laddr "tcp://0.0.0.0:${p2p_port}" -config-path /gnoland-data/config/config.toml
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set p2p.external_address "gnoland-${moniker}:${p2p_port}" -config-path /gnoland-data/config/config.toml
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set telemetry.metrics_enabled true -config-path /gnoland-data/config/config.toml
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set telemetry.traces_enabled true -config-path /gnoland-data/config/config.toml
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set telemetry.exporter_endpoint http://otelcol:4318 -config-path /gnoland-data/config/config.toml
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set telemetry.service_instance_id "$moniker" -config-path /gnoland-data/config/config.toml
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set consensus.priv_validator.remote_signer.server_address "" -config-path /gnoland-data/config/config.toml

  # Read identity
  ADDRESSES[$i]=$(docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    secrets get validator_key.address --raw -data-dir /gnoland-data/secrets)
  PUBKEYS[$i]=$(docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    secrets get validator_key.pub_key --raw -data-dir /gnoland-data/secrets)
  NODE_IDS[$i]=$(docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    secrets get node_id.id --raw -data-dir /gnoland-data/secrets)

  printf "    address: %s\n" "${ADDRESSES[$i]}"
  printf "    node_id: %s\n" "${NODE_IDS[$i]}"
done

# ---- Step 2: Patch P2P peers

printf "\n=== Step 2/3: Configuring P2P peers (%s) ===\n" "$TOPOLOGY"

# Build peer list per node
for i in $(seq 1 "$N"); do
  moniker="val-${i}"
  data_dir="$REPO_ROOT/nodes/${moniker}/gnoland-data"
  peers=""

  case "$TOPOLOGY" in
  star)
    if [ "$i" -eq 1 ]; then
      # val-1 is the hub: no configured peers (others connect to it)
      peers=""
    else
      # everyone else connects only to val-1
      peers="${NODE_IDS[1]}@gnoland-val-1:${BASE_P2P_PORT}"
    fi
    ;;
  mesh)
    for j in $(seq 1 "$N"); do
      [ "$j" -eq "$i" ] && continue
      if [ "$REMOTE" = true ]; then
        peer_p2p_port=$BASE_P2P_PORT
      else
        peer_p2p_port=$((BASE_P2P_PORT + (j - 1) * PORT_STEP))
      fi
      peer="${NODE_IDS[$j]}@gnoland-val-${j}:${peer_p2p_port}"
      peers="${peers:+${peers},}${peer}"
    done
    ;;
  esac

  printf "  [%s] persistent_peers/seeds: %s\n" "$moniker" "${peers:-(none)}"

  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set p2p.persistent_peers "$peers" -config-path /gnoland-data/config/config.toml
  docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config set p2p.seeds "$peers" -config-path /gnoland-data/config/config.toml

  # Validate final config
  if ! docker run --rm \
    -v "$data_dir:/gnoland-data" \
    --entrypoint gnoland \
    "$IMAGE" \
    config get -config-path /gnoland-data/config/config.toml >/dev/null; then
    printf "Error: invalid config for %s after mandatory keys\n" "$moniker" >&2
    exit 1
  fi
done

# ---- Step 3: Generate docker-compose.yml

printf "\n=== Step 3/3: Generating docker-compose.yml ===\n"

COMPOSE_FILE="$REPO_ROOT/docker-compose.yml"

cat >"$COMPOSE_FILE" <<EOF
# Generated by scripts/setup.sh — do not edit manually.
# Re-run 'make setup' to regenerate.

networks:
  gno-cluster:
    driver: overlay
    attachable: true

services:
EOF

for i in $(seq 1 "$N"); do
  moniker="val-${i}"
  if [ "$REMOTE" = true ]; then
    rpc_port=$BASE_RPC_PORT
    p2p_port=$BASE_P2P_PORT
  else
    rpc_port=$((BASE_RPC_PORT + (i - 1) * PORT_STEP))
    p2p_port=$((BASE_P2P_PORT + (i - 1) * PORT_STEP))
  fi

  if [ "$REMOTE" = true ]; then
    deploy_section="    deploy:
      placement:
        constraints:
          - node.labels.validator == ${moniker}
      restart_policy:
        condition: on-failure"
  else
    deploy_section="    deploy:
      restart_policy:
        condition: on-failure"
  fi

  cat >>"$COMPOSE_FILE" <<EOF
  gnoland-${moniker}:
    image: ${IMAGE}
    environment:
      MONIKER: ${moniker}
    command:
      - gnoland
      - start
      - --skip-genesis-sig-verification
      - -data-dir
      - /gnoland-data
      - -genesis
      - /genesis.json
    volumes:
      - ./nodes/${moniker}/gnoland-data:/gnoland-data
      - ./genesis.json:/genesis.json:ro
    ports:
      - "${rpc_port}:${rpc_port}"
      - "${p2p_port}:${p2p_port}"
    networks:
      - gno-cluster
${deploy_section}
    logging:
      driver: json-file
      options:
        max-size: 1g
        max-file: "30"

EOF
done

if [ "$REMOTE" = true ]; then
  monitoring_deploy="    deploy:
      placement:
        constraints:
          - node.labels.monitoring == true
      restart_policy:
        condition: on-failure"
else
  monitoring_deploy="    deploy:
      restart_policy:
        condition: on-failure"
fi

cat >>"$COMPOSE_FILE" <<EOF
  otelcol:
    image: otel/opentelemetry-collector-contrib:latest
    volumes:
      - ./telemetry/otelcol-config.yml:/etc/otelcol-contrib/config.yaml:ro
    networks:
      - gno-cluster
${monitoring_deploy}
    logging:
      driver: json-file
      options:
        max-size: 100m
        max-file: "1"

  prometheus:
    image: prom/prometheus:latest
    volumes:
      - ./telemetry/prometheus.yml:/etc/prometheus/prometheus.yml:ro
    networks:
      - gno-cluster
${monitoring_deploy}
    logging:
      driver: json-file
      options:
        max-size: 100m
        max-file: "1"

  tempo:
    image: grafana/tempo:latest
    command: ['-config.file=/etc/tempo.yaml']
    volumes:
      - ./telemetry/tempo.yml:/etc/tempo.yaml:ro
    networks:
      - gno-cluster
${monitoring_deploy}
    logging:
      driver: json-file
      options:
        max-size: 100m
        max-file: "1"

  grafana:
    image: grafana/grafana:latest
    environment:
      - GF_AUTH_ANONYMOUS_ENABLED=true
      - GF_AUTH_ANONYMOUS_ORG_ROLE=Admin
    volumes:
      - grafana_data:/var/lib/grafana
      - ./grafana/provisioning:/etc/grafana/provisioning:ro
    ports:
      - "\${GRAFANA_PORT:-3000}:3000"
    networks:
      - gno-cluster
${monitoring_deploy}
    logging:
      driver: json-file
      options:
        max-size: 100m
        max-file: "1"

volumes:
  grafana_data:
EOF

printf "  Written: docker-compose.yml\n"

# ---- Print INITIAL_VALSET

printf "\n=== INITIAL_VALSET ===\n"
printf "# Copy-paste into gen-genesis.sh:\n"
printf "INITIAL_VALSET=(\n"
for i in $(seq 1 "$N"); do
  printf '  "%s 1 %s %s"\n' "${MONIKERS[$i]}" "${ADDRESSES[$i]}" "${PUBKEYS[$i]}"
done
printf ")\n"

printf "\n=== Done ===\n"
printf "  Next steps:\n"
printf "    1. Copy genesis.json to the repo root\n"
printf "    2. make deploy\n"
