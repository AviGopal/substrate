#!/usr/bin/env bash
apikey_cfg() { [ -n "${1:-}" ] && printf 'header = "Authorization: ApiKey %s"\n' "$1"; return 0; }
set -euo pipefail
if [ -z "${HUB:-}" ]; then echo "ERROR: set HUB=root@<hub-host> — this script has no default hub, by design." >&2; exit 2; fi
HUB="${HUB}"
SSH_KEY="${SSH_KEY:?set SSH_KEY to the path of the hub deploy key — this script has no default key, by design}"
HUB_CONTAINER_IP="${HUB_CONTAINER_IP:-172.17.0.2}"
HUB_PORT="${HUB_PORT:-8221}"
PORT=18225
BRIDGE_IP="$(ip route get 1.1.1.1 | grep -oE 'src [0-9.]+' | awk '{print $2}')"
BIND_IP="$BRIDGE_IP"
MKEY="$(python3 -c "import json;print(json.load(open('$HOME/.metabob/config.json'))['metabob']['apiKey'])")"
DISCOVERY="http://localhost:18100"
VESSEL_ID="llm-resolver-google-remote"
cleanup() {
  echo "[bootstrap-google-arm] cleaning up…"
  curl -s -m 5 -X DELETE "$DISCOVERY/vessels/$VESSEL_ID" -K <(apikey_cfg "$MKEY") >/dev/null || true
  [ -n "${TUNNEL_PID:-}" ] && kill "$TUNNEL_PID" 2>/dev/null || true
}
trap cleanup EXIT INT TERM
echo "[bootstrap-google-arm] tunnel ${BIND_IP}:${PORT} → hub ${HUB_CONTAINER_IP}:${HUB_PORT}"
ssh -N -o StrictHostKeyChecking=accept-new -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -i "$SSH_KEY" -L "${BIND_IP}:${PORT}:${HUB_CONTAINER_IP}:${HUB_PORT}" "$HUB" &
TUNNEL_PID=$!
sleep 2
kill -0 "$TUNNEL_PID" || { echo "tunnel failed"; exit 1; }
probe() {
  curl -s -m 20 -X POST "http://${BRIDGE_IP}:${PORT}/resolve" -H 'Content-Type: application/json' -d '{"type":"llm_completion","prompt":"Reply with the single word: alive","model":"gemini-2.5-flash","max_tokens":50}'
}
echo "[bootstrap-google-arm] probe: $(probe | head -c 120)"
register() {
  curl -s -m 10 -X POST "$DISCOVERY/register" -K <(apikey_cfg "$MKEY") -H 'Content-Type: application/json' -d @- <<JSON
{ "vesselId": "$VESSEL_ID", "vesselName": "hub google arm via ssh conduit (bootstrap)",
  "endpoint": "http://${BRIDGE_IP}:${PORT}",
  "shapes": ["llm_completion", "llmCompletion"],
  "resolve_endpoint": "/resolve", "resolve_request_format": "flat",
  "health_score": 1, "version": "bootstrap-conduit" }
JSON
}
echo "[bootstrap-google-arm] registering with local discovery (re-register every 120s; Ctrl-C to stop + deregister)"
while true; do
  register >/dev/null || echo "[bootstrap-google-arm] register failed (will retry)"
  sleep 120
done
