#!/usr/bin/env bash
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENABLED_VESSELS="\
surrealdb.service,\
valkey.service,\
discovery-vessel.service,\
identity-vessel.service,\
activity-api.service,\
concept-db.service,\
analysis-vessel.service,\
bootstrap-seeder.service,\
identity-seeder.service,\
concept-db-seeder.service,\
substrate-ready.service,\
journald-stdout-forwarder.service"
if [ $# -eq 0 ]; then printf 'ENABLED_VESSELS=%s\n' "$ENABLED_VESSELS"; exit 0; fi
ENV_IN=""
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --env-file) ENV_IN="${2:-}"; shift 2 ;;
    --env-file=*) ENV_IN="${1#--env-file=}"; shift ;;
    *) args+=("$1"); shift ;;
  esac
done
if [ -z "$ENV_IN" ] || [ ! -r "$ENV_IN" ]; then echo "[analysis-backend] --env-file <file> is required for a remote deploy" >&2; exit 2; fi
if grep -qE '^[[:space:]]*(export[[:space:]]+)?ENABLED_VESSELS=' "$ENV_IN"; then echo "[analysis-backend] $ENV_IN already sets ENABLED_VESSELS; remove it or deploy with deploy.sh directly" >&2; exit 2; fi
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
chmod 600 "$tmp"
cat "$ENV_IN" > "$tmp"
printf '\nENABLED_VESSELS=%s\n' "$ENABLED_VESSELS" >> "$tmp"
"$HERE/deploy.sh" --env-file "$tmp" "${args[@]}"
