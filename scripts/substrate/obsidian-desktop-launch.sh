#!/usr/bin/env bash
set -uo pipefail
VAULT="${OBSIDIAN_VAULT:-/vaults/substrate-vault}"
DISPLAY_NUM="${OBSIDIAN_DISPLAY:-:0}"
DATA_JSON="${VAULT}/.obsidian/plugins/obsidian-vessel/data.json"
[ -f /etc/substrate/env ] && set -a && . /etc/substrate/env && set +a
PLUGIN_DIR="${VAULT}/.obsidian/plugins/obsidian-vessel"
mkdir -p "${PLUGIN_DIR}"
[ -f "${DATA_JSON}" ] || printf '%s\n' '{}' > "${DATA_JSON}"
tmp="$(mktemp)"
jq --arg key "${METABOB_API_KEY:-}" '
      .activityApiUrl   = "http://127.0.0.1:8080"
    | .websocketUrl     = "ws://127.0.0.1:8080/ws"
    | .conceptDbEndpoint = "http://127.0.0.1:8260"
    | .goalHostEndpoint = "http://127.0.0.1:8210"
    | .discoveryVesselEndpoint = "http://127.0.0.1:8100"
    | .advertisedHost   = "127.0.0.1"
    | .vesselId         = (if (.vesselId // "") == "" then "obsidian-vessel" else .vesselId end)
    | .vesselName       = (if (.vesselName // "") == "" then "Obsidian Knowledge Vessel" else .vesselName end)
    | (if $key != "" then .apiKey = $key else . end)
  ' "${DATA_JSON}" > "${tmp}" && mv "${tmp}" "${DATA_JSON}" \
  && echo "[obsidian-desktop] wrote in-container config to ${DATA_JSON}" >&2 || echo "[obsidian-desktop] WARN: could not write ${DATA_JSON}" >&2
mkdir -p /root/.config/obsidian
if [ ! -f /root/.config/obsidian/obsidian.json ]; then
  cat > /root/.config/obsidian/obsidian.json <<JSON
{"vaults":{"substratevault0000":{"path":"${VAULT}","ts":1700000000000,"open":true}}}
JSON
fi
OBSIDIAN_LS_DIR="/root/.config/obsidian/Local Storage/leveldb"
TRUST_KEY="enable-plugin-substratevault0000"
if ! grep -rq "${TRUST_KEY}" "${OBSIDIAN_LS_DIR}" 2>/dev/null; then
  mkdir -p "${OBSIDIAN_LS_DIR}"
  printf '%s' 'TUFOSUZFU1QtMDAwMDAxCg==' | base64 -d > "${OBSIDIAN_LS_DIR}/CURRENT"
  printf '%s' 'lXy5xSIAAQEabGV2ZWxkYi5CeXRld2lzZUNvbXBhcmF0b3ICAAMCBAA=' | base64 -d > "${OBSIDIAN_LS_DIR}/MANIFEST-000001"
  printf '%s' 'PhPZP5QAAQEAAAAAAAAAAwAAAAEHVkVSU0lPTgExARZNRVRBOmFwcDovL29ic2lkaWFuLm1kCwiv5dbC593sFxBDATZfYXBwOi8vb2JzaWRpYW4ubWQAAXN1YnN0cmF0ZXZhdWx0MDAwMC1yZWNlbnQtc2VhcmNoZXMgAVsicGF0aDpjb25jZXB0LWRiL2V4dHJhY3RlZCAgIl3LEAdnfAABBAAAAAAAAAACAAAAARZNRVRBOmFwcDovL29ic2lkaWFuLm1kCwiGr6a36N3sFxB5ATtfYXBwOi8vb2JzaWRpYW4ubWQAAXN1YnN0cmF0ZXZhdWx0MDAwMC1maWxlLWV4cGxvcmVyLXVuZm9sZA4BWyJTdWJzdHJhdGUiXQ4Q2jthAAEGAAAAAAAAAAIAAAABFk1FVEE6YXBwOi8vb2JzaWRpYW4ubWQMCKSvpfTo3ewXEJMBAShfYXBwOi8vb2JzaWRpYW4ubWQAAXNwZWxsY2hlY2stbGFuZ3VhZ2VzBQFudWxszIIpzm0AAQgAAAAAAAAAAgAAAAEWTUVUQTphcHA6Ly9vYnNpZGlhbi5tZAwI+r256Ond7BcQuQEBNF9hcHA6Ly9vYnNpZGlhbi5tZAABZW5hYmxlLXBsdWdpbi1zdWJzdHJhdGV2YXVsdDAwMDAFAXRydWXBASFDfQABCgAAAAAAAAACAAAAARZNRVRBOmFwcDovL29ic2lkaWFuLm1kDAi5v+/y6d3sFxC5AQE7X2FwcDovL29ic2lkaWFuLm1kAAFzdWJzdHJhdGV2YXVsdDAwMDAtZmlsZS1leHBsb3Jlci11bmZvbGQOAVsiU3Vic3RyYXRlIl0=' \
    | base64 -d > "${OBSIDIAN_LS_DIR}/000003.log"
  echo "[obsidian-desktop] seeded vault-trust flag (${TRUST_KEY}=true) into Local Storage" >&2
fi
CP_JSON="${VAULT}/.obsidian/community-plugins.json"
mkdir -p "${VAULT}/.obsidian"
if [ ! -f "${CP_JSON}" ]; then
  printf '%s\n' '["obsidian-vessel"]' > "${CP_JSON}"
elif ! jq -e 'index("obsidian-vessel")' "${CP_JSON}" >/dev/null 2>&1; then
  tmp="$(mktemp)"
  jq '. + ["obsidian-vessel"] | unique' "${CP_JSON}" > "${tmp}" && mv "${tmp}" "${CP_JSON}" || echo "[obsidian-desktop] WARN: could not patch ${CP_JSON}" >&2
fi
export DISPLAY="${DISPLAY_NUM}"
export ELECTRON_DISABLE_SANDBOX=1
exec /opt/obsidian/obsidian --no-sandbox --disable-gpu --disable-dev-shm-usage --disable-background-timer-throttling --disable-renderer-backgrounding --disable-backgrounding-occluded-windows
