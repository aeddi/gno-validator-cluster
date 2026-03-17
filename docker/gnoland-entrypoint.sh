#!/bin/sh

CONFIG="/gnoland-data/config/config.toml"

if [ ! -f "$CONFIG" ]; then
  printf "Error: config not found at %s.\nRun 'make setup' first.\n" "$CONFIG" >&2
  exit 1
fi

exec "$@"
