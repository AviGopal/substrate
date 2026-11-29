#!/usr/bin/env bash
set -euo pipefail
MANIFEST="${SUBSTRATE_MANIFEST:-/usr/local/share/substrate/docker-compose.yml}"
case "${1:-}" in
  --path) printf '%s\n' "$MANIFEST"; exit 0 ;;
  "") ;;
  *) echo "usage: substrate-manifest [--path]" >&2; exit 2 ;;
esac
[ -f "$MANIFEST" ] || { echo "[manifest] $MANIFEST is missing from this image" >&2; exit 1; }
cat "$MANIFEST"
