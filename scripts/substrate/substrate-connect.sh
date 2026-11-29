#!/usr/bin/env bash
set -uo pipefail
MODE=config
case "${1:-}" in
  "") ;;
  --values) MODE=values ;;
  --merge-script)
    for c in "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/connect-merge.sh" /usr/local/share/substrate/connect-merge.sh; do [ -r "$c" ] && { cat "$c"; exit 0; }; done
    echo "[connect] connect-merge.sh is missing from this image" >&2; exit 2 ;;
  --merge)
    echo "[connect] refusing --merge: it piped the client config (and any provider keys in it) into the container. Merge on the host instead:" >&2
    echo "  docker exec <container> substrate-connect --merge-script | bash -s -- ~/.metabob/config.json docker exec <container> substrate-connect --values" >&2
    exit 64 ;;
  *) echo "usage: substrate-connect [--values | --merge-script]" >&2; exit 64 ;;
esac
STATUS_BIN=""
for c in ${SUBSTRATE_STATUS_BIN:+"$SUBSTRATE_STATUS_BIN"} /usr/local/bin/substrate-status "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/substrate-status.sh"; do [ -x "$c" ] && { STATUS_BIN="$c"; break; }; done
[ -n "$STATUS_BIN" ] || { echo "[connect] substrate-status is missing from this image" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "[connect] jq required" >&2; exit 2; }
VERDICT="$("$STATUS_BIN" --quick --level seeded --json 2>/dev/null)"; RC=$?
if [ "$RC" != 0 ]; then
  echo "[connect] refusing: level 'seeded' is not pass, so there is no key a client can use yet." >&2
  printf '%s' "$VERDICT" | jq -r '.levels[] | select(.level=="live" or .level=="seeded") | "  \(.level)  \(.value)  \(.evidence)"' >&2 2>/dev/null || echo "  (no verdict: substrate-status exited $RC)" >&2
  echo "[connect] wait for it: substrate-status --wait seeded" >&2
  exit 1
fi
ENV_FILE="${SUBSTRATE_ENV_FILE:-/etc/substrate/env}"
envval() {
  local v=""
  [ -r "$ENV_FILE" ] && v="$(grep -m1 "^$1=" "$ENV_FILE" 2>/dev/null | cut -d= -f2- | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")"
  [ -n "$v" ] || v="$(printenv "$1" 2>/dev/null || true)"
  printf '%s' "$v"
}
KEY="$(envval METABOB_API_KEY)"
[ -n "$KEY" ] || { echo "[connect] refusing: METABOB_API_KEY is empty after seeding" >&2; exit 1; }
PREFIX="$(printf '%s' "$VERDICT" | jq -r '.port_prefix // empty' 2>/dev/null)"
PREFIX="${PREFIX:-18}"
if printf '%s' "$VERDICT" | jq -e '.launched_by_manifest == false' >/dev/null 2>&1; then
  echo "[connect] WARNING: this container was not launched by the launch manifest, so its host port mapping cannot be seen from here; the endpoint below assumes the default mapping" >&2
fi
HOST_PORT="$(printf '%s' "$VERDICT" | jq -r '.discovery_host_port // empty' 2>/dev/null)"
HOST_PORT="${HOST_PORT:-${PREFIX}100}"
if printf '%s' "$VERDICT" | jq -e '(.deprecated_port_aliases // []) | index("DISCOVERY_PORT")' >/dev/null 2>&1; then
  echo "[connect] WARNING: DISCOVERY_PORT is deprecated in favour of SUBSTRATE_PORT_PREFIX; honouring it (host port $HOST_PORT) as the launch manifest does" >&2
fi
ENDPOINT="http://127.0.0.1:${HOST_PORT}"
if [ "$(systemctl is-active development-vessel.service 2>/dev/null || true)" = "active" ]; then
  GAP_STORE_EP="http://127.0.0.1:${PREFIX}090"
else
  GAP_STORE_EP=""
  echo "[connect] this fleet runs no development-vessel, so the config names no gap store: a check-first glue test cannot be committed from this client (its tracked red is refused)" >&2
fi
if [ "$MODE" = values ]; then
  jq -n -c --arg e "$ENDPOINT" --arg k "$KEY" --arg g "$GAP_STORE_EP" '{endpoint:$e, discoveryEndpoint:$e, apiKey:$k} + (if $g == "" then {} else {gapStoreEndpoint:$g} end)' \
    || { echo "[connect] jq could not build the values; nothing printed" >&2; exit 2; }
  exit 0
fi
jq -n --arg e "$ENDPOINT" --arg k "$KEY" --arg g "$GAP_STORE_EP" '{metabob:{endpoint:$e, discoveryEndpoint:$e, apiKey:$k}} + (if $g == "" then {} else {substrate:{gapStoreEndpoint:$g}} end)' \
  || { echo "[connect] jq could not build the config; nothing printed" >&2; exit 2; }
{
  echo "[connect] stdout above is a FRESH client config. To update an existing ~/.substrate/config.json without losing its other keys, merge on the host (the file never enters the container; ~/.metabob/config.json is kept as a link to it for the cockpit):"
  echo "  docker exec <container> substrate-connect --merge-script | bash -s -- ~/.substrate/config.json docker exec <container> substrate-connect --values"
  echo "[connect] WARNING if either applies where the cockpit runs: METABOB_CONFIG_PATH, when set, overrides ~/.metabob/config.json; and if ./.metabob/config.json exists in the directory the cockpit starts in, it takes precedence over the file written here."
  echo "[connect] Register the cockpit (needs node/npx and Bun: https://bun.sh), then make one call such as registry_query:"
  echo "  claude mcp add metabob -- npx -y @metabob/mcp"
} >&2
